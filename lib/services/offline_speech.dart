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

  static Future<OfflineVoiceList> voices() async {
    if (!Platform.isAndroid) {
      throw UnsupportedError('Offline narration is currently Android only.');
    }
    final result = await _channel.invokeMapMethod<Object?, Object?>('voices')
        .timeout(const Duration(seconds: 15));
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

  static Future<void> synthesize(String voice, String text, String path) async {
    final ok = await _channel.invokeMethod<bool>('synthesize', {
      'voice': voice,
      'text': text,
      'path': path,
    }).timeout(const Duration(seconds: 90));
    if (ok != true) throw StateError('Speech generation failed.');
  }

  static Future<void> preview(OfflineVoice voice) async {
    await _channel.invokeMethod<bool>('preview', {'voice': voice.id})
        .timeout(const Duration(seconds: 20));
  }

  static Future<void> cancel() async {
    try {
      if (Platform.isAndroid) {
        await _channel.invokeMethod<void>('cancel').timeout(const Duration(seconds: 3));
      }
    } catch (_) {
      // Cancellation must not prevent the player or cache from being released.
    }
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
