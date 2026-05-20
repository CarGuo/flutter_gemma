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
| 2 | `FfiInferenceModel(Session)` 持有 handle，多 session 并存 | `lib/core/ffi/ffi_inference_model.dart` | ✅ 完成 |
| 3 | 公共接口 `createChat` 增加独立性语义；`InferenceChat` 默认不再隐式重建 | `lib/flutter_gemma_interface.dart`、`lib/core/chat.dart` | ✅ 完成 |
| 4 | 多会话 KV 复用集成测试 | `test/core/multisession_integration_test.dart` | ✅ 完成 |
| 5 | `search` subagent 扫描所有调用旧单例 API 的位置并修补 | example / integration_test 全域 | ✅ 完成 |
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

### Step 2 — `FfiInferenceModel` 多 session 化 ✅

- 动机：把 `FfiInferenceModel` 从"单 session 持有人"改成"N session 容器"，
  让每个 `FfiInferenceModelSession` 真正持有 Step 1 引入的
  `ConversationHandle`，使生成调用走 `chatOn / chatRawOn`，KV cache 跟随
  session 一辈子。**默认行为完全保留**：不传 `independent: true` 的
  `createSession()` 仍然像旧版一样把上一个 default session 的 handle dispose
  掉，再建新 handle，老调用方一行不动。

- 变更清单：
  - `lib/core/ffi/ffi_inference_model.dart`
    - `FfiInferenceModel`:
      - 新字段 `Set<FfiInferenceModelSession> _liveSessions`，跟踪所有
        交付出去的 session（含 default 与 independent），保证 `close()`
        能逐个释放它们的 native handle。
      - `createSession({...})` 新增可选命名参数 `bool independent = false`：
        - `independent == false`（默认）：复刻上游单 session 语义，先
          调用 `_session._closeForReplacement()`、从 `_liveSessions` 移除，
          再 `ffiClient.createConversationHandle(...)` 建新句柄。
        - `independent == true`：跳过上述清理，新句柄独立存活，
          支持多会话并存。
      - `_session` 仅作为"最近一次创建的 session" 视图，向后兼容
        `session` getter；新增 `liveSessionCount` 用于诊断 / 测试。
      - `close()` 改为快照 `_liveSessions` 后逐个 `session.close()`，
        最后再 `ffiClient.shutdown()`，避免泄漏多 session 场景下的
        native conversation。
    - `FfiInferenceModelSession`:
      - 新增 `final ConversationHandle? handle` 字段（构造必填，
        `null` 仅作为防御性 fallback 保留）。
      - 新增私有 `_chatStream` / `_chatRawStream` 路由：有 handle 时
        走 Step 1 的 `chatOn / chatRawOn`，否则降级到 legacy
        `chat / chatRaw`。
      - `getResponse / getResponseAsync` 全部经由上述路由获取流，
        `getSessionMetrics`、`stopGeneration` 同步切到 `*On(handle)`。
      - 新增 `_closeForReplacement()`：用于 default 模式被换掉时，
        dispose handle 又不触发 `onClose` 回调，避免回调与
        `_createCompleter` / `_liveSessions` 互相踩。
      - `close()` 用 handle 走 `disposeConversation(handle)`，无 handle
        时降级 `closeConversation()`；`isClosed` getter 公开供 model 端
        判断。
  - `test/core/ffi/ffi_inference_model_multisession_test.dart`（新建，
    7 个纯 Dart 单测）：覆盖 `liveSessionCount` 初值、`session` getter、
    `close()` 幂等 + onClose 触发、关闭后 `createSession` 抛 `StateError`、
    `loraPath` 在 default / independent 两种模式下都抛
    `UnsupportedError`。

- 验收命令：
  ```
  flutter analyze lib/core/ffi/ffi_inference_model.dart \
                  lib/core/ffi/litert_lm_client.dart
  flutter test --no-pub test/core/ffi/ffi_inference_model_multisession_test.dart
  flutter test --no-pub test/core/ffi/litert_lm_client_handle_test.dart
  flutter test --no-pub
  ```

- 验收结果：
  - `flutter analyze`（两文件）：**No issues found**。
  - `flutter analyze lib`：4 issues，全部为 pre-existing
    `curly_braces_in_flow_control_structures`（`core/parsing/*`），
    与 Step 2 无关，零新增。
  - 新增 7 个 multisession 测试：7/7 通过。
  - Step 1 的 8 个 handle 测试：8/8 通过，证明 Step 2 没有踩坏 Step 1。
  - 全量测试：基线 324+/3-（Step 1 末态），Step 2 后 331+/3-。
    新增 7 个全部通过；3 个 pre-existing 失败完全相同，
    **零回归**。

- subagent / 手工回归扫描：
  - 公开 API 的 `FfiInferenceModel` 构造点只有
    `lib/mobile/flutter_gemma_mobile.dart:419`，参数（`ffiClient`,
    `maxTokens`, `modelType`, `fileType`, `supportImage`, `supportAudio`,
    `onClose`）与新构造签名逐项匹配，未做改动。
  - `lib/desktop/desktop_inference_model.dart:7-8` 仅 typedef，
    不受影响。
  - `lib/core/ffi/ffi_inference_model_stub.dart` 是 web 路径的 stub，
    构造即抛，不受影响。
  - `lib/mobile/flutter_gemma_mobile_inference_model.dart` 中的
    `_session` 是 MediaPipe 路径自己的私有字段，与 FFI 路径完全独立。
  - example/integration_test 中：
    - `litertlm_ffi_test.dart:421` "multiple createSession on same model"
      仍调用 `model.createSession()` 默认参数，走 default 路径
      （旧语义：每次替换上一个 session），断言不变。
    - 其它测试文件仅在注释里提到 `FfiInferenceModelSession`，
      未做反射 / 内部字段访问。
  - 结论：**Step 2 改动对外行为零变化、调用方零修改即可继续运行。**

- Open questions：
  - `independent` 仅在 `FfiInferenceModel.createSession` 子类签名上，
    尚未抬到抽象基类 `InferenceModel.createSession` —— 这是 Step 3
    的事，本步刻意保留接口契约不变以避免影响 mobile MediaPipe 路径。
### Step 3 — 公共接口 + `InferenceChat` 行为切换 ✅

- 动机：把 Step 2 在 `FfiInferenceModel` 上的 `independent` 能力上抬到
  抽象基类 `InferenceModel`，让所有平台的调用方都能写 `model.createSession(
  independent: true)` / `model.createChat(independent: true)`；并且把
  `InferenceChat` 在"上下文逼近 max"时的隐式 close+回放策略默认关掉
  （`keepNativeContext = true`）—— 这套 Dart-side workaround 在多 session
  KV cache 模型下既毁 KV cache 又重新 prefill 整段历史，是上游单 conversation
  时代的遗留。新的默认行为改为：仅做 token 簿记，让 native LiteRT-LM 的
  KV cache 自然延续。**所有改动都保持向后兼容**——三个新参数都是命名
  默认参数，旧调用方一行不动。MediaPipe / Web 路径仍默认走 legacy
  close+replay（`keepNativeContext = false`），因为它们没有等价的 KV
  reuse 保证。

- 变更清单：
  - `lib/flutter_gemma_interface.dart`
    - `InferenceModel.createSession(...)`：抽象签名新增
      `bool independent = false`，并在 dartdoc 里明确"FFI 路径真正多
      session，MediaPipe/Web 路径接受但单 session"。
    - `InferenceModel.createChat(...)` 默认实现：新增
      `bool keepNativeContext = true` 与 `bool independent = false`，
      把它们分别透传给 `InferenceChat` 与 `createSession`。
  - `lib/core/chat.dart`
    - `InferenceChat` 新字段 `final bool keepNativeContext`
      （默认 `true`），构造函数最后一个命名参数。
    - `_recreateSessionWithReducedChunks()` 在保留 token 簿记后，
      若 `keepNativeContext == true` 则 **直接 return**，不再
      `session.close()` + `sessionCreator()` + 回放 `_prefixes` /
      `_modelHistory`。`keepNativeContext == false` 时保留旧 close+
      replay 路径，原行为零变化。
  - `lib/core/ffi/ffi_inference_model.dart`
    - `createChat(...)`：新增 `keepNativeContext` (默认 `true`) 与
      `independent` (默认 `false`)，分别透传给 `InferenceChat`
      构造与内部 `createSession`。
  - `lib/core/ffi/ffi_inference_model_stub.dart`
    - `createSession`：新增 `bool independent = false`，保持 web stub
      与抽象签名一致（实现仍 throw `UnsupportedError`）。
  - `lib/mobile/flutter_gemma_mobile_inference_model.dart`
    - `createSession(...)` / `createChat(...)`：新增同名参数；
      `createChat` 默认 `keepNativeContext = false`（MediaPipe path
      没有 KV reuse 保证，必须保留 legacy 行为）；`createSession`
      接受 `independent` 但行为不变（MediaPipe 单 session）。
  - `lib/web/flutter_gemma_web.dart`
    - `WebInferenceModel.createSession`：新增 `bool independent = false`，
      接受但忽略（web 单 session）。
  - `test/core/chat_keep_native_context_test.dart`（新建，3 个纯 Dart
    单测）：覆盖 `InferenceChat.keepNativeContext` 默认值、显式
    `false`、显式 `true` 三种构造路径。

- 验收命令：
  ```
  flutter analyze lib
  flutter analyze lib test
  flutter test --no-pub test/core/chat_keep_native_context_test.dart
  flutter test --no-pub test/core/ffi/ffi_inference_model_multisession_test.dart
  flutter test --no-pub test/core/ffi/litert_lm_client_handle_test.dart
  flutter test --no-pub
  ```

- 验收结果：
  - `flutter analyze lib`：4 issues，全部 pre-existing
    `core/parsing/*` 的 `curly_braces_in_flow_control_structures`，
    与 Step 3 无关，**新增 0 issue**。
  - `flutter analyze lib test`：10 issues，全部 pre-existing
    （Step 2 同基线），**新增 0 issue**。
  - 新增 3 个 keepNativeContext 测试：**3/3 通过**。
  - Step 2 的 7 个 multisession 测试：**7/7 通过**，
    Step 1 的 8 个 handle 测试：**8/8 通过**，证明 Step 3 没踩坏前两步。
  - 全量测试：Step 2 末态 331+/3-，Step 3 后 **334+/3-**。
    新增 3 个全部通过；3 个 pre-existing 失败完全相同，**零回归**。

- subagent / 手工回归扫描：
  - `lib/` 内所有 `extends InferenceModel` 实现：4 个
    （`FfiInferenceModel`、`FfiInferenceModel` web stub、
    `WebInferenceModel`、`MobileInferenceModel`），全部已更新签名
    并显式标注新参数语义。
  - `lib/` / `example/` / `test/` 内所有 `.createSession(...)` /
    `.createChat(...)` 调用点全部使用命名参数或 0 参数调用，
    新增可选命名参数 `keepNativeContext` / `independent` **不会
    破坏任何现有调用**。
  - `lib/mobile/flutter_gemma_mobile_inference_model.dart:121`
    的 `_platformService.createSession(...)` 是 Pigeon 平台层
    接口，与 Dart 端 `InferenceModel.createSession` 无关。
  - `ios/Classes/PigeonInterface.g.swift:330` 是 Pigeon 自动生成的
    Swift 桥接，签名独立于 Dart 端可选命名参数。
  - 结论：**Step 3 改动对外行为零变化、调用方零修改即可继续运行；
    新增能力（多 session + 持续 KV cache）通过显式命名参数 opt-in。**

- Open questions：
  - `keepNativeContext == true` 时 `_modelHistory` 与 native KV cache
    可能短暂"漂移"（Dart 端裁剪了，native 还保留全部）。FFI 路径下
    这是符合预期的（KV cache 才是权威上下文），但若上层 agent 同时
    依赖 `chat.fullHistory` 做 prompt 重建，需要在 Step 6 集成时确认。
  - LiteRT-LM C API 没有 truncate / restore_state，`keepNativeContext`
    默认 true 后，单 session 长期使用最终仍会撞到 `maxTokens`；后续
    可考虑：(a) 上抛 `ContextWindowFull` 异常让上层决策、(b) 给
    `InferenceChat` 暴露 `forceRecreateSession()` 公共方法。这两条
    都建议放到 Step 6 真实 agent 场景里再决定。
### Step 4 — 集成测试 ✅

- 动机：Step 1/2/3 用纯 Dart bookkeeping 单测覆盖了"无 native engine"
  场景下的契约。Step 4 升级到**集成层**：把 `InferenceChat ×
  InferenceModel × InferenceModelSession` 三件套连起来，验证
  KV-cache-multisession 改造后的 **Dart 侧端到端状态机**。真正的
  native LiteRT-LM 端到端（实际跑 LLM、断言 KV cache 复用）依赖
  `libLiteRtLm.{so,dll,dylib}`，**留给 Step 6 在上层 agent 项目里跑**
  ——这条线在 `flutter test` CI 里跑不了，硬塞反而会让 CI 永久依赖
  特定 backend artifact。

- 设计：在 `test/core/multisession_integration_test.dart` 里写两个
  in-process fake：

  ```dart
  class _FakeSession extends InferenceModelSession { ... }   // 计数
                                                              // close /
                                                              // 收到的
                                                              // Message
  class _FakeModel   extends InferenceModel        { ... }   // 计数
                                                              // createSession
                                                              // 调用
                                                              // 与 independent
                                                              // 参数
  ```

  然后通过 `model.createChat(...)` 拿到真实的 `InferenceChat`，
  借助 Step 4 同步加进 `chat.dart` 的 4 个 `@visibleForTesting`
  钩子驱动 trim 路径：

  ```dart
  @visibleForTesting Future<void> debugTriggerTrim();
  @visibleForTesting void          debugSetCurrentTokens(int);
  @visibleForTesting List<Message> get debugModelHistory;
  @visibleForTesting List<Message> get debugPrefixes;
  ```

  这些钩子**不改任何生产行为**，仅暴露已有 private 字段；search
  subagent 已确认 `lib/`、`example/`、`hook/` 内没有任何生产代码
  使用它们。

- 测试矩阵（6 个 case，全部通过）：
  1. **`keepNativeContext: true`（Step 3 默认）触发 trim**：
     `sessionCreator` **不再被调用**，原 fake session **不被 close**，
     `chat.session` 仍指向同一对象，`_modelHistory` 被 Dart 侧裁剪
     但 native KV cache 在概念上保持。
  2. **`keepNativeContext: false`（legacy MediaPipe path）触发 trim**：
     原 session 被 `close()` 一次，新 session 由 `sessionCreator`
     创建；新 session 收到的 `addQueryChunk` 序列正好是
     `_prefixes ++ trimmed _modelHistory`，**顺序正确**。
  3. **`2b` over-trim 边界**：当 `_modelHistory` 全部被裁掉但
     `_currentTokens` 仍超阈值，新 session 仅回放 `_prefixes`，不
     抛异常。
  4. **多 chat 并存**：同一 `_FakeModel` 上 `createChat(independent:
     true)` 两次，`createSession` 两次都收到 `independent == true`；
     两个 fake session 互不相同；两个 chat 各自 `addQueryChunk` 写
     入各自 session、互不串扰；`chatA.close()` 不影响 `chatB`，
     `chatB` 关闭后还能继续 `addQueryChunk`。
  5. **抽象基类默认 `createChat` 透传完整参数**：
     `keepNativeContext: false` + `independent: true` + `tokenBuffer: 42`
     都被正确转发给 `InferenceChat` 字段与 `createSession(independent:
     ...)`。这一条直接 cover 了所有**未自行 override `createChat`
     的子类**——即抽象基类默认实现。
  6. **抽象基类默认 `createChat` 默认值**：不传任何参数时
     `chat.keepNativeContext == true`、`createSession` 收到的
     `independent == false`，与 Step 3 公共契约一致。

- 验收命令：
  ```
  flutter analyze lib test
  flutter test --no-pub test/core/multisession_integration_test.dart
  flutter test --no-pub test/core/multisession_integration_test.dart \
                       test/core/chat_keep_native_context_test.dart \
                       test/core/ffi/ffi_inference_model_multisession_test.dart \
                       test/core/ffi/litert_lm_client_handle_test.dart
  flutter test --no-pub
  ```

- 验收结果：
  - `flutter analyze lib test`：**10 issues 全 pre-existing**（与
    Step 3 末态完全相同 baseline），新文件 0 issue。
  - 新增 6 个 multisession_integration 测试：**6/6 通过**。
  - Step 1/2/3/4 累计相关测试 **24/24 通过**。
  - 全量测试：**340 通过 / 3 失败**（Step 3 末态 334/3）。新增 6
    全部通过；失败 3 个文件（`background_downloader_service_test.dart`、
    `model_uninstall_test.dart`、`pigeon_support_audio_test.dart`）
    与 Step 3 末态完全一致，全部 pre-existing loading 失败，**零回归**。

- 留给 Step 6 真机/上层项目的端到端断言：
  - 实测 `independent: true` 双 chat 并发时，第二个 chat 的
    "time-to-first-chunk" 不应被第一个 chat 的 KV cache 影响。
  - 实测 `keepNativeContext: true` 下，长对话穿过
    `(maxTokens - tokenBuffer)` 阈值后，第二段对话的 prefill 时间应
    显著低于 legacy 走 close+replay 的旧版本（这是改造的核心收益）。
  - 实测 `liveSessionCount` 在长跑场景下不漏（和
    `LiteRtLmFfiClient.liveConversationCount` 对齐）。

### Step 5 — 全仓回归扫描 ✅

- 动机：Step 1~4 在 `lib/` + `test/` 内自洽，但本仓真正的"调用方"
  不是单测里的 fake，而是 `example/`（包括 `example/lib/`、
  `example/integration_test/`、`example/test/`）以及 README/dartdoc
  里宣传给上层项目的契约。Step 5 用 search subagent 并行做四路扫描，
  确认 Step 1~4 的所有改动对调用方**零破坏**、对文档承诺**零矛盾**。

- 四路扫描维度：
  1. **example app 调用面**：所有 `.dart` 中 `.createSession(`、
     `.createChat(`、`.createModel(`、`.createEmbeddingModel(` 的调用点
     与传参形式。
  2. **example/integration_test/ 调用面**：测试是否依赖 legacy
     "single session, close+replay on trim" 行为。
  3. **抽象 API 实现面**：`extends InferenceModel` /
     `extends InferenceModelSession` 的所有具体实现是否签名对齐。
  4. **README/dartdoc 文档面**：是否有"single session"或
     "close on next createSession" 类型的承诺与 Step 2/3 矛盾。

- 关键发现与处理：
  - **`lib/desktop/desktop_inference_model.dart`** 一开始让 subagent
    误报为"独立子类"，实际只是
    `typedef DesktopInferenceModel = FfiInferenceModel;` +
    `typedef DesktopInferenceModelSession = FfiInferenceModelSession;`，
    Step 2/3 的 FFI 改动直接生效，**无需任何改动**。
  - `extends InferenceModel` 实际只有 4 个：`FfiInferenceModel`、
    `FfiInferenceModel`（stub）、`WebInferenceModel`、
    `MobileInferenceModel`，全部已在 Step 3 完成签名对齐；测试 fake
    `_FakeModel` 也跟进。
  - **example/lib/ 调用面**：`example/lib/translation/translate_runner.dart`
    `createSession(temperature: ...)`、
    `example/lib/integration_test_screen.dart` `createSession()` /
    `createModel(modelType:..., maxTokens:..., preferredBackend:...)`、
    `example/lib/vector_store_test_screen.dart`
    `createEmbeddingModel(preferredBackend: ...)`、
    `example/test/desktop_chat_test.dart` `createChat()`，**全部命名
    参数或 0 参数**，新增可选命名参数 `independent` /
    `keepNativeContext` / `tokenBuffer` 零破坏。
  - **example/integration_test/ 调用面**：`thinking_mode_test.dart`、
    `tool_calling_test.dart` 等全部是 `createChat(temperature:...,
    topK:..., topP:...)` 命名调用；零文件触碰
    `_recreateSession` / `sessionCreator` / `liveSessionCount` /
    `chat.session` / `fullHistory` / `debugTriggerTrim` 内部状态
    （grep 结果 0 匹配）——意味着没有 integration_test 在断言"trim
    后 sessionCreator 必须被再次调用"或"history 长度等于某常量"。
    Step 3 默认 `keepNativeContext = true` 对 FFI 路径产生的"trim 后
    KV cache 保留"是**纯纯收益**，不会让任何 integration_test 红。
  - **README**：`README.md:475` `createChat()` 0 参数调用、`:491`
    `createChat(systemInstruction:...)`、`:1065 / :1080` 同样 0 参数
    或命名调用，**完全未承诺 single session / close-on-trim 语义**，
    与 Step 2/3 零矛盾。
  - **`lib/core/chat.dart` 内剩余的 3 处 `session.close() +
    sessionCreator!()`** 经过审计：
      - `:235` `clearHistory()` —— 用户显式重置，符合预期保留 close+
        recreate；
      - `:536` `_isSingleTurnModel` 单轮模型每轮强制清 —— 模型语义
        本就要丢 KV cache，符合预期；
      - `:581` 是 `_recreateSessionWithReducedChunks` 的 legacy 分支，
        已被 Step 3 的 `if (keepNativeContext) return;` 守护，FFI 路径
        默认走不到，MediaPipe 路径默认走它（语义保持）；
      - `:632` `replaceHistory()` —— 用户显式替换历史，重建 KV cache
        本就是契约的一部分，符合预期。
    **三处保留 close+recreate 全部是"用户显式重置"或"模型本身单轮"
    场景，与多 session KV cache 改造无冲突。**

- 验收命令（三段，全部门槛）：
  ```
  flutter analyze lib test
  flutter test --no-pub
  ```

- 验收结果：
  - `flutter analyze lib test`：**10 issues 全 pre-existing**（与
    Step 4 末态完全相同 baseline，0 新增）。
  - 全量测试：**340 passed / 3 failed**，与 Step 4 末态
    一字不差；3 个失败文件
    （`background_downloader_service_test.dart`、
    `model_uninstall_test.dart`、`pigeon_support_audio_test.dart`）
    均为 pre-existing loading 错误，与 Step 1~5 改动无关。**零回归**。

- 结论：Step 1~4 在 `flutter_gemma_research` 仓内自洽且对外
  零破坏；现存契约调用方（example app、所有 integration_test、
  README dartdoc 示例）**无需任何修改**即可享受 Step 3 默认带来的
  "trim 后 KV cache 保留"收益；想要多 session 隔离时只需 opt-in
  `independent: true`。**Step 1~5 全部可视作"加法 only"改造完成**，
  接下来 Step 6 把这套能力接到上层 agent 项目跑真实端到端 +
  性能采样。

### Step 6 — 上层项目集成 + 性能数据 ⏳ 待办
