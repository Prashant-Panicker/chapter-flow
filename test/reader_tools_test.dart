import 'package:chapterflow/models/chapter.dart';
import 'package:chapterflow/services/storage_service.dart';
import 'package:chapterflow/services/toc_service.dart';
import 'package:chapterflow/services/translation_service.dart';
import 'package:chapterflow/services/web_navigation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('legacy gist preference migrates and rapid mode persists', () async {
    SharedPreferences.setMockInitialValues({'translation_gist_mode': true});
    final storage = StorageService.instance;
    expect(await storage.getTranslationMode(), TranslationMode.gist);
    await storage.setTranslationMode(TranslationMode.rapid);
    expect(await storage.getTranslationMode(), TranslationMode.rapid);
    expect(await storage.getGistMode(), isFalse);
    await storage.setGistMode(false);
    expect(await storage.getTranslationMode(), TranslationMode.full);
  });

  test('TOC keeps original same-origin links and rejects unsafe entries', () async {
    SharedPreferences.setMockInitialValues({});
    const url = 'https://novel.invalid/book/contents';
    final page = TocPage.parse(url, {
      'entries': [
        {'url': '/book/chapter/1', 'original': '第一章'},
        {'url': '/book/chapter/2', 'original': '第二章'},
        {'url': '/book/chapter/1', 'original': 'Duplicate'},
        {'url': 'javascript:alert(1)', 'original': 'Bad'},
        {'url': 'https://other.invalid/chapter/3', 'original': 'Other'},
        {'url': 'https://user@novel.invalid/chapter/4', 'original': 'Credentials'},
      ],
      'pages': {'2': '/book/contents?page=2', 'Bad': 'https://other.invalid/'},
    });
    expect(page.entries.map((e) => e.url), [
      'https://novel.invalid/book/chapter/1', 'https://novel.invalid/book/chapter/2',
    ]);
    expect(page.pages, {'2': 'https://novel.invalid/book/contents?page=2'});
    final translated = page.withEntries([
      page.entries.first.withTitle('Chapter 1: Beginning'), page.entries.last,
    ]);
    await TocCache.write(translated);
    final cached = await TocCache.read(url);
    expect(cached?.entries.first.title, 'Chapter 1: Beginning');
    expect(cached?.entries.first.url, page.entries.first.url);
    expect(cached?.entries.last.title, '第二章');
  });

  test('concurrent TOC writes share one bounded snapshot', () async {
    SharedPreferences.setMockInitialValues({});
    final pages = List.generate(32, (index) {
      final url = 'https://test.invalid/contents?page=$index';
      return TocPage(url, [TocEntry('https://test.invalid/chapter/$index', 'Title')], {});
    });
    await Future.wait(pages.map(TocCache.write));
    expect(await TocCache.read(pages[0].url), isNull);
    expect(await TocCache.read(pages[1].url), isNull);
    for (final page in pages.skip(2)) {
      expect((await TocCache.read(page.url))?.entries.single.url, page.entries.single.url);
    }
  });

  test('reader accepts only the requested chapter after navigation', () {
    const expected = 'https://novel.invalid/book/chapter/5?language=en';
    expect(isRequestedDocument(expected, 'https://novel.invalid/book/chapter/5/?language=en'), isTrue);
    expect(isRequestedDocument(expected, 'https://novel.invalid/sign-in'), isFalse);
    expect(isRequestedDocument(expected, 'https://novel.invalid/book/chapter/6?language=en'), isFalse);
    expect(webLink(expected, 'https://other.invalid/book/chapter/5'), isNull);
    expect(webDocument('file:///test.html'), isNull);
    expect(webDocument('https://reader@novel.invalid/book/chapter/5'), isNull);
    expect(canExtractPage({'responseStatus': 404}), isFalse);
    expect(canExtractPage({'accountPage': true}), isFalse);
  });

  test('batch title responses reject unknown, duplicate and invalid IDs', () {
    final titles = TranslationService.parseTocTitles(
      '[{"id":2,"title":"Chapter 2"},{"id":1,"title":"Chapter 1"},'
      '{"id":1,"title":"Conflicting"},{"id":99,"title":"Injected"},'
      '{"id":"3","title":"Wrong type"},{"id":4,"title":""}]',
      {1, 2, 3, 4},
    );
    expect(titles, {2: 'Chapter 2'});
  });

  test('Rapid Read and stale glossary checkpoints do not reuse old text', () {
    final chapter = Chapter(
      id: 'https://novel.invalid/1', url: 'https://novel.invalid/1',
      bookTitle: 'Book', chapterTitle: 'Chapter 1', rawText: 'source',
      translatedText: 'translated', savedAt: DateTime(2026),
      lastReadAt: DateTime(2026), sourceDomain: 'novel.invalid',
      translationMode: 'rapid', checkpointVersion: Chapter.currentCheckpointVersion,
    );
    expect(chapter.canReuseTranslation('source', 'rapid'), isTrue);
    expect(chapter.canReuseTranslation('source', 'gist'), isFalse);
    expect(chapter.copyWith(checkpointVersion: -1).canReuseTranslation('source', 'rapid'), isFalse);
  });
}
