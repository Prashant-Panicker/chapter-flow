import 'dart:typed_data';

import 'package:chapterflow/services/ai_provider.dart';
import 'package:chapterflow/services/translation_engine.dart';
import 'package:chapterflow/services/translation_exceptions.dart';
import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('accepts a normally completed translation stream', () async {
    final engine = _engine(
      'data: {"choices":[{"delta":{"content":"Hello"},"finish_reason":null}]}\n'
      'data: {"choices":[{"delta":{},"finish_reason":"stop"}]}\n'
      'data: [DONE]\n',
    );

    final result = await engine.translateChunk(
      'source',
      terms: const [],
      continuity: '',
      shouldCancel: () => false,
      onStreamProgress: (_) {},
    );

    expect(result, 'Hello');
  });

  test('rejects a stream that ends without a completion signal', () async {
    final engine = _engine(
      'data: {"choices":[{"delta":{"content":"Partial"},"finish_reason":null}]}\n',
    );

    await expectLater(
      engine.translateChunk(
        'source',
        terms: const [],
        continuity: '',
        shouldCancel: () => false,
        onStreamProgress: (_) {},
      ),
      throwsA(isA<StateError>()),
    );
  });

  test('rejects output truncated by the provider token limit', () async {
    final engine = _engine(
      'data: {"choices":[{"delta":{"content":"Partial"},"finish_reason":null}]}\n'
      'data: {"choices":[{"delta":{},"finish_reason":"length"}]}\n',
    );

    await expectLater(
      engine.translateChunk(
        'source',
        terms: const [],
        continuity: '',
        shouldCancel: () => false,
        onStreamProgress: (_) {},
      ),
      throwsA(isA<StateError>()),
    );
  });
}

TranslationEngine _engine(String body) {
  final dio = Dio(BaseOptions(baseUrl: 'https://test.invalid'))
    ..httpClientAdapter = _StreamAdapter(body);
  return TranslationEngine(
    dio: dio,
    model: 'test-model',
    mode: TranslationMode.full,
    provider: AiProvider.kimi,
    cancelToken: CancelToken(),
    modelParams: ({
      required bool thinkingEnabled,
      bool stream = false,
      int? maxTokens,
    }) =>
        <String, dynamic>{},
  );
}

class _StreamAdapter implements HttpClientAdapter {
  _StreamAdapter(this.body);

  final String body;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    return ResponseBody.fromString(body, 200);
  }

  @override
  void close({bool force = false}) {}
}
