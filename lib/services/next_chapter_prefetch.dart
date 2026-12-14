import 'dart:async';

import 'package:flutter_inappwebview/flutter_inappwebview.dart';

import '../models/chapter.dart';
import 'extraction_js.dart';
import 'js_result.dart';
import 'storage_service.dart';
import 'translation_service.dart';
import 'web_navigation.dart';

class PrefetchPage {
  const PrefetchPage(this.url, this.data);
  final String url;
  final Map<String, dynamic> data;
}

typedef PrefetchPageLoader = Future<PrefetchPage> Function(String url);

/// One cancellable next-chapter job. Repeated calls to run join the same work.
class NextChapterPrefetch {
  NextChapterPrefetch({
    required this.targetUrl,
    required this.sourceUrl,
    required this.sourceText,
    required this.translationMode,
    required this.buildTranslator,
    required this.onStatus,
    this.pageLoader,
  });

  final String targetUrl;
  final String sourceUrl;
  final String sourceText;
  final String translationMode;
  final Future<TranslationService?> Function() buildTranslator;
  final void Function(String) onStatus;
  final PrefetchPageLoader? pageLoader;
  final _cancelSignal = Completer<void>();
  TranslationService? _translator;
  Future<Chapter?>? _future;
  bool _loadingFinished = false;

  static bool canPrefetch(String source, String target) {
    final a = webDocument(source);
    final b = webDocument(target);
    return a != null &&
        b != null &&
        sameWebOrigin(a, b) &&
        !isRequestedDocument(source, target) &&
        !b.hasFragment;
  }

  bool get isCancelled => _cancelSignal.isCompleted;

  void cancel() {
    if (isCancelled) return;
    _cancelSignal.complete();
    _translator?.cancel();
  }

  void _check() {
    if (isCancelled) throw TranslationCancelledException();
  }

  void _status(String value) {
    if (!isCancelled) onStatus(value);
  }

  Future<T> _cancellable<T>(Future<T> future) => Future.any<T>([
        future,
        _cancelSignal.future.then<T>((_) {
          throw TranslationCancelledException();
        }),
      ]);

  Future<Chapter?> run() => _future ??= _run();

  Future<Chapter?> _run() async {
    final storage = StorageService.instance;
    ChapterWrite? write;
    try {
      _check();
      if (!canPrefetch(sourceUrl, targetUrl)) return null;
      _status('Fetching next chapter…');
      final page = pageLoader == null
          ? await _loadPage()
          : await _cancellable(pageLoader!(targetUrl))
              .timeout(const Duration(seconds: 35));
      _check();
      final body = (page.data['bodyText'] as String? ?? '').trim();
      if (!canPrefetch(sourceUrl, page.url) ||
          !isRequestedDocument(targetUrl, page.url) ||
          page.data['chapterEvidence'] == false ||
          body.length < 40 ||
          body == sourceText.trim()) {
        throw StateError('Next chapter could not be identified');
      }
      final uri = Uri.parse(page.url);
      final title = (page.data['bookTitle'] as String? ?? '').trim();
      final chapterTitle = (page.data['chapterTitle'] as String? ?? '').trim();
      final number = (page.data['chapterNumber'] as String? ?? '').trim();
      final existing = storage.getChapter(page.url);
      final reusable = storage.getTranslation(page.url, body, translationMode);
      if (reusable?.isFullyTranslated == true) {
        _status('Next chapter ready');
        return reusable;
      }

      final draft = Chapter(
        id: page.url,
        url: page.url,
        bookTitle: title.isEmpty ? uri.host : title,
        bookTitleEnglish: reusable?.bookTitleEnglish,
        chapterTitle: chapterTitle.isEmpty
            ? (page.data['pageTitle'] as String? ?? '')
            : chapterTitle,
        chapterTitleEnglish: reusable?.chapterTitleEnglish,
        chapterNumber: number.isEmpty ? null : number,
        rawText: body,
        translatedText: reusable?.translatedText ?? '',
        scrollPosition: reusable?.scrollPosition ?? 0,
        savedAt: DateTime.now(),
        lastReadAt: existing?.lastReadAt ??
            DateTime.fromMillisecondsSinceEpoch(0, isUtc: true),
        sourceDomain: uri.host,
        prevUrl: page.data['prevUrl'] as String?,
        nextUrl: page.data['nextUrl'] as String?,
        tocUrl: page.data['tocUrl'] as String?,
        translationMode: translationMode,
        checkpointVersion: Chapter.currentCheckpointVersion,
      );

      final translator = await buildTranslator();
      _translator = translator;
      _check();
      if (translator == null || translator.mode.name != translationMode) {
        throw StateError('Translation settings changed');
      }

      final currentWrite = storage.beginTranslation(draft.id, draft.seriesKey);
      write = currentWrite;
      bool cancelled() =>
          isCancelled || !storage.translationIsCurrent(currentWrite);
      var glossary = storage.glossaryFor(draft.seriesKey);
      _status('Preparing next chapter glossary…');
      try {
        final extracted = await translator.extractGlossary(
          rawText: body,
          known: glossary,
          shouldCancel: cancelled,
        );
        _check();
        await storage.mergeGlossary(currentWrite, extracted,
            cancelled: cancelled);
        glossary = storage.glossaryFor(draft.seriesKey).toList();
      } on TranslationCancelledException {
        rethrow;
      } catch (_) {
        // Glossary preparation is best effort.
      }
      _check();
      _status('Translating next chapter…');
      final result = await translator.translateChapter(
        rawText: body,
        glossary: () => glossary,
        shouldCancel: cancelled,
        startFromChunk: reusable?.completedSourceChunks ?? 0,
        priorParts: reusable?.checkpointParts ?? const [],
        onProgress: (current, total, _) {
          _status('Translating next chapter ($current/$total)…');
        },
        onRetry: (delay) {
          _status('Next chapter retry in ${delay.inSeconds}s…');
        },
        onChunkComplete: (completed, total, parts) async {
          _check();
          await storage.saveCheckpoint(
            currentWrite,
            draft.copyWith(
              translatedText: parts.join('\n\n'),
              completedSourceChunks: completed,
              checkpointParts: List<String>.from(parts),
            ),
            cancelled: cancelled,
          );
        },
      );
      _check();
      if (result.trim().isEmpty) {
        throw StateError('Empty next chapter translation');
      }
      final complete = draft.copyWith(
        translatedText: result,
        completedSourceChunks: 0,
      );
      final published = await storage.publishTranslation(
        currentWrite,
        complete,
        cancelled: cancelled,
      );
      _check();
      _status(published == null
          ? 'Next chapter ready for this session'
          : 'Next chapter ready');
      return published ?? complete;
    } on TranslationCancelledException {
      return null;
    } catch (_) {
      _status('Next chapter not ready — will translate when opened');
      return null;
    } finally {
      if (write != null) storage.endTranslation(write);
      _translator?.dispose();
      _translator = null;
    }
  }

  Future<PrefetchPage> _loadPage() async {
    final created = Completer<InAppWebViewController>();
    var failed = false;
    final webView = HeadlessInAppWebView(
      initialUrlRequest: URLRequest(url: WebUri(targetUrl)),
      initialSettings: InAppWebViewSettings(
        userAgent:
            'Mozilla/5.0 (Linux; Android 14; Pixel 8) AppleWebKit/537.36 '
            '(KHTML, like Gecko) Chrome/126.0.0.0 Mobile Safari/537.36',
        javaScriptEnabled: true,
        javaScriptCanOpenWindowsAutomatically: false,
        cacheEnabled: true,
        databaseEnabled: true,
        domStorageEnabled: true,
        thirdPartyCookiesEnabled: false,
        mixedContentMode: MixedContentMode.MIXED_CONTENT_NEVER_ALLOW,
        useShouldOverrideUrlLoading: true,
        allowFileAccess: false,
        javaScriptBridgeEnabled: false,
        mediaPlaybackRequiresUserGesture: true,
        allowFileAccessFromFileURLs: false,
        allowUniversalAccessFromFileURLs: false,
        geolocationEnabled: false,
      ),
      shouldOverrideUrlLoading: (_, navigation) async {
        if (navigation.isForMainFrame == true &&
            !isRequestedDocument(
                targetUrl, navigation.request.url?.toString())) {
          failed = true;
          return NavigationActionPolicy.CANCEL;
        }
        return NavigationActionPolicy.ALLOW;
      },
      onReceivedHttpError: (_, request, __) {
        if (request.isForMainFrame == true) failed = true;
      },
      onWebViewCreated: (controller) {
        if (!created.isCompleted) created.complete(controller);
      },
    );
    try {
      await webView.run().timeout(const Duration(seconds: 10));
      _check();
      final controller = await _cancellable(created.future)
          .timeout(const Duration(seconds: 10));
      return await _cancellable(_extract(controller, () => failed))
          .timeout(const Duration(seconds: 30));
    } finally {
      _loadingFinished = true;
      await webView.dispose();
    }
  }

  Future<PrefetchPage> _extract(
    InAppWebViewController controller,
    bool Function() failed,
  ) async {
    String? previousBody;
    String? previousUrl;
    for (var i = 0; i < 75; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 400));
      _check();
      if (_loadingFinished) throw TranslationCancelledException();
      if (failed()) throw StateError('Next chapter could not be loaded');
      final url = (await controller.getUrl())?.toString();
      if (url == null ||
          !isRequestedDocument(targetUrl, url) ||
          (await controller.getProgress() ?? 0) < 100) {
        continue;
      }
      final pageState = parseExtractResult(await controller.evaluateJavascript(
        source: kPageStateJs,
      ));
      if (!canExtractPage(pageState)) {
        throw StateError('Site verification required');
      }
      final data = parseExtractResult(await controller.evaluateJavascript(
        source: kExtractChapterJs,
      ));
      final afterUrl = (await controller.getUrl())?.toString();
      if (failed() ||
          !isRequestedDocument(url, afterUrl) ||
          !isRequestedDocument(url, data['url']) ||
          data['chapterEvidence'] != true) {
        previousBody = null;
        continue;
      }
      final body = (data['bodyText'] as String? ?? '').trim();
      if (body.length >= 40 && body == previousBody && url == previousUrl) {
        return PrefetchPage(url, data);
      }
      previousBody = body;
      previousUrl = url;
    }
    throw TimeoutException('Next chapter did not finish loading');
  }
}
