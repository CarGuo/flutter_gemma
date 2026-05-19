// Step 2 verification (kv-cache-multisession): ensure FfiInferenceModel's
// new multi-session bookkeeping does not regress its pre-existing
// single-session lifecycle invariants.
//
// These tests deliberately avoid initialize() / createSession() — those
// reach into native LiteRT-LM via ffiClient.createConversationHandle(...)
// and require a platform-specific libLiteRtLm.{so,dll,dylib}. Instead they
// probe the pure-Dart bookkeeping that Step 2 added on top of the upstream
// behaviour:
//
//   * liveSessionCount starts at 0 on a fresh model
//   * session getter returns null on a fresh model (legacy contract)
//   * close() on a fresh model is silent and idempotent, fires onClose,
//     and shuts the underlying client down
//   * createSession() after close() throws StateError (legacy contract)
//   * createSession(loraPath: ...) still throws UnsupportedError on the
//     FFI path (legacy contract)
//
// See docs/KV_CACHE_PLAN.md.

import 'package:flutter/foundation.dart';
import 'package:flutter_gemma/core/ffi/ffi_inference_model.dart';
import 'package:flutter_gemma/core/ffi/litert_lm_client.dart';
import 'package:flutter_gemma/core/model.dart';
import 'package:flutter_test/flutter_test.dart';

FfiInferenceModel _buildModel({VoidCallback? onClose}) {
  return FfiInferenceModel(
    ffiClient: LiteRtLmFfiClient(),
    maxTokens: 1024,
    modelType: ModelType.gemmaIt,
    onClose: onClose ?? () {},
  );
}

void main() {
  group('FfiInferenceModel — Step 2 multi-session bookkeeping', () {
    test('liveSessionCount is 0 on a fresh model', () {
      final m = _buildModel();
      expect(m.liveSessionCount, 0);
    });

    test('session getter returns null on a fresh model', () {
      final m = _buildModel();
      expect(m.session, isNull);
    });

    test('close() on a fresh model is silent and fires onClose', () async {
      var onCloseCalls = 0;
      final m = _buildModel(onClose: () => onCloseCalls++);
      await m.close();
      expect(onCloseCalls, 1);
      expect(m.liveSessionCount, 0);
    });

    test('close() is idempotent (second call still safe)', () async {
      final m = _buildModel();
      await m.close();
      await expectLater(m.close(), completes);
    });

    test('createSession after close throws StateError', () async {
      final m = _buildModel();
      await m.close();
      await expectLater(
        m.createSession(),
        throwsA(isA<StateError>()),
      );
    });

    test(
      'createSession with loraPath throws UnsupportedError on FFI path',
      () async {
        final m = _buildModel();
        await expectLater(
          m.createSession(loraPath: '/tmp/lora.bin'),
          throwsA(isA<UnsupportedError>()),
        );
      },
    );

    test(
      'createSession with loraPath also throws when independent: true',
      () async {
        final m = _buildModel();
        await expectLater(
          m.createSession(loraPath: '/tmp/lora.bin', independent: true),
          throwsA(isA<UnsupportedError>()),
        );
      },
    );
  });
}
