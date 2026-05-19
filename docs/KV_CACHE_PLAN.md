# KV Cache & 多会话能力改造计划（flutter_gemma fork）

> 工作分支：`kv-cache-multisession`
> 起始 commit：`a8edeac`（origin/main）
> 目的：让 flutter_gemma 暴露稳定的多 conversation / KV cache 复用能力，
> 支撑上层 agent runtime 中"每个 AI 会话长期持有一个 native chat、不每次
> close、切换时管理对应 native chat 生命周期"的需求。

---

## 0. 背景结论（审计）

LiteRT-LM 这条技术栈分三层，KV cache 能力在不同层暴露程度不同：

| 层 | KV cache 能力 | flutter_gemma 现状 |
|---|---|---|
| LiteRT-LM 内核 (C++) | 真有 KV cache | 不可达 |
| LiteRT-LM C API (`native/litert_lm/include/engine.h`) | 隐式：复用 `LiteRtLmConversation*` | 已 binding，但 Dart 层单例化 |
| flutter_gemma Dart 层 | ❌ 单例 `_conversation`、token 满即重建 | 改造目标 |

关键证据：

- C API 支持有状态会话：`engine.h:288` `litert_lm_session_generate_content`、
  `engine.h:489` `litert_lm_conversation_send_message_stream` 都可以对**同一个
  conversation 反复调用**，KV cache 自然延续。
- C API **没有** clone / fork / save_state / restore_state / reset 等显式
  KV 控制（见 `lib/core/ffi/litert_lm_bindings.dart` 全量符号）。
- Dart 端把单例 `_conversation` 写死：
  - `lib/core/ffi/litert_lm_client.dart:45` `Pointer<LiteRtLmConversation>? _conversation;`
  - `lib/core/ffi/litert_lm_client.dart:442-445` `createConversation()` 进来
    第一件事就是 `litert_lm_conversation_delete(_conversation!)`。
- chat 层主动炸 KV cache：
  - `lib/core/chat.dart:540-566` `_recreateSessionWithReducedChunks()` 一旦
    上下文 ≥ `maxTokens - tokenBuffer` 就 close + 重建 + 回放整段历史。
  - `lib/core/chat.dart:568-582` `clearHistory()` 同理。
- 上层模型也是单例 session：`lib/core/ffi/ffi_inference_model.dart:37`
  `FfiInferenceModelSession? _session;`。

→ 所以你看到的"换 session = 冷启动"是 Dart 封装造成的，**不是 LiteRT-LM
本身的限制**。

---

## 1. 目标与非目标

**目标**

1. 同一个 `LiteRtLmFfiClient` / `FfiInferenceModel` 可同时持有 N 个独立
   `LiteRtLmConversation*`，互不污染。
2. 每个 `InferenceChat` / `InferenceModelSession` 持有自己 conversation 的
   句柄，KV cache 在该 chat 生命周期内持续累积（不再每次 close）。
3. 关闭某个 chat 不影响其它 chat，也不销毁 engine。
4. 提供"上下文逼近 max"时的可选策略（默认不再隐式 close+回放）。
5. 公共 API 向后兼容：旧调用方语义不变，新能力通过新 API / 可选参数提供。

**非目标**

1. 不修改 LiteRT-LM C API（不写 save_state / restore_state / truncate 等）。
2. 不实现真正的 KV slot 滑窗（C API 无此能力，留作 Phase 3 上游 PR）。
3. 不动 MediaPipe (Android `.task`) 路径。

---

## 2. 路线图（Step 0 → Step 6）

| Step | 主题 | 主要文件 | 状态 |
|---|---|---|---|
| 0 | 建立基线（分支 + 本文档） | `docs/KV_CACHE_PLAN.md` | ✅ 完成 |
| 1 | 引入 `ConversationHandle`，`LiteRtLmFfiClient` 改成多 handle | `lib/core/ffi/litert_lm_client.dart` | ✅ 完成 |
| 2 | `FfiInferenceModel(Session)` 持有 handle，多 session 并存 | `lib/core/ffi/ffi_inference_model.dart` | 待办 |
| 3 | 公共接口 `createChat` 增加独立性语义；`InferenceChat` 默认不再隐式重建 | `lib/flutter_gemma_interface.dart`、`lib/core/chat.dart` | 待办 |
| 4 | 多会话 KV 复用集成测试 | `example/integration_test/multi_chat_kvcache_test.dart` | 待办 |
| 5 | `search` subagent 扫描所有调用旧单例 API 的位置并修补 | example / integration_test 全域 | 待办 |
| 6 | 接到上层项目，跑真实 agent 多会话场景，回填性能数据 | 上层项目 | 待办 |

---

## 3. 每步验收清单模板

每个 Step 完成时，必须填写：

- 本步动机（一句话）
- 变更清单（带 `file:line`）
- 验收命令
- 验收结果摘要（成功/失败/数据）
- subagent 回归报告链接 / 摘要
- Open questions（若有）

---

## 4. 步骤日志

### Step 0 — 建立基线 ✅

- 动机：把所有改动收敛到 `kv-cache-multisession` 分支，建立逐步可审计
  的工作记录。
- 变更：
  - 切出 `kv-cache-multisession`（基于 `a8edeac`）
  - 新建 `docs/KV_CACHE_PLAN.md`（本文件）
- 验收命令：`git status --short && git log -n 1 --oneline`
- 验收结果：分支干净，HEAD = `a8edeac` Merge pull request #282 from Neo-vortex/main
- 回归：本步无代码变更，跳过 subagent 回归
- Open questions：无

### Step 1 — 引入 `ConversationHandle` ✅

- 动机：把 `LiteRtLmFfiClient` 的"单例 `Pointer<LiteRtLmConversation>?
  _conversation`"换成"多 handle 集合 + active handle"，让上层有能力同时
  持有多个独立 native conversation，每个独立 KV cache。**不改任何公共行为**——
  旧 5 个方法（`createConversation` / `sendMessageStreamRaw` / `sendMessage` /
  `cancelGeneration` / `closeConversation` / `getSessionMetrics`）保留为
  legacy shell，逐字节等价于上游语义。

- 变更清单：
  - `lib/core/ffi/litert_lm_client.dart`
    - 删除字段 `Pointer<LiteRtLmConversation>? _conversation;`（旧 L45）
    - 新增字段 `final Set<ConversationHandle> _liveHandles = {};`
      和 `ConversationHandle? _activeHandle;`
    - 新增 API：
      - `ConversationHandle createConversationHandle({...})` — 真正的工作函数
      - `Stream<String> sendMessageStreamRawOn(handle, json, {extraContext})`
      - `Future<String> sendMessageOn(handle, json, {extraContext})`
      - `void cancelGenerationOn(handle)`
      - `void disposeConversation(handle)`
      - `SessionMetrics getSessionMetricsOn(handle)`
      - `int get liveConversationCount`
      - `void _disposeHandleInternal(handle)`（私有）
      - `void _assertHandle(handle)`（私有）
    - Legacy shells（行为不变）：
      - `createConversation(...)` → 先 dispose 老 active，再
        `createConversationHandle(...)`，结果赋给 `_activeHandle`
      - `sendMessageStreamRaw(...)` / `sendMessage(...)` → 校验 active
        存在 → 委托 `*On(_activeHandle!, ...)`
      - `cancelGeneration()` / `closeConversation()` / `getSessionMetrics()`
        → 同上
      - `shutdown()` → 释放所有 live handles 后再 delete engine
    - 删除原 `_assertConversation()`（被 `_assertHandle` 取代）
  - `lib/core/ffi/litert_lm_client.dart` 文件底部新增顶层类
    `class ConversationHandle`（library-private 构造、`isDisposed` getter、
    `dispose()` 便利方法）
  - 新建 `test/core/ffi/litert_lm_client_handle_test.dart`：8 个纯 Dart
    单元测试覆盖 legacy shell + `liveConversationCount` + `shutdown` 幂等性

- 验收命令：
  ```
  flutter analyze lib/core/ffi/litert_lm_client.dart
  flutter test --no-pub test/core/ffi/litert_lm_client_handle_test.dart
  flutter test --no-pub
  ```

- 验收结果：
  - `flutter analyze`：基线 401 issues（全 info / 全是 example/* 的
    `avoid_print` 等历史遗留），改动后 401 issues。**新增 0 issue。**
  - 新增测试：8/8 通过
  - 全量测试：基线 316+/3-，改动后 324+/3-。新增 8 个全部通过；3 个
    pre-existing 失败完全相同，零回归。

- subagent 回归：扫描全 `lib/` 调用方，结论：
  - 调用方仅 4 处（`flutter_gemma_mobile.dart:389`、
    `flutter_gemma_desktop.dart:142`、`ffi_inference_model.dart:86/397/406`），
    全部使用 legacy shell。
  - 没有任何外部代码直接读 `_conversation` 字段、做 subclass、extension
    或反射。
  - `litert_lm_client_stub.dart`（web）构造即抛，不受影响。
  - 结论：**Step 1 改动对外行为零变化，可以安全合并。**

- Open questions：无（Step 2 才需要 `ffi_inference_model.dart` 真正切到
  handle API）。

### Step 2 — `FfiInferenceModel` 多 session 化 ⏳ 待办
### Step 3 — 公共接口 + `InferenceChat` 行为切换 ⏳ 待办
### Step 4 — 集成测试 ⏳ 待办
### Step 5 — 全仓回归扫描 ⏳ 待办
### Step 6 — 上层项目集成 + 性能数据 ⏳ 待办
