// Step 3 verification (kv-cache-multisession): ensure InferenceChat
// surfaces the new `keepNativeContext` flag with the documented default,
// and that toggling it off restores the legacy contract. We don't drive
// the full streaming generation pipeline here — that needs a real native
// session — so we only assert on the public configuration surface.
//
// See docs/KV_CACHE_PLAN.md Step 3.

import 'package:flutter_gemma/core/chat.dart';
import 'package:flutter_gemma/core/model.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('InferenceChat — Step 3 keepNativeContext flag', () {
    test('defaults to true (keep native KV cache across trim)', () {
      final chat = InferenceChat(
        sessionCreator: null,
        maxTokens: 1024,
        modelType: ModelType.gemmaIt,
      );
      expect(chat.keepNativeContext, isTrue);
    });

    test('honours explicit keepNativeContext: false (legacy behaviour)', () {
      final chat = InferenceChat(
        sessionCreator: null,
        maxTokens: 1024,
        modelType: ModelType.gemmaIt,
        keepNativeContext: false,
      );
      expect(chat.keepNativeContext, isFalse);
    });

    test('honours explicit keepNativeContext: true', () {
      final chat = InferenceChat(
        sessionCreator: null,
        maxTokens: 1024,
        modelType: ModelType.gemmaIt,
        keepNativeContext: true,
      );
      expect(chat.keepNativeContext, isTrue);
    });
  });
}
