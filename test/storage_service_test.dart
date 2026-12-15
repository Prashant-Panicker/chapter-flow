import 'dart:io';

import 'package:chapterflow/models/chapter.dart';
import 'package:chapterflow/models/glossary_entry.dart';
import 'package:chapterflow/services/storage_service.dart';
import 'package:chapterflow/services/translation_exceptions.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';

void main() {
  late Directory directory;
  late StorageService storage;

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('chapterflow-storage-');
    storage = StorageService.forTest();
    await storage.init(path: directory.path);
  });

  tearDown(() async {
    await Hive.close();
    await directory.delete(recursive: true);
  });

  test('cancelled replacement leaves published content and resumable draft', () async {
    final full = _chapter('Full English');
    final initial = storage.beginTranslation(full.id, full.seriesKey);
    await storage.publishTranslation(initial, full, cancelled: () => false);
    storage.endTranslation(initial);
    final draft = full.copyWith(
      translationMode: 'rapid',
      translatedText: 'Partial Rapid',
      completedSourceChunks: 1,
      checkpointParts: ['Partial Rapid'],
    );
    final replacement = storage.beginTranslation(full.id, full.seriesKey);
    await storage.saveCheckpoint(replacement, draft, cancelled: () => false);
    await expectLater(
      storage.publishTranslation(replacement,
        draft.copyWith(translatedText: 'Revised English', completedSourceChunks: 0),
        cancelled: () => true,
      ),
      throwsA(isA<TranslationCancelledException>()),
    );
    await Hive.close();
    storage = StorageService.forTest();
    await storage.init(path: directory.path);
    expect(storage.getChapter(full.id)?.translatedText, 'Full English');
    final resumed = storage.getTranslation(full.id, full.rawText, 'rapid');
    expect(resumed?.checkpointParts, ['Partial Rapid']);
    final resumedWrite = storage.beginTranslation(full.id, full.seriesKey);
    await storage.publishTranslation(resumedWrite,
      draft.copyWith(translatedText: 'Revised English', completedSourceChunks: 0),
      cancelled: () => false,
    );
    expect(storage.getChapter(full.id)?.translatedText, 'Revised English');
    expect(storage.getTranslation(full.id, full.rawText, 'full'), isNull);
  });

  test('a locked correction rejects late writes and unread stale chapters', () async {
    final unread = _chapter('Uncorrected English', unread: true);
    final initial = storage.beginTranslation(unread.id, unread.seriesKey);
    final saved = (await storage.publishTranslation(initial, unread,
      cancelled: () => false))!;
    final outstanding = storage.beginTranslation(unread.id, unread.seriesKey);
    await storage.editGlossary(unread.seriesKey, _locked);
    expect(storage.getChapter(unread.id), isNull);
    expect(storage.isCurrentChapter(saved), isFalse);
    await storage.touchLastRead(unread.id);
    expect(storage.getChapter(unread.id), isNull);
    await expectLater(
      storage.mergeGlossary(outstanding, [_old], cancelled: () => false),
      throwsA(isA<TranslationCancelledException>()),
    );
    expect(storage.glossaryFor(unread.seriesKey).single.english, _locked.english);
  });

  test('startup rolls forward a persisted rebuild journal', () async {
    final original = _chapter('Original English');
    final initial = storage.beginTranslation(original.id, original.seriesKey);
    await storage.publishTranslation(initial, original, cancelled: () => false);
    final replacement = original.copyWith(
      translatedText: 'Corrected English', glossaryRevision: 1,
    );
    final recovery = Hive.box<List<dynamic>>('translation_recovery');
    await recovery.put('rebuild', [replacement, [1, _locked], replacement.seriesKey]);
    await recovery.flush();
    // Simulate a process stopping before either materialized copy was saved.
    await Hive.close();
    storage = StorageService.forTest();
    await storage.init(path: directory.path);
    expect(storage.getChapter(original.id)?.translatedText, 'Corrected English');
    expect(storage.glossaryRevision(original.seriesKey), 1);
    expect(storage.glossaryFor(original.seriesKey).single.english, _locked.english);
    expect(Hive.box<List<dynamic>>('translation_recovery').containsKey('rebuild'), isFalse);
  });

  test('glossary rebuild retains existing interface exclusions', () async {
    const label = GlossaryEntry(
      source: 'name',
      english: 'Website control',
      type: 'Interface label',
      style: GlossaryStyle.english,
    );
    final chapter = _chapter('Story');
    await storage.editGlossary(chapter.seriesKey, label);
    final write = storage.beginTranslation(chapter.id, chapter.seriesKey);
    final rebuild = storage.prepareRebuild(write, chapter.rawText, const []);
    await storage.publishTranslation(
      write,
      chapter,
      cancelled: () => false,
      rebuild: rebuild,
    );
    expect(storage.glossaryFor(chapter.seriesKey).single.type, label.type);
  });

  test('scoped descriptive chapters reconcile compatible Hive records', () async {
    final first = _scopedChapter(
      'books/river/the-ferry',
      'The ferry',
    );
    final second = _scopedChapter(
      'books/river/after-midnight',
      'After midnight',
      toc: 'books/river/contents',
    );
    final flat = _scopedChapter(
      'chapter/514',
      'A long way home',
      toc: 'books/river/toc',
    );
    final unrelated = _scopedChapter(
      'books/ocean/a-storm',
      'A storm',
      toc: 'contents',
    );
    final ambiguousFirst = _scopedChapter(
      'fiction/chapter/111', 'Unknown 111', toc: 'contents',
    );
    final ambiguousSecond = _scopedChapter(
      'fiction/chapter/222', 'Unknown 222', toc: 'contents',
    );

    final chapters = Hive.box<Chapter>('chapters');
    for (final chapter in [first, second, flat, unrelated, ambiguousFirst, ambiguousSecond]) {
      await chapters.put(chapter.id, chapter);
    }
    final glossaries = Hive.box<List<dynamic>>('glossaries');
    const savedSecond = GlossaryEntry(
      source: 'island', english: 'The Island', type: 'location',
      style: GlossaryStyle.english, locked: true,
    );
    const conflictingLock = GlossaryEntry(
      source: 'name', english: 'Another Name', type: 'character',
      style: GlossaryStyle.transliteration, locked: true,
    );
    const unique = GlossaryEntry(
      source: 'ferry', english: 'Ferry', type: 'location',
      style: GlossaryStyle.english, locked: true,
    );
    await glossaries.put(first.previousSeriesKey, [2, _locked, unique]);
    await glossaries.put(second.previousSeriesKey, [3, savedSecond, conflictingLock]);
    expect(ambiguousFirst.previousSeriesKey, ambiguousSecond.previousSeriesKey);
    expect(ambiguousFirst.previousSeriesKey, unrelated.previousSeriesKey);
    await glossaries.put(ambiguousFirst.previousSeriesKey, [4, _old]);
    await Hive.box<List<dynamic>>('translation_recovery').put('series_keys_v2', [true]);
    await Hive.box<List<dynamic>>('translation_recovery').delete('series_keys_v4');
    await Hive.close();
    storage = StorageService.forTest();
    await storage.init(path: directory.path);

    expect(first.seriesKey, second.seriesKey);
    expect(first.seriesKey, flat.seriesKey);
    expect(storage.libraryEntries().map((chapter) => chapter.seriesKey).toSet(),
        {first.seriesKey, unrelated.seriesKey, ambiguousFirst.seriesKey, ambiguousSecond.seriesKey});
    expect(storage.getChapter(first.id)?.translatedText, first.translatedText);
    expect(storage.getChapter(flat.id)?.translatedText, flat.translatedText);
    expect(storage.getChapter(first.id)?.scrollPosition, .42);
    final merged = storage.glossaryFor(first.seriesKey);
    expect(merged.map((term) => term.english), unorderedEquals([unique.english, savedSecond.english]));
    expect(merged.every((term) => term.locked), isTrue);
    expect(storage.glossaryRevision(first.seriesKey), greaterThan(3));
    expect(storage.glossaryFor(first.previousSeriesKey).first.english, _locked.english);
    expect(storage.glossaryFor(second.previousSeriesKey).last.english, conflictingLock.english);
    expect(storage.glossaryFor(unrelated.seriesKey), isEmpty);
    expect(storage.glossaryFor(ambiguousFirst.seriesKey), isEmpty);
    expect(storage.contentsFor(flat.url, flat.rawText, null), flat.tocUrl);
    expect(storage.contentsFor(flat.url, 'changed source', null), isNull);

    await storage.editGlossary(unrelated.seriesKey, savedSecond);
    await storage.deleteSeries(first.seriesKey);
    expect(storage.getChapter(first.id), isNull);
    expect(storage.getChapter(second.id), isNull);
    expect(storage.getChapter(flat.id), isNull);
    expect(storage.getChapter(unrelated.id)?.translatedText, unrelated.translatedText);
    expect(storage.getChapter(ambiguousFirst.id)?.translatedText, ambiguousFirst.translatedText);
    expect(storage.getChapter(ambiguousSecond.id)?.translatedText, ambiguousSecond.translatedText);
    expect(storage.glossaryFor(unrelated.seriesKey).single.english, savedSecond.english);
  });

  test('startup replays an old rebuild before rekeying its glossary', () async {
    final chapter = _scopedChapter(
      'books/river/after-midnight',
      'Already translated',
      toc: 'books/river/contents',
    ).copyWith(glossaryRevision: 3);
    expect(chapter.previousSeriesKey, isNot(chapter.seriesKey));
    final recovery = Hive.box<List<dynamic>>('translation_recovery');
    await recovery.put('series_keys_v2', [true]);
    await recovery.put('rebuild', [chapter, [3, _locked]]);
    await Hive.box<List<dynamic>>('translation_recovery').delete('series_keys_v4');
    await Hive.close();
    storage = StorageService.forTest();
    await storage.init(path: directory.path);
    expect(storage.getChapter(chapter.id)?.translatedText, chapter.translatedText);
    expect(storage.glossaryRevision(chapter.seriesKey), 3);
    expect(storage.glossaryFor(chapter.seriesKey).single.locked, isTrue);
  });

  test('saved alternate routes inherit a unique Contents link and delete together', () async {
    const contents = 'books/river/contents';
    final first = _scopedChapter('books/river/first-light', 'First', toc: contents);
    final alternate = _scopedChapter(
      'read/river/chapter-after-midnight', 'Alternate', toc: contents,
    );
    final missing = _scopedChapter('read/river/chapter-the-ferry', 'Missing link');
    final other = _scopedChapter('books/ocean/start', 'Another novel');
    final chapters = Hive.box<Chapter>('chapters');
    for (final chapter in [first, alternate, missing, other]) {
      await chapters.put(chapter.id, chapter);
    }
    await Hive.box<List<dynamic>>('glossaries').put(alternate.seriesKeyV3, [2, _locked]);
    final recovery = Hive.box<List<dynamic>>('translation_recovery');
    await recovery.put('series_keys_v3', [true]);
    await recovery.delete('series_keys_v4');
    await Hive.close();
    storage = StorageService.forTest();
    await storage.init(path: directory.path);

    expect(storage.libraryEntries().map((chapter) => chapter.seriesKey),
        unorderedEquals([first.seriesKey, other.seriesKey]));
    expect(storage.getChapter(missing.id)?.seriesKey, first.seriesKey);
    expect(storage.getChapter(missing.id)?.translatedText, missing.translatedText);
    expect(storage.getChapter(missing.id)?.scrollPosition, missing.scrollPosition);
    expect(storage.glossaryFor(first.seriesKey).single.english, _locked.english);
    final extra = _scopedChapter('read/river/chapter-two-days-later', 'New chapter');
    expect(storage.contentsFor(extra.id, extra.rawText, null), first.tocUrl);
    await storage.deleteSeries(first.seriesKey);
    expect(storage.getChapter(first.id), isNull);
    expect(storage.getChapter(alternate.id), isNull);
    expect(storage.getChapter(missing.id), isNull);
    expect(storage.getChapter(other.id)?.translatedText, other.translatedText);
    expect(storage.contentsFor(extra.id, extra.rawText, null), isNull);
    expect(storage.glossaryFor(alternate.seriesKeyV3).single.english, _locked.english);
  });

  test('conflicting saved Contents do not guess an alias for a chapter', () async {
    final a = _scopedChapter(
      'read/river/chapter-dawn', 'A', toc: 'books/river/contents',
    );
    final b = _scopedChapter(
      'read/river/chapter-dusk', 'B', toc: 'novels/river/contents',
    );
    final missing = _scopedChapter('read/river/chapter-noon', 'Uncertain');
    for (final chapter in [a, b, missing]) {
      final write = storage.beginTranslation(chapter.id, chapter.seriesKey);
      await storage.publishTranslation(write, chapter, cancelled: () => false);
      storage.endTranslation(write);
    }
    await Hive.close();
    storage = StorageService.forTest();
    await storage.init(path: directory.path);
    expect(storage.contentsFor(missing.id, missing.rawText, null), isNull);
    expect(storage.libraryEntries().map((chapter) => chapter.seriesKey),
        unorderedEquals([a.seriesKey, b.seriesKey, missing.seriesKey]));
    await storage.deleteSeries(a.seriesKey);
    expect(storage.getChapter(b.id)?.translatedText, b.translatedText);
    await Hive.close();
    storage = StorageService.forTest();
    await storage.init(path: directory.path);
    expect(storage.contentsFor(missing.id, missing.rawText, null), isNull);
    await storage.deleteSeries(b.seriesKey);
    expect(storage.getChapter(missing.id)?.translatedText, missing.translatedText);
  });

  for (final fromV3 in [false, true]) {
    final version = fromV3 ? 'v3' : 'v2';
    test('equal revisions from $version cannot reuse other glossary output', () async {
      const contents = 'books/river/contents';
      final alreadyRead = _scopedChapter(
        'books/river/chapter-1', 'Read with progress',
      ).copyWith(glossaryRevision: 3);
      final prefetched = _scopedChapter(
        'books/river/chapter-2', 'From the other glossary', toc: contents,
      ).copyWith(lastReadAt: DateTime.fromMillisecondsSinceEpoch(0), glossaryRevision: 3);
      final draft = _scopedChapter(
        'books/river/chapter-3', 'Stale first chunk', toc: contents,
      ).copyWith(
        glossaryRevision: 3,
        completedSourceChunks: 1,
        checkpointParts: ['Stale first chunk'],
        checkpointVersion: Chapter.currentCheckpointVersion,
      );
      final chapters = Hive.box<Chapter>('chapters');
      await chapters.put(alreadyRead.id, alreadyRead);
      await chapters.put(prefetched.id, prefetched);
      await Hive.box<Chapter>('chapter_drafts').put(draft.id, draft);
      final glossaries = Hive.box<List<dynamic>>('glossaries');
      final wrong = GlossaryEntry(
        source: _locked.source, english: 'Different rendering',
        type: _locked.type, style: _locked.style, locked: true,
      );
      await glossaries.put(alreadyRead.seriesKey, [3, _locked]);
      await glossaries.put(prefetched.previousSeriesKey, [3, wrong]);
      final recovery = Hive.box<List<dynamic>>('translation_recovery');
      await recovery.put('series_keys_v2', [true]);
      if (fromV3) await recovery.put('series_keys_v3', [true]);
      await recovery.delete('series_keys_v4');
      await Hive.close();
      storage = StorageService.forTest();
      await storage.init(path: directory.path);

      final revision = storage.glossaryRevision(alreadyRead.seriesKey);
      expect(revision, greaterThan(3));
      expect(storage.glossaryFor(alreadyRead.seriesKey).single.english, _locked.english);
      expect(storage.glossaryFor(prefetched.previousSeriesKey).single.english, wrong.english);
      expect(storage.getTranslation(prefetched.id, prefetched.rawText, prefetched.translationMode), isNull);
      expect(storage.getTranslation(draft.id, draft.rawText, draft.translationMode), isNull);
      expect(storage.getChapter(alreadyRead.id)?.translatedText, alreadyRead.translatedText);
      expect(storage.getChapter(alreadyRead.id)?.scrollPosition, alreadyRead.scrollPosition);
      expect(Hive.box<Chapter>('chapters').get(prefetched.id)?.translatedText, prefetched.translatedText);
      expect(Hive.box<Chapter>('chapter_drafts').get(draft.id)?.checkpointParts, draft.checkpointParts);

      await Hive.close();
      storage = StorageService.forTest();
      await storage.init(path: directory.path);
      expect(storage.glossaryRevision(alreadyRead.seriesKey), revision);
      expect(storage.getChapter(prefetched.id), isNull);

      final write = storage.beginTranslation(prefetched.id, prefetched.seriesKey);
      final fresh = prefetched.copyWith(translatedText: 'Using the current glossary');
      await storage.publishTranslation(write, fresh, cancelled: () => false);
      expect(storage.getChapter(prefetched.id)?.translatedText, fresh.translatedText);
    });
  }

  test('progress and library deletion cannot be overwritten by a late job', () async {
    final full = _chapter('Original');
    final first = storage.beginTranslation(full.id, full.seriesKey);
    await storage.publishTranslation(first, full, cancelled: () => false);
    final late = storage.beginTranslation(full.id, full.seriesKey);
    await storage.saveReadingProgress(full.id, .7);
    final revised = await storage.publishTranslation(late,
      full.copyWith(translatedText: 'Updated'), cancelled: () => false,
    );
    expect(revised?.scrollPosition, .7);
    final outstanding = storage.beginTranslation(full.id, full.seriesKey);
    await storage.deleteSeries(full.seriesKey);
    await expectLater(
      storage.publishTranslation(outstanding, full, cancelled: () => false),
      throwsA(isA<TranslationCancelledException>()),
    );
    expect(storage.getChapter(full.id), isNull);
  });
}

Chapter _chapter(String text, {bool unread = false}) => Chapter(
  id: 'https://novel.invalid/book/chapter/2',
  url: 'https://novel.invalid/book/chapter/2',
  bookTitle: 'Book',
  chapterTitle: 'Chapter 2',
  rawText: 'Source with a name',
  translatedText: text,
  savedAt: DateTime(2026),
  lastReadAt: unread ? DateTime.fromMillisecondsSinceEpoch(0) : DateTime(2026),
  sourceDomain: 'novel.invalid',
  checkpointVersion: Chapter.currentCheckpointVersion,
);

Chapter _scopedChapter(String path, String text, {String? toc}) {
  const host = 'https://novel.invalid/';
  final url = host + path;
  return Chapter(
    id: url,
    url: url,
    bookTitle: 'The same display title',
    chapterTitle: text,
    rawText: 'Source for $text',
    translatedText: text,
    scrollPosition: .42,
    savedAt: DateTime(2026),
    lastReadAt: DateTime(2026),
    sourceDomain: 'novel.invalid',
    tocUrl: toc == null ? null : host + toc,
  );
}

const _locked = GlossaryEntry(
  source: 'name', english: 'Correct', type: 'character',
  style: GlossaryStyle.transliteration, locked: true,
);
const _old = GlossaryEntry(
  source: 'name', english: 'Wrong', type: 'character',
  style: GlossaryStyle.transliteration,
);
