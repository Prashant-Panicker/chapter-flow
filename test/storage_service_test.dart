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
    await recovery.put('rebuild', [replacement, [1, _locked]]);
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

const _locked = GlossaryEntry(
  source: 'name', english: 'Correct', type: 'character',
  style: GlossaryStyle.transliteration, locked: true,
);
const _old = GlossaryEntry(
  source: 'name', english: 'Wrong', type: 'character',
  style: GlossaryStyle.transliteration,
);
