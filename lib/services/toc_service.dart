import 'dart:async';
import 'dart:convert';

import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'js_result.dart';
import 'web_navigation.dart';

class TocEntry {
  const TocEntry(this.url, this.original, {this.english});
  final String url;
  final String original;
  final String? english;
  String get title => english ?? original;
  TocEntry withTitle(String value) => TocEntry(url, original, english: value);
  Map<String, dynamic> toJson() =>
      {'url': url, 'original': original, 'english': english};
}

class TocPage {
  const TocPage(this.url, this.entries, this.pages);
  final String url;
  final List<TocEntry> entries;
  final Map<String, String> pages;

  TocPage withEntries(List<TocEntry> value) => TocPage(url, value, pages);

  Map<String, dynamic> toJson() => {
        'url': url,
        'entries': entries.map((e) => e.toJson()).toList(),
        'pages': pages,
      };

  static String? safeLink(String base, Object? value) => webLink(base, value);

  static TocPage parse(String url, Map<String, dynamic> data) {
    final entries = <TocEntry>[];
    final seen = <String>{};
    final rawEntries = data['entries'];
    for (final item
        in (rawEntries is List ? rawEntries.take(5000) : const [])) {
      if (item is! Map) continue;
      final link = safeLink(url, item['url']);
      final original = item['original'];
      if (link == null ||
          isRequestedDocument(url, link) ||
          original is! String ||
          original.trim().isEmpty ||
          original.length > 240 ||
          !seen.add(link)) {
        continue;
      }
      final english = item['english'];
      entries.add(TocEntry(link, original.trim(),
          english: english is String &&
                  english.trim().isNotEmpty &&
                  english.length <= 240
              ? english
              : null));
    }
    final pages = <String, String>{};
    final rawPages = data['pages'];
    if (rawPages is Map) {
      final seenPages = <String>{};
      for (final e in rawPages.entries) {
        final label = e.key;
        final link = safeLink(url, e.value);
        if (label is String &&
            label.trim().isNotEmpty &&
            label.length <= 40 &&
            link != null &&
            !isRequestedDocument(url, link) &&
            seenPages.add(link)) {
          pages[label] = link;
          if (pages.length >= 200) break;
        }
      }
    }
    return TocPage(url, entries, pages);
  }
}

/// Bounded page cache; original links are parsed again when restored.
class TocCache {
  static const _key = 'toc_cache_v2';
  static const _legacyIndex = 'toc_cache_pages_v1';
  static const _legacyPrefix = 'toc_v1_';
  static const _byteLimit = 2 * 1024 * 1024;
  static const _maxAge = Duration(days: 7);
  static Future<void> _writes = Future.value();

  static Map<String, dynamic> _decode(String? raw) {
    try {
      if (raw != null) return Map<String, dynamic>.from(jsonDecode(raw) as Map);
    } catch (_) {
      // Treat an invalid cache as empty.
    }
    return {};
  }

  static Future<TocPage?> read(String url, {bool allowExpired = false}) async {
    if (webDocument(url) == null) return null;
    final prefs = await SharedPreferences.getInstance();
    final current = prefs.getString(_key);
    final entry = _decode(current)[url];
    Map<String, dynamic> data;
    if (entry case {'savedAt': final int savedAt, 'page': final Map page}) {
      final age = DateTime.now()
          .difference(DateTime.fromMillisecondsSinceEpoch(savedAt));
      if (age > _maxAge && !allowExpired) return null;
      data = Map<String, dynamic>.from(page);
    } else if (current == null) {
      data = _decode(prefs
          .getString('$_legacyPrefix${base64Url.encode(utf8.encode(url))}'));
    } else {
      return null;
    }
    final page = TocPage.parse(url, data);
    return page.entries.isEmpty ? null : page;
  }

  static Future<void> write(TocPage page) {
    final write = _writes.then((_) async {
      final prefs = await SharedPreferences.getInstance();
      final saved = prefs.getString(_key);
      final pages = _decode(saved);
      final now = DateTime.now().millisecondsSinceEpoch;
      if (saved == null) {
        for (final key in prefs.getStringList(_legacyIndex) ?? <String>[]) {
          final legacy = _decode(prefs.getString(key));
          final url = legacy['url'];
          if (url is String && webDocument(url) != null) {
            pages[url] = {'savedAt': now, 'page': legacy};
          }
        }
      }
      pages.remove(page.url);
      pages[page.url] = {'savedAt': now, 'page': page.toJson()};
      pages.removeWhere((_, value) =>
          value is! Map ||
          value['savedAt'] is! int ||
          now - (value['savedAt'] as int) > _maxAge.inMilliseconds);
      while (pages.length > 30) {
        pages.remove(pages.keys.first);
      }
      var raw = jsonEncode(pages);
      while (utf8.encode(raw).length > _byteLimit && pages.isNotEmpty) {
        pages.remove(pages.keys.first);
        raw = jsonEncode(pages);
      }
      if (!await prefs.setString(_key, raw)) {
        throw StateError('Could not cache contents');
      }
      if (saved == null) {
        for (final key in prefs.getKeys()) {
          if (key == _legacyIndex || key.startsWith(_legacyPrefix)) {
            await prefs.remove(key);
          }
        }
      }
    });
    _writes = write.then<void>((_) {}, onError: (Object _, StackTrace __) {});
    return write;
  }
}

/// Extract actual anchors from common chapter-list markup. For unknown layouts
/// only explicitly chapter-like titles/URLs qualify; never infer new URLs.
const tocExtractionJs = r'''
(function() {
  const clean = s => (s || '').replace(/\s+/g, ' ').trim();
  const entries = [], pages = Object.create(null);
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
    if (entries.length >= 5000) continue;
    if (/^(?:home|index|contents|toc|next|previous|prev|目录|目錄|下一章|上一章|返回|\d+)$/i.test(title)) continue;
    const inside = roots.some(r => r.contains(a));
    if (!chapterLabel.test(title) && !chapterPath.test(url.pathname) && !inside) continue;
    if (seen.has(url.href)) continue;
    seen.add(url.href);
    entries.push({url: url.href, original: title});
  }
  return JSON.stringify({url: location.href, entries, pages});
})()
''';

class TocLoader {
  final _cancelled = Completer<void>();

  void cancel() {
    if (!_cancelled.isCompleted) _cancelled.complete();
  }

  Future<TocPage> load(String url) async {
    if (webDocument(url) == null) {
      throw ArgumentError('Invalid contents address');
    }
    if (_cancelled.isCompleted) throw StateError('Contents load cancelled');
    final created = Completer<InAppWebViewController>();
    var failed = false;
    final web = HeadlessInAppWebView(
      initialUrlRequest: URLRequest(url: WebUri(url)),
      initialSettings: InAppWebViewSettings(
        javaScriptEnabled: true,
        javaScriptCanOpenWindowsAutomatically: false,
        cacheEnabled: true,
        domStorageEnabled: true,
        thirdPartyCookiesEnabled: false,
        mixedContentMode: MixedContentMode.MIXED_CONTENT_NEVER_ALLOW,
        useShouldOverrideUrlLoading: true,
        mediaPlaybackRequiresUserGesture: true,
        allowFileAccess: false,
        javaScriptBridgeEnabled: false,
        allowFileAccessFromFileURLs: false,
        allowUniversalAccessFromFileURLs: false,
        geolocationEnabled: false,
      ),
      shouldOverrideUrlLoading: (_, navigation) async {
        if (navigation.isForMainFrame == true &&
            !isRequestedDocument(url, navigation.request.url?.toString())) {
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
      return await Future.any([
        () async {
          await web.run().timeout(const Duration(seconds: 10));
          final controller =
              await created.future.timeout(const Duration(seconds: 10));
          String? previous;
          while (!_cancelled.isCompleted && !failed) {
            await Future<void>.delayed(const Duration(milliseconds: 400));
            if (_cancelled.isCompleted || failed) break;
            final actual = (await controller.getUrl())?.toString();
            if (!isRequestedDocument(url, actual) ||
                (await controller.getProgress() ?? 0) < 100) {
              continue;
            }
            final data = parseExtractResult(
              await controller.evaluateJavascript(source: tocExtractionJs),
            );
            if (_cancelled.isCompleted ||
                failed ||
                !isRequestedDocument(
                    url, (await controller.getUrl())?.toString()) ||
                !isRequestedDocument(url, data['url'])) {
              break;
            }
            final page = TocPage.parse(url, data);
            final signature = page.entries.map((entry) => entry.url).join('\n');
            if (page.entries.isNotEmpty && signature == previous) return page;
            previous = signature;
          }
          throw StateError('Could not extract contents');
        }()
            .timeout(const Duration(seconds: 35)),
        _cancelled.future
            .then<TocPage>((_) => throw StateError('Contents load cancelled')),
      ]);
    } finally {
      cancel();
      await web.dispose().timeout(const Duration(seconds: 5), onTimeout: () {});
    }
  }
}
