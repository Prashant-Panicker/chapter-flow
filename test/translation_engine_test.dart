import 'dart:typed_data';

import 'package:chapterflow/services/ai_provider.dart';
import 'package:chapterflow/models/glossary_entry.dart';
import 'package:chapterflow/services/translation_engine.dart';
import 'package:chapterflow/services/translation_exceptions.dart';
import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('user-locked glossary entries override conflicting bindings', () {
    final engine = _engine('');
    const corrected = GlossaryEntry(source: '张三', english: 'Zhang San',
      style: GlossaryStyle.transliteration, type: 'character', locked: true);
    const corrupt = GlossaryEntry(source: '张三', english: 'Li Si',
      style: GlossaryStyle.english, type: 'character');
    expect(engine.relevantTerms('张三 walked away', [corrupt, corrected]), [corrected]);
  });

  test('Rapid Read uses a dedicated condensed prompt', () async {
    RequestOptions? request;
    final engine = _engine(
      'data: {"choices":[{"delta":{"content":"Concise narrative"},"finish_reason":"stop"}]}\n'
      'data: [DONE]\n',
      mode: TranslationMode.rapid,
      onRequest: (value) => request = value,
    );
    await engine.translateChunk('source', terms: const [], continuity: '',
      shouldCancel: () => false, onStreamProgress: (_) {});
    final messages = (request!.data as Map)['messages'] as List;
    expect((messages.first as Map)['content'], contains('25–30%'));
  });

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

  test('accepts SSE without a space and ignores usage-only events', () async {
    final engine = _engine(
      'data:{"choices":[{"delta":{"content":"Hello"},"finish_reason":"stop"}]}\n'
      'data:{"choices":[],"usage":{"completion_tokens":1}}\n'
      'data:[DONE]\n',
    );
    expect(
        await engine.translateChunk(
          'source',
          terms: const [],
          continuity: '',
          shouldCancel: () => false,
          onStreamProgress: (_) {},
        ),
        'Hello');
  });

  test('batches rapid deltas without losing the final output', () async {
    final engine = _engine(
      '${'data:{"choices":[{"delta":{"content":"x"}}]}\n' * 1000}'
      'data:[DONE]\n',
    );
    final updates = <String>[];
    final result = await engine.translateChunk(
      'source',
      terms: const [],
      continuity: '',
      shouldCancel: () => false,
      onStreamProgress: updates.add,
    );
    expect(result, 'x' * 1000);
    expect(updates.last, result);
    expect(updates.length, lessThan(100));
  });

  test('oversized paragraphs prefer sentence boundaries', () {
    final engine = _engine('');
    final source = '${'a' * 2000}. ${'b' * 1800}';
    final chunks = engine.chunkText(source);
    expect(chunks, ['${'a' * 2000}.', 'b' * 1800]);
    expect(
        chunks.every((chunk) => chunk.length <= TranslationEngine.chunkChars),
        isTrue);
  });
}

TranslationEngine _engine(String body, {TranslationMode mode = TranslationMode.full,
  void Function(RequestOptions)? onRequest}) {
  final dio = Dio(BaseOptions(baseUrl: 'https://test.invalid'))
    ..httpClientAdapter = _StreamAdapter(body, onRequest: onRequest);
  return TranslationEngine(
    dio: dio,
    model: 'test-model',
    mode: mode,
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
  _StreamAdapter(this.body, {this.onRequest});

  final void Function(RequestOptions)? onRequest;

  final String body;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    onRequest?.call(options);
    return ResponseBody.fromString(body, 200);
  }

  @override
  void close({bool force = false}) {}
}
