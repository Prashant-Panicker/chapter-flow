import 'dart:async';

import 'package:flutter/material.dart';

import '../main.dart' show browserNavigationUrl, rootTabIndex;
import '../models/chapter.dart';
import '../services/storage_service.dart';
import '../services/interface_labels.dart';
import '../services/background_processing.dart';
import '../services/web_navigation.dart';
import '../services/reader_display.dart';
import '../services/narration_controller.dart';
import '../theme/app_theme.dart';
import '../widgets/reader_nav_bar.dart';
import '../widgets/narration_bar.dart';
import '../services/offline_speech.dart' show narrationFingerprint;
import '../widgets/reader_title_header.dart';
import '../widgets/glossary_manager.dart';
import '../widgets/retranslate_dialog.dart';
import '../widgets/translated_toc.dart';

enum _OfflineViewMode { english, bilingual, source }

class OfflineReaderScreen extends StatefulWidget {
  const OfflineReaderScreen({super.key, required this.chapter});

  final Chapter chapter;

  @override
  State<OfflineReaderScreen> createState() => _OfflineReaderScreenState();
}

class _OfflineReaderScreenState extends State<OfflineReaderScreen>
    with WidgetsBindingObserver {
  final ScrollController _scrollController = ScrollController();
  Timer? _progressTimer;
  bool _fullscreen = false;

  void _toggleFullscreen() {
    setState(() => _fullscreen = !_fullscreen);
    unawaited(setReaderFullscreen(_fullscreen));
  }
  late Chapter _chapter;
  _OfflineViewMode _mode = _OfflineViewMode.english;
  double _fontSize = StorageService.defaultFontSize;
  bool _continuousEnabled = false;
  bool _restoredPosition = false;
  String? _pendingScrollRestore;

  @override
  void initState() {
    super.initState();
    _scrollController.addListener(_queueProgress);
    _chapter = widget.chapter;
    WidgetsBinding.instance.addObserver(this);
    _loadPrefs();
  }

  @override
  void dispose() {
    if (_fullscreen) unawaited(setReaderFullscreen(false));
    WidgetsBinding.instance.removeObserver(this);
    _persistProgress();
    _scrollController.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // Leaving the app may be the last chance to record where you were.
    if (state != AppLifecycleState.resumed) _persistProgress();
  }

  Future<void> _loadPrefs() async {
    final enabled = await StorageService.instance.getContinuousEnabled();
    final fontSize = await StorageService.instance.getFontSize();
    if (!mounted) return;
    setState(() {
      _continuousEnabled = enabled;
      _fontSize = fontSize;
    });
    _restoreProgress();
  }

  /// Drops you back where you stopped reading. Runs after a frame so the
  /// scroll extent reflects the laid-out text.
  void _restoreProgress() {
    final fraction = _chapter.scrollPosition;
    if (_restoredPosition) return;
    _restoredPosition = true;
    final targetUrl = _chapter.url;
    _pendingScrollRestore = targetUrl;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _chapter.url != targetUrl || _pendingScrollRestore != targetUrl) return;
      _pendingScrollRestore = null;
      if (!_scrollController.hasClients) return;
      final max = _scrollController.position.maxScrollExtent;
      _scrollController.jumpTo((fraction * max).clamp(0, max));
    });
  }

  void _queueProgress() {
    if (_mode != _OfflineViewMode.english || _pendingScrollRestore != null) return;
    _progressTimer?.cancel();
    _progressTimer = Timer(const Duration(milliseconds: 500), _persistProgress);
  }

  void _persistProgress() {
    _progressTimer?.cancel();
    if (_mode != _OfflineViewMode.english) return;
    if (_pendingScrollRestore != null || !_scrollController.hasClients) return;
    final max = _scrollController.position.maxScrollExtent;
    if (max <= 0) return;
    unawaited(
      StorageService.instance.saveReadingProgress(
        _chapter.url,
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

  Future<void> _setContinuousEnabled(bool enabled) async {
    setState(() => _continuousEnabled = enabled);
    if (enabled) {
      unawaited(BackgroundProcessing.instance.requestNotificationPermission());
    }
    await StorageService.instance.setContinuousEnabled(enabled);
  }

  /// Follows a saved link. A chapter that is still in the library opens
  /// instantly and stays offline; anything else needs the live page, which
  /// only exists on the Browser tab.
  Future<void> _openToc() async {
    final toc = webLink(_chapter.url, _chapter.tocUrl);
    if (toc == null) return;
    final selection = await showTranslatedToc(context,
      tocUrl: toc, currentUrl: _chapter.url, book: _chapter.displayBookTitle);
    if (!mounted || selection == null) return;
    if (selection.originalPage) {
      await _openInBrowser(selection.url, 'Opening original contents.');
    } else if (selection.url != _chapter.url) {
      await _follow(selection.url, label: 'Chapter');
    }
  }

  Future<void> _manageGlossary() async {
    await showGlossaryManager(context, _chapter.seriesKey,
      beforeChange: NarrationController.instance.stopSession);
    if (mounted) setState(() {});
  }

  Future<void> _retranslate() async {
    await NarrationController.instance.stopSession();
    if (!mounted) return;
    final replacement = await showRetranslateDialog(context, _chapter);
    if (!mounted || replacement == null) return;
    setState(() { _chapter = replacement; _restoredPosition = false; });
    _restoreProgress();
  }

  Future<void> _follow(String? url, {required String label}) async {
    final target = webLink(_chapter.url, url);
    if (target == null || isRequestedDocument(_chapter.url, target)) return;
    url = target;
    _persistProgress();
    await NarrationController.instance.stopSession();
    if (!mounted) return;

    final saved = StorageService.instance.getChapter(url);
    if (saved != null && saved.translatedText.isNotEmpty) {
      await StorageService.instance.touchLastRead(url);
      if (!mounted) return;
      await Navigator.of(context).pushReplacement(
        MaterialPageRoute(builder: (_) => OfflineReaderScreen(chapter: saved)),
      );
      return;
    }

    await _openInBrowser(
        url, '$label is not saved offline — opening in Browser.');
  }

  Future<NarrationChapter?> _nextNarrationChapter(bool Function() isCurrent) async {
    final source = _chapter.url;
    final target = webLink(source, _chapter.nextUrl);
    if (!mounted || !isCurrent() || target == null || isRequestedDocument(source, target)) return null;
    final next = StorageService.instance.getChapter(target);
    if (next == null || !next.isFullyTranslated || next.checkpointVersion < 0 ||
        next.translationMode != _chapter.translationMode) {
      return null;
    }
    return NarrationChapter(
      id: next.url,
      resumeId: '${next.url}:${next.translationMode}:${narrationFingerprint(next.rawText)}',
      title: next.displayChapterTitle,
      book: next.displayBookTitle,
      text: _cleanEnglish(next),
      onSelected: () {
        if (!mounted || _chapter.url != source ||
            !StorageService.instance.isCurrentChapter(next)) {
          return false;
        }
        _persistProgress();
        setState(() {
          _chapter = next;
          _restoredPosition = false;
        });
        _restoreProgress();
        unawaited(StorageService.instance.touchLastRead(next.url));
        return true;
      },
    );
  }

  Future<void> _openInBrowser(String url, String message) async {
    await NarrationController.instance.stopSession();
    await StorageService.instance.setLastUrl(url);
    if (!mounted) return;
    browserNavigationUrl.value = url;
    ScaffoldMessenger.of(context)
      ..removeCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          content: Text(message),
          duration: const Duration(seconds: 3),
        ),
      );
    Navigator.of(context).popUntil((route) => route.isFirst);
    rootTabIndex.value = 0;
  }

  String _cleanEnglish(Chapter chapter) => InterfaceLabels.stripTranslation(
    chapter.translatedText, chapter.rawText,
    StorageService.instance.glossaryFor(chapter.seriesKey),
  );

  String get _text {
    final c = _chapter;
    switch (_mode) {
      case _OfflineViewMode.english:
        return c.translatedText.isEmpty
            ? '(No translation saved for this chapter.)'
            : _cleanEnglish(c);
      case _OfflineViewMode.source:
        return c.rawText;
      case _OfflineViewMode.bilingual:
        final eng = c.translatedText.isEmpty
            ? '(No translation saved.)'
            : _cleanEnglish(c);
        return '${c.rawText}\n\n──── English ────\n\n$eng';
    }
  }

  @override
  Widget build(BuildContext context) {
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
          chapterTitle: _chapter.displayChapterTitle,
          bookTitle: _chapter.displayBookTitle,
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
          PopupMenuButton<_OfflineViewMode>(
            initialValue: _mode,
            onSelected: (mode) {
              _persistProgress();
              setState(() => _mode = mode);
              if (mode == _OfflineViewMode.english) {
                _restoredPosition = false;
                _chapter = StorageService.instance.getChapter(_chapter.url) ?? _chapter;
                _restoreProgress();
              }
            },
            itemBuilder: (_) => const [
              PopupMenuItem(
                value: _OfflineViewMode.english,
                child: Text('English only'),
              ),
              PopupMenuItem(
                value: _OfflineViewMode.bilingual,
                child: Text('Bilingual'),
              ),
              PopupMenuItem(
                value: _OfflineViewMode.source,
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
              PopupMenuItem(value: 'retranslate', enabled: _chapter.rawText.trim().isNotEmpty, child: const Text('Retranslate chapter')),
              const PopupMenuItem(value: 'glossary', child: Text('Manage glossary')),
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
          if (!_fullscreen && !_chapter.isFullyTranslated)
            Padding(
              padding: const EdgeInsets.all(12),
              child: Column(
                children: [
                  const Text(
                      'Partial translation saved. The chapter is not complete.'),
                  TextButton.icon(
                    onPressed: () => _openInBrowser(
                      _chapter.url,
                      'Open Reader in Browser to resume this translation.',
                    ),
                    icon: const Icon(Icons.play_arrow),
                    label: const Text('Resume in Browser'),
                  ),
                ],
              ),
            ),
          Expanded(
            child: SelectionArea(
              child: SingleChildScrollView(
                controller: _scrollController,
                padding: const EdgeInsets.fromLTRB(20, 16, 20, 40),
                child: Center(
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 720),
                    child: Text(
                      _text,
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
          if (_chapter.isFullyTranslated)
            NarrationBar(
              key: const ValueKey('offline-reader-narration'),
              chapterId: _chapter.url,
              resumeId: '${_chapter.url}:${_chapter.translationMode}:'
                  '${narrationFingerprint(_chapter.rawText)}',
              title: _chapter.displayChapterTitle,
              book: _chapter.displayBookTitle,
              text: _cleanEnglish(_chapter),
              nextChapter: _nextNarrationChapter,
            ),
          ReaderNavBar(
            hasPrev: (_chapter.prevUrl ?? '').isNotEmpty,
            hasNext: (_chapter.nextUrl ?? '').isNotEmpty,
            hasToc: (_chapter.tocUrl ?? '').isNotEmpty,
            onPrev: () =>
                _follow(_chapter.prevUrl, label: 'Previous chapter'),
            onNext: () => _follow(_chapter.nextUrl, label: 'Next chapter'),
            onToc: _openToc,
            autoTranslateEnabled: _continuousEnabled,
            autoTranslateBusy: false,
            onAutoTranslateChanged: _setContinuousEnabled,
            showAutoTranslate: false,
          ),
        ],
      )),
      ),
    );
  }
}
