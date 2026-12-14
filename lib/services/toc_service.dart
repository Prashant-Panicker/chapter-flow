import 'dart:async';
import 'dart:convert';

import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'js_result.dart';

class TocEntry {
  const TocEntry(this.url, this.original, {this.english});
  final String url;
  final String original;
  final String? english;
  String get title => english ?? original;
  TocEntry withTitle(String value) => TocEntry(url, original, english: value);
  Map<String, dynamic> toJson() => {'url': url, 'original': original, 'english': english};
}

class TocPage {
  const TocPage(this.url, this.entries, this.pages);
  final String url;
  final List<TocEntry> entries;
  final Map<String, String> pages;

  TocPage withEntries(List<TocEntry> value) => TocPage(url, value, pages);

  Map<String, dynamic> toJson() => {
    'url': url, 'entries': entries.map((e) => e.toJson()).toList(), 'pages': pages,
  };

  static String? safeLink(String base, Object? value) {
    if (value is! String) return null;
    final origin = Uri.tryParse(base);
    final parsed = Uri.tryParse(value);
    if (parsed == null) return null;
    final uri = origin?.resolveUri(parsed);
    if (origin == null || uri == null || !['https', 'http'].contains(uri.scheme) ||
        origin.scheme != uri.scheme || origin.host != uri.host || origin.port != uri.port ||
        uri.userInfo.isNotEmpty || uri.host.isEmpty) {
      return null;
    }
    return uri.removeFragment().toString();
  }

  static TocPage parse(String url, Map<String, dynamic> data) {
    final entries = <TocEntry>[];
    final seen = <String>{};
    final rawEntries = data['entries'];
    for (final item in (rawEntries is List ? rawEntries.take(5000) : const [])) {
      if (item is! Map) continue;
      final link = safeLink(url, item['url']);
      final original = item['original'];
      if (link == null || link == url || original is! String ||
          original.trim().isEmpty || original.length > 240 || !seen.add(link)) {
        continue;
      }
      final english = item['english'];
      entries.add(TocEntry(link, original.trim(),
          english: english is String && english.trim().isNotEmpty && english.length <= 240
              ? english : null));
    }
    final pages = <String, String>{};
    final rawPages = data['pages'];
    if (rawPages is Map) {
      for (final e in rawPages.entries) {
        final link = safeLink(url, e.value);
        if (e.key is String && link != null && link != url) pages[e.key as String] = link;
      }
    }
    return TocPage(url, entries, pages);
  }
}

/// Bounded page cache; original links are parsed again when restored.
class TocCache {
  static const _index = 'toc_cache_pages_v1';
  static String _key(String url) => 'toc_v1_${base64Url.encode(utf8.encode(url))}';

  static Future<TocPage?> read(String url) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_key(url));
      if (raw == null) return null;
      final page = TocPage.parse(url, Map<String, dynamic>.from(jsonDecode(raw) as Map));
      return page.entries.isEmpty ? null : page;
    } catch (_) { return null; }
  }

  static Future<void> write(TocPage page) async {
    final prefs = await SharedPreferences.getInstance();
    final keys = prefs.getStringList(_index) ?? <String>[];
    final key = _key(page.url);
    keys.remove(key);
    keys.add(key);
    await prefs.setString(key, jsonEncode(page.toJson()));
    while (keys.length > 30) { await prefs.remove(keys.removeAt(0)); }
    await prefs.setStringList(_index, keys);
  }
}

/// Extract actual anchors from common chapter-list markup. For unknown layouts
/// only explicitly chapter-like titles/URLs qualify; never infer new URLs.
const tocExtractionJs = r'''
(function() {
  const clean = s => (s || '').replace(/\s+/g, ' ').trim();
  const entries = [], pages = {};
  const seen = new Set();
  const roots = Array.from(document.querySelectorAll(
    '#list, #chapterlist, #chapter-list, #chapters, .chapter-list, .chapterlist, .chapters, .list-chapter, .listmain, #catalog, .catalog, .toc-list, #toc'));
  const chapterLabel = /(?:第\s*[\d一二三四五六七八九十百千万零〇兩两]+\s*[章节節回話话卷]|\bchapter\s*[\d]+|\bch\.?\s*\d+|\bepisode\s*\d+|\d+\s*[話话章回])/i;
  const chapterPath = /(?:chapter|chapters|episode|read)[/_-]?\d|\/\d+\.(?:html?|aspx?)$/i;
  for (const a of document.querySelectorAll('a[href]')) {
    let url;
    try { url = new URL(a.getAttribute('href'), location.href); } catch (_) { continue; }
    if (url.origin !== location.origin || !/^https?:$/.test(url.protocol)) continue;
    url.hash = '';
    const title = clean(a.innerText || a.textContent || a.title);
    if (!title || title.length > 240 || url.href === location.href) continue;
    const rel = (a.rel || '').toLowerCase();
    const pagination = a.closest('.pagination, .pager, .pages, .page-nav, .pagebar, #pages, #pagination');
    if (pagination || (rel === 'next' || rel === 'prev') && /page|list|catalog|toc/i.test(url.pathname + url.search)) {
      if (/^(?:\d+|next|previous|prev|下一页|下一頁|上一页|上一頁|[«»‹›])$/i.test(title) || rel === 'next' || rel === 'prev') {
        pages[rel === 'next' ? 'Next page' : rel === 'prev' ? 'Previous page' : title] = url.href;
      }
      continue;
    }
    if (/^(?:home|index|contents|toc|next|previous|prev|目录|目錄|下一章|上一章|返回|\d+)$/i.test(title)) continue;
    const inside = roots.some(r => r.contains(a));
    if (!chapterLabel.test(title) && !chapterPath.test(url.pathname) && !inside) continue;
    if (seen.has(url.href)) continue;
    seen.add(url.href);
    entries.push({url: url.href, original: title});
    if (entries.length >= 5000) break;
  }
  return JSON.stringify({entries, pages});
})()
''';

class TocLoader {
  bool _cancelled = false;
  HeadlessInAppWebView? _web;
  void cancel() {
    _cancelled = true;
  }

  Future<TocPage> load(String url) async {
    final created = Completer<InAppWebViewController>();
    final web = HeadlessInAppWebView(
      initialUrlRequest: URLRequest(url: WebUri(url)),
      initialSettings: InAppWebViewSettings(
        javaScriptEnabled: true, javaScriptCanOpenWindowsAutomatically: false,
        cacheEnabled: true, domStorageEnabled: true, thirdPartyCookiesEnabled: true,
        mediaPlaybackRequiresUserGesture: true, allowFileAccessFromFileURLs: false,
        allowUniversalAccessFromFileURLs: false, geolocationEnabled: false,
      ),
      onWebViewCreated: (controller) { if (!created.isCompleted) created.complete(controller); },
    );
    _web = web;
    try {
      await web.run().timeout(const Duration(seconds: 10));
      final controller = await created.future.timeout(const Duration(seconds: 10));
      String? previous;
      for (var i = 0; i < 60 && !_cancelled; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 400));
        if (_cancelled) break;
        final actual = (await controller.getUrl())?.toString();
        if (actual == null || TocPage.safeLink(url, actual) == null ||
            (await controller.getProgress() ?? 0) < 100) {
          continue;
        }
        final data = parseExtractResult(await controller.evaluateJavascript(source: tocExtractionJs));
        final page = TocPage.parse(url, data);
        final signature = jsonEncode(page.entries.map((e) => e.url).toList());
        if (page.entries.isNotEmpty && signature == previous) return page;
        previous = signature;
      }
      throw StateError('Could not extract contents');
    } finally {
      if (identical(_web, web)) _web = null;
      await web.dispose();
    }
  }
}
