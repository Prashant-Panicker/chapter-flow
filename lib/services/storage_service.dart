import 'dart:async';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:hive_ce_flutter/hive_flutter.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/chapter.dart';
import '../models/glossary_entry.dart';
import 'interface_labels.dart';
import 'ai_provider.dart';
import 'translation_exceptions.dart';

class ChapterWrite {
  const ChapterWrite._(this.url, this.seriesKey, this.glossaryRevision);

  final String url;
  final String seriesKey;
  final int glossaryRevision;
}

class GlossaryRebuild {
  const GlossaryRebuild._(this._original, this.entries);

  final List<dynamic> _original;
  final List<GlossaryEntry> entries;
}

/// Central place for everything persisted on-device:
/// - Hive box "chapters" for offline raw+translated text (keyed by URL)
/// - Hive box "glossaries" for per-novel term bindings (keyed by series)
/// - SharedPreferences for last URL / continuous-translate toggle / AI provider
/// - flutter_secure_storage for the user's own API keys (per provider)
class StorageService {
  StorageService._();

  @visibleForTesting
  factory StorageService.forTest() => StorageService._();
  static final StorageService instance = StorageService._();

  static const _chaptersBoxName = 'chapters';
  static const _draftsBoxName = 'chapter_drafts';
  static const _recoveryBoxName = 'translation_recovery';
  static const _rebuildKey = 'rebuild';
  static const _glossaryBoxName = 'glossaries';
  static const _keyLastUrl = 'last_url';
  static const _keyContinuousEnabled = 'continuous_translate_enabled';
  static const _keyFontSize = 'reader_font_size';
  static const _keyGistMode = 'translation_gist_mode';
  static const _keyTranslationMode = 'translation_mode';
  static const _keyAiProvider = 'ai_provider';

  /// Matches the clamp in both readers' text-size buttons.
  static const double minFontSize = 14;
  static const double maxFontSize = 28;
  static const double defaultFontSize = 17;

  /// Bounds prompt-building work and storage for very long novels.
  static const _maxGlossaryEntries = 1500;

  /// A term may hold a second binding only when it is a genuine homonym.
  static const _maxSensesPerTerm = 2;

  final _secureStorage = const FlutterSecureStorage();
  late Box<Chapter> _chaptersBox;
  late Box<Chapter> _draftsBox;
  late Box<List<dynamic>> _recoveryBox;
  final _writers = <String, ChapterWrite>{};
  final _deletingSeries = <String>{};
  Future<void> _mutations = Future.value();
  late Box<List<dynamic>> _glossaryBox;
  bool _initialized = false;

  /// False while the reader is running without a usable library.
  bool get isInitialized => _initialized;

  Future<void> init({String? path}) async {
    if (_initialized) return;
    if (path == null) {
      await Hive.initFlutter();
    } else {
      Hive.init(path);
    }
    if (!Hive.isAdapterRegistered(0)) {
      Hive.registerAdapter(ChapterAdapter());
    }
    if (!Hive.isAdapterRegistered(1)) {
      Hive.registerAdapter(GlossaryEntryAdapter());
    }
    _chaptersBox = await Hive.openBox<Chapter>(_chaptersBoxName);
    _glossaryBox = await Hive.openBox<List<dynamic>>(_glossaryBoxName);
    _draftsBox = await Hive.openBox<Chapter>(_draftsBoxName);
    _recoveryBox = await Hive.openBox<List<dynamic>>(_recoveryBoxName);
    await _replayRebuild();
    await _migrateSeriesKeys();
    // Note: pruneAllSeries() is not called at startup to avoid silent data loss.
    // Call it explicitly if you want to enforce the retention policy.
    _initialized = true;
  }

  Future<void> _migrateSeriesKeys() async {
    const marker = 'series_keys_v3';
    if (_recoveryBox.containsKey(marker)) return;
    final migrateLegacyTitles = !_recoveryBox.containsKey('series_keys_v2');
    final destinations = <String, Set<String>>{};
    final previousKeys = <String, Set<String>>{};
    final highestRevision = <String, int>{};
    for (final box in [_chaptersBox, _draftsBox]) {
      for (final chapter in box.values) {
        final key = chapter.seriesKey;
        final previous = chapter.previousSeriesKey;
        destinations.putIfAbsent(previous, () => {}).add(key);
        previousKeys.putIfAbsent(key, () => {}).add(previous);
        highestRevision.update(key,
            (revision) => max(revision, chapter.glossaryRevision),
            ifAbsent: () => chapter.glossaryRevision);
        if (migrateLegacyTitles) {
          destinations.putIfAbsent(chapter.legacySeriesKey, () => {}).add(key);
        }
      }
    }

    // A key that used to encompass multiple works stays archived. The
    // migration never copies it into any of those works.
    final imports = <String, Map<String, List<dynamic>>>{};
    for (final entry in destinations.entries) {
      if (entry.value.length != 1) continue;
      final key = entry.value.single;
      if (key == entry.key) continue;
      final record = _glossaryBox.get(entry.key);
      if (record == null) continue;
      imports.putIfAbsent(key, () => {})[entry.key] = record;
    }

    for (final entry in imports.entries) {
      final key = entry.key;
      final current = _glossaryBox.get(key);
      final records = entry.value;
      if (current == null && records.length == 1 &&
          previousKeys[key]?.length == 1 &&
          previousKeys[key]?.single == records.keys.single) {
        // The glossary and its checkpoints kept the same revision history.
        await _glossaryBox.put(key, records.values.single);
        continue;
      }
      final terms = current?.whereType<GlossaryEntry>().toList() ?? [];
      final currentRevision = _recordRevision(current);
      if (currentRevision > 0 && terms.isEmpty) continue;
      final occupied = terms.map((term) => term.source).toSet();
      final candidates = <String, List<GlossaryEntry>>{};
      var revision = max(currentRevision, highestRevision[key] ?? 0);
      for (final record in records.values) {
        revision = max(revision, _recordRevision(record));
        for (final term in record.whereType<GlossaryEntry>()) {
          if (!occupied.contains(term.source)) {
            candidates.putIfAbsent(term.source, () => []).add(term);
          }
        }
      }
      final incoming = <GlossaryEntry>[];
      for (final matching in candidates.values) {
        final locked = matching.where((term) => term.locked).toList();
        final pins = locked
            .map((term) => (term.pinKey, term.style, term.type))
            .toSet();
        if (pins.length <= 1) {
          incoming.addAll(locked.isEmpty ? matching : [locked.first]);
        }
      }
      final before = terms.length;
      _mergeTerms(terms, incoming);
      if (current != null && before == terms.length) continue;
      // A merged glossary starts a new history. Old drafts remain on disk
      // but cannot be mistaken for resumable work under the merged glossary.
      await _glossaryBox.put(key, [revision + 1, ...terms]);
    }
    await _glossaryBox.flush();
    await _recoveryBox.put(marker, [true]);
  }

  static int _recordRevision(List<dynamic>? record) =>
      record != null && record.isNotEmpty && record.first is int
          ? record.first as int
          : 0;

  Future<T> _mutate<T>(Future<T> Function() action) {
    if (!_initialized) return action();
    final result = _mutations.then((_) async {
      await _replayRebuild();
      return action();
    });
    _mutations =
        result.then<void>((_) {}, onError: (Object _, StackTrace __) {});
    return result;
  }

  // A rebuild publishes one journal record before touching either box.
  // Readers see the journal until both copies are durable. Startup replays it.
  List<dynamic>? get _pendingRebuild => _recoveryBox.get(_rebuildKey);

  String _rebuildSeriesKey(List<dynamic> pending, Chapter chapter) =>
      pending.length >= 3 ? pending[2] as String : chapter.previousSeriesKey;

  Future<void> _replayRebuild() async {
    final pending = _pendingRebuild;
    if (pending == null) return;
    final chapter = pending[0] as Chapter;
    final glossary = pending[1] as List<dynamic>;
    await _glossaryBox.put(_rebuildSeriesKey(pending, chapter), glossary);
    await _chaptersBox.put(chapter.id, chapter);
    await _glossaryBox.flush();
    await _chaptersBox.flush();
    await _recoveryBox.delete(_rebuildKey);
  }

  List<dynamic> _glossaryRecord(String seriesKey) {
    if (!_initialized) return const [];
    final pending = _pendingRebuild;
    if (pending != null &&
        _rebuildSeriesKey(pending, pending[0] as Chapter) == seriesKey) {
      return pending[1] as List<dynamic>;
    }
    return _glossaryBox.get(seriesKey) ?? const [];
  }

  int glossaryRevision(String seriesKey) =>
      _recordRevision(_glossaryRecord(seriesKey));

  List<GlossaryEntry> glossaryFor(String seriesKey) =>
      _glossaryRecord(seriesKey).whereType<GlossaryEntry>().toList();

  ChapterWrite beginTranslation(String url, String seriesKey) {
    final write = ChapterWrite._(url, seriesKey, glossaryRevision(seriesKey));
    if (_initialized && !_deletingSeries.contains(seriesKey)) _writers[url] = write;
    return write;
  }

  void endTranslation(ChapterWrite write) {
    if (identical(_writers[write.url], write)) _writers.remove(write.url);
  }

  bool translationIsCurrent(ChapterWrite write) =>
      !_initialized ||
      (identical(_writers[write.url], write) &&
          glossaryRevision(write.seriesKey) == write.glossaryRevision);

  void _checkTranslation(ChapterWrite write, bool Function() cancelled) {
    if (cancelled() || !translationIsCurrent(write)) {
      throw TranslationCancelledException();
    }
  }

  /// Adds only non-conflicting terms and preserves the first established sense.
  bool _mergeTerms(List<GlossaryEntry> current, List<GlossaryEntry> incoming) {
    final senses = <String, List<GlossaryEntry>>{};
    for (final entry in current) {
      senses.putIfAbsent(entry.source, () => []).add(entry);
    }
    for (final entry in incoming) {
      final existing = senses.putIfAbsent(entry.source, () => []);
      if (existing.length >= _maxSensesPerTerm ||
          existing.any((item) =>
              item.locked ||
              item.style == entry.style ||
              item.pinKey == entry.pinKey)) {
        continue;
      }
      if (current.length >= _maxGlossaryEntries) return false;
      current.add(entry);
      existing.add(entry);
    }
    return true;
  }

  Future<bool> mergeGlossary(
    ChapterWrite write,
    List<GlossaryEntry> incoming, {
    required bool Function() cancelled,
  }) =>
      _mutate(() async {
        _checkTranslation(write, cancelled);
        if (!_initialized) return false;
        final current = glossaryFor(write.seriesKey);
        final before = current.length;
        final accepted = _mergeTerms(current, incoming);
        if (before != current.length) {
          await _glossaryBox
              .put(write.seriesKey, [write.glossaryRevision, ...current]);
        }
        return accepted;
      });

  Future<void> _updateGlossary(
    String seriesKey,
    List<GlossaryEntry> Function(List<GlossaryEntry>) update,
  ) =>
      _mutate(() async {
        if (!_initialized) throw StateError('Library storage unavailable');
        final entries = update(glossaryFor(seriesKey));
        await _glossaryBox
            .put(seriesKey, [glossaryRevision(seriesKey) + 1, ...entries]);
      });

  Future<void> editGlossary(
    String seriesKey,
    GlossaryEntry entry, {
    GlossaryEntry? previous,
  }) =>
      _updateGlossary(seriesKey, (entries) {
        final current = entries
            .where((item) =>
                item.source != entry.source && item.pinKey != previous?.pinKey)
            .toList();
        if (current.length >= _maxGlossaryEntries) {
          throw StateError('Glossary full');
        }
        return current..add(entry);
      });

  Future<void> removeGlossaryEntry(String seriesKey, GlossaryEntry entry) =>
      _updateGlossary(
          seriesKey,
          (entries) =>
              entries.where((item) => item.pinKey != entry.pinKey).toList());

  Future<void> resetGlossary(String seriesKey) =>
      _updateGlossary(seriesKey, (_) => []);

  /// Use the same candidate for translation and publication.
  GlossaryRebuild prepareRebuild(
    ChapterWrite write,
    String rawText,
    List<GlossaryEntry> fresh,
  ) {
    _checkTranslation(write, () => false);
    final terms = glossaryFor(write.seriesKey)
        .where((term) =>
            term.locked ||
            InterfaceLabels.isInterfaceLabel(term) ||
            !rawText.contains(term.source))
        .toList();
    _mergeTerms(terms, fresh);
    return GlossaryRebuild._(
        _glossaryRecord(write.seriesKey), List.unmodifiable(terms));
  }

  Chapter? _published(String url) {
    final pending = _pendingRebuild;
    if (pending != null && (pending[0] as Chapter).id == url) {
      return pending[0] as Chapter;
    }
    return _chaptersBox.get(url);
  }

  bool _isAvailable(Chapter chapter) {
    // An already-read complete chapter remains readable after glossary edits.
    if (chapter.isFullyTranslated && chapter.hasBeenRead) return true;
    return chapter.checkpointVersion >= 0 &&
        glossaryRevision(chapter.seriesKey) == chapter.glossaryRevision;
  }

  Chapter? getChapter(String url) {
    if (!_initialized) return null;
    final chapter = _published(url);
    if (chapter != null && chapter.isFullyTranslated && _isAvailable(chapter)) {
      return chapter;
    }
    final draft = _draftsBox.get(url) ?? chapter;
    return draft != null && _isAvailable(draft) ? draft : null;
  }

  /// Keep verified contents for an unchanged saved source when only the
  /// current site template omits its contents link.
  String? contentsFor(String url, String source, String? extracted) {
    if (extracted != null || !_initialized) return extracted;
    for (final chapter in [_published(url), _draftsBox.get(url)]) {
      if (chapter?.rawText == source && chapter?.tocUrl != null) {
        return chapter!.tocUrl;
      }
    }
    return null;
  }

  Chapter? getTranslation(String url, String source, String mode) {
    if (!_initialized) return null;
    final published = _published(url);
    if (published != null &&
        published.isFullyTranslated &&
        _isAvailable(published) &&
        published.canReuseTranslation(source, mode)) {
      return published;
    }
    final draft = _draftsBox.get(url) ?? published;
    if (draft != null &&
        _isAvailable(draft) &&
        draft.canReuseTranslation(source, mode)) {
      return draft;
    }
    return null;
  }

  bool isCurrentChapter(Chapter chapter) {
    if (!_initialized) return true;
    final current =
        getTranslation(chapter.id, chapter.rawText, chapter.translationMode);
    return current != null &&
        current.isFullyTranslated &&
        current.glossaryRevision == chapter.glossaryRevision &&
        current.translatedText == chapter.translatedText;
  }

  Future<bool> saveCheckpoint(
    ChapterWrite write,
    Chapter chapter, {
    required bool Function() cancelled,
  }) =>
      _mutate(() async {
        _checkTranslation(write, cancelled);
        if (!_initialized) return false;
        if (chapter.id != write.url ||
            chapter.seriesKey != write.seriesKey ||
            chapter.completedSourceChunks <= 0 ||
            !chapter.canReuseTranslation(
                chapter.rawText, chapter.translationMode)) {
          throw ArgumentError('Invalid chapter checkpoint');
        }
        final previous = getChapter(chapter.id);
        await _draftsBox.put(
            chapter.id,
            chapter.copyWith(
              glossaryRevision: write.glossaryRevision,
              lastReadAt: !chapter.hasBeenRead ? previous?.lastReadAt : null,
              scrollPosition: previous?.scrollPosition,
            ));
        return true;
      });

  /// The check inside the storage queue is the commit boundary. Once a write
  /// starts, closing the reader does not undo that commit.
  Future<Chapter?> publishTranslation(
    ChapterWrite write,
    Chapter chapter, {
    required bool Function() cancelled,
    GlossaryRebuild? rebuild,
    bool preserveProgress = true,
  }) =>
      _mutate(() async {
        _checkTranslation(write, cancelled);
        if (!_initialized) return null;
        if (chapter.id != write.url ||
            chapter.seriesKey != write.seriesKey ||
            !chapter.isFullyTranslated) {
          throw ArgumentError('Only a complete chapter can be published');
        }
        if (rebuild != null &&
            !identical(rebuild._original, _glossaryRecord(write.seriesKey))) {
          throw StateError(
              'The glossary changed. Retry with the latest terms.');
        }
        final previous = getChapter(chapter.id);
        final revision = write.glossaryRevision + (rebuild == null ? 0 : 1);
        final saved = chapter.copyWith(
          glossaryRevision: revision,
          scrollPosition: preserveProgress ? previous?.scrollPosition : null,
          lastReadAt: !chapter.hasBeenRead ? previous?.lastReadAt : null,
          bookTitleEnglish: previous?.bookTitle == chapter.bookTitle
              ? previous?.bookTitleEnglish
              : null,
          chapterTitleEnglish: previous?.chapterTitle == chapter.chapterTitle
              ? previous?.chapterTitleEnglish
              : null,
        );
        if (rebuild == null) {
          await _chaptersBox.put(chapter.id, saved);
        } else {
          await _recoveryBox.put(_rebuildKey, [
            saved,
            [revision, ...rebuild.entries],
            saved.seriesKey,
          ]);
          await _recoveryBox.flush();
          try {
            await _replayRebuild();
          } catch (_) {
            // The persisted journal remains authoritative until replay succeeds.
            debugPrint(
                'ChapterFlow could not finalize a glossary rebuild. It will retry.');
          }
        }
        try {
          await _draftsBox.delete(chapter.id);
        } catch (_) {
          // A published chapter takes precedence over an older matching draft.
          debugPrint('ChapterFlow could not remove a published chapter draft.');
        }
        return saved;
      });

  Set<String> get _chapterIds => {
        ..._chaptersBox.keys.cast<String>(),
        ..._draftsBox.keys.cast<String>(),
        if (_pendingRebuild case [final Chapter chapter, ...]) chapter.id,
      };

  List<Chapter> libraryEntries() {
    if (!_initialized) return const [];
    final latest = <String, Chapter>{};
    for (final id in _chapterIds) {
      final chapter = getChapter(id);
      if (chapter == null || !chapter.hasBeenRead) continue;
      final existing = latest[chapter.seriesKey];
      if (existing == null || chapter.lastReadAt.isAfter(existing.lastReadAt)) {
        latest[chapter.seriesKey] = chapter;
      }
    }
    return latest.values.toList()
      ..sort((a, b) => b.lastReadAt.compareTo(a.lastReadAt));
  }

  Future<void> pruneAllSeries() => _mutate(() async {
        if (!_initialized) return;
        final keep = <String>{..._writers.keys};
        for (final entry in libraryEntries()) {
          keep.add(entry.id);
          if (entry.prevUrl != null) keep.add(entry.prevUrl!);
          if (entry.nextUrl != null) keep.add(entry.nextUrl!);
        }
        final stale = _chapterIds.difference(keep);
        await _chaptersBox.deleteAll(stale);
        await _draftsBox.deleteAll(stale);
      });

  Future<void> deleteSeries(String seriesKey) => _mutate(() async {
    if (!_initialized) return;
    _deletingSeries.add(seriesKey);
    _writers.removeWhere((_, write) => write.seriesKey == seriesKey);
    try {
      final chapterIds = _chaptersBox.values
          .where((chapter) => chapter.seriesKey == seriesKey).map((chapter) => chapter.id);
      final draftIds = _draftsBox.values
          .where((chapter) => chapter.seriesKey == seriesKey).map((chapter) => chapter.id);
      await _chaptersBox.deleteAll(chapterIds.toList());
      await _draftsBox.deleteAll(draftIds.toList());
      await _glossaryBox.delete(seriesKey);
    } finally {
      _deletingSeries.remove(seriesKey);
    }
  });

  Future<void> _updateChapter(
    String id,
    Chapter? Function(Chapter) update,
  ) async {
    for (final box in [_chaptersBox, _draftsBox]) {
      final chapter = box.get(id);
      if (chapter == null || !_isAvailable(chapter)) continue;
      final changed = update(chapter);
      if (changed != null) await box.put(id, changed);
    }
  }

  Future<void> setSeriesEnglishTitle(
    String seriesKey,
    String englishTitle, {
    String? sourceTitle,
  }) =>
      _mutate(() async {
        if (!_initialized) return;
        for (final id in _chapterIds) {
          await _updateChapter(id, (chapter) {
            if (chapter.seriesKey != seriesKey ||
                (sourceTitle != null && chapter.bookTitle != sourceTitle) ||
                chapter.bookTitleEnglish == englishTitle) {
              return null;
            }
            return chapter.copyWith(bookTitleEnglish: englishTitle);
          });
        }
      });

  Future<void> setChapterEnglishTitle(
    String id,
    String englishTitle, {
    String? sourceTitle,
  }) =>
      _mutate(() async {
        if (!_initialized) return;
        await _updateChapter(id, (chapter) {
          if (chapter.chapterTitleEnglish == englishTitle ||
              (sourceTitle != null && chapter.chapterTitle != sourceTitle)) {
            return null;
          }
          return chapter.copyWith(chapterTitleEnglish: englishTitle);
        });
      });

  Future<void> touchLastRead(String url) => _mutate(() async {
        if (!_initialized) return;
        final now = DateTime.now();
        await _updateChapter(
            url, (chapter) => chapter.copyWith(lastReadAt: now));
      });

  Future<void> saveReadingProgress(String url, double fraction) =>
      _mutate(() async {
        if (!_initialized || !fraction.isFinite) return;
        final clamped = fraction.clamp(0.0, 1.0);
        await _updateChapter(url, (chapter) {
          if ((chapter.scrollPosition - clamped).abs() < 0.01) return null;
          return chapter.copyWith(scrollPosition: clamped);
        });
      });

  // ---------------- Preferences ----------------

  Future<void> setLastUrl(String url) async {
    if (url.isEmpty || url == 'about:blank') return;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_keyLastUrl, url);
  }

  Future<String?> getLastUrl() async {
    final prefs = await SharedPreferences.getInstance();
    final v = prefs.getString(_keyLastUrl);
    if (v == null || v.isEmpty || v == 'about:blank') return null;
    return v;
  }

  Future<void> setContinuousEnabled(bool enabled) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_keyContinuousEnabled, enabled);
  }

  Future<bool> getContinuousEnabled() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getBool(_keyContinuousEnabled) ?? false;
  }

  /// Text size is a reader-wide preference, shared by the live and offline
  /// readers, so it never has to be set twice.
  Future<void> setFontSize(double size) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setDouble(_keyFontSize, size);
  }

  Future<double> getFontSize() async {
    final prefs = await SharedPreferences.getInstance();
    final v = prefs.getDouble(_keyFontSize) ?? defaultFontSize;
    return v.clamp(minFontSize, maxFontSize);
  }

  /// When true, chapters are translated in condensed (gist) style instead of
  /// full literary output. Live Reader only reuses matching cached output.
  Future<void> setGistMode(bool enabled) async {
    await setTranslationMode(
        enabled ? TranslationMode.gist : TranslationMode.full);
  }

  Future<bool> getGistMode() async =>
      await getTranslationMode() == TranslationMode.gist;

  Future<TranslationMode> getTranslationMode() async {
    final prefs = await SharedPreferences.getInstance();
    final saved = prefs.getString(_keyTranslationMode);
    return saved == null
        ? (prefs.getBool(_keyGistMode) == true
            ? TranslationMode.gist
            : TranslationMode.full)
        : TranslationModeLabels.fromId(saved);
  }

  Future<void> setTranslationMode(TranslationMode mode) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_keyTranslationMode, mode.name);
    await prefs.setBool(_keyGistMode, mode == TranslationMode.gist);
  }

  // ---------------- AI provider selection ----------------

  Future<void> setAiProvider(AiProvider provider) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_keyAiProvider, provider.id);
  }

  Future<AiProvider> getAiProvider() async {
    final prefs = await SharedPreferences.getInstance();
    return AiProviderX.fromId(prefs.getString(_keyAiProvider));
  }

  // ---------------- API keys (secure, device-only, per provider) ----------------

  /// Convenience: key for the currently selected provider.
  Future<void> setApiKey(String key) async {
    final provider = await getAiProvider();
    await setApiKeyFor(provider, key);
  }

  Future<String?> getApiKey() async {
    final provider = await getAiProvider();
    return getApiKeyFor(provider);
  }

  Future<bool> hasApiKey() async {
    final k = await getApiKey();
    return k != null && k.isNotEmpty;
  }

  Future<void> clearApiKey() async {
    final provider = await getAiProvider();
    await clearApiKeyFor(provider);
  }

  Future<void> setApiKeyFor(AiProvider provider, String key) async {
    await _secureStorage.write(key: provider.secureStorageKey, value: key);
  }

  Future<String?> getApiKeyFor(AiProvider provider) async {
    return _secureStorage.read(key: provider.secureStorageKey);
  }

  Future<bool> hasApiKeyFor(AiProvider provider) async {
    final k = await getApiKeyFor(provider);
    return k != null && k.isNotEmpty;
  }

  Future<void> clearApiKeyFor(AiProvider provider) async {
    await _secureStorage.delete(key: provider.secureStorageKey);
  }
}
