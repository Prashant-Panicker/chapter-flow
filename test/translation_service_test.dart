import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:chapterflow/models/glossary_entry.dart';
import 'package:chapterflow/services/translation_service.dart';
import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('cancel during the final checkpoint prevents a successful result', () async {
    final service = _service((_) async => _translation('Complete'));
    addTearDown(service.dispose);
    final writing = Completer<void>();
    final committed = Completer<void>();
    final result = service.translateChapter(
      rawText: 'One passage',
      shouldCancel: () => false,
      onProgress: (_, __, ___) {},
      onChunkComplete: (_, __, ___) {
        writing.complete();
        return committed.future;
      },
    );
    final checked = expectLater(result, throwsA(isA<TranslationCancelledException>()));
    await writing.future;
    service.cancel();
    committed.complete();
    await checked;
  });

  test('awaits durable checkpoint completion before requesting the next chunk',
      () async {
    final saving = Completer<void>();
    final saved = Completer<void>();
    var requests = 0;
    final service = _service((_) async {
      requests++;
      return _translation('part $requests');
    });
    addTearDown(service.dispose);
    final progress = <int>[];
    final result = service.translateChapter(
      rawText: '${'a' * 2000}\n\n${'b' * 2000}',
      shouldCancel: () => false,
      onProgress: (current, total, text) => progress.add(current),
      onChunkComplete: (completed, total, parts) async {
        if (completed == 1) {
          expect(parts, ['part 1']);
          saved.complete();
          await saving.future;
        }
      },
    );
    await saved.future;
    expect(progress.first, 1);
    expect(requests, 1);
    saving.complete();
    expect(await result, 'part 1\n\npart 2');
    expect(requests, 2);
  });

  test('label-only chunks preserve checkpoints and story continuity', () async {
    const label = GlossaryEntry(
      source: 'Bookmark this chapter',
      english: 'Bookmark this chapter',
      type: 'Interface label',
      style: GlossaryStyle.english,
    );
    final checkpoints = <List<String>>[];
    final references = <String>[];
    final service = _service((request) async {
      final messages = (request.data as Map)['messages'] as List;
      final user = jsonDecode((messages.last as Map)['content'] as String) as Map;
      references.add(user['reference'] as String);
      return _translation(references.length == 1 ? 'First passage' : 'Next passage');
    });
    addTearDown(service.dispose);
    final result = await service.translateChapter(
      rawText: ['a' * 3000, label.source, 'b' * 3000].join('\n\n'),
      glossary: () => const [label],
      shouldCancel: () => false,
      onProgress: (_, __, ___) {},
      onChunkComplete: (_, __, parts) => checkpoints.add(parts),
    );
    expect(result, 'First passage\n\nNext passage');
    expect(references, hasLength(2));
    expect(references.last, contains('First passage'));
    expect(checkpoints, [
      ['First passage'],
      ['First passage', ''],
      ['First passage', '', 'Next passage'],
    ]);
  });

  test('cancels a queued translation before the running request completes',
      () async {
    final response = Completer<ResponseBody>();
    final started = Completer<void>();
    final first = _service((_) {
      started.complete();
      return response.future;
    });
    var queuedRequests = 0;
    final second = _service((_) async {
      queuedRequests++;
      return _translation('must not run');
    });
    addTearDown(first.dispose);
    addTearDown(second.dispose);
    final running = first.translateChapter(
      rawText: 'first',
      shouldCancel: () => false,
      onProgress: (_, __, ___) {},
    );
    await started.future;
    final queued = second.translateChapter(
      rawText: 'second',
      shouldCancel: () => false,
      onProgress: (_, __, ___) {},
    );
    final cancelled = expectLater(
      queued.timeout(const Duration(seconds: 1)),
      throwsA(isA<TranslationCancelledException>()),
    );
    second.cancel();
    await cancelled;
    expect(queuedRequests, 0);
    response.complete(_translation('first result'));
    expect(await running, 'first result');
  });

  test('rejects inconsistent checkpoints without skipping source text',
      () async {
    var requests = 0;
    final service = _service((_) async {
      requests++;
      return _translation('unexpected');
    });
    addTearDown(service.dispose);
    await expectLater(
      service.translateChapter(
        rawText: 'source',
        startFromChunk: 1,
        priorParts: const [],
        shouldCancel: () => false,
        onProgress: (_, __, ___) {},
      ),
      throwsArgumentError,
    );
    expect(requests, 0);
  });

  test('glossary only accepts source terms actually present in the sample',
      () async {
    final service = _service((_) async => _jsonResponse(jsonEncode([
          {
            'source': 'Alice',
            'english': 'Alice',
            'style': 'transliteration',
            'type': 'person',
          },
          {
            'source': 'Invented',
            'english': 'Invented',
            'style': 'transliteration',
            'type': 'person',
          },
        ])));
    addTearDown(service.dispose);
    final terms = await service.extractGlossary(
      rawText: 'Alice walked through the forest. ' * 10,
      known: const [],
      shouldCancel: () => false,
    );
    expect(terms.map((e) => e.source), ['Alice']);
  });

  test('invalid glossary output fails instead of masquerading as no terms',
      () async {
    final service = _service((_) async => _jsonResponse('not JSON'));
    addTearDown(service.dispose);
    await expectLater(
      service.extractGlossary(
        rawText: 'a' * 250,
        known: const [],
        shouldCancel: () => false,
      ),
      throwsFormatException,
    );
  });

  test('glossary deadline cancels the request and permits translation',
      () async {
    var requests = 0;
    final service = _service((_) async {
      if (++requests == 1) return Completer<ResponseBody>().future;
      return _translation('recovered');
    });
    addTearDown(service.dispose);
    final result = service.extractGlossary(
      rawText: 'a' * 250,
      known: const [],
      shouldCancel: () => false,
    );
    await expectLater(result, throwsA(isA<TimeoutException>()));
    final translated = service.translateChapter(
      rawText: 'source',
      shouldCancel: () => false,
      onProgress: (_, __, ___) {},
    );
    expect(await translated, 'recovered');
  });
}

TranslationService _service(
    Future<ResponseBody> Function(RequestOptions) respond) {
  final dio = Dio(BaseOptions(baseUrl: 'https://test.invalid'))
    ..httpClientAdapter = _Adapter(respond);
  return TranslationService(apiKey: 'test-key', dio: dio);
}

ResponseBody _translation(String text) => ResponseBody.fromString(
      'data: ${jsonEncode({
            'choices': [
              {
                'delta': {'content': text},
                'finish_reason': 'stop',
              }
            ]
          })}\n\ndata: [DONE]\n\n',
      200,
    );

ResponseBody _jsonResponse(String content) => ResponseBody.fromString(
      jsonEncode({
        'choices': [
          {
            'message': {'content': content},
          }
        ]
      }),
      200,
      headers: {
        Headers.contentTypeHeader: [Headers.jsonContentType],
      },
    );

class _Adapter implements HttpClientAdapter {
  _Adapter(this.respond);
  final Future<ResponseBody> Function(RequestOptions) respond;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) =>
      respond(options);

  @override
  void close({bool force = false}) {}
}
