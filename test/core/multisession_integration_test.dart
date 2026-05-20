// Step 4 verification (kv-cache-multisession): pure-Dart integration
// tests covering the *Dart-side* state machine that ties InferenceChat,
// InferenceModel and InferenceModelSession together when multi-session
// KV cache reuse is in play.
//
// These tests deliberately use in-process fakes — a real end-to-end run
// against LiteRT-LM C API requires a platform-specific
// libLiteRtLm.{so,dll,dylib} and lives in
// `example/integration_test/multi_chat_kvcache_test.dart` (Step 6 will
// wire that one up against the upper agent project).
//
// What we cover here:
//
//   1. `keepNativeContext: true` (Step 3 default): when InferenceChat
//      hits its trim threshold the *same* underlying session is reused
//      — no recreate, no replay. This is the bit that lets the native
//      LiteRT-LM KV cache survive a "context window near max" event.
//
//   2. `keepNativeContext: false` (legacy MediaPipe path): trim still
//      closes the old session, asks the sessionCreator for a fresh one,
//      and replays both `_prefixes` and the trimmed `_modelHistory`.
//
//   3. Two `InferenceChat`s built on the same model coexist with fully
//      independent fake sessions — each tracks its own history, its own
//      `currentTokens`, its own session.close() call.
//
//   4. The default `InferenceModel.createChat` implementation in the
//      abstract base class correctly forwards
//      `keepNativeContext` / `independent` / `tokenBuffer` to
//      InferenceChat and to `createSession`.
//
// See docs/KV_CACHE_PLAN.md Step 4.

import 'package:flutter_gemma/core/message.dart';
import 'package:flutter_gemma/core/model.dart';
import 'package:flutter_gemma/core/tool.dart';
import 'package:flutter_gemma/flutter_gemma_interface.dart';
import 'package:flutter_test/flutter_test.dart';

class _FakeSession extends InferenceModelSession {
  _FakeSession(this.id);

  final int id;
  int closeCalls = 0;
  bool get isClosed => closeCalls > 0;
  final List<Message> received = <Message>[];

  @override
  Future<void> addQueryChunk(Message message) async {
    received.add(message);
  }

  @override
  Future<String> getResponse() async => '';

  @override
  Stream<String> getResponseAsync() async* {}

  @override
  Future<int> sizeInTokens(String text) async => text.length;

  @override
  Future<void> stopGeneration() async {}

  @override
  SessionMetrics getSessionMetrics() => SessionMetrics();

  @override
  Future<void> close() async {
    closeCalls++;
  }
}

class _FakeModel extends InferenceModel {
  _FakeModel({this.maxTokens = 1024});

  @override
  final int maxTokens;
  @override
  final ModelFileType fileType = ModelFileType.litertlm;

  int _nextId = 0;
  final List<_FakeSession> created = <_FakeSession>[];
  final List<bool> createSessionIndependentArg = <bool>[];

  _FakeSession? _latest;

  @override
  InferenceModelSession? get session => _latest;

  @override
  Future<InferenceModelSession> createSession({
    double temperature = .8,
    int randomSeed = 1,
    int topK = 1,
    double? topP,
    String? loraPath,
    bool? enableVisionModality,
    bool? enableAudioModality,
    String? systemInstruction,
    bool enableThinking = false,
    List<Tool> tools = const [],
    bool independent = false,
  }) async {
    createSessionIndependentArg.add(independent);
    final s = _FakeSession(_nextId++);
    created.add(s);
    _latest = s;
    return s;
  }

  @override
  Future<void> close() async {}
}

void main() {
  group('Step 4: multi-session KV cache integration (Dart-side)', () {
    test(
        '1. keepNativeContext: true — trim does NOT recreate or close session',
        () async {
      final model = _FakeModel(maxTokens: 100);
      final chat = await model.createChat(
        tokenBuffer: 10,
        // explicit for clarity; this is also the abstract default.
        keepNativeContext: true,
      );

      expect(model.created.length, 1,
          reason: 'createChat should call sessionCreator exactly once');
      final initialSession = model.created.first;
      expect(initialSession.closeCalls, 0);

      // Seed history + tokens past the threshold (maxTokens - tokenBuffer).
      await chat.addQueryChunk(const Message(text: 'turn-1', isUser: true));
      await chat.addQueryChunk(const Message(text: 'turn-2', isUser: false));
      await chat.addQueryChunk(const Message(text: 'turn-3', isUser: true));
      chat.debugSetCurrentTokens(95); // 95 >= (100 - 10)

      await chat.debugTriggerTrim();

      expect(model.created.length, 1,
          reason:
              'sessionCreator must NOT be called again under keepNativeContext: true');
      expect(initialSession.closeCalls, 0,
          reason: 'native session must stay alive — KV cache survives trim');
      expect(identical(chat.session, initialSession), isTrue,
          reason: 'chat.session must still point at the original session');
      expect(chat.currentTokens < 95, isTrue,
          reason: 'token bookkeeping should still trim history Dart-side');
      expect(chat.debugModelHistory.length < 3, isTrue,
          reason: '_modelHistory should be trimmed even when KV cache is kept');
    });

    test(
        '2. keepNativeContext: false — trim closes session, recreates, '
        'replays prefixes + trimmed model history', () async {
      final model = _FakeModel(maxTokens: 100);
      final chat = await model.createChat(
        tokenBuffer: 10,
        keepNativeContext: false, // legacy MediaPipe path
      );

      final initialSession = model.created.first;

      // Seed prefix + history. Use addQueryChunk with `prefix: true` to
      // populate _prefixes (this is what supportsFunctionCalls flows do).
      // Each "turn-N" text is 6 chars so our fake `sizeInTokens` returns 6
      // per entry: trim from 95 below the 90 threshold by removing exactly
      // one entry, leaving two model-history entries to replay.
      await chat.addQueryChunk(
        const Message(text: 'PREFIX-tools-prompt', isUser: true),
        false,
        true, // prefix
      );
      await chat.addQueryChunk(const Message(text: 'turn-1', isUser: true));
      await chat.addQueryChunk(const Message(text: 'turn-2', isUser: false));
      await chat.addQueryChunk(const Message(text: 'turn-3', isUser: true));
      chat.debugSetCurrentTokens(95);

      // Sanity: prefix + 3 history entries went to the original session.
      expect(initialSession.received.length, 4);

      await chat.debugTriggerTrim();

      expect(initialSession.closeCalls, 1,
          reason: 'legacy path must close the old session');
      expect(model.created.length, 2,
          reason: 'legacy path must request a fresh session from creator');
      final newSession = model.created.last;
      expect(identical(chat.session, newSession), isTrue);

      // Newly created session should have received exactly:
      //   1 prefix message + 2 trimmed model-history messages = 3
      // (we trimmed 'turn-1' to drop _currentTokens from 95 → 89 < 90).
      expect(newSession.received.length, 3,
          reason: 'replay = prefixes + trimmed _modelHistory');
      expect(newSession.received[0].text, 'PREFIX-tools-prompt',
          reason: '_prefixes must be replayed before _modelHistory');
      expect(newSession.received[1].text, 'turn-2');
      expect(newSession.received[2].text, 'turn-3');
    });

    test(
        '2b. keepNativeContext: false — over-trim drains _modelHistory but '
        'still replays _prefixes', () async {
      // Edge case: the trim loop stops when _modelHistory is empty even if
      // _currentTokens is still above the threshold. The new session must
      // still come up cleanly with just the prefix(es) replayed.
      final model = _FakeModel(maxTokens: 100);
      final chat = await model.createChat(
        tokenBuffer: 10,
        keepNativeContext: false,
      );

      await chat.addQueryChunk(
        const Message(text: 'PFX', isUser: true),
        false,
        true,
      );
      // Each text is 2 chars → 2 fake tokens; 3 entries × 2 = 6 < (95 - 90).
      await chat.addQueryChunk(const Message(text: 't1', isUser: true));
      await chat.addQueryChunk(const Message(text: 't2', isUser: false));
      await chat.addQueryChunk(const Message(text: 't3', isUser: true));
      chat.debugSetCurrentTokens(95);

      await chat.debugTriggerTrim();

      final newSession = model.created.last;
      expect(newSession.received.length, 1,
          reason: 'all 3 history entries trimmed; only the prefix replays');
      expect(newSession.received.first.text, 'PFX');
    });

    test(
        '3. Two InferenceChats on one model: independent sessions, '
        'independent close()', () async {
      final model = _FakeModel(maxTokens: 100);

      final chatA = await model.createChat(
        tokenBuffer: 10,
        independent: true,
      );
      final chatB = await model.createChat(
        tokenBuffer: 10,
        independent: true,
      );

      expect(model.created.length, 2);
      final sessionA = model.created[0];
      final sessionB = model.created[1];
      expect(identical(sessionA, sessionB), isFalse);

      // Both invocations of createSession must have received independent: true.
      expect(model.createSessionIndependentArg, [true, true]);

      // Drive separate histories — they must not bleed into each other.
      await chatA.addQueryChunk(const Message(text: 'A-1', isUser: true));
      await chatA.addQueryChunk(const Message(text: 'A-2', isUser: false));
      await chatB.addQueryChunk(const Message(text: 'B-1', isUser: true));

      expect(sessionA.received.map((m) => m.text), ['A-1', 'A-2']);
      expect(sessionB.received.map((m) => m.text), ['B-1']);

      // Closing chatA must not affect chatB's session.
      await chatA.close();
      expect(sessionA.closeCalls, 1);
      expect(sessionB.closeCalls, 0);

      // chatB stays usable.
      await chatB.addQueryChunk(const Message(text: 'B-2', isUser: false));
      expect(sessionB.received.map((m) => m.text), ['B-1', 'B-2']);
    });

    test(
        '4. abstract InferenceModel.createChat forwards independent + '
        'keepNativeContext + tokenBuffer to sessionCreator and chat',
        () async {
      // Drives the *default* implementation in flutter_gemma_interface.dart
      // (not overridden by FfiInferenceModel / mobile / web), proving every
      // subclass that doesn't override createChat inherits the wiring.
      final model = _FakeModel(maxTokens: 200);
      final chat = await model.createChat(
        tokenBuffer: 42,
        keepNativeContext: false,
        independent: true,
      );

      expect(chat.keepNativeContext, isFalse);
      expect(chat.tokenBuffer, 42);
      expect(model.createSessionIndependentArg, [true]);

      // The default implementation must use the ModelType default
      // (gemmaIt) and the model's own fileType.
      expect(chat.modelType, ModelType.gemmaIt);
      expect(chat.fileType, ModelFileType.litertlm);
    });

    test(
        '4b. abstract InferenceModel.createChat defaults: '
        'keepNativeContext: true, independent: false', () async {
      final model = _FakeModel();
      final chat = await model.createChat();

      expect(chat.keepNativeContext, isTrue,
          reason: 'public default exposes Step 3 KV-cache-friendly behaviour');
      expect(model.createSessionIndependentArg, [false],
          reason: 'public default keeps single-session semantics for callers '
              'that have not opted in');
    });
  });
}
