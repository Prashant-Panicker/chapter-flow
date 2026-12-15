import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:just_audio/just_audio.dart';
import 'package:audio_service/audio_service.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'background_processing.dart';
import 'offline_speech.dart';
import 'progressive_narration.dart';

enum NarrationPhase { idle, preparing, ready, stopping, failed }

class NarrationChapter {
  const NarrationChapter({
    required this.id, required this.resumeId, required this.title,
    required this.book, required this.text, required this.onSelected,
  });
  final String id;
  final String resumeId;
  final String title;
  final String book;
  final String text;
  final bool Function() onSelected;
}

typedef NarrationNextChapter = Future<NarrationChapter?> Function(
    bool Function() isCurrent);

class _NarrationCancelled implements Exception {}

class _SavedPosition {
  const _SavedPosition(this.index, this.ms, this.fingerprint);
  final int index;
  final int ms;
  final String fingerprint;

  static _SavedPosition? parse(String? value) {
    final parts = value?.split('|');
    if (parts == null || parts.length != 3) return null;
    final i = int.tryParse(parts[0]);
    final ms = int.tryParse(parts[1]);
    if (i == null || i < 0 || ms == null || ms < 0) return null;
    return _SavedPosition(i, ms, parts[2]);
  }
}

/// One player and one ordered synthesis worker. Only completed translations
/// are accepted; independently finalized WAV files are appended to a playlist.
class NarrationController extends ChangeNotifier {
  NarrationController._() {
    _background.interruptions.listen((_) {
      final owner = _owner;
      if (owner != null && _activeSpeechWork > 0) unawaited(close(owner));
    });
  }
  static final instance = NarrationController._();

  final _background = BackgroundProcessing.instance;
  final _speechOwner = Object();
  int _activeSpeechWork = 0;
  String _resumeId = '';
  NarrationNextChapter? _nextChapter;
  bool _advancing = false;
  int _advanceRevision = 0;
  bool autoNext = true;
  bool get canAutoNext => _nextChapter != null;
  bool ownsChapter(Object owner, String id) => owns(owner) && _resumeId == id;

  void setAutoNext(bool enabled) {
    if (!enabled) _advanceRevision++;
    autoNext = enabled;
    final prefs = _prefs;
    if (prefs != null) {
      unawaited(prefs.setBool('narration_auto_next', enabled).then<void>((_) {}, onError: (Object _) {}));
    }
    notifyListeners();
  }
  AudioPlayer? _audio;
  Object? _owner;
  Future<void>? _setup;
  Future<void>? _work;
  Future<void>? _closing;
  Future<void> _audioOps = Future.value();
  Directory? _directory;
  SharedPreferences? _prefs;
  String? _positionKey;
  _SavedPosition? _restore;
  NarrationFeed _feed = NarrationFeed();
  NarrationTimeline _timeline = NarrationTimeline();
  OfflineVoice? _voice;
  String _chapterId = '';
  String _title = '';
  String _book = '';
  bool _inputComplete = false;
  bool _translationActive = false;
  bool _initialized = false;
  bool _loaded = false;
  bool _wantsPlayback = false;
  int _generation = 0;
  DateTime? _lastSaved;
  Timer? _sleepTimer;
  DateTime? sleepUntil;

  NarrationPhase phase = NarrationPhase.idle;
  String? error;
  int get completed => _timeline.length;
  int get total => _feed.segments.length;
  double speed = 1;
  int skipSeconds = 10;
  String voiceLabel = '';

  bool owns(Object owner) => identical(_owner, owner);
  String get chapterId => _chapterId;
  String get title => _title;
  String get book => _book;
  bool get hasSession => _owner != null && phase != NarrationPhase.idle;

  void updateChapter({required String resumeId, required String text,
    required bool inputComplete, required bool translationActive}) {
    final owner = _owner;
    if (owner == null || _resumeId != resumeId) return;
    update(owner, text, inputComplete: inputComplete,
        translationActive: translationActive);
  }

  Future<void> stopSession() async {
    final owner = _owner;
    if (owner != null) await close(owner);
  }

  Future<void> playSession() => _changePlayback(true);
  Future<void> pauseSession() => _changePlayback(false);

  bool get isPlaying => _wantsPlayback &&
      (phase == NarrationPhase.ready || phase == NarrationPhase.preparing);
  bool get allAudioReady => _inputComplete && completed == total;
  bool get waitingForAudio => _advancing || !allAudioReady &&
      (!_loaded || _audio?.processingState == ProcessingState.completed ||
          _audio?.processingState == ProcessingState.buffering);
  String get progressLabel {
    if (_advancing) return 'Preparing next chapter…';
    if (!_initialized) return 'Checking offline voice…';
    if (waitingForAudio && completed < total) return 'Preparing audio…';
    if (waitingForAudio && !_inputComplete) {
      return _translationActive
          ? 'Waiting for next translated passage…'
          : 'Translation paused — resume to hear more';
    }
    if (!allAudioReady) return 'More audio is being prepared';
    return 'Chapter audio ready';
  }

  Duration get position => !_loaded
      ? Duration.zero
      : _timeline.position(_audio?.currentIndex ?? 0, _audio?.position ?? Duration.zero);
  Duration get duration => _timeline.duration;

  AudioPlayer _player() {
    if (_audio != null) return _audio!;
    final player = AudioPlayer();
    _audio = player;
    player.positionStream.listen((_) {
      if (phase != NarrationPhase.ready) return;
      _savePosition();
      notifyListeners();
    });
    player.currentIndexStream.listen((_) {
      if (phase == NarrationPhase.ready) notifyListeners();
    });
    player.playerStateStream.listen((state) {
      if (phase != NarrationPhase.ready) return;
      // just_audio keeps playing=true at the end of a playlist. While the
      // playlist is growing, that is our auto-resume intent. A system/media
      // pause changes playing=false and prevents auto-resuming.
      _wantsPlayback = state.playing;
      if (state.processingState == ProcessingState.completed) {
        _savePosition(force: true);
        _finishIfDrained();
      }
      notifyListeners();
    });
    player.errorStream.listen((_) {
      if (phase == NarrationPhase.ready) {
        unawaited(_fail(_generation, StateError('Audio playback failed.')));
      }
    });
    return player;
  }

  void _check(int generation) {
    if (_generation != generation || phase == NarrationPhase.failed) {
      throw _NarrationCancelled();
    }
  }

  Future<void> _serializeAudio(Future<void> Function() operation) {
    final task = _audioOps.then((_) => operation());
    _audioOps = task.then<void>((_) {}, onError: (Object _, StackTrace __) {});
    return task;
  }

  Future<void> start({
    required Object owner,
    required String chapterId,
    required String resumeId,
    required String title,
    required String book,
    required String text,
    required bool inputComplete,
    required bool translationActive,
    NarrationNextChapter? nextChapter,
  }) async {
    if (_owner != null) {
      if (owns(owner) && (phase == NarrationPhase.preparing || phase == NarrationPhase.ready)) return;
      await close(_owner!);
      if (_owner != null) return;
    }
    _owner = owner;
    final generation = ++_generation;
    _chapterId = chapterId;
    _resumeId = resumeId;
    _nextChapter = nextChapter;
    _advancing = false;
    _title = title;
    _book = book;
    _feed = NarrationFeed()..update(text);
    _timeline = NarrationTimeline();
    _inputComplete = inputComplete;
    _translationActive = translationActive;
    _initialized = false;
    _loaded = false;
    _wantsPlayback = true;
    _voice = null;
    _restore = null;
    phase = NarrationPhase.preparing;
    error = null;
    voiceLabel = '';
    notifyListeners();
    final setup = _prepare(generation, resumeId);
    _setup = setup;
    await setup;
    if (identical(_setup, setup)) _setup = null;
  }

  /// Called by the reader after a committed checkpoint, completion, or retry.
  void update(Object owner, String text, {
    required bool inputComplete,
    required bool translationActive,
  }) {
    if (!owns(owner) ||
        (phase != NarrationPhase.preparing && phase != NarrationPhase.ready)) {
      return;
    }
    if (!_feed.update(text)) {
      // A restarted translation no longer matches the spoken text. Stop rather
      // than playing a mixture of two different translations.
      unawaited(close(owner));
      return;
    }
    _inputComplete = inputComplete;
    _translationActive = translationActive;
    notifyListeners();
    _kick();
    _finishIfDrained();
  }

  Future<void> _prepare(int generation, String resumeId, {bool restorePosition = true}) async {
    final lease = Object();
    _activeSpeechWork++;
    try {
      await _background.acquire(lease);
      _check(generation);
      final prefs = await SharedPreferences.getInstance();
      _check(generation);
      _prefs = prefs;
      speed = (prefs.getDouble('narration_speed') ?? 1).clamp(0.5, 3.0).toDouble();
      autoNext = prefs.getBool('narration_auto_next') ?? true;
      final savedSkip = prefs.getInt('narration_skip') ?? 10;
      skipSeconds = [5, 10, 15].contains(savedSkip) ? savedSkip : 10;
      final voices = await OfflineSpeech.voices(owner: _speechOwner);
      _check(generation);
      final voice = voices.choose(await OfflineSpeech.selectedKey());
      _check(generation);
      if (voice == null) {
        throw StateError('Choose an installed offline English voice in Narration settings.');
      }
      _voice = voice;
      voiceLabel = voices.displayName(voice);
      _positionKey = 'narration_progressive_${narrationFingerprint('$resumeId|${voices.keyFor(voice)}')}';
      _restore = restorePosition ? _SavedPosition.parse(prefs.getString(_positionKey!)) : null;

      final cache = await getTemporaryDirectory();
      _check(generation);
      final root = Directory('${cache.path}/chapterflow_narration');
      await root.create(recursive: true);
      await for (final entry in root.list()) {
        _check(generation);
        if (entry is Directory && entry.path.split(Platform.pathSeparator).last.startsWith('session-')) {
          try { await entry.delete(recursive: true); } catch (_) {}
        }
      }
      _check(generation);
      _directory = await root.createTemp('session-');
      _check(generation);
      _initialized = true;
      notifyListeners();
      _kick();
    } on _NarrationCancelled {
      // close waits for setup before removing its directory.
    } catch (failure) {
      await _fail(generation, failure);
    } finally {
      _activeSpeechWork--;
      await _background.release(lease);
    }
  }

  void _kick() {
    if (!_initialized || _work != null ||
        (phase != NarrationPhase.preparing && phase != NarrationPhase.ready)) {
      return;
    }
    if (completed >= total &&
        !(phase == NarrationPhase.preparing &&
            (_inputComplete || (!_translationActive && _loaded)))) {
      return;
    }
    final generation = _generation;
    final work = _pump(generation);
    _work = work;
    unawaited(work.whenComplete(() {
      if (identical(_work, work)) _work = null;
      if (_generation == generation &&
          (phase == NarrationPhase.preparing || phase == NarrationPhase.ready)) {
        if (completed < total) _kick();
        _finishIfDrained();
          }
    }));
  }

  Future<void> _pump(int generation) async {
    final lease = Object();
    final hasAudioToGenerate = completed < total;
    try {
      if (hasAudioToGenerate) {
        _activeSpeechWork++;
        await _background.acquire(lease);
      }
      while (completed < total) {
        _check(generation);
        final index = completed;
        final segment = File('${_directory!.path}/segment-$index.wav');
        await OfflineSpeech.synthesize(_voice!.id, _feed.segments[index], segment.path, owner: _speechOwner);
        _check(generation);
        final length = await readNarrationDuration(segment);
        _check(generation);
        await _serializeAudio(() async {
          _check(generation);
          final player = _player();
          final source = AudioSource.uri(
            segment.uri,
            tag: MediaItem(
              id: '$_chapterId#narration-$index',
              title: _title,
              album: _book,
              artist: voiceLabel,
              duration: length,
            ),
          );
          // Capture the old tail before adding. If the playlist finished while
          // we generated this file, explicitly move to the newly available one.
          final oldIndex = player.currentIndex;
          final atTail = _loaded && index > 0 && oldIndex == index - 1 &&
              (player.processingState == ProcessingState.completed ||
                  player.position >= _timeline.segmentDuration(index - 1));
          if (!_loaded) {
            await player.setAudioSource(source);
            _loaded = true;
          } else {
            await player.addAudioSource(source);
          }
          _check(generation);
          _timeline.append(length);

          if (phase == NarrationPhase.preparing) {
            await _maybeStartPlayback(generation);
          } else if (index > 0 && oldIndex == index - 1 &&
              player.currentIndex == oldIndex &&
              (atTail || player.processingState == ProcessingState.completed)) {
            final resume = _wantsPlayback;
            await player.seek(Duration.zero, index: index);
            _check(generation);
            if (resume && _wantsPlayback) _play();
          }
          notifyListeners();
        });
      }
      if (phase == NarrationPhase.preparing && _loaded) {
        await _serializeAudio(() => _maybeStartPlayback(generation));
      }
      if (total == 0 && _inputComplete) {
        throw StateError('This chapter has no translated text.');
      }
    } on _NarrationCancelled {
      // close owns cleanup.
    } catch (failure) {
      await _fail(generation, failure);
    } finally {
      if (hasAudioToGenerate) {
        _activeSpeechWork--;
        await _background.release(lease);
      }
    }
  }

  Future<void> _maybeStartPlayback(int generation) async {
    _check(generation);
    final player = _audio;
    if (!_loaded || player == null || phase != NarrationPhase.preparing) return;
    final saved = _restore;
    if (saved != null && saved.index >= completed &&
        (!allAudioReady && (_translationActive || completed < total))) {
      return; // Generate the saved listening point before resuming it.
    }
    if (saved != null && saved.index < completed &&
        _feed.fingerprintThrough(saved.index) == saved.fingerprint) {
      final atEnd = allAudioReady && saved.index == completed - 1 &&
          saved.ms >= _timeline.segmentDuration(saved.index).inMilliseconds - 500;
      if (!atEnd) {
        final offset = saved.ms.clamp(0, _timeline.segmentDuration(saved.index).inMilliseconds).toInt();
        await player.seek(Duration(milliseconds: offset), index: saved.index);
      }
    }
    _restore = null;
    _check(generation);
    await player.setSpeed(speed);
    _check(generation);
    _lastSaved = null;
    phase = NarrationPhase.ready;
    notifyListeners();
    // AudioService has already published the user-initiated buffering
    // session before the first WAV is ready, including with the screen locked.
    if (_wantsPlayback) _play();
  }

  Future<void> _fail(int generation, Object failure) async {
    if (_generation != generation || phase == NarrationPhase.failed) return;
    phase = NarrationPhase.failed;
    _wantsPlayback = false;
    notifyListeners();
    await OfflineSpeech.cancel(_speechOwner);
    if (_generation != generation) return;
    _wantsPlayback = false;
    try { await _audio?.pause(); } catch (_) {}
    if (_generation != generation) return;
    error = failure is PlatformException
        ? failure.message ?? 'Offline speech unavailable.'
        : failure is StateError
            ? failure.message.toString()
            : 'Could not prepare offline audio. Check your voice and try again.';
    phase = NarrationPhase.failed;
    if (_generation == generation) notifyListeners();
  }

  void _play() {
    final player = _audio;
    if (player == null || phase != NarrationPhase.ready || !_wantsPlayback) return;
    final generation = _generation;
    unawaited(player.play().catchError((Object _) {
      if (_generation == generation && phase == NarrationPhase.ready) {
        unawaited(_fail(generation, StateError('Could not start playback.')));
      }
    }));
  }

  void _finishIfDrained() {
    if (phase != NarrationPhase.ready || !allAudioReady ||
        _audio?.processingState != ProcessingState.completed ||
        _audio?.currentIndex != completed - 1) {
      return;
    }
    if (_advancing) return;
    if (_wantsPlayback && autoNext && _nextChapter != null) {
      _advancing = true;
      notifyListeners();
      unawaited(_advance(_generation));
      return;
    }
    _endChapter();
  }

  void _endChapter() {
    _wantsPlayback = false;
    _sleepTimer?.cancel();
    sleepUntil = null;
    final player = _audio;
    if (player != null && player.playing) {
      unawaited(player.pause().catchError((Object _) {}));
    }
    _savePosition(force: true);
    notifyListeners();
  }

  Future<void> _advance(int generation) async {
    final revision = _advanceRevision;
    bool mayAdvance() => generation == _generation &&
        revision == _advanceRevision && _wantsPlayback && autoNext;
    try {
      final next = await _nextChapter?.call(mayAdvance);
      _check(generation);
      await _work;
      _check(generation);
      final selected = await _serializeSelection(generation, next, mayAdvance);
      _check(generation);
      if (!selected) {
        _advancing = false;
        _endChapter();
        return;
      }
      _check(generation);
      final old = _directory;
      _directory = null;
      if (old != null) {
        try { await old.delete(recursive: true); } catch (_) {}
      }
      _check(generation);
      final setup = _prepare(generation, next!.resumeId, restorePosition: false);
      _setup = setup;
      await setup;
      if (identical(_setup, setup)) _setup = null;
    } on _NarrationCancelled {
      // The user left the reader while the handoff was pending.
    } catch (failure) {
      if (_generation != generation) return;
      _advancing = false;
      await _fail(generation, failure);
    }
  }

  Future<bool> _serializeSelection(
    int generation,
    NarrationChapter? next,
    bool Function() mayAdvance,
  ) async {
    var selected = false;
    await _serializeAudio(() async {
      _check(generation);
      if (next == null || !mayAdvance() || !next.onSelected()) return;
      selected = true;
      _savePosition(force: true);
      phase = NarrationPhase.preparing;
      _chapterId = next.id;
      _resumeId = next.resumeId;
      _title = next.title;
      _book = next.book;
      _feed = NarrationFeed()..update(next.text);
      _timeline = NarrationTimeline();
      _inputComplete = true;
      _translationActive = false;
      _initialized = false;
      _loaded = false;
      _positionKey = null;
      _restore = null;
      _advancing = false;
      notifyListeners();
      await _audio?.stop();
    });
    return selected;
  }

  Future<void> toggle() => _changePlayback(!_wantsPlayback);

  Future<void> _changePlayback(bool play) async {
    if ((phase != NarrationPhase.ready && phase != NarrationPhase.preparing) ||
        _wantsPlayback == play) {
      return;
    }
    if (!play) _advanceRevision++;
    _wantsPlayback = play;
    final generation = _generation;
    notifyListeners();
    try {
      await _serializeAudio(() async {
        _check(generation);
        if (_wantsPlayback != play) return;
        final player = _audio;
        if (!play) {
          await player?.pause();
          if (phase == NarrationPhase.ready) _savePosition(force: true);
        } else if (!_advancing && phase == NarrationPhase.ready && player != null) {
          if (allAudioReady && player.processingState == ProcessingState.completed) {
            await player.seek(Duration.zero, index: 0);
          }
          _check(generation);
          _play();
        }
      });
    } on _NarrationCancelled {
      // Session closed while the action was queued.
    } catch (_) {
      if (_generation != generation) return;
      error = 'Could not change playback. Try again.';
      notifyListeners();
    }
  }

  Future<void> seek(Duration target) async {
    if (phase != NarrationPhase.ready || duration <= Duration.zero || _advancing) return;
    final generation = _generation;
    try {
      await _serializeAudio(() async {
        _check(generation);
        final point = _timeline.locate(target);
        await _audio!.seek(point.offset, index: point.index);
        _check(generation);
        _savePosition(force: true);
        if (_wantsPlayback) _play();
      });
    } on _NarrationCancelled {
      return;
    } catch (_) {
      if (_generation != generation) return;
      error = 'Could not seek in the current audio.';
    }
    notifyListeners();
  }

  Future<void> skip(int direction) =>
      seek(position + Duration(seconds: direction * skipSeconds));

  Future<void> setSpeed(double value) async {
    if (phase != NarrationPhase.ready) return;
    try {
      await _audio!.setSpeed(value);
      speed = value;
      await _prefs?.setDouble('narration_speed', value);
    } catch (_) {
      error = 'Could not change playback speed.';
    }
    notifyListeners();
  }

  Future<void> setSkip(int value) async {
    if (![5, 10, 15].contains(value)) return;
    skipSeconds = value;
    try { await _prefs?.setInt('narration_skip', value); } catch (_) {}
    notifyListeners();
  }

  void setSleepTimer(Duration? interval) {
    _sleepTimer?.cancel();
    sleepUntil = interval == null ? null : DateTime.now().add(interval);
    if (interval != null) {
      _sleepTimer = Timer(interval, () {
        sleepUntil = null;
        unawaited(pauseSession());
        notifyListeners();
      });
    }
    notifyListeners();
  }

  void _savePosition({bool force = false}) {
    final key = _positionKey;
    final prefs = _prefs;
    final player = _audio;
    final index = player?.currentIndex;
    if (key == null || prefs == null || player == null || index == null ||
        index < 0 || index >= completed || phase != NarrationPhase.ready) {
      return;
    }
    final now = DateTime.now();
    if (!force && _lastSaved != null &&
        now.difference(_lastSaved!) < const Duration(seconds: 5)) {
      return;
    }
    _lastSaved = now;
    final ms = player.position.inMilliseconds
        .clamp(0, _timeline.segmentDuration(index).inMilliseconds).toInt();
    final value = '$index|$ms|${_feed.fingerprintThrough(index)}';
    unawaited(prefs.setString(key, value).then<void>((_) {}, onError: (Object _) {}));
  }

  Future<void> close(Object owner) {
    if (!owns(owner)) return Future.value();
    return _closing ??= _close().whenComplete(() => _closing = null);
  }

  Future<void> _close() async {
    if (phase == NarrationPhase.ready) _savePosition(force: true);
    ++_generation;
    _advancing = false;
    _nextChapter = null;
    _wantsPlayback = false;
    phase = NarrationPhase.stopping;
    _sleepTimer?.cancel();
    sleepUntil = null;
    notifyListeners();
    await OfflineSpeech.cancel(_speechOwner);
    try { await _setup; } catch (_) {}
    try { await _work; } catch (_) {}
    try { await _audioOps; } catch (_) {}
    try { await _audio?.stop(); } catch (_) {}
    final directory = _directory;
    _directory = null;
    if (directory != null) {
      try { await directory.delete(recursive: true); } catch (_) {}
    }
    _positionKey = null;
    _owner = null;
    _initialized = false;
    _loaded = false;
    _voice = null;
    error = null;
    phase = NarrationPhase.idle;
    notifyListeners();
  }
}
