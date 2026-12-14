import 'package:chapterflow/models/chapter.dart';
import 'package:chapterflow/services/storage_service.dart';
import 'package:chapterflow/services/toc_service.dart';
import 'package:chapterflow/services/translation_service.dart';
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
