import 'package:flutter/material.dart';

import '../main.dart' show rootTabIndex;
import '../models/chapter.dart';
import '../services/storage_service.dart';
import '../services/translation_service.dart';
import '../theme/app_theme.dart';
import 'offline_reader_screen.dart';

class LibraryScreen extends StatefulWidget {
  const LibraryScreen({super.key});

  @override
  State<LibraryScreen> createState() => _LibraryScreenState();
}

class _LibraryScreenState extends State<LibraryScreen> {
  List<Chapter> _chapters = [];

  bool _translatingTitles = false;
  TranslationService? _titleTranslator;
  bool _refreshTitlesPending = false;

  @override
  void initState() {
    super.initState();
    rootTabIndex.addListener(_onTabChanged);
    // IndexedStack mounts every tab at launch; only refresh (and backfill
    // titles) immediately if Library is already the active tab.
    if (rootTabIndex.value == 1) _refresh();
  }

  @override
  void dispose() {
    rootTabIndex.removeListener(_onTabChanged);
    _titleTranslator?.cancel();
    super.dispose();
  }

  void _onTabChanged() {
    // Library is tab index 1; IndexedStack keeps this screen's state alive
    // across tab switches, so refresh explicitly when it becomes visible.
    if (!mounted) return;
    if (rootTabIndex.value == 1) {
      _refresh();
    } else {
      _refreshTitlesPending = false;
      _titleTranslator?.cancel();
    }
  }

  void _refresh() {
    setState(() => _chapters = StorageService.instance.libraryEntries());
    _backfillEnglishTitles();
  }

  /// Cards and the offline reader must read in English. Anything still stored
  /// under its source-language name (older entries, or entries saved while
  /// translation was unavailable) gets translated once and persisted.
  Future<void> _backfillEnglishTitles() async {
    if (_translatingTitles) {
      _refreshTitlesPending = true;
      return;
    }
    final pending = _chapters
        .where(
          (c) => (_needsTranslation(c.bookTitle, c.bookTitleEnglish) ||
              _needsTranslation(c.chapterTitle, c.chapterTitleEnglish)),
        )
        .toList();
    if (pending.isEmpty) return;

    if (mounted) setState(() => _translatingTitles = true);
    try {
      final provider = await StorageService.instance.getAiProvider();
      final apiKey = await StorageService.instance.getApiKeyFor(provider);
      if (apiKey == null || apiKey.isEmpty) return;
      if (!mounted || rootTabIndex.value != 1) return;
      final translator = TranslationService(apiKey: apiKey, provider: provider);
      _titleTranslator = translator;
      var changed = false;
      for (final chapter in pending) {
        if (!mounted || rootTabIndex.value != 1) return;
        if (_needsTranslation(chapter.bookTitle, chapter.bookTitleEnglish)) {
          final english = await translator.translateTitle(chapter.bookTitle, scope: chapter.seriesKey);
          if (english.isNotEmpty) {
            await StorageService.instance.setSeriesEnglishTitle(
              chapter.seriesKey,
              english,
              sourceTitle: chapter.bookTitle,
            );
            changed = true;
          }
        }
        if (_needsTranslation(
          chapter.chapterTitle,
          chapter.chapterTitleEnglish,
        )) {
          final english = await translator.translateTitle(chapter.chapterTitle, scope: chapter.seriesKey);
          if (english.isNotEmpty) {
            await StorageService.instance.setChapterEnglishTitle(
              chapter.id,
              english,
              sourceTitle: chapter.chapterTitle,
            );
            changed = true;
          }
        }
      }
      if (!mounted || !changed) return;
      setState(() => _chapters = StorageService.instance.libraryEntries());
    } on TranslationCancelledException {
      // Leaving Library cancels its optional title lookups.
    } catch (_) {
      if (mounted && rootTabIndex.value == 1) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text(
              'Could not translate library titles. Pull to refresh to retry.',
            ),
          ),
        );
      }
    } finally {
      _titleTranslator?.dispose();
      _titleTranslator = null;
      if (mounted) setState(() => _translatingTitles = false);
      if (mounted && rootTabIndex.value == 1 && _refreshTitlesPending) {
        _refreshTitlesPending = false;
        _refresh();
      }
    }
  }

  static bool _needsTranslation(String source, String? english) =>
      (english?.trim().isEmpty ?? true) &&
      source.trim().isNotEmpty &&
      RegExp(r'[^\x00-\x7F]').hasMatch(source);

  String _cardTitle(Chapter chapter) {
    final novel = chapter.displayBookTitle.trim();
    final number = chapter.chapterNumber?.trim() ?? '';
    if (novel.isEmpty) return chapter.url;
    if (number.isNotEmpty) return '$novel — Chapter $number';
    // No number detected: use the English heading rather than leaking the
    // source-language title onto the card.
    final heading = chapter.chapterTitleEnglish?.trim() ?? '';
    return heading.isEmpty ? novel : '$novel — $heading';
  }

  /// Shows the whole URL when it is short, otherwise host + last segment.
  String _urlSubtext(String url) {
    if (url.length <= 52) return url;
    final uri = Uri.tryParse(url);
    if (uri == null) return '${url.substring(0, 49)}…';
    final segments =
        uri.pathSegments.where((s) => s.trim().isNotEmpty).toList();
    final tail = segments.isEmpty ? '' : segments.last;
    final short = tail.isEmpty ? uri.host : '${uri.host}/…/$tail';
    return short.length <= 52 ? short : '${short.substring(0, 51)}…';
  }

  Future<void> _delete(Chapter chapter) async {
    await StorageService.instance.deleteSeries(chapter.seriesKey);
    if (!mounted) return;
    _refresh();
  }

  Future<bool> _confirmSeriesDeletion(Chapter chapter) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Remove from library?'),
        content: Text(
          'This deletes all saved chapters and the glossary for '
          '"${chapter.displayBookTitle}".',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Cancel'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx, true),
            style: TextButton.styleFrom(foregroundColor: AppTheme.danger),
            child: const Text('Delete'),
          ),
        ],
      ),
    );
    return confirmed ?? false;
  }

  Future<void> _confirmDelete(Chapter chapter) async {
    if (!await _confirmSeriesDeletion(chapter)) return;
    await _delete(chapter);
  }

  @override
  Widget build(BuildContext context) {
    if (_chapters.isEmpty) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(32),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                Icons.collections_bookmark_outlined,
                size: 48,
                color: AppTheme.textSecondary.withValues(alpha: 0.45),
              ),
              const SizedBox(height: 16),
              const Text(
                'No saved chapters',
                style: TextStyle(
                  fontSize: 17,
                  fontWeight: FontWeight.w600,
                  color: AppTheme.textPrimary,
                ),
              ),
            ],
          ),
        ),
      );
    }

    return RefreshIndicator(
      color: AppTheme.accent,
      backgroundColor: AppTheme.surface,
      onRefresh: () async => _refresh(),
      child: Column(
        children: [
          if (_translatingTitles)
            LinearProgressIndicator(
              minHeight: 2,
              backgroundColor: AppTheme.surface,
              valueColor: const AlwaysStoppedAnimation(AppTheme.accent),
            ),
          Expanded(
            child: ListView.separated(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
              itemCount: _chapters.length,
              separatorBuilder: (_, __) => const SizedBox(height: 10),
              itemBuilder: (context, index) {
                final chapter = _chapters[index];
                return Dismissible(
                  key: ValueKey(chapter.seriesKey),
                  direction: DismissDirection.endToStart,
                  background: Container(
                    alignment: Alignment.centerRight,
                    padding: const EdgeInsets.only(right: 20),
                    decoration: BoxDecoration(
                      color: AppTheme.danger.withValues(alpha: 0.2),
                      borderRadius: BorderRadius.circular(14),
              ),
              child: const Icon(Icons.delete_outline, color: AppTheme.danger),
            ),
            confirmDismiss: (_) async {
              return _confirmSeriesDeletion(chapter);
            },
            onDismissed: (_) => _delete(chapter),
            child: Material(
              color: AppTheme.surface,
              borderRadius: BorderRadius.circular(14),
              child: InkWell(
                borderRadius: BorderRadius.circular(14),
                onTap: () async {
                  await StorageService.instance.touchLastRead(chapter.url);
                  if (!context.mounted) return;
                  await Navigator.of(context).push(
                    MaterialPageRoute(
                      builder: (_) => OfflineReaderScreen(chapter: chapter),
                    ),
                  );
                  if (!mounted) return;
                  _refresh();
                },
                child: Container(
                  padding: const EdgeInsets.fromLTRB(14, 12, 6, 12),
                  decoration: BoxDecoration(
                    borderRadius: BorderRadius.circular(14),
                    border: Border.all(color: AppTheme.border),
                  ),
                  child: Row(
                    children: [
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              _cardTitle(chapter),
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                fontWeight: FontWeight.w600,
                                fontSize: 15,
                                color: AppTheme.textPrimary,
                              ),
                            ),
                            const SizedBox(height: 6),
                            Text(
                              '${chapter.isFullyTranslated ? '' : 'Partial translation · '}'
                              '${_urlSubtext(chapter.url)}',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                color: AppTheme.textSecondary
                                    .withValues(alpha: 0.85),
                                fontSize: 11.5,
                              ),
                            ),
                          ],
                        ),
                      ),
                      IconButton(
                        tooltip: 'Delete',
                        onPressed: () => _confirmDelete(chapter),
                        icon: const Icon(
                          Icons.delete_outline,
                          size: 20,
                          color: AppTheme.textSecondary,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          );
        },
      ),
            ),
          ],
        ),
    );
  }
}
