import 'dart:io';
import 'dart:typed_data';

import 'offline_speech.dart';

/// Translation updates must be append-only committed text, never live tokens.
/// Paragraph boundaries make segmentation stable for cached and live chapters.
class NarrationFeed {
  String _accepted = '';
  final List<String> segments = [];

  bool update(String text) {
    final next = text.trim();
    if (next == _accepted) return true;
    if (_accepted.isNotEmpty && !next.startsWith('$_accepted\n\n')) {
      return false;
    }
    final suffix = _accepted.isEmpty ? next : next.substring(_accepted.length + 2);
    for (final paragraph in suffix.split('\n\n')) {
      segments.addAll(splitNarration(paragraph, limit: 900));
    }
    _accepted = next;
    return true;
  }

  String fingerprintThrough(int index) =>
      narrationFingerprint(segments.take(index + 1).join('\n\n'));
}

class NarrationLocation {
  const NarrationLocation(this.index, this.offset);
  final int index;
  final Duration offset;
}

/// The media backend exposes per-file positions; the UI uses a chapter-wide
/// timeline with the actual PCM durations, not estimated reading speed.
class NarrationTimeline {
  final List<Duration> _durations = [];

  int get length => _durations.length;
  Duration get duration => _durations.fold(Duration.zero, (a, b) => a + b);

  void append(Duration duration) {
    if (duration <= Duration.zero) throw ArgumentError('Empty narration segment');
    _durations.add(duration);
  }

  Duration segmentDuration(int index) => _durations[index];

  Duration position(int index, Duration offset) {
    if (_durations.isEmpty) return Duration.zero;
    final i = index.clamp(0, _durations.length - 1).toInt();
    final before = _durations.take(i).fold(Duration.zero, (a, b) => a + b);
    final within = offset.inMicroseconds.clamp(0, _durations[i].inMicroseconds).toInt();
    return before + Duration(microseconds: within);
  }

  NarrationLocation locate(Duration target) {
    if (_durations.isEmpty) return const NarrationLocation(0, Duration.zero);
    var remaining = target.inMicroseconds.clamp(0, duration.inMicroseconds).toInt();
    for (var i = 0; i < _durations.length; i++) {
      final length = _durations[i].inMicroseconds;
      if (remaining < length || i == _durations.length - 1) {
        return NarrationLocation(i, Duration(microseconds: remaining.clamp(0, length).toInt()));
      }
      remaining -= length;
    }
    throw StateError('Invalid audio timeline');
  }
}

/// Read WAV metadata without loading PCM into memory. Android TTS writes
/// independently finalized WAV files; only those files enter the playlist.
Future<Duration> readNarrationDuration(File file) async {
  final input = await file.open();
  try {
    Future<Uint8List> read(int count) async {
      final bytes = await input.read(count);
      if (bytes.length != count) throw const FormatException('Truncated speech WAV');
      return bytes;
    }

    int u32(Uint8List bytes, int offset) =>
        ByteData.sublistView(bytes).getUint32(offset, Endian.little);

    final header = await read(12);
    if (String.fromCharCodes(header.sublist(0, 4)) != 'RIFF' ||
        String.fromCharCodes(header.sublist(8)) != 'WAVE') {
      throw const FormatException('Invalid speech WAV');
    }
    final length = await input.length();
    int? rate;
    int? dataSize;
    while (await input.position() + 8 <= length) {
      final chunk = await read(8);
      final name = String.fromCharCodes(chunk.sublist(0, 4));
      final size = u32(chunk, 4);
      final start = await input.position();
      if (start + size > length) throw const FormatException('Truncated speech WAV chunk');
      if (name == 'fmt ') {
        if (size < 16) throw const FormatException('Invalid speech format');
        final format = await read(16);
        final view = ByteData.sublistView(format);
        final encoding = view.getUint16(0, Endian.little);
        if (encoding != 1 && encoding != 3) {
          throw const FormatException('Unsupported speech format');
        }
        rate = u32(format, 8);
      } else if (name == 'data') {
        dataSize = size;
      }
      if (rate != null && dataSize != null) break;
      await input.setPosition(start + size + (size.isOdd ? 1 : 0));
    }
    if (rate == null || rate <= 0 || dataSize == null || dataSize <= 0) {
      throw const FormatException('Empty speech WAV');
    }
    final duration = Duration(microseconds: dataSize * 1000000 ~/ rate);
    if (duration <= Duration.zero) throw const FormatException('Empty speech WAV');
    return duration;
  } finally {
    await input.close();
  }
}
