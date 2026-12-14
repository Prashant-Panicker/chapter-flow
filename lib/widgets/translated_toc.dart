import 'dart:async';

import 'package:flutter/material.dart';

import '../services/storage_service.dart';
import '../services/toc_service.dart';
import '../services/translation_service.dart';

class TocSelection {
  const TocSelection(this.url, {this.originalPage = false});
  final String url;
  final bool originalPage;
}

Future<TocSelection?> showTranslatedToc(
  BuildContext context, {
  required String tocUrl,
  required String currentUrl,
  required String book,
}) =>
    showModalBottomSheet<TocSelection>(
      context: context,
      useSafeArea: true,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (context) => Padding(
        padding:
            EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(context).bottom),
        child: _TocSheet(tocUrl: tocUrl, currentUrl: currentUrl, book: book),
      ),
    );

class _TocSheet extends StatefulWidget {
  const _TocSheet(
      {required this.tocUrl, required this.currentUrl, required this.book});
  final String tocUrl;
  final String currentUrl;
  final String book;

  @override
  State<_TocSheet> createState() => _TocSheetState();
}

class _TocSheetState extends State<_TocSheet> {
  final _scroll = ScrollController();
  TocPage? _page;
  TocLoader? _loader;
  TranslationService? _translator;
  bool _loading = true;
  bool _translating = false;
  bool _reverse = false;
  String _search = '';
  String? _error;
  static const _rowHeight = 64.0;
  TocPage? _indexedPage;
  final _searchIndex = <String, String>{};

  @override
  void initState() {
    super.initState();
    unawaited(_load(widget.tocUrl));
  }

  @override
  void dispose() {
    _loader?.cancel();
    _translator?.cancel();
    _scroll.dispose();
    super.dispose();
  }

  String get _current =>
      Uri.tryParse(widget.currentUrl)?.removeFragment().toString() ??
      widget.currentUrl;

  List<TocEntry> get _visible {
    final q = _search.trim().toLowerCase();
    final source = _page?.entries ?? const <TocEntry>[];
    if (!identical(_indexedPage, _page)) {
      _indexedPage = _page;
      _searchIndex
        ..clear()
        ..addEntries(source.map((entry) => MapEntry(
          entry.url, '${entry.title} ${entry.original}'.toLowerCase(),
        )));
    }
    final entries = q.isEmpty
        ? source : source.where((entry) => _searchIndex[entry.url]!.contains(q)).toList();
    return _reverse ? entries.reversed.toList() : entries;
  }

  Future<void> _load(String url, {bool refresh = false}) async {
    if (_translating) return;
    _loader?.cancel();
    final loader = TocLoader();
    _loader = loader;
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final cached = await TocCache.read(url, allowExpired: true);
      final freshCache = refresh ? null : await TocCache.read(url);
      var page = freshCache;
      var fetched = false;
      if (page == null) {
        try {
          page = await loader.load(url);
          fetched = true;
        } catch (_) {
          if (cached == null) rethrow;
          page = cached;
        }
      }
      if (!mounted || !identical(_loader, loader)) return;
      // Keep cached titles only when both original title and URL match.
      final prior = {
        for (final e in cached?.entries ?? const <TocEntry>[]) e.url: e
      };
      page = page.withEntries(page.entries.map((e) {
        final old = prior[e.url];
        final saved = StorageService.instance.getChapter(e.url);
        final english = old?.original == e.original ? old?.english : null;
        final savedTitle = saved?.chapterTitle == e.original
            ? saved?.chapterTitleEnglish
            : null;
        final title = english ?? savedTitle;
        return title == null || title.isEmpty ? e : e.withTitle(title);
      }).toList());
      setState(() {
        _page = page;
        _loading = false;
      });
      if (fetched) await TocCache.write(page);
      if (!mounted || !identical(_loader, loader)) return;
      _jumpToCurrent();
      await _translateBatch(nearCurrent: true);
    } catch (_) {
      if (mounted && identical(_loader, loader)) {
        setState(() {
          _loading = false;
          _error = 'Could not load contents.';
        });
      }
    }
  }

  void _jumpToCurrent() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_scroll.hasClients) return;
      final i = _visible.indexWhere((e) => e.url == _current);
      if (i >= 0) {
        _scroll.jumpTo((i * _rowHeight - 2 * _rowHeight)
            .clamp(0.0, _scroll.position.maxScrollExtent)
            .toDouble());
      } else {
        _scroll.jumpTo(0);
      }
    });
  }

  Future<void> _translateBatch({bool nearCurrent = false}) async {
    final page = _page;
    if (page == null || _translating || _loading) return;
    final searchResults = _visible;
    final visible = searchResults.any((entry) => entry.english == null)
        ? searchResults
        : page.entries;
    final currentIndex = visible.indexWhere((e) => e.url == _current);
    final anchor = nearCurrent && currentIndex >= 0
        ? (currentIndex - 2).clamp(0, visible.length).toInt()
        : _scroll.hasClients
            ? (_scroll.offset / _rowHeight).floor()
            : 0;
    final ordered = <TocEntry>[
      ...visible.skip(anchor.clamp(0, visible.length).toInt()),
      ...visible.take(anchor.clamp(0, visible.length).toInt()),
    ];
    final batch = ordered.where((e) => e.english == null).take(30).toList();
    if (batch.isEmpty) return;
    setState(() {
      _translating = true;
      _error = null;
    });
    TranslationService? translator;
    try {
      final storage = StorageService.instance;
      final provider = await storage.getAiProvider();
      final key = await storage.getApiKeyFor(provider);
      if (!mounted) return;
      if (key == null || key.isEmpty) throw MissingApiKeyException();
      translator = TranslationService(apiKey: key, provider: provider);
      _translator = translator;
      final result = await translator.translateTocTitles({
        for (var i = 0; i < batch.length; i++) i: batch[i].original,
      });
      if (!mounted || !identical(_page, page)) return;
      final byUrl = {for (final e in result.entries) batch[e.key].url: e.value};
      final updated = page.withEntries(page.entries
          .map((e) => byUrl.containsKey(e.url) ? e.withTitle(byUrl[e.url]!) : e)
          .toList());
      setState(() {
        _page = updated;
        if (result.length < batch.length) {
          _error = 'Some titles were not translated. Retry.';
        }
      });
      await TocCache.write(updated);
    } catch (_) {
      if (mounted) {
        setState(() => _error =
            'Title translation unavailable. Original links still work.');
      }
    } finally {
      translator?.dispose();
      if (identical(_translator, translator)) _translator = null;
      if (mounted) setState(() => _translating = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final page = _page;
    final entries = _visible;
    final color = Theme.of(context).colorScheme;
    return FractionallySizedBox(
      heightFactor: .88,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
        child: Column(children: [
          Row(children: [
            Expanded(
                child: Text('Contents',
                    style: Theme.of(context).textTheme.titleLarge)),
            IconButton(
                tooltip: 'Reverse chapter order',
                icon: const Icon(Icons.swap_vert),
                onPressed: () {
                  setState(() => _reverse = !_reverse);
                  _jumpToCurrent();
                }),
            IconButton(
                tooltip: 'Refresh contents',
                icon: const Icon(Icons.refresh),
                onPressed: _loading || _translating
                    ? null
                    : () => _load(page?.url ?? widget.tocUrl, refresh: true)),
            IconButton(
                tooltip: 'Close contents',
                icon: const Icon(Icons.close),
                onPressed: () => Navigator.pop(context)),
          ]),
          Align(
              alignment: Alignment.centerLeft,
              child: Text(widget.book,
                  maxLines: 1, overflow: TextOverflow.ellipsis)),
          const SizedBox(height: 8),
          TextField(
              decoration: const InputDecoration(
                  hintText: 'Search this page', prefixIcon: Icon(Icons.search)),
              onChanged: (value) {
                setState(() => _search = value);
                if (_scroll.hasClients) _scroll.jumpTo(0);
              }),
          if (_loading || _translating) const LinearProgressIndicator(),
          if (_error != null)
            Padding(
                padding: const EdgeInsets.all(6),
                child: Text(_error!, style: TextStyle(color: color.error))),
          Expanded(
              child: entries.isEmpty
                  ? Center(
                      child: Text(
                          _loading ? 'Loading contents…' : 'No chapters found'))
                  : ListView.builder(
                      controller: _scroll,
                      itemExtent: _rowHeight,
                      itemCount: entries.length,
                      itemBuilder: (context, index) {
                        final e = entries[index];
                        final selected = e.url == _current;
                        final saved = StorageService.instance
                                .getChapter(e.url)
                                ?.isFullyTranslated ==
                            true;
                        return ListTile(
                          dense: true,
                          selected: selected,
                          title: Text(e.title,
                              maxLines: 2, overflow: TextOverflow.ellipsis),
                          subtitle:
                              selected ? const Text('Current chapter') : null,
                          trailing: Icon(selected
                              ? Icons.play_arrow
                              : saved
                                  ? Icons.check_circle_outline
                                  : Icons.chevron_right),
                          onTap: () =>
                              Navigator.pop(context, TocSelection(e.url)),
                        );
                      })),
          if (page != null && page.pages.isNotEmpty)
            SizedBox(
                height: 44,
                child: ListView(scrollDirection: Axis.horizontal, children: [
                  for (final entry in page.pages.entries)
                    Padding(
                        padding: const EdgeInsets.only(right: 6),
                        child: OutlinedButton(
                            onPressed: _loading || _translating
                                ? null
                                : () => _load(entry.value),
                            child: Text(entry.key))),
                ])),
          Row(children: [
            Expanded(
                child: TextButton.icon(
                    onPressed: () => Navigator.pop(
                        context,
                        TocSelection(page?.url ?? widget.tocUrl,
                            originalPage: true)),
                    icon: const Icon(Icons.open_in_browser),
                    label: const Text('Original TOC'))),
            if (page?.entries.any((e) => e.english == null) == true)
              Expanded(
                  child: FilledButton(
                      onPressed:
                          _loading || _translating ? null : _translateBatch,
                      child: const Text('Translate more'))),
          ]),
        ]),
      ),
    );
  }
}
