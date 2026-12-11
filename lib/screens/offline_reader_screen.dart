import 'dart:async';

import 'package:flutter/material.dart';

import '../main.dart' show browserNavigationUrl, rootTabIndex;
import '../models/chapter.dart';
import '../services/storage_service.dart';
import '../services/narration_controller.dart';
import '../theme/app_theme.dart';
import '../widgets/reader_nav_bar.dart';
import '../widgets/narration_bar.dart';
import '../services/offline_speech.dart' show narrationFingerprint;
import '../widgets/reader_title_header.dart';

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
  late Chapter _chapter;
  _OfflineViewMode _mode = _OfflineViewMode.english;
  double _fontSize = StorageService.defaultFontSize;
  bool _continuousEnabled = false;
  bool _restoredPosition = false;
  String? _pendingScrollRestore;

  @override
  void initState() {
    super.initState();
    _chapter = widget.chapter;
    WidgetsBinding.instance.addObserver(this);
    _loadPrefs();
  }

  @override
  void dispose() {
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

  void _persistProgress() {
    if (_pendingScrollRestore != null || !_scrollController.hasClients) return;
    final max = _scrollController.position.maxScrollExtent;
    if (max <= 0) return;
    unawaited(
      StorageService.instance.saveReadingProgress(
        _chapter.url,
        (_scrollController.offset / max).clamp(0.0, 1.0),
      ),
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
    await StorageService.instance.setContinuousEnabled(enabled);
  }

  /// Follows a saved link. A chapter that is still in the library opens
  /// instantly and stays offline; anything else needs the live page, which
  /// only exists on the Browser tab.
  Future<void> _follow(String? url, {required String label}) async {
    if (url == null || url.isEmpty) return;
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
    final target = _chapter.nextUrl;
    if (!mounted || !isCurrent() || target == null || target == source) return null;
    final next = StorageService.instance.getChapter(target);
    if (next == null || !next.isFullyTranslated ||
        next.translationMode != _chapter.translationMode) {
      return null;
    }
    return NarrationChapter(
      id: next.url,
      resumeId: '${next.url}:${next.translationMode}:${narrationFingerprint(next.rawText)}',
      title: next.displayChapterTitle,
      book: next.displayBookTitle,
      text: next.translatedText,
      onSelected: () {
        if (!mounted || _chapter.url != source) return;
        _persistProgress();
        setState(() {
          _chapter = next;
          _restoredPosition = false;
        });
        _restoreProgress();
        unawaited(StorageService.instance.touchLastRead(next.url));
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

  String get _text {
    final c = _chapter;
    switch (_mode) {
      case _OfflineViewMode.english:
        return c.translatedText.isEmpty
            ? '(No translation saved for this chapter.)'
            : c.translatedText;
      case _OfflineViewMode.source:
        return c.rawText;
      case _OfflineViewMode.bilingual:
        final eng = c.translatedText.isEmpty
            ? '(No translation saved.)'
            : c.translatedText;
        return '${c.rawText}\n\n──── English ────\n\n$eng';
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: AppTheme.bg,
      appBar: AppBar(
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
            onSelected: (m) => setState(() => _mode = m),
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
        ],
      ),
      body: Column(
        children: [
          if (!_chapter.isFullyTranslated)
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
      ),
      bottomNavigationBar: Column(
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
              text: _chapter.translatedText,
              nextChapter: _nextNarrationChapter,
            ),
          ReaderNavBar(
            hasPrev: (_chapter.prevUrl ?? '').isNotEmpty,
            hasNext: (_chapter.nextUrl ?? '').isNotEmpty,
            hasToc: (_chapter.tocUrl ?? '').isNotEmpty,
            onPrev: () =>
                _follow(_chapter.prevUrl, label: 'Previous chapter'),
            onNext: () => _follow(_chapter.nextUrl, label: 'Next chapter'),
            onToc: () => _follow(_chapter.tocUrl, label: 'Contents'),
            autoTranslateEnabled: _continuousEnabled,
            autoTranslateBusy: false,
            onAutoTranslateChanged: _setContinuousEnabled,
            showAutoTranslate: false,
          ),
        ],
      ),
    );
  }
}
