import 'dart:async';

import 'package:flutter_inappwebview/flutter_inappwebview.dart';

import '../models/chapter.dart';
import 'extraction_js.dart';
import 'js_result.dart';
import 'storage_service.dart';
import 'translation_service.dart';
import 'web_navigation.dart';
import 'web_view_settings.dart';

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
    final a = networkWebDocument(source);
    final b = networkWebDocument(target);
    return a != null &&
        b != null &&
        sameWebOrigin(a, b) &&
        !isChapterDestination(source, target) &&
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
          !allowsWebNavigation(page.url,
              automaticTarget: targetUrl, chapterRedirect: true) ||
          !matchesChapterDocument(page.url, page.url, page.data) ||
          page.data['chapterEvidence'] != true ||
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
        prevUrl: webLink(page.url, page.data['prevUrl']),
        nextUrl: webLink(page.url, page.data['nextUrl']),
        tocUrl: storage.contentsFor(
            page.url, body, webLink(page.url, page.data['tocUrl'])),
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
      initialSettings: chapterWebViewSettings(userAgent: mobileChromeUserAgent),
      shouldOverrideUrlLoading: (_, navigation) async {
        if (navigation.isForMainFrame == true &&
            !allowsWebNavigation(navigation.request.url?.toString(),
                automaticTarget: targetUrl, chapterRedirect: true)) {
          failed = true;
          return NavigationActionPolicy.CANCEL;
        }
        return NavigationActionPolicy.ALLOW;
      },
      shouldInterceptRequest: (_, request) async {
        final response = blockAutomaticRequest(request,
            target: targetUrl, chapterRedirect: true);
        if (response != null) failed = true;
        return response;
      },
      onLoadStart: (controller, url) async {
        if (url?.toString() == 'about:blank') return;
        if (!allowsWebNavigation(url?.toString(),
            automaticTarget: targetUrl, chapterRedirect: true)) {
          failed = true;
          await controller.stopLoading();
        }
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
          !allowsWebNavigation(url,
              automaticTarget: targetUrl, chapterRedirect: true) ||
          (await controller.getProgress() ?? 0) < 100) {
        continue;
      }
      final pageState = parseExtractResult(await controller.evaluateJavascript(
        source: kPageStateJs,
      ));
      _check();
      if (_loadingFinished || failed() ||
          !isRequestedDocument(url, pageState['url']) ||
          !canExtractPage(pageState)) {
        throw StateError('Site verification required');
      }
      final data = parseExtractResult(await controller.evaluateJavascript(
        source: kExtractChapterJs,
      ));
      final afterUrl = (await controller.getUrl())?.toString();
      _check();
      if (_loadingFinished || failed() ||
          !matchesChapterDocument(url, afterUrl, data) ||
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
