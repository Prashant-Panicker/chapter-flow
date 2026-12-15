import 'dart:io';

import 'package:chapterflow/models/chapter.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';

void main() {
  test('cached translations must match source text and requested mode', () {
    final chapter = _chapter();
    expect(chapter.canReuseTranslation('source', 'full'), isTrue);
    expect(chapter.canReuseTranslation('revised source', 'full'), isFalse);
    expect(chapter.canReuseTranslation('source', 'gist'), isFalse);
  });

  test('resumes only versioned checkpoints with exact translated part counts',
      () {
    final checkpoint = _chapter().copyWith(
      completedSourceChunks: 1,
      checkpointParts: ['first part'],
      checkpointVersion: Chapter.currentCheckpointVersion,
    );
    expect(checkpoint.canReuseTranslation('source', 'full'), isTrue);
    expect(
        checkpoint
            .copyWith(checkpointVersion: 0)
            .canReuseTranslation('source', 'full'),
        isFalse);
    expect(
        checkpoint
            .copyWith(completedSourceChunks: 2)
            .canReuseTranslation('source', 'full'),
        isFalse);
  });

  test('missing titles do not share glossary keys across unrelated URLs', () {
    final a = _chapter();
    final b = Chapter(
      id: 'https://test.invalid/b',
      url: 'https://test.invalid/b',
      bookTitle: 'test.invalid',
      chapterTitle: 'b',
      rawText: 'source',
      translatedText: 'English',
      savedAt: a.savedAt,
      lastReadAt: a.lastReadAt,
      sourceDomain: 'test.invalid',
    );
    expect(a.seriesKey, isNot(b.seriesKey));
  });

  test('canonical contents separate books with identical display titles', () {
    final first = Chapter.seriesKeyFor(
      'https://test.invalid/books/first/chapter/3',
      tocUrl: 'https://test.invalid/books/first/contents',
    );
    final other = Chapter.seriesKeyFor(
      'https://test.invalid/books/second/chapter/3',
      tocUrl: 'https://test.invalid/books/second/contents',
    );
    expect(first, isNot(other));
    expect(first, Chapter.seriesKeyFor(
      'https://test.invalid/books/first/chapter/4',
      tocUrl: 'https://test.invalid/books/first/contents/',
    ));
    expect(Chapter.seriesKeyFor('https://test.invalid/books/first/chapter/3'),
      Chapter.seriesKeyFor('https://test.invalid/books/first/chapter/4'));
  });

  test('a scoped work keeps its identity across descriptive chapter URLs', () {
    const origin = 'https://test.invalid';
    final first = Chapter.seriesKeyFor('$origin/novels/east/the-arrival');
    final second = Chapter.seriesKeyFor('$origin/novels/east/open-water',
        tocUrl: '$origin/novels/east/contents/');
    final flat = Chapter.seriesKeyFor('$origin/read/892',
        tocUrl: '$origin/novels/east/toc');
    expect(first, second);
    expect(first, flat);
    expect(first, isNot(Chapter.seriesKeyFor('$origin/novels/west/the-arrival')));
    expect(Chapter.seriesKeyFor('$origin/east/chapter-002-late-ferry'),
        Chapter.seriesKeyFor('$origin/east/chapter-003-storm'));
  });

  test('matching scoped Contents reconcile alternate chapter routes', () {
    const origin = 'https://novel.invalid';
    const toc = '$origin/books/river/contents';
    final first = Chapter.seriesKeyFor('$origin/books/river/first-light', tocUrl: toc);
    final alternate = '$origin/read/river/chapter-after-midnight';
    expect(Chapter.seriesKeyFor(alternate, tocUrl: toc), first);
    expect(Chapter.seriesKeyFor(alternate, tocUrl: '/books/river/contents'), first);
    expect(Chapter.seriesKeyFor('$origin/books/river/another-morning'), first);
    expect(Chapter.seriesKeyFor('$origin/read/ocean/chapter-at-sea', tocUrl: toc),
        isNot(first));
    expect(Chapter.seriesKeyFor('$origin/en/read/river/chapter-at-dawn', tocUrl: toc),
        isNot(first));
    expect(Chapter.seriesKeyFor(alternate, tocUrl: '$origin/contents'), isNot(first));
    expect(Chapter.seriesKeyFor(alternate, tocUrl: '$origin/books/river/login'),
        isNot(first));
  });

  test('generic chapter and contents routes do not establish a shared work', () {
    const origin = 'https://test.invalid';
    final first = Chapter.seriesKeyFor('$origin/fiction/chapter/7',
        tocUrl: '$origin/contents');
    final second = Chapter.seriesKeyFor('$origin/fiction/chapter/8',
        tocUrl: '$origin/contents');
    expect(first, isNot(second));
    expect(Chapter.seriesKeyFor('$origin/read/31'),
        isNot(Chapter.seriesKeyFor('$origin/read/32')));
  });

  test('new cache metadata survives a Hive disk round trip', () async {
    final directory =
        await Directory.systemTemp.createTemp('chapterflow-test-');
    Hive.init(directory.path);
    Hive.registerAdapter(ChapterAdapter());
    try {
      var box = await Hive.openBox<Chapter>('chapters');
      await box.put(
        'chapter',
        _chapter().copyWith(
          translationMode: 'gist',
          checkpointVersion: Chapter.currentCheckpointVersion,
          completedSourceChunks: 1,
          checkpointParts: ['part'],
        ),
      );
      await box.close();
      box = await Hive.openBox<Chapter>('chapters');
      final restored = box.get('chapter')!;
      expect(restored.translationMode, 'gist');
      expect(restored.checkpointParts, ['part']);
      expect(restored.canReuseTranslation('source', 'gist'), isTrue);
    } finally {
      await Hive.close();
      await directory.delete(recursive: true);
    }
  });

  test('legacy saved chapters remain readable without new metadata', () async {
    final directory =
        await Directory.systemTemp.createTemp('chapterflow-legacy-');
    Hive.init(directory.path);
    Hive.registerAdapter<Chapter>(_LegacyChapterAdapter(), override: true);
    try {
      var box = await Hive.openBox<Chapter>('legacy');
      await box.put('chapter', _chapter());
      await box.close();
      Hive.registerAdapter<Chapter>(ChapterAdapter(), override: true);
      box = await Hive.openBox<Chapter>('legacy');
      final restored = box.get('chapter')!;
      expect(restored.isFullyTranslated, isTrue);
      expect(restored.canReuseTranslation('source', 'full'), isFalse);
      expect(restored.translationMode, 'legacy');
      expect(restored.checkpointVersion, 0);
    } finally {
      await Hive.close();
      await directory.delete(recursive: true);
    }
  });
}

class _LegacyChapterAdapter extends ChapterAdapter {
  @override
  void write(BinaryWriter writer, Chapter chapter) {
    final fields = <dynamic>[
      chapter.id,
      chapter.url,
      chapter.bookTitle,
      chapter.chapterTitle,
      chapter.rawText,
      chapter.translatedText,
      chapter.scrollPosition,
      chapter.savedAt,
      chapter.lastReadAt,
      chapter.sourceDomain,
      chapter.prevUrl,
      chapter.nextUrl,
      chapter.tocUrl,
      chapter.bookTitleEnglish,
      chapter.chapterNumber,
      chapter.chapterTitleEnglish,
      chapter.completedSourceChunks,
      chapter.checkpointParts,
    ];
    writer.writeByte(fields.length);
    for (var i = 0; i < fields.length; i++) {
      writer
        ..writeByte(i)
        ..write(fields[i]);
    }
  }
}

Chapter _chapter() => Chapter(
      id: 'https://test.invalid/a',
      url: 'https://test.invalid/a',
      bookTitle: 'test.invalid',
      chapterTitle: 'a',
      rawText: 'source',
      translatedText: 'English',
      savedAt: DateTime(2026),
      lastReadAt: DateTime(2026),
      sourceDomain: 'test.invalid',
    );
