// Step 1 verification (kv-cache-multisession): ensure the refactored
// LiteRtLmFfiClient single-conversation API surface still behaves
// correctly when no native engine / conversation is attached.
//
// These tests intentionally avoid initialize() — that path requires a
// platform-specific libLiteRtLm.{so,dll,dylib}. Instead they probe the
// guard / legacy-shell logic that used to read _conversation directly,
// proving the refactor preserved upstream behaviour:
//
//   * cancelGeneration() on a fresh client: silent no-op
//   * closeConversation() on a fresh client: silent no-op
//   * getSessionMetrics() on a fresh client: returns empty SessionMetrics
//   * sendMessage() / sendMessageStreamRaw() on a fresh client: throw
//     StateError (engine not initialized OR no conversation)
//   * shutdown() on a fresh client: silent, idempotent
//   * liveConversationCount starts at 0
//
// See docs/KV_CACHE_PLAN.md.

import 'package:flutter_gemma/core/ffi/litert_lm_client.dart';
import 'package:flutter_gemma/flutter_gemma_interface.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('LiteRtLmFfiClient — Step 1 multi-handle refactor', () {
    test('liveConversationCount is 0 on a fresh client', () {
      final c = LiteRtLmFfiClient();
      expect(c.liveConversationCount, 0);
    });

    test('cancelGeneration is a silent no-op without an active handle', () {
      final c = LiteRtLmFfiClient();
      expect(() => c.cancelGeneration(), returnsNormally);
    });

    test('closeConversation is a silent no-op without an active handle', () {
      final c = LiteRtLmFfiClient();
      expect(() => c.closeConversation(), returnsNormally);
      expect(c.liveConversationCount, 0);
    });

    test('getSessionMetrics returns empty metrics without an active handle',
        () {
      final c = LiteRtLmFfiClient();
      final m = c.getSessionMetrics();
      expect(m, isA<SessionMetrics>());
      expect(m.totalTokens, 0);
      expect(m.inputTokens, 0);
      expect(m.outputTokens, 0);
    });

    test('sendMessage throws StateError on a fresh client', () async {
      final c = LiteRtLmFfiClient();
      await expectLater(
        c.sendMessage('{"role":"user","content":[]}'),
        throwsA(isA<StateError>()),
      );
    });

    test('sendMessageStreamRaw throws StateError on a fresh client', () {
      final c = LiteRtLmFfiClient();
      expect(
        () => c.sendMessageStreamRaw('{"role":"user","content":[]}'),
        throwsA(isA<StateError>()),
      );
    });

    test('shutdown on a fresh client is a silent no-op', () {
      final c = LiteRtLmFfiClient();
      expect(() => c.shutdown(), returnsNormally);
      expect(c.liveConversationCount, 0);
    });

    test('shutdown is idempotent', () {
      final c = LiteRtLmFfiClient();
      c.shutdown();
      expect(() => c.shutdown(), returnsNormally);
      expect(c.liveConversationCount, 0);
    });
  });
}
