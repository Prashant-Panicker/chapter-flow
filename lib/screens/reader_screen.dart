import 'dart:async';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';

import '../models/chapter.dart';
import '../models/glossary_entry.dart';
import '../services/ai_provider.dart';
import '../services/background_processing.dart';
import '../services/narration_controller.dart';
import '../services/extraction_js.dart';
import '../services/interface_labels.dart';
import '../services/js_result.dart';
import '../services/next_chapter_prefetch.dart';
import '../services/storage_service.dart';
import '../services/reader_display.dart';
import '../services/translation_service.dart';
import '../services/web_navigation.dart';
import '../theme/app_theme.dart';
import '../widgets/reader_nav_bar.dart';
import '../widgets/narration_bar.dart';
import '../services/offline_speech.dart' show narrationFingerprint;
import '../widgets/reader_title_header.dart';
import '../widgets/glossary_manager.dart';
import '../widgets/retranslate_dialog.dart';
import '../widgets/translated_toc.dart';

enum ReaderViewMode { english, bilingual, source }

class ReaderScreen extends StatefulWidget {
  const ReaderScreen({
    super.key,
    required this.url,
    required this.pageTitle,
    required this.bodyText,
    required this.webViewController,
    this.pageFailed,
    this.loadAutomaticPage,
    this.bookTitle,
    this.chapterTitle,
    this.chapterNumber,
    this.prevUrl,
    this.nextUrl,
    this.tocUrl,
    this.translatorBuilder,
    this.prefetchPageLoader,
    this.backgroundProcessing,
  });

  final String url;
  final String pageTitle;
  final String bodyText;
  final String? bookTitle;
  final String? chapterTitle;
  final String? chapterNumber;
  final String? prevUrl;
  final String? nextUrl;
  final String? tocUrl;
  final InAppWebViewController webViewController;
  final bool Function(String url)? pageFailed;
  final Future<void> Function(String url, {required bool chapter})?
      loadAutomaticPage;
  final Future<TranslationService?> Function()? translatorBuilder;
  final PrefetchPageLoader? prefetchPageLoader;
  final BackgroundProcessing? backgroundProcessing;

  @override
  State<ReaderScreen> createState() => _ReaderScreenState();
}

class _ReaderScreenState extends State<ReaderScreen>
    with WidgetsBindingObserver {
  late String _url;
  late String _pageTitle;
  late String _rawText;
  String _translatedText = '';
  String _sourceBookTitle = '';
  String? _englishBookTitle;
  String _sourceChapterTitle = '';
  String? _englishChapterTitle;
  String? _chapterNumber;
  String? _prevUrl;
  String? _nextUrl;
  String? _tocUrl;

  final ScrollController _scrollController = ScrollController();
  Timer? _progressTimer;
  double? _progressFraction;
  bool _fullscreen = false;

  void _toggleFullscreen() {
    setState(() => _fullscreen = !_fullscreen);
    unawaited(setReaderFullscreen(_fullscreen));
  }

  ReaderViewMode _viewMode = ReaderViewMode.english;
  bool _continuousEnabled = false;
  bool _busy = false;
  bool _translating = false;
  bool _preferencesLoaded = false;
  int _translationAttemptId = 0; // Per-attempt token to prevent state races
  int _titleResolutionId = 0;
  bool _cancelRequested = false;
  bool _resumeTranslation = false;
  TranslationService? _activeTranslator;
  TranslationService? _titleTranslator;
  bool _translationComplete = false;
  String _translationMode = 'full';
  String? _translationStatus;
  int _chunkCurrent = 0;
  int _chunkTotal = 0;
  double _fontSize = StorageService.defaultFontSize;
  List<String> _completedParts = [];
  int _checkpointChunks = 0; // Chunk count backing _completedParts, for resume
  List<GlossaryEntry> _glossary = []; // Extracted glossary for this series
  int _checkpointGlossaryRevision = 0;
  bool _glossaryReady = false; // True once this chapter's terms were extracted
  NextChapterPrefetch? _prefetchJob;
  Future<Chapter?>? _prefetchFuture;
  String? _prefetchStatus;
  late final _background =
      widget.backgroundProcessing ?? BackgroundProcessing.instance;
  StreamSubscription<void>? _backgroundInterruptions;
  String? _deferredBrowserUrl;
  Future<void>? _browserSync;
  Object? _navigation;
  String? _pendingScrollRestore;

  String _cleanEnglish(String text) => InterfaceLabels.stripTranslation(
    text, _rawText, StorageService.instance.glossaryFor(_seriesKey),
  );

  String get _narrationId =>
      '$_url:$_translationMode:${narrationFingerprint(_rawText)}';

  // Translation callbacks run independently of Flutter's rendering frames.
  // In the background, widgets may not rebuild until the Activity resumes.
  void _publishNarration() {
    NarrationController.instance.updateChapter(
      resumeId: _narrationId,
      text: _cleanEnglish(_translationComplete ? _translatedText : _completedParts.join('\n\n')),
      inputComplete: _translationComplete,
      translationActive: _translating && !_cancelRequested,
    );
  }

  void _interruptBackground({required bool resume}) {
    if (!mounted) return;
    _cancelNextPrefetch();
    if (_translating) {
      _resumeTranslation = resume;
      _cancelRequested = true;
      _activeTranslator?.cancel();
    }
    _publishNarration();
  }

  @override
  void dispose() {
    if (_fullscreen) {
      unawaited(setReaderFullscreen(false));
    }
    WidgetsBinding.instance.removeObserver(this);
    unawaited(_backgroundInterruptions?.cancel());
    _cancelRequested = true;
    _activeTranslator?.cancel();
    _titleTranslator?.dispose();
    _navigation = null;
    _prefetchJob?.cancel();
    _prefetchJob = null;
    _persistProgress();
    _scrollController.dispose();
    super.dispose();
  }

  @override
  void initState() {
    super.initState();
    _scrollController.addListener(_queueProgress);
    WidgetsBinding.instance.addObserver(this);
    _backgroundInterruptions = _background.interruptions.listen((_) {
      _interruptBackground(resume: false);
    });
    _url = widget.url;
    _pageTitle = widget.pageTitle;
    _rawText = widget.bodyText;
    _sourceBookTitle = _normalizeBookTitle(widget.bookTitle);
    _sourceChapterTitle = _normalizeChapterTitle(widget.chapterTitle);
    _chapterNumber = widget.chapterNumber?.trim().isEmpty ?? true
        ? null
        : widget.chapterNumber!.trim();
    _prevUrl = widget.prevUrl;
    _nextUrl = widget.nextUrl;
    _tocUrl = StorageService.instance.contentsFor(
        _url, _rawText, webLink(_url, widget.tocUrl));
    _loadPrefsAndMaybeTranslate();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _resumeAfterBackground();
      unawaited(_syncBrowserOnReturn());
      _scheduleNextPrefetch();
      return;
    }
    _persistProgress();
    // An acknowledged Android foreground service keeps work alive even
    // when Flutter stops rendering. If it cannot start, fall back to the
    // previous checkpoint-and-resume behaviour.
    if (state == AppLifecycleState.detached ||
        (state == AppLifecycleState.paused && !_background.isProtected)) {
      _interruptBackground(resume: true);
    }
  }

  void _resumeAfterBackground() {
    if (!mounted) return;
    final lifecycle = WidgetsBinding.instance.lifecycleState;
    if (_resumeTranslation &&
        !_translating &&
        !_busy &&
        (lifecycle == null || lifecycle == AppLifecycleState.resumed)) {
      _resumeTranslation = false;
      _startTranslation(keepCheckpoint: true);
    }
  }

  Future<void> _loadPrefsAndMaybeTranslate() async {
    final enabled = await StorageService.instance.getContinuousEnabled();
    final fontSize = await StorageService.instance.getFontSize();
    final mode = (await StorageService.instance.getTranslationMode()).name;
    final cached = StorageService.instance.getTranslation(_url, _rawText, mode);
    if (!mounted) return;
    setState(() {
      _continuousEnabled = enabled;
      _preferencesLoaded = true;
      _fontSize = fontSize;
      _translationMode = mode;
      _translationComplete = cached?.isFullyTranslated ?? false;
      _englishBookTitle = cached?.bookTitleEnglish;
      _englishChapterTitle = cached?.chapterTitleEnglish;
      if (cached != null && cached.translatedText.isNotEmpty) {
        _translatedText = cached.translatedText;
        // Only resume from an exact per-chunk checkpoint; re-splitting the
        // joined text on '\n\n' can't recover the original chunk boundaries.
        if (cached.completedSourceChunks > 0 &&
            cached.checkpointParts != null &&
            cached.checkpointParts!.isNotEmpty) {
          _checkpointGlossaryRevision = cached.glossaryRevision;
          _checkpointChunks = cached.completedSourceChunks;
          _completedParts = List<String>.from(cached.checkpointParts!);
        }
      }
    });
    if (cached != null && cached.isFullyTranslated) {
      _restoreProgress(cached.scrollPosition);
      unawaited(StorageService.instance.touchLastRead(_url));
    }
    if (_continuousEnabled && (cached == null || !cached.isFullyTranslated)) {
      await _startTranslation(keepCheckpoint: true);
    } else {
      _scheduleNextPrefetch();
      _resolveEnglishTitles();
    }
  }

  Future<TranslationService?> _buildTranslator({
    bool showMissingKeyMessage = true,
  }) async {
    if (widget.translatorBuilder != null) {
      return widget.translatorBuilder!();
    }
    final provider = await StorageService.instance.getAiProvider();
    String? key;
    try {
      key = await StorageService.instance.getApiKeyFor(provider);
    } catch (_) {
      if (showMissingKeyMessage) _showSnack('API key unavailable.');
      return null;
    }
    if (key == null || key.isEmpty) {
      if (showMissingKeyMessage) {
        _showSnack(
          'Add your ${provider.displayName} API key in Settings to translate.',
        );
      }
      return null;
    }
    final mode = await StorageService.instance.getTranslationMode();
    return TranslationService(
      apiKey: key,
      provider: provider,
      mode: mode,
    );
  }

  Future<void> _startTranslation({bool keepCheckpoint = false}) async {
    if (_translating || _busy || !_preferencesLoaded) return;
    final attemptId = ++_translationAttemptId;
    _titleResolutionId++;
    _titleTranslator?.cancel();
    setState(() {
      _translating = true;
      _cancelRequested = false;
      _translationStatus = 'Preparing translation…';
      _chunkCurrent = 0;
      _chunkTotal = 0;
    });
    final lease = Object();
    TranslationService? translator;
    ChapterWrite? write;
    final storage = StorageService.instance;
    try {
      await _background.acquire(lease);
      if (!mounted || _cancelRequested) return;
      final lifecycle = WidgetsBinding.instance.lifecycleState;
      if (lifecycle == AppLifecycleState.paused && !_background.isProtected) {
        _resumeTranslation = true;
        return;
      }
      _publishNarration();
      translator = await _buildTranslator();
      if (translator == null || !mounted) return;
      _activeTranslator = translator;
      if (_cancelRequested) throw TranslationCancelledException();
      final seriesKey = _seriesKey;
      final currentWrite = storage.beginTranslation(_url, seriesKey);
      write = currentWrite;
      bool cancelled() =>
          !mounted ||
          _cancelRequested ||
          _translationAttemptId != attemptId ||
          !storage.translationIsCurrent(currentWrite);
      if (_translationMode != translator.mode.name ||
          !keepCheckpoint ||
          _checkpointGlossaryRevision != currentWrite.glossaryRevision) {
        _checkpointChunks = 0;
        _completedParts = [];
        _glossaryReady = false;
        _translatedText = '';
      }
      _translationMode = translator.mode.name;
      _translationComplete = false;
      _publishNarration();
      final resumeChunks = _checkpointChunks;
      final resumeParts = List<String>.from(_completedParts);
      _checkpointGlossaryRevision = currentWrite.glossaryRevision;

      // Resuming mid-chapter reuses the terms the first attempt extracted;
      // re-running extraction would pay for the same request twice.
      if (!_glossaryReady) {
        _glossary = StorageService.instance.glossaryFor(seriesKey).toList();
        setState(
          () => _translationStatus = 'Preparing glossary (up to 20 seconds)…',
        );
        if (!_cancelRequested) {
          try {
            final extracted = await translator.extractGlossary(
              rawText: _rawText,
              known: _glossary,
              shouldCancel: cancelled,
            );
            final accepted = await storage.mergeGlossary(
              currentWrite,
              extracted,
              cancelled: cancelled,
            );
            if (!accepted && StorageService.instance.isInitialized) {
              _showSnack('Glossary is full. Existing terms will be used.');
            }
            _glossary = StorageService.instance.glossaryFor(seriesKey).toList();
            _glossaryReady = true;
          } on TranslationCancelledException {
            rethrow;
          } catch (e) {
            _showSnack(
              'Glossary unavailable: ${_sanitizeError(e)}. Using saved terms.',
            );
          }
        }
      }

      // Translate the chapter with glossary context, resuming from any checkpoint
      final result = await translator.translateChapter(
        rawText: _rawText,
        glossary: () => _glossary,
        shouldCancel: cancelled,
        startFromChunk: resumeChunks,
        priorParts: resumeParts,
        onProgress: (current, total, partial) {
          if (cancelled()) return;
          setState(() {
            _chunkCurrent = current;
            _chunkTotal = total;
            _translatedText = partial;
            _translationStatus = null;
          });
        },
        onRetry: (delay) {
          if (cancelled()) return;
          setState(
            () => _translationStatus =
                'Provider busy. Retrying in ${delay.inSeconds} seconds…',
          );
        },
        onChunkComplete: (completed, total, parts) async {
          if (cancelled()) throw TranslationCancelledException();
          await storage.saveCheckpoint(
            currentWrite,
            _chapterForSave(parts.join('\n\n'),
                chunks: completed, parts: parts),
            cancelled: cancelled,
          );
          if (!mounted || _translationAttemptId != attemptId) return;
          setState(() {
            _checkpointChunks = completed;
            _completedParts = List<String>.from(parts);
          });
          _publishNarration();
        },
      );

      if (cancelled()) throw TranslationCancelledException();
      final published = await storage.publishTranslation(
        currentWrite,
        _chapterForSave(result),
        cancelled: cancelled,
      );
      if (!mounted || _translationAttemptId != attemptId) return;
      _translatedText = result;
      _checkpointChunks = 0;
      _completedParts = [];
      _translationComplete = true;
      _resumeTranslation = false;
      if (published == null) {
        _showSnack('Translation available for this session.');
      }
    } on TranslationCancelledException {
      if (mounted && _translationAttemptId == attemptId) {
        _translatedText = _completedParts.join('\n\n');
      }
    } catch (e) {
      if (mounted && _translationAttemptId == attemptId) {
        _translatedText = _completedParts.join('\n\n');
        _showSnack('Translation error: ${_sanitizeError(e)}');
      }
    } finally {
      if (write != null) storage.endTranslation(write);
      translator?.dispose();
      if (identical(_activeTranslator, translator)) _activeTranslator = null;
      if (mounted && _translationAttemptId == attemptId) {
        setState(() {
          _translating = false;
          _translationStatus = null;
        });
        _publishNarration();
        if (_resumeTranslation) {
          _resumeAfterBackground();
        } else if (!_cancelRequested) {
          _scheduleNextPrefetch();
          _resolveEnglishTitles();
        }
      }
      await _background.release(lease);
    }
  }

  String _sanitizeError(dynamic error) {
    if (error is DioException) {
      return 'Network error. Check your connection and API key.';
    }
    return error.toString();
  }

  void _cancelTranslation() {
    _resumeTranslation = false;
    setState(() => _cancelRequested = true);
    _activeTranslator?.cancel();
    _publishNarration();
  }

  Future<void> _setContinuousEnabled(bool enabled) async {
    setState(() => _continuousEnabled = enabled);
    if (!enabled) {
      _cancelNextPrefetch();
    } else {
      unawaited(_background.requestNotificationPermission());
    }
    await StorageService.instance.setContinuousEnabled(enabled);
    if (!mounted || _continuousEnabled != enabled || !enabled) return;
    if (!_translationComplete && !_translating) {
      _startTranslation(keepCheckpoint: true);
    } else {
      _scheduleNextPrefetch();
    }
  }

  void _cancelNextPrefetch() {
    _prefetchJob?.cancel();
    _prefetchJob = null;
    _prefetchFuture = null;
    if (mounted && _prefetchStatus != null) {
      setState(() => _prefetchStatus = null);
    }
  }

  void _scheduleNextPrefetch() {
    final target = _nextUrl;
    final lifecycle = WidgetsBinding.instance.lifecycleState;
    if (!mounted ||
        !_continuousEnabled ||
        !_translationComplete ||
        _translating ||
        _busy ||
        target == null ||
        (lifecycle != null &&
            lifecycle != AppLifecycleState.resumed &&
            !_background.isProtected &&
            !NarrationController.instance.isPlaying) ||
        !NextChapterPrefetch.canPrefetch(_url, target)) {
      return;
    }
    if (_prefetchJob?.targetUrl == target) return;
    _cancelNextPrefetch();
    late final NextChapterPrefetch job;
    job = NextChapterPrefetch(
      targetUrl: target,
      sourceUrl: _url,
      sourceText: _rawText,
      translationMode: _translationMode,
      buildTranslator: () => _buildTranslator(showMissingKeyMessage: false),
      pageLoader: widget.prefetchPageLoader,
      onStatus: (status) {
        if (mounted && identical(_prefetchJob, job)) {
          setState(() => _prefetchStatus = status);
        }
      },
    );
    _prefetchJob = job;
    _prefetchFuture = _runProtectedPrefetch(job);
  }

  Future<Chapter?> _runProtectedPrefetch(NextChapterPrefetch job) async {
    final lease = Object();
    await _background.acquire(lease);
    try {
      final lifecycle = WidgetsBinding.instance.lifecycleState;
      if (job.isCancelled ||
          (lifecycle == AppLifecycleState.paused &&
              !_background.isProtected &&
              !NarrationController.instance.isPlaying)) {
        job.cancel();
        return null;
      }
      final chapter = await job.run();
      if (chapter == null && identical(_prefetchJob, job)) {
        _prefetchJob = null;
        _prefetchFuture = null;
      }
      return chapter;
    } finally {
      if (job.isCancelled && identical(_prefetchJob, job)) {
        _prefetchJob = null;
        _prefetchFuture = null;
      }
      await _background.release(lease);
    }
  }

  Future<void> _syncBrowserOnReturn() async {
    final pending = _browserSync;
    if (pending != null) await pending;
    final target = _deferredBrowserUrl;
    final lifecycle = WidgetsBinding.instance.lifecycleState;
    if (!mounted ||
        target == null ||
        (lifecycle != null && lifecycle != AppLifecycleState.resumed)) {
      return;
    }
    _deferredBrowserUrl = null;
    final sync = () async {
      try {
        await _loadAutomaticPage(target, chapter: true);
      } catch (_) {
        // The saved translation is still usable.
      }
    }();
    _browserSync = sync;
    await sync;
    if (identical(_browserSync, sync)) _browserSync = null;
  }

  Future<NarrationChapter?> _nextNarrationChapter(
      bool Function() isCurrent) async {
    final target = _nextUrl;
    if (!mounted ||
        !isCurrent() ||
        _busy ||
        !_continuousEnabled ||
        target == null ||
        !NextChapterPrefetch.canPrefetch(_url, target)) {
      return null;
    }
    final source = _url;
    _scheduleNextPrefetch();
    final job = _prefetchJob;
    final chapter = job?.targetUrl == target ? await _prefetchFuture : null;
    if (!mounted ||
        !isCurrent() ||
        _busy ||
        !_continuousEnabled ||
        _url != source ||
        !identical(_prefetchJob, job) ||
        chapter == null ||
        !chapter.isFullyTranslated ||
        chapter.translationMode != _translationMode ||
        !StorageService.instance.isCurrentChapter(chapter)) {
      return null;
    }
    return NarrationChapter(
      id: chapter.url,
      resumeId:
          '${chapter.url}:${chapter.translationMode}:${narrationFingerprint(chapter.rawText)}',
      title: chapter.displayChapterTitle,
      book: chapter.displayBookTitle,
      text: InterfaceLabels.stripTranslation(chapter.translatedText,
          chapter.rawText, StorageService.instance.glossaryFor(chapter.seriesKey)),
      onSelected: () {
        if (!mounted || _url != source || _busy || !_continuousEnabled ||
            !StorageService.instance.isCurrentChapter(chapter)) {
          return false;
        }
        _persistProgress();
        _titleResolutionId++;
        _titleTranslator?.cancel();
        _cancelNextPrefetch();
        unawaited(_openPrefetchedChapter(chapter));
        return true;
      },
    );
  }

  Future<void> _openPrefetchedChapter(Chapter chapter) async {
    if (!mounted) return;
    // Adopt saved content immediately. Never navigate the visible WebView
    // while locked; synchronize it when the reader returns to the foreground.
    _deferredBrowserUrl = chapter.url;
    final bookChanged = _sourceBookTitle != chapter.bookTitle;
    setState(() {
      _url = chapter.url;
      _pageTitle = chapter.chapterTitle;
      _rawText = chapter.rawText;
      _sourceBookTitle = chapter.bookTitle;
      _sourceChapterTitle = chapter.chapterTitle;
      _chapterNumber = chapter.chapterNumber;
      if (bookChanged) _englishBookTitle = chapter.bookTitleEnglish;
      _englishChapterTitle = chapter.chapterTitleEnglish;
      _prevUrl = chapter.prevUrl;
      _nextUrl = chapter.nextUrl;
      _tocUrl = chapter.tocUrl;
      _translatedText = chapter.translatedText;
      _translationMode = chapter.translationMode;
      _translationComplete = true;
      _checkpointChunks = 0;
      _completedParts = [];
      _glossary = [];
      _glossaryReady = false;
      _busy = false;
    });
    _restoreProgress(chapter.scrollPosition);
    unawaited(_syncBrowserOnReturn());
    try {
      await StorageService.instance.touchLastRead(chapter.url);
    } catch (_) {
      _showSnack('Could not update reading progress.');
    }
    if (!mounted) return;
    _scheduleNextPrefetch();
    _resolveEnglishTitles();
  }

  String _normalizeBookTitle(String? extracted, {String? sourceUrl}) {
    final value = extracted?.trim() ?? '';
    if (value.isNotEmpty) return value;
    return Uri.tryParse(sourceUrl ?? _url)?.host ?? 'Unknown book';
  }

  String get _displayBookTitle =>
      (_englishBookTitle?.trim().isNotEmpty ?? false)
          ? _englishBookTitle!
          : _sourceBookTitle;

  String _normalizeChapterTitle(String? extracted) {
    final value = extracted?.trim() ?? '';
    return value.isNotEmpty ? value : _pageTitle.trim();
  }

  String get _displayChapterTitle {
    if (_englishChapterTitle?.trim().isNotEmpty ?? false) {
      return _englishChapterTitle!;
    }
    if (_chapterNumber?.trim().isNotEmpty ?? false) {
      return 'Chapter ${_chapterNumber!}';
    }
    return _sourceChapterTitle.isEmpty ? 'Chapter' : _sourceChapterTitle;
  }

  Future<void> _resolveEnglishTitles() async {
    final resolutionId = ++_titleResolutionId;
    final bookTitle = _sourceBookTitle;
    final chapterTitle = _sourceChapterTitle;
    final url = _url;
    final series = _seriesKey;
    _titleTranslator?.cancel();
    final translator = await _buildTranslator(showMissingKeyMessage: false);
    if (translator == null || !mounted || resolutionId != _titleResolutionId) {
      translator?.dispose();
      return;
    }
    _titleTranslator = translator;
    try {
      if (bookTitle.isNotEmpty && _englishBookTitle == null) {
        final english = await translator.translateTitle(bookTitle, scope: series);
        if (mounted &&
            resolutionId == _titleResolutionId &&
            english.isNotEmpty) {
          setState(() => _englishBookTitle = english);
          await StorageService.instance.setSeriesEnglishTitle(series, english, sourceTitle: bookTitle);
        }
      }
      if (!mounted || resolutionId != _titleResolutionId) return;
      if (chapterTitle.isNotEmpty && _englishChapterTitle == null) {
        final english = await translator.translateTitle(chapterTitle, scope: series);
        if (mounted &&
            resolutionId == _titleResolutionId &&
            english.isNotEmpty) {
          setState(() => _englishChapterTitle = english);
          await StorageService.instance.setChapterEnglishTitle(url, english, sourceTitle: chapterTitle);
        }
      }
    } on TranslationCancelledException {
      // Navigation or a foreground translation superseded these title requests.
    } catch (error) {
      _showSnack('Title translation unavailable: ${_sanitizeError(error)}');
    } finally {
      translator.dispose();
      if (identical(_titleTranslator, translator)) _titleTranslator = null;
    }
  }

  Chapter _chapterForSave(
    String text, {
    int chunks = 0,
    List<String>? parts,
  }) {
    final uri = Uri.tryParse(_url);
    final existing = StorageService.instance.getChapter(_url);
    final double scrollPosition = _viewMode == ReaderViewMode.english &&
            _scrollController.hasClients &&
            _scrollController.position.maxScrollExtent > 0
        ? (_scrollController.offset /
                _scrollController.position.maxScrollExtent)
            .clamp(0.0, 1.0)
            .toDouble()
        : existing?.scrollPosition ?? 0.0;
    return Chapter(
      id: _url,
      url: _url,
      bookTitle: _sourceBookTitle,
      bookTitleEnglish: _englishBookTitle,
      chapterTitle:
          _sourceChapterTitle.isEmpty ? _pageTitle : _sourceChapterTitle,
      chapterTitleEnglish: _englishChapterTitle,
      chapterNumber: _chapterNumber,
      rawText: _rawText,
      translatedText: text,
      scrollPosition: scrollPosition,
      savedAt: DateTime.now(),
      lastReadAt: DateTime.now(),
      sourceDomain: uri?.host ?? '',
      prevUrl: _prevUrl,
      nextUrl: _nextUrl,
      tocUrl: _tocUrl,
      completedSourceChunks: chunks,
      checkpointParts: parts,
      translationMode: _translationMode,
      checkpointVersion: Chapter.currentCheckpointVersion,
    );
  }

  Future<void> _loadAutomaticPage(String url, {required bool chapter}) {
    final target = networkWebDocument(url);
    if (target == null) throw ArgumentError.value(url, 'url');
    final load = widget.loadAutomaticPage;
    return load != null
        ? load(url, chapter: chapter)
        : widget.webViewController.loadUrl(
            urlRequest: URLRequest(url: WebUri(url)),
          );
  }

  Future<void> _navigate(String targetUrl) async {
    if (_busy || _translating) return;
    final target = webLink(_url, targetUrl);
    if (target == null || networkWebDocument(target) == null ||
        isChapterDestination(_url, target)) {
      return;
    }
    final navigation = Object();
    _navigation = navigation;
    _persistProgress();
    _titleResolutionId++;
    _titleTranslator?.cancel();
    setState(() => _busy = true);
    var adopted = false;
    try {
      await NarrationController.instance.stopSession();
      if (!mounted) return;
      await _syncBrowserOnReturn();
      if (!mounted) return;
      final pending = _prefetchJob;
      if (pending != null && pending.targetUrl == target) {
        // Join the existing job instead of paying for a duplicate request.
        final chapter = await _prefetchFuture;
        if (!mounted) return;
        final stillCurrent = identical(_prefetchJob, pending);
        _cancelNextPrefetch();
        if (stillCurrent &&
            chapter != null &&
            chapter.translationMode == _translationMode &&
            StorageService.instance.isCurrentChapter(chapter)) {
          await _openPrefetchedChapter(chapter);
          return;
        }
      } else {
        _cancelNextPrefetch();
      }
      final previousUrl = (await widget.webViewController.getUrl()
              .timeout(const Duration(seconds: 10)))
          ?.toString() ?? _url;
      if (!mounted) return;
      await _loadAutomaticPage(target, chapter: true)
          .timeout(const Duration(seconds: 10));
      adopted = await _waitForLoadThenExtract(
        target,
        previousUrl: previousUrl,
        navigation: navigation,
      ).timeout(const Duration(seconds: 35));
    } catch (_) {
      _showSnack('Navigation failed.');
      if (mounted) setState(() => _busy = false);
    } finally {
      if (identical(_navigation, navigation)) _navigation = null;
    }

    if (!adopted || !mounted) return;
    if (_continuousEnabled && !_translationComplete) {
      await _startTranslation(keepCheckpoint: true);
      return;
    }
    if (_translationComplete) {
      try {
        await StorageService.instance.touchLastRead(_url);
      } catch (_) {
        _showSnack('Could not update reading progress.');
      }
    }
    if (!mounted) return;
    _scheduleNextPrefetch();
    _resolveEnglishTitles();
  }

  Future<bool> _waitForLoadThenExtract(
    String targetUrl, {
    required String previousUrl,
    required Object navigation,
  }) async {
    bool isCurrent() => mounted && identical(_navigation, navigation);
    String? lastBody;
    String? lastUrl;
    for (var attempt = 0; attempt < 75; attempt++) {
      await Future<void>.delayed(const Duration(milliseconds: 400));
      if (!isCurrent()) return false;
      try {
        final controller = widget.webViewController;
        final currentUrl = (await controller.getUrl())?.toString();
        final progress = await controller.getProgress() ?? 0;
        if (!isCurrent()) return false;
        if (currentUrl == null ||
            isRequestedDocument(previousUrl, currentUrl) || progress < 100) {
          continue;
        }
        if (!allowsWebNavigation(currentUrl,
            automaticTarget: targetUrl, chapterRedirect: true)) {
          break;
        }
        final pageState = parseExtractResult(
          await controller.evaluateJavascript(source: kPageStateJs),
        );
        if (!isCurrent()) return false;
        if (!isRequestedDocument(currentUrl, pageState['url'])) break;
        if (pageState['challenge'] == true) {
          _showSnack(
            'Complete the site verification in Browser, then open Reader.',
          );
          if (mounted && identical(_navigation, navigation)) {
            Navigator.of(context).pop();
          }
          return false;
        }
        if (!canExtractPage(pageState) ||
            widget.pageFailed?.call(currentUrl) == true) {
          break;
        }
        final data = parseExtractResult(
          await controller.evaluateJavascript(source: kExtractChapterJs),
        );
        final afterUrl = (await controller.getUrl())?.toString();
        if (!isCurrent()) return false;
        if (!matchesChapterDocument(currentUrl, afterUrl, data) ||
            widget.pageFailed?.call(currentUrl) == true) {
          break;
        }
        if (data['chapterEvidence'] != true) continue;
        final bodyText = (data['bodyText'] as String? ?? '').trim();
        if (bodyText != lastBody || currentUrl != lastUrl) {
          lastBody = bodyText;
          lastUrl = currentUrl;
          continue;
        }
        if (bodyText == _rawText.trim()) break;
        if (bodyText.length >= 40) {
          final bookTitle = _normalizeBookTitle(
            data['bookTitle'] as String?,
            sourceUrl: currentUrl,
          );
          final bookChanged = bookTitle != _sourceBookTitle;
          final mode =
              (await StorageService.instance.getTranslationMode()).name;
          final settledUrl =
              (await widget.webViewController.getUrl())?.toString();
          if (!isCurrent()) return false;
          if (!isRequestedDocument(currentUrl, settledUrl) ||
              widget.pageFailed?.call(currentUrl) == true) {
            break;
          }
          final reusableChapter = StorageService.instance
              .getTranslation(currentUrl, bodyText, mode);
          final savedParts = reusableChapter?.checkpointParts;
          final hasCheckpoint =
              (reusableChapter?.completedSourceChunks ?? 0) > 0 &&
                  savedParts != null &&
                  savedParts.isNotEmpty;
          setState(() {
            _url = currentUrl;
            _pageTitle = data['pageTitle'] as String? ?? '';
            _rawText = bodyText;
            _chapterNumber = (data['chapterNumber'] as String?)?.trim();
            if (_chapterNumber?.isEmpty ?? true) _chapterNumber = null;
            _prevUrl = webLink(currentUrl, data['prevUrl']);
            _nextUrl = webLink(currentUrl, data['nextUrl']);
            _tocUrl = StorageService.instance.contentsFor(
                currentUrl, bodyText, webLink(currentUrl, data['tocUrl']));
            _sourceChapterTitle = _normalizeChapterTitle(
              data['chapterTitle'] as String?,
            );
            _sourceBookTitle = bookTitle;
            if (bookChanged) {
              _englishBookTitle = reusableChapter?.bookTitleEnglish;
            }
            _englishChapterTitle = reusableChapter?.chapterTitleEnglish;
            _translatedText = reusableChapter?.translatedText ?? '';
            _translationMode = mode;
            _translationComplete = reusableChapter?.isFullyTranslated ?? false;
            _busy = false;
            // A new chapter has nothing in common with the last one's
            // checkpoint or glossary — discard both.
            _checkpointGlossaryRevision =
                reusableChapter?.glossaryRevision ?? 0;
            _checkpointChunks =
                hasCheckpoint ? reusableChapter!.completedSourceChunks : 0;
            _completedParts =
                hasCheckpoint ? List<String>.from(savedParts) : [];
            _glossary = [];
            _glossaryReady = false;
          });
          _restoreProgress(reusableChapter?.scrollPosition ?? 0);
          return true;
        }
      } catch (_) {
        if (!isCurrent()) return false;
      }
    }
    if (isCurrent()) {
      setState(() => _busy = false);
      _showSnack('Chapter not found.');
    }
    return false;
  }

  Future<void> _openToc() async {
    final toc = webLink(_url, _tocUrl);
    if (toc == null || _busy || _translating) return;
    final openedFrom = _url;
    final selection = await showTranslatedToc(context,
        tocUrl: toc, currentUrl: _url, book: _displayBookTitle);
    if (!mounted || selection == null || _url != openedFrom) return;
    if (!selection.originalPage) {
      if (selection.url != _url) await _navigate(selection.url);
      return;
    }
    final url = webLink(openedFrom, selection.url);
    if (url == null) return;
    _cancelNextPrefetch();
    await NarrationController.instance.stopSession();
    if (!mounted || _url != openedFrom) return;
    _deferredBrowserUrl = null;
    await _browserSync;
    if (!mounted) return;
    try {
      await _loadAutomaticPage(url, chapter: false);
      if (mounted) Navigator.of(context).pop();
    } catch (_) {
      _showSnack('TOC failed to open.');
    }
  }

  String get _seriesKey => Chapter.seriesKeyFor(_url, tocUrl: _tocUrl);

  Future<void> _prepareChapterOptions() async {
    setState(() => _busy = true);
    final pending = _prefetchFuture;
    _cancelNextPrefetch();
    _titleResolutionId++;
    _titleTranslator?.cancel();
    await NarrationController.instance.stopSession();
    await pending;
  }

  Future<void> _manageGlossary() async {
    if (_busy || _translating) return;
    final series = _seriesKey;
    var preparingEdit = false;
    try {
      // Browsing the glossary must not cancel a running or ready prefetch.
      // Stop dependent work only immediately before the first real mutation.
      await showGlossaryManager(context, series, beforeChange: () async {
        if (!mounted || _seriesKey != series || _translating) {
          throw StateError('Reader changed while the glossary was open');
        }
        preparingEdit = true;
        await _prepareChapterOptions();
        if (!mounted || _seriesKey != series) {
          throw StateError('Reader changed while preparing the glossary edit');
        }
      });
    } finally {
      if (mounted && preparingEdit) {
        setState(() {
          _glossaryReady = false;
          _glossary = [];
          if (!_translationComplete) {
            _completedParts = [];
            _checkpointChunks = 0;
            _translatedText = '';
          }
          _busy = false;
        });
        _scheduleNextPrefetch();
      }
    }
  }

  Future<void> _retranslate() async {
    if (_busy || _translating || _rawText.trim().isEmpty) return;
    await _prepareChapterOptions();
    if (!mounted) return;
    try {
      final old = StorageService.instance.getChapter(_url);
      final snapshot = Chapter(
        id: _url,
        url: _url,
        bookTitle: _sourceBookTitle,
        bookTitleEnglish: _englishBookTitle,
        chapterTitle:
            _sourceChapterTitle.isEmpty ? _pageTitle : _sourceChapterTitle,
        chapterTitleEnglish: _englishChapterTitle,
        chapterNumber: _chapterNumber,
        rawText: _rawText,
        translatedText: _translatedText,
        savedAt: old?.savedAt ?? DateTime.now(),
        lastReadAt: DateTime.now(),
        sourceDomain: Uri.tryParse(_url)?.host ?? '',
        prevUrl: _prevUrl,
        nextUrl: _nextUrl,
        tocUrl: _tocUrl,
        translationMode: _translationMode,
        checkpointVersion: Chapter.currentCheckpointVersion,
      );
      final updated = await showRetranslateDialog(context, snapshot);
      if (!mounted || updated == null) return;
      setState(() {
        _translatedText = updated.translatedText;
        _translationMode = updated.translationMode;
        _translationComplete = true;
        _checkpointChunks = 0;
        _completedParts = [];
        _glossaryReady = false;
        _glossary = [];
      });
      _restoreProgress(0);
    } finally {
      if (mounted) {
        setState(() => _busy = false);
        _scheduleNextPrefetch();
      }
    }
  }

  void _showSnack(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(message)));
  }

  void _restoreProgress(double fraction) {
    _progressFraction = fraction;
    final targetUrl = _url;
    _pendingScrollRestore = targetUrl;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _url != targetUrl || _pendingScrollRestore != targetUrl) {
        return;
      }
      _pendingScrollRestore = null;
      if (!_scrollController.hasClients) return;
      final max = _scrollController.position.maxScrollExtent;
      final double target =
          max <= 0 ? 0.0 : (fraction * max).clamp(0.0, max).toDouble();
      _scrollController.jumpTo(target);
    });
  }

  void _queueProgress() {
    if (_viewMode != ReaderViewMode.english || _pendingScrollRestore != null) return;
    _progressTimer?.cancel();
    _progressTimer = Timer(const Duration(milliseconds: 500), _persistProgress);
  }

  void _persistProgress() {
    _progressTimer?.cancel();
    if (_viewMode != ReaderViewMode.english) return;
    if (_translating ||
        _pendingScrollRestore != null ||
        !_scrollController.hasClients) {
      return;
    }
    final max = _scrollController.position.maxScrollExtent;
    if (max <= 0) return;
    unawaited(
      StorageService.instance.saveReadingProgress(
        _url,
        (_scrollController.offset / max).clamp(0.0, 1.0),
      ).catchError((Object _) {}),
    );
  }

  Future<void> _setFontSize(double size) async {
    final clamped = size.clamp(
      StorageService.minFontSize,
      StorageService.maxFontSize,
    );
    if (clamped == _fontSize) return;
    setState(() => _fontSize = clamped);
    await StorageService.instance.setFontSize(clamped);
  }

  String get _displayText {
    switch (_viewMode) {
      case ReaderViewMode.english:
        return _cleanEnglish(_translatedText);
      case ReaderViewMode.source:
        return _rawText;
      case ReaderViewMode.bilingual:
        final eng =
            _translatedText.isEmpty ? '(Not translated yet)' : _cleanEnglish(_translatedText);
        return '$_rawText\n\n──── English ────\n\n$eng';
    }
  }

  @override
  Widget build(BuildContext context) {
    final showTranslateButton = !_translationComplete && !_translating;
    final showPlaceholder = _viewMode != ReaderViewMode.source &&
        _translatedText.isEmpty &&
        !_translating;

    return PopScope(
      canPop: !_fullscreen,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && _fullscreen) _toggleFullscreen();
      },
      child: Scaffold(
      backgroundColor: AppTheme.bg,
      appBar: _fullscreen ? null : AppBar(
        toolbarHeight: 64,
        title: ReaderTitleHeader(
          chapterTitle: _displayChapterTitle,
          bookTitle: _displayBookTitle,
        ),
        actions: [
          IconButton(
            tooltip: 'Smaller text',
            onPressed: () => _setFontSize(_fontSize - 1),
            icon: const Icon(Icons.text_decrease, size: 20),
          ),
          IconButton(
            tooltip: 'Larger text',
            onPressed: () => _setFontSize(_fontSize + 1),
            icon: const Icon(Icons.text_increase, size: 20),
          ),
          PopupMenuButton<ReaderViewMode>(
            initialValue: _viewMode,
            onSelected: (mode) {
                      _persistProgress();
                      setState(() => _viewMode = mode);
                      if (mode == ReaderViewMode.english) {
                        _restoreProgress(_progressFraction ??
                            StorageService.instance.getChapter(_url)?.scrollPosition ?? 0);
                      }
                    },
            itemBuilder: (_) => const [
              PopupMenuItem(
                value: ReaderViewMode.english,
                child: Text('English only'),
              ),
              PopupMenuItem(
                value: ReaderViewMode.bilingual,
                child: Text('Bilingual'),
              ),
              PopupMenuItem(
                value: ReaderViewMode.source,
                child: Text('Source'),
              ),
            ],
            icon: const Icon(Icons.visibility_outlined),
          ),
          PopupMenuButton<String>(
            tooltip: 'Chapter options',
            onSelected: (value) {
              if (value == 'fullscreen') { _toggleFullscreen(); }
              if (value == 'retranslate') { unawaited(_retranslate()); }
              if (value == 'glossary') { unawaited(_manageGlossary()); }
            },
            itemBuilder: (_) => [
              const PopupMenuItem(value: 'fullscreen', child: Text('Full screen')),
              PopupMenuItem(value: 'retranslate', enabled: !_busy && !_translating && _rawText.trim().isNotEmpty, child: const Text('Retranslate chapter')),
              PopupMenuItem(value: 'glossary', enabled: !_busy && !_translating, child: const Text('Manage glossary')),
            ],
          ),
        ],
      ),
      floatingActionButton: _fullscreen ? FloatingActionButton.small(
        tooltip: 'Exit full screen', onPressed: _toggleFullscreen,
        child: const Icon(Icons.fullscreen_exit),
      ) : null,
      body: SafeArea(top: _fullscreen, bottom: _fullscreen, child: Column(
        children: [
          if (!_fullscreen && _translating)
            Container(
              width: double.infinity,
              padding: const EdgeInsets.fromLTRB(16, 10, 8, 10),
              color: AppTheme.accentSoft.withValues(alpha: 0.35),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      _translationStatus ??
                          (_chunkTotal == 0
                              ? 'Translating…'
                              : 'Chunk $_chunkCurrent/$_chunkTotal'),
                      style: const TextStyle(
                        fontWeight: FontWeight.w600,
                        fontSize: 13,
                      ),
                    ),
                  ),
                  TextButton(
                    onPressed: _cancelTranslation,
                    child: const Text('Cancel'),
                  ),
                ],
              ),
            ),
          if (!_fullscreen && showTranslateButton)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
              child: SizedBox(
                width: double.infinity,
                child: OutlinedButton.icon(
                  onPressed: _busy || !_preferencesLoaded
                      ? null
                      : () => _startTranslation(keepCheckpoint: true),
                  icon: const Icon(Icons.translate, size: 18),
                  label: Text(
                    _checkpointChunks > 0
                        ? 'Resume translation'
                        : 'Translate this chapter',
                  ),
                ),
              ),
            ),
          if (!_fullscreen && _prefetchStatus != null && _continuousEnabled)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
              child: Text(
                _prefetchStatus!,
                style: const TextStyle(fontSize: 12, color: AppTheme.textSecondary),
              ),
            ),
          if (_busy) const LinearProgressIndicator(minHeight: 2),
          Expanded(
            child: showPlaceholder
                ? const Center(
                    child: Text(
                      'No translation',
                      style: TextStyle(color: AppTheme.textSecondary),
                    ),
                  )
                : SelectionArea(
                    child: SingleChildScrollView(
                      controller: _scrollController,
                      padding: const EdgeInsets.fromLTRB(20, 20, 20, 40),
                      child: Center(
                        child: ConstrainedBox(
                          constraints: const BoxConstraints(maxWidth: 720),
                          child: Text(
                            _displayText,
                            style: TextStyle(
                              fontSize: _fontSize,
                              height: 1.7,
                              color: AppTheme.textPrimary,
                              letterSpacing: 0.15,
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
          ),
        ],
      )),
      bottomNavigationBar: Offstage(offstage: _fullscreen, child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (_preferencesLoaded && !_busy)
            NarrationBar(
              key: const ValueKey('live-reader-narration'),
              chapterId: _url,
              resumeId: _narrationId,
              title: _displayChapterTitle,
              book: _displayBookTitle,
              text: _cleanEnglish(_translationComplete
                  ? _translatedText
                  : _completedParts.join('\n\n')),
              inputComplete: _translationComplete,
              translationActive: _translating,
              nextChapter: _nextNarrationChapter,
            ),
          ReaderNavBar(
            hasPrev: _prevUrl != null,
            hasNext: _nextUrl != null,
            hasToc: _tocUrl != null,
            autoTranslateEnabled: _continuousEnabled,
            autoTranslateBusy: !_preferencesLoaded,
            onAutoTranslateChanged: _setContinuousEnabled,
            busy: _busy || _translating || !_preferencesLoaded,
            onPrev: () {
              if (_prevUrl != null) _navigate(_prevUrl!);
            },
            onNext: () {
              if (_nextUrl != null) _navigate(_nextUrl!);
            },
            onToc: _openToc,
          ),
        ],
      )),
      ),
    );
  }
}
