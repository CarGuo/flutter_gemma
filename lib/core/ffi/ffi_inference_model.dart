import 'dart:async';

import 'package:flutter/foundation.dart';

import '../../flutter_gemma_interface.dart';
import '../message.dart';
import '../model.dart';
import '../tool.dart';
import '../chat.dart';
import '../extensions.dart';
import '../parsing/sdk_response_parser.dart';
import 'litert_lm_client.dart';

/// FFI implementation of InferenceModel using dart:ffi → LiteRT-LM C API.
/// Shared between desktop and mobile (iOS) for .litertlm models.
///
/// Multi-session / KV-cache support (kv-cache-multisession branch, Step 2):
///
/// Each [FfiInferenceModelSession] now owns its own
/// [ConversationHandle] from [LiteRtLmFfiClient], so multiple sessions can
/// coexist on the same engine without invalidating each other's KV cache.
///
/// Default (`independent == false`) preserves the legacy single-session
/// semantics bit-for-bit: each new [createSession] disposes the handle of
/// the previously created default session, exactly mirroring the upstream
/// behaviour where `createConversation()` clobbered any prior conversation.
///
/// Pass `independent: true` to opt into the new behaviour: a new handle
/// is created without touching prior live sessions. Each independent
/// session must be `close()`d explicitly to release its native KV cache.
///
/// See `docs/KV_CACHE_PLAN.md` for the full rationale.
class FfiInferenceModel extends InferenceModel {
  FfiInferenceModel({
    required this.ffiClient,
    required this.maxTokens,
    required this.modelType,
    this.fileType = ModelFileType.litertlm,
    this.supportImage = false,
    this.supportAudio = false,
    required this.onClose,
  });

  final LiteRtLmFfiClient ffiClient;
  final ModelType modelType;
  @override
  final ModelFileType fileType;
  @override
  final int maxTokens;
  final bool supportImage;
  final bool supportAudio;
  final VoidCallback onClose;

  /// Most recently created session (default-mode). Returned by [session]
  /// for backward compatibility with single-session callers.
  FfiInferenceModelSession? _session;

  /// Every live session this model has handed out, including independent
  /// ones. Tracked so [close] can release all native conversations.
  final Set<FfiInferenceModelSession> _liveSessions =
      <FfiInferenceModelSession>{};

  Completer<InferenceModelSession>? _createCompleter;
  bool _isClosed = false;

  @override
  InferenceModelSession? get session => _session;

  /// Number of currently live (un-closed) sessions held by this model.
  /// Exposed mainly for tests / diagnostics.
  int get liveSessionCount => _liveSessions.length;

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
    // Step 2 extension: opt into multi-session mode. When true the new
    // session does not clobber the previously created default session;
    // both remain live with independent KV caches until close()d.
    bool independent = false,
  }) async {
    if (_isClosed) {
      throw StateError(
          'Model is closed. Create a new instance to use it again');
    }

    if (loraPath != null) {
      throw UnsupportedError(
        'LoRA weights are not supported on the .litertlm FFI path '
        '(loraPath=$loraPath). Track upstream LiteRT-LM C API support; '
        'remove loraPath or use a MediaPipe .task model on Android/iOS.',
      );
    }

    // Independent sessions intentionally skip the in-flight de-duplication
    // because their whole point is to coexist with whatever else is being
    // built. Default-mode keeps the original "one create at a time" guard.
    if (!independent) {
      if (_createCompleter case Completer<InferenceModelSession> completer) {
        return completer.future;
      }
    }

    final completer = independent
        ? Completer<InferenceModelSession>()
        : (_createCompleter = Completer<InferenceModelSession>());
    final sessionSw = Stopwatch()..start();

    try {
      // For Gemma 4, push tools into the SDK conversation config so it can
      // render native `<|tool>declaration:...<tool|>` tokens via minja. Other
      // model types still use Dart-side prompt injection in chat.dart.
      final toolsJson = (modelType == ModelType.gemma4 && tools.isNotEmpty)
          ? SdkResponseParser.serializeToolsForSdk(tools)
          : null;

      // Default-mode: replicate upstream's "one active conversation"
      // behaviour by disposing the previous default session's handle
      // before allocating a new one. Independent sessions skip this so
      // multiple KV caches stay alive in parallel.
      if (!independent && _session != null) {
        final prev = _session!;
        if (!prev.isClosed) {
          prev._closeForReplacement();
        }
        // _closeForReplacement intentionally skips the onClose callback
        // (we do not want it to null out _createCompleter mid-creation).
        // Drop the dead session from _liveSessions ourselves so it doesn't
        // leak across many createSession() calls.
        _liveSessions.remove(prev);
        _session = null;
      }

      final beforeConv = sessionSw.elapsedMilliseconds;
      final handle = ffiClient.createConversationHandle(
        systemMessage: systemInstruction,
        toolsJson: toolsJson,
        temperature: temperature,
        topK: topK,
        topP: topP,
        seed: randomSeed,
      );
      debugPrint(
          '[FfiInferenceModel/perf] createConversation (FFI): ${sessionSw.elapsedMilliseconds - beforeConv}ms '
          '(independent=$independent, liveHandles=${ffiClient.liveConversationCount})');

      late final FfiInferenceModelSession session;
      session = FfiInferenceModelSession(
        ffiClient: ffiClient,
        handle: handle,
        modelType: modelType,
        fileType: fileType,
        supportImage: enableVisionModality ?? supportImage,
        supportAudio: enableAudioModality ?? supportAudio,
        enableThinking: enableThinking,
        onClose: () {
          _liveSessions.remove(session);
          if (identical(_session, session)) {
            _session = null;
            _createCompleter = null;
          }
        },
      );
      _liveSessions.add(session);
      // _session always tracks the most recently created session (whether
      // independent or default). The session getter therefore preserves
      // its upstream meaning of "the latest session you made".
      _session = session;

      completer.complete(session);
      debugPrint(
          '[FfiInferenceModel/perf] createSession total: ${sessionSw.elapsedMilliseconds}ms '
          '(liveSessions=${_liveSessions.length})');
      return session;
    } catch (e, st) {
      completer.completeError(e, st);
      if (!independent) _createCompleter = null;
      rethrow;
    }
  }

  @override
  Future<InferenceChat> createChat({
    double temperature = .8,
    int randomSeed = 1,
    int topK = 1,
    double? topP,
    int tokenBuffer = 256,
    String? loraPath,
    bool? supportImage,
    bool? supportAudio,
    List<Tool> tools = const [],
    bool? supportsFunctionCalls,
    bool isThinking = false,
    ModelType? modelType,
    ToolChoice toolChoice = ToolChoice.auto,
    int? maxFunctionBufferLength,
    String? systemInstruction,
    // Step 3 (kv-cache-multisession): defaults match the public interface
    // — keep native KV cache across trim, single-session per model.
    bool keepNativeContext = true,
    bool independent = false,
  }) async {
    if (_isClosed) {
      throw StateError(
          'Model is closed. Create a new instance to use it again');
    }
    chat = InferenceChat(
      sessionCreator: () => createSession(
        temperature: temperature,
        randomSeed: randomSeed,
        topK: topK,
        topP: topP,
        loraPath: loraPath,
        enableVisionModality: supportImage ?? this.supportImage,
        enableAudioModality: supportAudio ?? this.supportAudio,
        systemInstruction: systemInstruction,
        enableThinking: isThinking,
        tools: tools,
        independent: independent,
      ),
      maxTokens: maxTokens,
      tokenBuffer: tokenBuffer,
      supportImage: supportImage ?? this.supportImage,
      supportAudio: supportAudio ?? this.supportAudio,
      supportsFunctionCalls: supportsFunctionCalls ?? false,
      maxFunctionBufferLength:
          maxFunctionBufferLength ?? defaultMaxFunctionBufferLength,
      tools: tools,
      modelType: modelType ?? this.modelType,
      isThinking: isThinking,
      fileType: fileType,
      toolChoice: toolChoice,
      systemInstruction: systemInstruction,
      keepNativeContext: keepNativeContext,
    );
    await chat!.initSession();
    return chat!;
  }

  @override
  Future<void> close() async {
    _isClosed = true;
    try {
      // Snapshot because session.close() removes from _liveSessions.
      final sessions = List<FfiInferenceModelSession>.from(_liveSessions);
      for (final s in sessions) {
        if (!s.isClosed) {
          await s.close();
        }
      }
    } finally {
      ffiClient.shutdown();
      onClose();
    }
  }
}

/// FFI implementation of InferenceModelSession.
/// Buffers query chunks until [getResponse] is called.
///
/// Each session pins to a single [ConversationHandle], guaranteeing its
/// LiteRT-LM KV cache survives across [getResponse] / [getResponseAsync]
/// calls and is independent of any other coexisting session. See
/// `docs/KV_CACHE_PLAN.md` (Step 2).
class FfiInferenceModelSession extends InferenceModelSession
    with RawSdkResponseSession {
  FfiInferenceModelSession({
    required this.ffiClient,
    required this.handle,
    required this.modelType,
    required this.fileType,
    required this.supportImage,
    required this.supportAudio,
    this.enableThinking = false,
    required this.onClose,
  });

  final LiteRtLmFfiClient ffiClient;

  /// The conversation handle this session is pinned to. Lives for the
  /// lifetime of the session; disposed in [close]. May be null only if
  /// the caller used the legacy code path that pre-dates Step 2 — current
  /// code always provides a handle.
  final ConversationHandle? handle;

  final ModelType modelType;
  final ModelFileType fileType;
  final bool supportImage;
  final bool supportAudio;
  final bool enableThinking;
  final VoidCallback onClose;

  final StringBuffer _queryBuffer = StringBuffer();
  final List<Uint8List> _pendingImages = [];
  Uint8List? _pendingAudio;
  bool _isClosed = false;

  /// True once [close] (or [_closeForReplacement]) has run. Read by the
  /// owning [FfiInferenceModel] so it can skip already-disposed sessions
  /// during model shutdown.
  bool get isClosed => _isClosed;

  /// Last full raw JSON response from SDK. For Gemma 4 this is the structured
  /// OpenAI Chat Completions object (with `tool_calls` if any). chat.dart reads
  /// it via [lastRawResponse] before fallback to text extraction.
  String? _lastRawResponse;

  /// Most recent raw SDK JSON. Returns the response of the last [getResponse]
  /// or [getResponseAsync]. For Gemma 4 use [LiteRtLmFfiClient.extractToolCalls]
  /// on this string to surface tool calls.
  @override
  String? get lastRawResponse => _lastRawResponse;

  void _assertNotClosed() {
    if (_isClosed) {
      throw StateError('Session is closed');
    }
  }

  @override
  Future<void> addQueryChunk(Message message) async {
    _assertNotClosed();
    final prompt =
        message.transformToChatPrompt(type: modelType, fileType: fileType);
    _queryBuffer.write(prompt);

    if (message.hasImage && supportImage) {
      if (message.imageBytes != null) {
        _pendingImages.add(message.imageBytes!);
      }
      for (final image in message.images) {
        if (!_pendingImages.contains(image)) {
          _pendingImages.add(image);
        }
      }
    }
    if (message.hasAudio && message.audioBytes != null && supportAudio) {
      _pendingAudio = message.audioBytes;
    }
  }

  /// Stream raw SDK JSON for this session. Uses the pinned [handle] when
  /// available so KV cache reuse is guaranteed; falls back to the legacy
  /// active-conversation path otherwise (kept for defensive compatibility
  /// only — current code always supplies a handle).
  Stream<String> _chatRawStream(
    String text, {
    List<Uint8List>? images,
    Uint8List? audio,
  }) {
    final h = handle;
    if (h != null) {
      return ffiClient.chatRawOn(
        h,
        text,
        imageBytes: images,
        audioBytes: audio,
        enableThinking: enableThinking,
      );
    }
    return ffiClient.chatRaw(
      text,
      imageBytes: images,
      audioBytes: audio,
      enableThinking: enableThinking,
    );
  }

  /// Stream plain-text chunks for this session, pinned to [handle] when
  /// available. See [_chatRawStream].
  Stream<String> _chatStream(
    String text, {
    List<Uint8List>? images,
    Uint8List? audio,
  }) {
    final h = handle;
    if (h != null) {
      return ffiClient.chatOn(
        h,
        text,
        imageBytes: images,
        audioBytes: audio,
        enableThinking: enableThinking,
      );
    }
    return ffiClient.chat(
      text,
      imageBytes: images,
      audioBytes: audio,
      enableThinking: enableThinking,
    );
  }

  @override
  Future<String> getResponse() async {
    _assertNotClosed();
    final text = _queryBuffer.toString();
    _queryBuffer.clear();
    final audio = _pendingAudio;
    final images =
        _pendingImages.isNotEmpty ? List<Uint8List>.from(_pendingImages) : null;
    _pendingAudio = null;
    _pendingImages.clear();

    final genSw = Stopwatch()..start();
    int? firstChunkMs;
    var chunkCount = 0;

    // For Gemma 4, walk raw SDK JSON so chat.dart can read `tool_calls` via
    // [LiteRtLmFfiClient.extractToolCalls]. Other models keep the existing
    // text-only fast path (raw JSON cache stays null).
    if (modelType == ModelType.gemma4) {
      final rawBuffer = StringBuffer();
      final textBuffer = StringBuffer();
      await for (final rawChunk in _chatRawStream(
        text,
        images: images,
        audio: audio,
      )) {
        if (firstChunkMs == null) {
          firstChunkMs = genSw.elapsedMilliseconds;
          debugPrint(
              '[FfiInferenceModelSession/perf] time-to-first-chunk (prefill): ${firstChunkMs}ms');
        }
        chunkCount++;
        rawBuffer.write(rawChunk);
        textBuffer.write(LiteRtLmFfiClient.extractTextFromResponse(rawChunk));
      }
      _lastRawResponse = rawBuffer.toString();
      _logGenerationStats(genSw, firstChunkMs, chunkCount);
      return textBuffer.toString();
    }

    _lastRawResponse = null;
    final buffer = StringBuffer();
    await for (final chunk in _chatStream(
      text,
      images: images,
      audio: audio,
    )) {
      if (firstChunkMs == null) {
        firstChunkMs = genSw.elapsedMilliseconds;
        debugPrint(
            '[FfiInferenceModelSession/perf] time-to-first-chunk (prefill): ${firstChunkMs}ms');
      }
      chunkCount++;
      buffer.write(chunk);
    }
    _logGenerationStats(genSw, firstChunkMs, chunkCount);
    return buffer.toString();
  }

  void _logGenerationStats(Stopwatch sw, int? firstChunkMs, int chunks) {
    final total = sw.elapsedMilliseconds;
    if (firstChunkMs == null || chunks == 0) {
      debugPrint(
          '[FfiInferenceModelSession/perf] generation total: ${total}ms (no chunks emitted)');
      return;
    }
    final decodeMs = total - firstChunkMs;
    final decodeRate = chunks > 1 && decodeMs > 0
        ? ((chunks - 1) * 1000.0 / decodeMs).toStringAsFixed(1)
        : 'n/a';
    debugPrint(
        '[FfiInferenceModelSession/perf] generation total: ${total}ms '
        '(prefill ${firstChunkMs}ms + decode ${decodeMs}ms over $chunks chunks, '
        '~$decodeRate chunks/sec)');
  }

  @override
  Stream<String> getResponseAsync() async* {
    _assertNotClosed();
    final text = _queryBuffer.toString();
    _queryBuffer.clear();
    final audio = _pendingAudio;
    final images =
        _pendingImages.isNotEmpty ? List<Uint8List>.from(_pendingImages) : null;
    _pendingAudio = null;
    _pendingImages.clear();

    final genSw = Stopwatch()..start();
    int? firstChunkMs;
    var chunkCount = 0;

    if (modelType == ModelType.gemma4) {
      final rawBuffer = StringBuffer();
      await for (final rawChunk in _chatRawStream(
        text,
        images: images,
        audio: audio,
      )) {
        if (firstChunkMs == null) {
          firstChunkMs = genSw.elapsedMilliseconds;
          debugPrint(
              '[FfiInferenceModelSession/perf] (async) time-to-first-chunk (prefill): ${firstChunkMs}ms');
        }
        chunkCount++;
        rawBuffer.write(rawChunk);
        yield LiteRtLmFfiClient.extractTextFromResponse(rawChunk);
      }
      _lastRawResponse = rawBuffer.toString();
      _logGenerationStats(genSw, firstChunkMs, chunkCount);
      return;
    }

    _lastRawResponse = null;
    await for (final chunk in _chatStream(
      text,
      images: images,
      audio: audio,
    )) {
      if (firstChunkMs == null) {
        firstChunkMs = genSw.elapsedMilliseconds;
        debugPrint(
            '[FfiInferenceModelSession/perf] (async) time-to-first-chunk (prefill): ${firstChunkMs}ms');
      }
      chunkCount++;
      yield chunk;
    }
    _logGenerationStats(genSw, firstChunkMs, chunkCount);
  }

  @override
  SessionMetrics getSessionMetrics() {
    final h = handle;
    if (h != null && !h.isDisposed) {
      return ffiClient.getSessionMetricsOn(h);
    }
    return ffiClient.getSessionMetrics();
  }

  @override
  Future<int> sizeInTokens(String text) async {
    return (text.length / 4).ceil();
  }

  @override
  Future<void> stopGeneration() async {
    final h = handle;
    if (h != null && !h.isDisposed) {
      ffiClient.cancelGenerationOn(h);
    } else {
      ffiClient.cancelGeneration();
    }
  }

  /// Internal: dispose the handle and mark this session closed when the
  /// owning model is replacing it with a fresh default-mode session. Skips
  /// the public [close] so `onClose` callbacks (which mutate _liveSessions
  /// while we may be iterating it) fire only for explicit caller-driven
  /// closes.
  void _closeForReplacement() {
    if (_isClosed) return;
    _isClosed = true;
    _queryBuffer.clear();
    _pendingImages.clear();
    _pendingAudio = null;
    final h = handle;
    if (h != null && !h.isDisposed) {
      ffiClient.disposeConversation(h);
    } else {
      ffiClient.closeConversation();
    }
  }

  @override
  Future<void> close() async {
    if (_isClosed) return;
    _isClosed = true;
    _queryBuffer.clear();
    _pendingImages.clear();
    _pendingAudio = null;
    final h = handle;
    if (h != null && !h.isDisposed) {
      ffiClient.disposeConversation(h);
    } else {
      // Defensive fallback: pre-Step-2 sessions or already-disposed handles
      // fall back to clearing whatever the client treats as active.
      ffiClient.closeConversation();
    }
    onClose();
  }
}
