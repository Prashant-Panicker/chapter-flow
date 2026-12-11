import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';

/// Concatenates PCM WAVE files from a single Android voice into one seekable
/// chapter. Copy bounded blocks rather than retaining a whole novel in RAM.
class NarrationWaveWriter {
  NarrationWaveWriter(this.output);
  final File output;
  RandomAccessFile? _out;
  Uint8List? _format;
  int _dataBytes = 0;
  int _dataSizeOffset = 0;

  static int _u32(Uint8List bytes, [int offset = 0]) =>
      ByteData.sublistView(bytes).getUint32(offset, Endian.little);

  static Uint8List _uint32(int number) {
    final data = ByteData(4)..setUint32(0, number, Endian.little);
    return data.buffer.asUint8List();
  }

  static Future<Uint8List> _read(RandomAccessFile file, int size) async {
    final bytes = await file.read(size);
    if (bytes.length != size) throw const FormatException('Truncated WAV file');
    return bytes;
  }

  Future<void> append(File segment) async {
    final input = await segment.open();
    try {
      final header = await _read(input, 12);
      if (String.fromCharCodes(header.sublist(0, 4)) != 'RIFF' ||
          String.fromCharCodes(header.sublist(8, 12)) != 'WAVE') {
        throw const FormatException('Speech engine did not produce WAV audio');
      }
      final length = await input.length();
      Uint8List? format;
      int? dataOffset;
      int? dataLength;
      while (await input.position() + 8 <= length) {
        final chunk = await _read(input, 8);
        final name = String.fromCharCodes(chunk.sublist(0, 4));
        final size = _u32(chunk, 4);
        final start = await input.position();
        if (start + size > length) {
          throw const FormatException('Invalid WAV chunk size');
        }
        if (name == 'fmt ') {
          if (size < 16 || size > 256) throw const FormatException('Invalid WAV format');
          format = await _read(input, size);
        } else if (name == 'data') {
          dataOffset = start;
          dataLength = size;
        }
        if (format != null && dataOffset != null) break;
        await input.setPosition(start + size + (size.isOdd ? 1 : 0));
      }
      if (format == null || dataOffset == null || dataLength == null || dataLength == 0) {
        throw const FormatException('Empty or incomplete speech audio');
      }
      final fmt = ByteData.sublistView(format);
      final encoding = fmt.getUint16(0, Endian.little);
      final alignment = fmt.getUint16(12, Endian.little);
      if ((encoding != 1 && encoding != 3) ||
          alignment == 0 || dataLength % alignment != 0) {
        throw const FormatException('Unsupported speech WAV encoding');
      }
      if (_format == null) {
        _format = format;
        final out = await output.open(mode: FileMode.write);
        _out = out;
        await out.writeFrom('RIFF'.codeUnits);
        await out.writeFrom(_uint32(0));
        await out.writeFrom('WAVEfmt '.codeUnits);
        await out.writeFrom(_uint32(format.length));
        await out.writeFrom(format);
        if (format.length.isOdd) await out.writeByte(0);
        await out.writeFrom('data'.codeUnits);
        _dataSizeOffset = await out.position();
        await out.writeFrom(_uint32(0));
      } else if (!listEquals(_format, format)) {
        throw const FormatException('Voice changed its audio format mid-chapter');
      }
      if (_dataBytes + dataLength > 0xffffffff - 1024) {
        throw const FormatException('Chapter audio is too large');
      }
      await input.setPosition(dataOffset);
      var remaining = dataLength;
      while (remaining > 0) {
        final block = await _read(input, remaining.clamp(0, 65536).toInt());
        await _out!.writeFrom(block);
        remaining -= block.length;
      }
      _dataBytes += dataLength;
    } finally {
      await input.close();
    }
  }

  Future<void> finish() async {
    final out = _out;
    if (out == null || _dataBytes == 0) throw StateError('No speech audio generated');
    if (_dataBytes.isOdd) await out.writeByte(0);
    final length = await out.position();
    await out.setPosition(4);
    await out.writeFrom(_uint32(length - 8));
    await out.setPosition(_dataSizeOffset);
    await out.writeFrom(_uint32(_dataBytes));
    await out.flush();
    await close();
  }

  Future<void> close() async {
    final out = _out;
    _out = null;
    await out?.close();
  }
}
