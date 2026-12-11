import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:just_audio/just_audio.dart';
import 'package:just_audio_background/just_audio_background.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'narration_wave_writer.dart';
import 'offline_speech.dart';

enum NarrationPhase { idle, preparing, ready, stopping, failed }

class _NarrationCancelled implements Exception {}

/// One audio player for the application, allocated only when Listen is tapped.
/// Reader instances own sessions; leaving the reader stops that chapter.
class NarrationController extends ChangeNotifier {
  NarrationController._();
  static final instance = NarrationController._();

  AudioPlayer? _audio;
  Object? _owner;
  Future<void>? _work;
  Future<void>? _closing;
  Directory? _directory;
  SharedPreferences? _prefs;
  String? _positionKey;
  int _generation = 0;
  DateTime? _lastSaved;
  Timer? _sleepTimer;
  DateTime? sleepUntil;

  NarrationPhase phase = NarrationPhase.idle;
  String? error;
  int completed = 0;
  int total = 0;
  double speed = 1;
  int skipSeconds = 10;
  String voiceLabel = '';

  bool owns(Object owner) => identical(_owner, owner);
  bool get isPlaying => _audio?.playing == true &&
      _audio?.processingState != ProcessingState.completed;
  Duration get position => _audio?.position ?? Duration.zero;
  Duration get duration => _audio?.duration ?? Duration.zero;

  AudioPlayer _player() {
    if (_audio != null) return _audio!;
    final player = AudioPlayer();
    _audio = player;
    player.positionStream.listen((_) {
      if (phase != NarrationPhase.ready) return;
      _savePosition();
      notifyListeners();
    });
    player.durationStream.listen((_) {
      if (phase == NarrationPhase.ready) notifyListeners();
    });
    player.playerStateStream.listen((state) {
      if (phase != NarrationPhase.ready) return;
      if (state.processingState == ProcessingState.completed) {
        _sleepTimer?.cancel();
        sleepUntil = null;
        unawaited(player.pause().catchError((Object _) {}));
        _savePosition(force: true);
      }
      notifyListeners();
    });
    player.errorStream.listen((failure) {
      if (phase == NarrationPhase.ready) {
        error = 'Audio playback failed. Close and try again.';
        phase = NarrationPhase.failed;
        notifyListeners();
      }
    });
    return player;
  }

  void _check(int generation) {
    if (_generation != generation) throw _NarrationCancelled();
  }

  Future<void> start({
    required Object owner,
    required String chapterId,
    required String title,
    required String book,
    required String text,
  }) async {
    if (_owner != null) {
      if (owns(owner) && (phase == NarrationPhase.preparing || phase == NarrationPhase.ready)) return;
      await close(_owner!);
      // Another reader may have acquired the shared player while closing.
      if (_owner != null) return;
    }
    _owner = owner;
    final generation = ++_generation;
    phase = NarrationPhase.preparing;
    error = null;
    completed = 0;
    total = 0;
    voiceLabel = '';
    notifyListeners();
    final work = _prepare(generation, chapterId, title, book, text);
    _work = work;
    await work;
    if (identical(_work, work)) _work = null;
  }

  Future<void> _prepare(int generation, String chapterId, String title,
      String book, String text) async {
    NarrationWaveWriter? writer;
    try {
      final prefs = await SharedPreferences.getInstance();
      _check(generation);
      _prefs = prefs;
      speed = (prefs.getDouble('narration_speed') ?? 1).clamp(0.5, 3.0).toDouble();
      final savedSkip = prefs.getInt('narration_skip') ?? 10;
      skipSeconds = [5, 10, 15].contains(savedSkip) ? savedSkip : 10;
      final voices = await OfflineSpeech.voices();
      _check(generation);
      final voice = voices.choose(await OfflineSpeech.selectedKey());
      _check(generation);
      if (voice == null) {
        throw StateError('Choose an installed offline English voice in Narration settings.');
      }
      voiceLabel = voice.label;
      final chunks = splitNarration(text);
      if (chunks.isEmpty) throw StateError('This chapter has no translated text.');
      total = chunks.length;
      notifyListeners();

      final cache = await getTemporaryDirectory();
      _check(generation);
      final root = Directory('${cache.path}/chapterflow_narration');
      await root.create(recursive: true);
      // A previous process may have died before its session was cleaned up.
      await for (final entry in root.list()) {
        _check(generation);
        if (entry is Directory && entry.path.split(Platform.pathSeparator).last.startsWith('session-')) {
          try { await entry.delete(recursive: true); } catch (_) {}
        }
      }
      _check(generation);
      final directory = await root.createTemp('session-');
      _directory = directory;
      _check(generation);
      final output = File('${directory.path}/chapter.wav');
      final segment = File('${directory.path}/segment.wav');
      writer = NarrationWaveWriter(output);
      for (final chunk in chunks) {
        _check(generation);
        await OfflineSpeech.synthesize(voice.id, chunk, segment.path);
        _check(generation);
        await writer.append(segment);
        await segment.delete();
        _check(generation);
        completed++;
        notifyListeners();
      }
      await writer.finish();
      _check(generation);

      // Different source translations and different voices have independent positions.
      _positionKey = 'narration_position_${narrationFingerprint('$chapterId|${voices.keyFor(voice)}|$text')}';
      final player = _player();
      final length = await player.setAudioSource(AudioSource.uri(
        output.uri,
        tag: MediaItem(id: chapterId, title: title, album: book, artist: voiceLabel),
      ));
      _check(generation);
      final saved = prefs.getInt(_positionKey!) ?? 0;
      if (length != null && saved > 0 && saved < length.inMilliseconds - 1000) {
        await player.seek(Duration(milliseconds: saved));
      }
      _check(generation);
      await player.setSpeed(speed);
      _check(generation);
      _lastSaved = null;
      phase = NarrationPhase.ready;
      notifyListeners();
      // A media foreground service cannot always be started from the background.
      // If the user locked the phone while preparing audio, leave it ready.
      final lifecycle = WidgetsBinding.instance.lifecycleState;
      if (lifecycle == null || lifecycle == AppLifecycleState.resumed) _play();
    } on _NarrationCancelled {
      // close() handles cleanup after this task finishes.
    } catch (failure) {
      if (_generation == generation) {
        await OfflineSpeech.cancel();
        if (_generation == generation) {
          error = failure is PlatformException
              ? failure.message ?? 'Offline speech unavailable.'
              : failure is StateError
                  ? failure.message.toString()
                  : 'Could not prepare offline audio. Check your voice and try again.';
          phase = NarrationPhase.failed;
          notifyListeners();
        }
      }
    } finally {
      await writer?.close();
    }
  }

  void _play() {
    final player = _audio;
    if (player == null || phase != NarrationPhase.ready) return;
    final generation = _generation;
    unawaited(player.play().catchError((Object _) {
      if (_generation == generation && phase == NarrationPhase.ready) {
        error = 'Could not start playback. Close and try again.';
        phase = NarrationPhase.failed;
        notifyListeners();
      }
    }));
  }

  Future<void> toggle() async {
    final player = _audio;
    if (phase != NarrationPhase.ready || player == null) return;
    try {
      if (isPlaying) {
        await player.pause();
        _savePosition(force: true);
      } else {
        if (player.processingState == ProcessingState.completed ||
            (duration > Duration.zero && position >= duration)) {
          await player.seek(Duration.zero);
        }
        _play();
      }
    } catch (_) {
      error = 'Could not change playback. Try again.';
      notifyListeners();
    }
  }

  Future<void> seek(Duration target) async {
    if (phase != NarrationPhase.ready || duration <= Duration.zero) return;
    final ms = target.inMilliseconds.clamp(0, duration.inMilliseconds).toInt();
    try {
      await _audio!.seek(Duration(milliseconds: ms));
      _savePosition(force: true);
    } catch (_) {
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
        final player = _audio;
        if (phase == NarrationPhase.ready && player != null) {
          unawaited(player.pause().catchError((Object _) {}));
          _savePosition(force: true);
        }
        notifyListeners();
      });
    }
    notifyListeners();
  }

  void _savePosition({bool force = false}) {
    final key = _positionKey;
    final prefs = _prefs;
    if (key == null || prefs == null || _audio == null || duration == Duration.zero) return;
    final now = DateTime.now();
    if (!force && _lastSaved != null &&
        now.difference(_lastSaved!) < const Duration(seconds: 5)) return;
    _lastSaved = now;
    unawaited(prefs.setInt(key, position.inMilliseconds).then<void>((_) {}, onError: (Object _) {}));
  }

  Future<void> close(Object owner) {
    if (!owns(owner)) return Future.value();
    return _closing ??= _close().whenComplete(() => _closing = null);
  }

  Future<void> _close() async {
    if (phase == NarrationPhase.ready) _savePosition(force: true);
    ++_generation;
    phase = NarrationPhase.stopping;
    _sleepTimer?.cancel();
    sleepUntil = null;
    notifyListeners();
    await OfflineSpeech.cancel();
    try { await _work; } catch (_) {}
    try { await _audio?.stop(); } catch (_) {}
    final directory = _directory;
    _directory = null;
    if (directory != null) {
      try { await directory.delete(recursive: true); } catch (_) {}
    }
    _positionKey = null;
    _owner = null;
    error = null;
    phase = NarrationPhase.idle;
    notifyListeners();
  }
}
