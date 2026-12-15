import 'dart:async';

import 'package:chapterflow/main.dart' show browserNavigationUrl, rootTabIndex;
import 'package:chapterflow/models/chapter.dart';
import 'package:chapterflow/models/glossary_entry.dart';
import 'package:chapterflow/screens/offline_reader_screen.dart';
import 'package:chapterflow/screens/reader_screen.dart';
import 'package:chapterflow/services/extraction_js.dart';
import 'package:chapterflow/services/translation_service.dart';
import 'package:chapterflow/services/background_processing.dart';
import 'package:chapterflow/services/next_chapter_prefetch.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  testWidgets('offline full screen hides controls and restores them', (tester) async {
    SharedPreferences.setMockInitialValues({});
    final chapter = Chapter(
      id: 'https://test.invalid/1', url: 'https://test.invalid/1',
      bookTitle: 'Book', chapterTitle: 'Chapter 1', rawText: 'Source',
      translatedText: 'Readable text', savedAt: DateTime(2026),
      lastReadAt: DateTime(2026), sourceDomain: 'test.invalid',
    );
    await tester.pumpWidget(MaterialApp(home: OfflineReaderScreen(chapter: chapter)));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Chapter options'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Full screen'));
    await tester.pumpAndSettle();
    expect(find.text('Readable text'), findsOneWidget);
    expect(find.byTooltip('Chapter options'), findsNothing);
    expect(find.byTooltip('Exit full screen'), findsOneWidget);
    await tester.tap(find.byTooltip('Exit full screen'));
    await tester.pumpAndSettle();
    expect(find.byTooltip('Chapter options'), findsOneWidget);
  });

  setUp(() {
    SharedPreferences.setMockInitialValues({
      'continuous_translate_enabled': true,
    });
    browserNavigationUrl.value = null;
    rootTabIndex.value = 1;
  });

  testWidgets('foreground processing leases keep the service alive until every job is done',
      (tester) async {
    const channel = MethodChannel('chapterflow/test/leases');
    final calls = <String>[];
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call.method);
      return call.method == 'start' ? true : null;
    });
    final background = BackgroundProcessing.forTest(channel);
    final translation = Object();
    final audio = Object();
    await background.acquire(translation);
    await background.acquire(audio);
    expect(background.isProtected, isTrue);
    expect(calls, ['start']);
    await background.release(translation);
    expect(background.isProtected, isTrue);
    expect(calls, ['start']);
    await background.release(audio);
    expect(background.isProtected, isFalse);
    expect(calls, ['start', 'stop']);
    messenger.setMockMethodCallHandler(channel, null);
  });

  testWidgets('a stale native service callback cannot revoke newer leases',
      (tester) async {
    const channel = MethodChannel('chapterflow/test/session-lease');
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final starts = <int>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'start') {
        starts.add(call.arguments as int);
        return true;
      }
      return null;
    });
    final processing = BackgroundProcessing.forTest(channel);
    final first = Object();
    final next = Object();
    await processing.acquire(first);
    await processing.release(first);
    await processing.acquire(next);
    expect(starts, hasLength(2));

    Future<void> interrupt(int id) async {
      await messenger.handlePlatformMessage(
        channel.name,
        channel.codec.encodeMethodCall(MethodCall('interrupted', id)),
        (_) {},
      );
      await tester.pump();
    }

    await interrupt(starts.first);
    expect(processing.isProtected, isTrue);
    await interrupt(starts.last);
    expect(processing.isProtected, isFalse);
    await processing.release(next);
    messenger.setMockMethodCallHandler(channel, null);
  });

  testWidgets('protected translation and next prefetch continue with no visible reader frames',
      (tester) async {
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    const channel = MethodChannel('chapterflow/test/protected-reader');
    final calls = <String>[];
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call.method);
      return call.method == 'start' ? true : null;
    });
    final background = BackgroundProcessing.forTest(channel);
    final pending = Completer<String>();
    var translations = 0;
    var fetched = 0;
    Future<TranslationService?> build() async => _Translator(
      translate: (_, __, ___) {
        translations++;
        return translations == 1 ? pending.future : Future.value('Next ready');
      },
    );
    const next = 'https://test.invalid/chapter/2';
    await tester.pumpWidget(MaterialApp(
      home: ReaderScreen(
        url: 'https://test.invalid/chapter/1',
        pageTitle: 'Chapter 1',
        bodyText: 'current source',
        bookTitle: 'Book',
        nextUrl: next,
        webViewController: _Controller(),
        translatorBuilder: build,
        backgroundProcessing: background,
        prefetchPageLoader: (_) async {
          fetched++;
          return const PrefetchPage(next, {
            'url': next,
            'chapterEvidence': true,
            'bookTitle': 'Book',
            'chapterTitle': 'Chapter 2',
            'bodyText': 'A different chapter with enough source text to be extracted.',
          });
        },
      ),
    ));
    await tester.pumpAndSettle();
    expect(translations, 1);
    expect(background.isProtected, isTrue);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    pending.complete('Current ready');
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    expect(fetched, 1);
    expect(translations, 2);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpAndSettle();
    expect(find.text('Current ready'), findsOneWidget);
    expect(translations, 2);
    expect(background.isProtected, isFalse);
    expect(calls, ['start', 'stop']);
    messenger.setMockMethodCallHandler(channel, null);
  });

  testWidgets(
      'resumes when background cancellation finishes after foregrounding',
      (tester) async {
    final cancellation = Completer<String>();
    var translations = 0;
    Future<TranslationService?> build() async => _Translator(
          translate: (_, __, ___) {
            translations++;
            return translations == 1
                ? cancellation.future
                : Future.value('Finished translation');
          },
        );
    await tester.pumpWidget(_reader(build));
    await tester.pumpAndSettle();
    expect(translations, 1);
    tester.binding
        .handleAppLifecycleStateChanged(AppLifecycleState.paused);
    tester.binding
        .handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump();
    expect(translations, 1);
    cancellation.completeError(TranslationCancelledException());
    await tester.pumpAndSettle();
    expect(translations, 2);
    expect(find.text('Finished translation'), findsOneWidget);
  });

  testWidgets('failed partial translation exposes retry with exact chunk parts',
      (tester) async {
    var translations = 0;
    Future<TranslationService?> build() async => _Translator(
          translate: (start, prior, onChunkComplete) async {
            if (++translations == 1) {
              await onChunkComplete?.call(1, 2, ['completed first chunk']);
              throw TranslationChunkFailure(1, 2, 'connection lost');
            }
            expect(start, 1);
            expect(prior, ['completed first chunk']);
            return 'Finished translation';
          },
        );
    await tester.pumpWidget(_reader(build));
    await tester.pumpAndSettle();
    expect(find.text('Resume translation'), findsOneWidget);
    expect(find.text('completed first chunk'), findsOneWidget);
    await tester.tap(find.text('Resume translation'));
    await tester.pumpAndSettle();
    expect(translations, 2);
    expect(find.text('Finished translation'), findsOneWidget);
    expect(find.text('Resume translation'), findsNothing);
  });

  testWidgets('auto prefetches one chapter and Next joins the in-flight job',
      (tester) async {
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    final pending = Completer<String>();
    var translations = 0;
    var fetched = 0;
    const nextUrl = 'https://test.invalid/chapter/2';
    Future<TranslationService?> build() async => _Translator(
          translate: (_, __, ___) {
            translations++;
            return translations == 1
                ? Future.value('Current translation')
                : pending.future;
          },
        );
    await tester.pumpWidget(MaterialApp(
      home: ReaderScreen(
        url: 'https://test.invalid/chapter/1',
        pageTitle: 'Chapter 1',
        bodyText: 'current source',
        bookTitle: 'Book',
        nextUrl: nextUrl,
        webViewController: _Controller(),
        translatorBuilder: build,
        prefetchPageLoader: (url) async {
          fetched++;
          expect(url, nextUrl);
          return const PrefetchPage(nextUrl, {
            'url': nextUrl,
            'chapterEvidence': true,
            'bookTitle': 'Book',
            'chapterTitle': 'Chapter 2',
            'chapterNumber': '2',
            'bodyText': 'A different chapter with enough source text to be extracted.',
          });
        },
      ),
    ));
    await tester.pumpAndSettle();
    expect(find.text('Current translation'), findsOneWidget);
    expect(fetched, 1);
    expect(translations, 2);
    // Opening, searching, and closing without editing must not replace the job.
    await tester.tap(find.byTooltip('Chapter options'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Manage glossary'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), 'nothing');
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Done'));
    await tester.pumpAndSettle();
    expect(fetched, 1);
    expect(translations, 2);
    await tester.tap(find.byTooltip('Next'));
    await tester.pump();
    expect(translations, 2);
    pending.complete('Prepared next translation');
    await tester.pumpAndSettle();
    expect(find.text('Prepared next translation'), findsOneWidget);
    expect(translations, 2);
    expect(fetched, 1);
  });

  testWidgets('slow translation after Next does not time out navigation',
      (tester) async {
    final translation = Completer<String>();
    var translations = 0;
    final webView = _NavigatingWebView(
      finalUrl: 'https://test.invalid/chapter/2',
    );
    await tester.pumpWidget(_foregroundNavigationReader(
      webView,
      () async => _Translator(translate: (_, __, ___) {
        translations++;
        return translations == 1
            ? Future.value('First translation')
            : translation.future;
      }),
    ));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Next'));
    await _settleChapterDocument(tester);
    expect(webView.chapterReads, 2);
    expect(translations, 2);
    await tester.pump(const Duration(seconds: 36));
    expect(find.text('Navigation failed.'), findsNothing);
    expect(find.text('Chapter not found.'), findsNothing);
    translation.complete('Finished after the navigation deadline');
    await tester.pumpAndSettle();
    expect(find.text('Finished after the navigation deadline'), findsOneWidget);
  });

  for (final scenario in [
    (name: 'same-origin account redirect', url: 'https://test.invalid/account', status: 200, navigatesDuringJs: false),
    (name: 'unexpected origin', url: 'https://other.invalid/chapter/2.html', status: 200, navigatesDuringJs: false),
    (name: '404 chapter template', url: _nextNavigationUrl, status: 404, navigatesDuringJs: false),
    (name: 'document changes during extraction', url: _nextNavigationUrl, status: 200, navigatesDuringJs: true),
  ]) {
    testWidgets('Next rejects ${scenario.name} without translating', (tester) async {
      var requests = 0;
      final webView = _NavigatingWebView(
        finalUrl: scenario.url,
        status: scenario.status,
        navigatesDuringJs: scenario.navigatesDuringJs,
      );
      await tester.pumpWidget(_foregroundNavigationReader(
        webView,
        () async => _Translator(translate: (_, __, ___) async {
          requests++;
          return 'First translation';
        }),
      ));
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('Next'));
      await _settleChapterDocument(tester);
      await tester.pumpAndSettle();
      expect(webView.loads, 1);
      expect(webView.chapterReads, scenario.navigatesDuringJs ? 1 : 0);
      expect(requests, 1);
      expect(find.text('First translation'), findsOneWidget);
      expect(find.byType(LinearProgressIndicator), findsNothing);
    });
  }

  test('prefetch validates injected page evidence before building AI client',
      () async {
    for (final data in [
      {'url': 'https://test.invalid/account', 'chapterEvidence': true},
      {'url': _nextNavigationUrl, 'chapterEvidence': true, 'responseStatus': 404},
      {'url': _nextNavigationUrl, 'chapterEvidence': false},
    ]) {
      final job = NextChapterPrefetch(
        targetUrl: _nextNavigationUrl,
        sourceUrl: _previousNavigationUrl,
        sourceText: 'Current passage',
        translationMode: 'full',
        buildTranslator: () async => fail('Unexpected AI request'),
        onStatus: (_) {},
        pageLoader: (_) async => PrefetchPage(_nextNavigationUrl, {
          ...data,
          'bodyText': 'This long template should not be billed as a novel chapter.',
        }),
      );
      expect(await job.run(), isNull);
    }
  });

  testWidgets('switching Auto off cancels the next chapter fetch',
      (tester) async {
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    final pending = Completer<PrefetchPage>();
    var translations = 0;
    var fetched = 0;
    const nextUrl = 'https://test.invalid/chapter/2';
    Future<TranslationService?> build() async => _Translator(
          translate: (_, __, ___) async {
            translations++;
            return 'Current translation';
          },
        );
    await tester.pumpWidget(MaterialApp(
      home: ReaderScreen(
        url: 'https://test.invalid/chapter/1',
        pageTitle: 'Chapter 1',
        bodyText: 'current source',
        bookTitle: 'Book',
        nextUrl: nextUrl,
        webViewController: _Controller(),
        translatorBuilder: build,
        prefetchPageLoader: (_) {
          fetched++;
          return pending.future;
        },
      ),
    ));
    await tester.pumpAndSettle();
    expect(fetched, 1);
    expect(translations, 1);
    await tester.tap(find.byTooltip('Turn auto-translate off'));
    await tester.pumpAndSettle();
    pending.complete(const PrefetchPage(nextUrl, {
      'url': nextUrl,
      'chapterEvidence': true,
      'bookTitle': 'Book',
      'chapterTitle': 'Chapter 2',
      'bodyText': 'A different chapter with enough source text to be extracted.',
    }));
    await tester.pumpAndSettle();
    expect(translations, 1);
    expect(find.text('Current translation'), findsOneWidget);
    expect(find.text('Next chapter ready'), findsNothing);
  });

  test('prefetch restricts navigation to distinct HTTPS same-origin pages', () {
    const source = 'https://test.invalid/chapter/1';
    expect(NextChapterPrefetch.canPrefetch(
      source, 'https://test.invalid/chapter/2'), isTrue);
    for (final target in [
      source,
      '$source#part',
      'https://other.invalid/chapter/2',
      'http://test.invalid/chapter/2',
      'https://test.invalid:444/chapter/2',
      'javascript:alert(1)',
    ]) {
      expect(NextChapterPrefetch.canPrefetch(source, target), isFalse);
    }
  });

  testWidgets(
      'partial offline chapters identify incompleteness and offer resume',
      (tester) async {
    final chapter = Chapter(
      id: 'https://test.invalid/chapter',
      url: 'https://test.invalid/chapter',
      bookTitle: 'Book',
      chapterTitle: 'Chapter',
      rawText: 'source',
      translatedText: 'first part',
      completedSourceChunks: 1,
      checkpointParts: ['first part'],
      savedAt: DateTime(2026),
      lastReadAt: DateTime(2026),
      sourceDomain: 'test.invalid',
    );
    await tester.pumpWidget(MaterialApp(
      home: OfflineReaderScreen(chapter: chapter),
    ));
    await tester.pumpAndSettle();
    expect(find.textContaining('not complete'), findsOneWidget);
    await tester.tap(find.text('Resume in Browser'));
    await tester.pumpAndSettle();
    expect(browserNavigationUrl.value, chapter.url);
    expect(rootTabIndex.value, 0);
  });
}

Widget _reader(Future<TranslationService?> Function() build) => MaterialApp(
      home: ReaderScreen(
        url: 'https://test.invalid/chapter',
        pageTitle: 'Chapter',
        bodyText: 'source',
        bookTitle: 'Book',
        webViewController: _Controller(),
        translatorBuilder: build,
      ),
    );

const _previousNavigationUrl = 'https://test.invalid/chapter/1';
const _nextNavigationUrl = 'https://test.invalid/chapter/2.html';

Widget _foregroundNavigationReader(
  _NavigatingWebView webView,
  Future<TranslationService?> Function() build,
) => MaterialApp(
      home: ReaderScreen(
        url: _previousNavigationUrl,
        pageTitle: 'Chapter 1',
        bodyText: 'Current passage',
        bookTitle: 'Book',
        nextUrl: _nextNavigationUrl,
        webViewController: webView,
        translatorBuilder: build,
        prefetchPageLoader: (_) async => throw StateError(
          'Fixture routes Next through the visible WebView',
        ),
      ),
    );

Future<void> _settleChapterDocument(WidgetTester tester) async {
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 400));
  await tester.pump(const Duration(milliseconds: 400));
  await tester.pump();
}

class _NavigatingWebView implements InAppWebViewController {
  _NavigatingWebView({
    required this.finalUrl,
    this.status = 200,
    this.navigatesDuringJs = false,
  });
  final String finalUrl;
  final int status;
  final bool navigatesDuringJs;
  String _url = _previousNavigationUrl;
  int loads = 0;
  int chapterReads = 0;

  @override
  dynamic noSuchMethod(Invocation invocation) {
    switch (invocation.memberName) {
      case #getUrl:
        return Future<WebUri?>.value(WebUri(_url));
      case #loadUrl:
        loads++;
        _url = finalUrl;
        return Future<void>.value();
      case #getProgress:
        return Future<int?>.value(100);
      case #evaluateJavascript:
        if (invocation.namedArguments[#source] == kPageStateJs) {
          return Future<dynamic>.value({'url': _url, 'responseStatus': status});
        }
        expect(invocation.namedArguments[#source], kExtractChapterJs);
        final extractedUrl = _url;
        chapterReads++;
        if (navigatesDuringJs) _url = 'https://test.invalid/account';
        return Future<dynamic>.value({
          'url': extractedUrl,
          'responseStatus': status,
          'chapterEvidence': true,
          'pageTitle': 'Chapter 2',
          'bookTitle': 'Book',
          'bodyText': 'This is a stable and distinct chapter body for the fixture.',
        });
      default:
        return super.noSuchMethod(invocation);
    }
  }
}

class _Controller implements InAppWebViewController {
  @override
  dynamic noSuchMethod(Invocation invocation) {
    if (invocation.memberName == #loadUrl) return Future<void>.value();
    return super.noSuchMethod(invocation);
  }
}

class _Translator extends TranslationService {
  _Translator({required this.translate}) : super(apiKey: 'test-key');

  final Future<String> Function(
    int start,
    List<String> prior,
    FutureOr<void> Function(int, int, List<String>)? onChunkComplete,
  ) translate;

  @override
  Future<String> translateTitle(String title, {String? scope}) async => title;

  @override
  Future<List<GlossaryEntry>> extractGlossary({
    required String rawText,
    required List<GlossaryEntry> known,
    required bool Function() shouldCancel,
  }) async =>
      [];

  @override
  Future<String> translateChapter({
    required String rawText,
    required void Function(int, int, String) onProgress,
    required bool Function() shouldCancel,
    List<GlossaryEntry> Function()? glossary,
    int startFromChunk = 0,
    List<String> priorParts = const [],
    FutureOr<void> Function(int, int, List<String>)? onChunkComplete,
    void Function(Duration)? onRetry,
  }) =>
      translate(startFromChunk, priorParts, onChunkComplete);
}
