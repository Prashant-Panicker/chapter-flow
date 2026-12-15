import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

class OfflineVoice {
  const OfflineVoice({
    required this.id,
    required this.locale,
    required this.label,
    required this.isDefault,
  });
  final String id;
  final String locale;
  final String label;
  final bool isDefault;

  factory OfflineVoice.fromMap(Map<Object?, Object?> map) => OfflineVoice(
        id: map['id'] as String,
        locale: map['locale'] as String,
        label: map['label'] as String,
        isDefault: map['default'] == true,
      );
}

class OfflineVoiceList {
  const OfflineVoiceList(this.engine, this.voices);
  final String engine;
  final List<OfflineVoice> voices;

  String keyFor(OfflineVoice voice) => '$engine::${voice.id}';

  // Android Voice has no gender field. These exact Google voice IDs have
  // documented historical voice types; unknown IDs are never guessed.
  // https://crosstales.com/media/data/assets/rtvoice/RTVoice-doc.pdf (p. 43)
  String? voiceType(OfflineVoice voice) {
    if (engine != 'com.google.android.tts') return null;
    const male = {
      'en-in-x-end-local', 'en-in-x-ene-local',
      'en-us-x-iol-local', 'en-us-x-iom-local', 'en-us-x-tpd-local',
      'en-gb-x-gbb-local', 'en-gb-x-gbd-local', 'en-gb-x-rjs-local',
      'en-au-x-aud-local',
    };
    const female = {
      'en-in-x-ena-local', 'en-in-x-enc-local', 'en-in-x-ahp-local',
      'en-in-x-cxx-local', 'en-us-x-iob-local', 'en-us-x-iog-local',
      'en-us-x-sfg-local', 'en-us-x-tpc-local', 'en-us-x-tpf-local',
      'en-gb-x-fis-local', 'en-gb-x-gba-local', 'en-gb-x-gbc-local',
      'en-gb-x-gbg-local', 'en-ng-x-tfn-local',
    };
    final id = voice.id.toLowerCase();
    if (male.contains(id)) return 'Male';
    if (female.contains(id)) return 'Female';
    return null;
  }

  List<OfflineVoice> get displayVoices {
    final result = List<OfflineVoice>.of(voices);
    int rank(OfflineVoice v) => switch (voiceType(v)) {
      'Male' => 0,
      'Female' => 1,
      _ => 2,
    };
    result.sort((a, b) {
      final group = a.locale.compareTo(b.locale);
      if (group != 0) return group;
      final type = rank(a).compareTo(rank(b));
      return type != 0 ? type : a.id.compareTo(b.id);
    });
    return result;
  }

  String displayName(OfflineVoice voice) {
    final type = voiceType(voice);
    final group = displayVoices.where((v) =>
        v.locale == voice.locale && voiceType(v) == type &&
        (v.id.endsWith('-language') == voice.id.endsWith('-language'))).toList();
    if (voice.id.endsWith('-language')) return '${voice.label} · Default';
    final number = group.indexWhere((v) => v.id == voice.id) + 1;
    final kind = type ?? 'Voice';
    return '${voice.label} · $kind${group.length > 1 ? ' $number' : ''}';
  }

  OfflineVoice? choose(String? saved) {
    if (saved != null) {
      for (final voice in voices) {
        if (keyFor(voice) == saved) return voice;
      }
      // Never silently substitute a different explicitly chosen voice.
      return null;
    }
    for (final voice in voices) {
      if (voice.isDefault) return voice;
    }
    return voices.isEmpty ? null : voices.first;
  }
}

class OfflineSpeech {
  static const _channel = MethodChannel('chapterflow/offline_speech');
  static const _voiceKey = 'narration_offline_voice';

  static int _nextRequest = 0;
  static final _requests = <Object, Set<int>>{};

  static Future<T?> _request<T>(
    String method,
    Map<String, Object?> arguments,
    Duration timeout,
    Object owner,
  ) async {
    final request = ++_nextRequest;
    final requests = _requests.putIfAbsent(owner, () => {});
    requests.add(request);
    try {
      return await _channel.invokeMethod<T>(method, {
        ...arguments,
        'request': request,
      }).timeout(timeout);
    } on TimeoutException {
      await _cancelRequest(request);
      rethrow;
    } finally {
      requests.remove(request);
      if (requests.isEmpty) _requests.remove(owner);
    }
  }

  static Future<OfflineVoiceList> voices({required Object owner}) async {
    if (!Platform.isAndroid) {
      throw UnsupportedError('Offline narration is currently Android only.');
    }
    final result = await _request<Map<Object?, Object?>>(
      'voices', const {}, const Duration(seconds: 15), owner,
    );
    if (result == null) throw StateError('No Android speech engine.');
    return OfflineVoiceList(
      result['engine'] as String? ?? 'default',
      (result['voices'] as List? ?? const [])
          .map((value) => OfflineVoice.fromMap(Map<Object?, Object?>.from(value as Map)))
          .toList(),
    );
  }

  static Future<String?> selectedKey() async =>
      (await SharedPreferences.getInstance()).getString(_voiceKey);

  static Future<void> select(OfflineVoiceList list, OfflineVoice voice) async {
    await (await SharedPreferences.getInstance()).setString(_voiceKey, list.keyFor(voice));
  }

  static Future<void> synthesize(
    String voice, String text, String path, {required Object owner}
  ) async {
    final ok = await _request<bool>('synthesize', {
      'voice': voice,
      'text': text,
      'path': path,
    }, const Duration(seconds: 90), owner);
    if (ok != true) throw StateError('Speech generation failed.');
  }

  static Future<void> preview(OfflineVoice voice, {required Object owner}) async {
    await _request<bool>('preview', {'voice': voice.id}, const Duration(seconds: 20), owner);
  }

  static Future<void> _cancelRequest(int request) async {
    try {
      await _channel.invokeMethod<void>('cancel', request).timeout(const Duration(seconds: 3));
    } catch (_) {
      // Cleanup of the app session must still be possible.
    }
  }

  static Future<void> cancel(Object owner) async {
    final requests = _requests[owner]?.toList() ?? [];
    await Future.wait(requests.map(_cancelRequest));
  }

  static Future<bool> openSettings() async =>
      await _channel.invokeMethod<bool>('settings') ?? false;
}

/// Android's minimum supported TTS input limit is 4000 UTF-16 code units.
/// Prefer natural sentence and word breaks; never split a surrogate pair.
List<String> splitNarration(String text, {int limit = 1800}) {
  if (limit < 2 || limit > 4000) throw ArgumentError.value(limit, 'limit');
  final input = text.trim();
  final result = <String>[];
  var offset = 0;
  while (offset < input.length) {
    var end = (offset + limit).clamp(0, input.length).toInt();
    if (end < input.length) {
      final piece = input.substring(offset, end);
      final sentence = RegExp(r'[.!?]["”’)]?\s+|\n\s*\n')
          .allMatches(piece).where((m) => m.end >= limit ~/ 2).lastOrNull;
      if (sentence != null) {
        end = offset + sentence.end;
      } else {
        final space = piece.lastIndexOf(RegExp(r'\s'));
        if (space >= limit ~/ 2) end = offset + space + 1;
      }
      final previous = input.codeUnitAt(end - 1);
      if (previous >= 0xD800 && previous <= 0xDBFF) end--;
    }
    final chunk = input.substring(offset, end).trim();
    if (chunk.isNotEmpty) result.add(chunk);
    offset = end;
  }
  return result;
}

/// Stable across app restarts, unlike String.hashCode.
String narrationFingerprint(String text) {
  var hash = 0x811c9dc5;
  for (final code in text.codeUnits) {
    hash = ((hash ^ code) * 0x01000193) & 0xffffffff;
  }
  return '${text.length}-${hash.toRadixString(16)}';
}
