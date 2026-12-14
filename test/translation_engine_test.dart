import 'dart:typed_data';
import 'dart:convert';

import 'package:chapterflow/services/ai_provider.dart';
import 'package:chapterflow/models/glossary_entry.dart';
import 'package:chapterflow/services/translation_engine.dart';
import 'package:chapterflow/services/interface_labels.dart';
import 'package:chapterflow/services/translation_exceptions.dart';
import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const label = GlossaryEntry(source: '加入書籤', english: 'Add to Bookmarks',
      style: GlossaryStyle.english, type: 'Interface label');
  const source = '故事第一段。\n\n加入書籤\n\n故事第二段。';

  test('interface labels are not injected as story glossary terms', () {
    expect(_engine('').relevantTerms(source, [label]), isEmpty);
  });

  test('all reading styles omit website controls and preserve narrative mentions', () async {
    for (final mode in TranslationMode.values) {
      RequestOptions? request;
      final output = 'He arrived.\n\nAdd to Bookmarks\n\nShe said add to bookmarks and smiled.';
      final response = jsonEncode({'choices': [{'delta': {'content': output}, 'finish_reason': 'stop'}]});
      final engine = _engine('data: $response\n\ndata: [DONE]\n\n',
        mode: mode, onRequest: (value) => request = value);
      final result = await engine.translateChunk(source,
        terms: const [], interfaceLabels: const [label], continuity: '',
        shouldCancel: () => false, onStreamProgress: (_) {});
      expect(result, 'He arrived.\n\nShe said add to bookmarks and smiled.');
      final messages = (request!.data as Map)['messages'] as List;
      final data = jsonDecode((messages.last as Map)['content'] as String) as Map;
      expect(data['source_text'], '故事第一段。\n\n故事第二段。');
      expect((messages.first as Map)['content'], contains('website interface'));
    }
  });

  test('cached text cleanup requires a standalone source label and preserves prose', () {
    expect(InterfaceLabels.stripTranslation('Add to Bookmarks\n\nStory', source, [label]), 'Story');
    expect(InterfaceLabels.stripTranslation('Add to Bookmarks\n\nStory', '故事提到加入書籤。', [label]),
      'Add to Bookmarks\n\nStory');
    expect(InterfaceLabels.stripTranslation('She selected Add to Bookmarks.', source, [label]),
      'She selected Add to Bookmarks.');
  });

  test('label-only source chunk does not consume an API request', () async {
    final engine = _engine('', onRequest: (_) => fail('Unexpected request'));
    expect(await engine.translateChunk('加入書籤', terms: const [],
      interfaceLabels: const [label], continuity: '', shouldCancel: () => false,
      onStreamProgress: (_) {}), isEmpty);
  });

  test('user-locked glossary entries override conflicting bindings', () {
    final engine = _engine('');
    const corrected = GlossaryEntry(
        source: '张三',
        english: 'Zhang San',
        style: GlossaryStyle.transliteration,
        type: 'character',
        locked: true);
    const corrupt = GlossaryEntry(
        source: '张三',
        english: 'Li Si',
        style: GlossaryStyle.english,
        type: 'character');
    expect(engine.relevantTerms('张三 walked away', [corrupt, corrected]),
        [corrected]);
  });

  test('Rapid Read uses a dedicated condensed prompt', () async {
    RequestOptions? request;
    final engine = _engine(
      'data: {"choices":[{"delta":{"content":"Concise narrative"},"finish_reason":"stop"}]}\n\n'
      'data: [DONE]\n\n',
      mode: TranslationMode.rapid,
      onRequest: (value) => request = value,
    );
    await engine.translateChunk('source',
        terms: const [],
        continuity: '',
        shouldCancel: () => false,
        onStreamProgress: (_) {});
    final messages = (request!.data as Map)['messages'] as List;
    expect((messages.first as Map)['content'], contains('25–30%'));
  });

  test('accepts a normally completed translation stream', () async {
    final engine = _engine(
      'data: {"choices":[{"delta":{"content":"Hello"},"finish_reason":null}]}\n\n'
      'data: {"choices":[{"delta":{},"finish_reason":"stop"}]}\n\n'
      'data: [DONE]\n\n',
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
      'data: {"choices":[{"delta":{"content":"Partial"},"finish_reason":null}]}\n\n',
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

  test('a DONE event cannot certify partial output', () async {
    final engine = _engine(
      'data: {"choices":[{"delta":{"content":"Partial"},"finish_reason":null}]}\n\n'
      'data: [DONE]\n\n',
    );
    await expectLater(
      engine.translateChunk('source', terms: const [], continuity: '',
        shouldCancel: () => false, onStreamProgress: (_) {}),
      throwsA(isA<StateError>()),
    );
  });

  test('assembles one multiline SSE event before decoding', () async {
    final engine = _engine(
      ': keepalive\r\n\r\n'
      'data: {"choices":[\r\n'
      'data: {"index":0,"delta":{"content":"Complete"},"finish_reason":"stop"}]}\r\n\r\n',
    );
    expect(
      await engine.translateChunk('source', terms: const [], continuity: '',
        shouldCancel: () => false, onStreamProgress: (_) {}),
      'Complete',
    );
  });

  test('rejects output truncated by the provider token limit', () async {
    final engine = _engine(
      'data: {"choices":[{"delta":{"content":"Partial"},"finish_reason":null}]}\n\n'
      'data: {"choices":[{"delta":{},"finish_reason":"length"}]}\n\n',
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
      'data:{"choices":[{"delta":{"content":"Hello"},"finish_reason":"stop"}]}\n\n'
      'data:{"choices":[],"usage":{"completion_tokens":1}}\n\n'
      'data:[DONE]\n\n',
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
      '${'data:{"choices":[{"delta":{"content":"x"}}]}\n\n' * 1000}'
      'data:{"choices":[{"delta":{},"finish_reason":"stop"}]}\n\n'
      'data:[DONE]\n\n',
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

TranslationEngine _engine(String body,
    {TranslationMode mode = TranslationMode.full,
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
