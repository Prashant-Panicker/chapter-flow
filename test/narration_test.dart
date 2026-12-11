import 'dart:io';
import 'dart:typed_data';

import 'package:chapterflow/services/narration_wave_writer.dart';
import 'package:chapterflow/services/offline_speech.dart';
import 'package:chapterflow/services/progressive_narration.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('voice names distinguish known Google variants without guessing others', () {
    const male = OfflineVoice(id: 'en-in-x-end-local', locale: 'en-IN',
        label: 'English (India)', isDefault: false);
    const female = OfflineVoice(id: 'en-in-x-ena-local', locale: 'en-IN',
        label: 'English (India)', isDefault: false);
    const unknown = OfflineVoice(id: 'new-voice', locale: 'en-IN',
        label: 'English (India)', isDefault: false);
    const list = OfflineVoiceList('com.google.android.tts', [female, unknown, male]);
    expect(list.displayVoices.first, male);
    expect(list.displayName(male), 'English (India) · Male');
    expect(list.displayName(female), 'English (India) · Female');
    expect(list.displayName(unknown), 'English (India) · Voice');
    expect(const OfflineVoiceList('other.engine', [male]).voiceType(male), isNull);
    expect(list.choose(list.keyFor(female)), female);
  });

  test('completed translation updates append once and match saved chapter segmentation', () {
    final live = NarrationFeed();
    expect(live.update(''), isTrue);
    expect(live.segments, isEmpty);
    expect(live.update('First paragraph.\n\nSecond paragraph.'), isTrue);
    expect(live.segments, ['First paragraph.', 'Second paragraph.']);
    expect(live.update('First paragraph.\n\nSecond paragraph.'), isTrue);
    expect(live.segments.length, 2);
    const finalText = 'First paragraph.\n\nSecond paragraph.\n\nThird paragraph.';
    expect(live.update(finalText), isTrue);
    expect(live.segments, ['First paragraph.', 'Second paragraph.', 'Third paragraph.']);
    final cached = NarrationFeed()..update(finalText);
    expect(live.segments, cached.segments);
    expect(live.fingerprintThrough(1), cached.fingerprintThrough(1));
    expect(live.update('Rewritten translation.'), isFalse);
    expect(live.segments.length, 3);
  });

  test('chapter timeline seeks and rewinds across segment boundaries', () {
    final timeline = NarrationTimeline();
    timeline.append(const Duration(seconds: 8));
    timeline.append(const Duration(seconds: 13));
    expect(timeline.duration, const Duration(seconds: 21));
    expect(timeline.position(1, const Duration(seconds: 3)), const Duration(seconds: 11));
    final rewind = timeline.locate(const Duration(seconds: 11) - const Duration(seconds: 5));
    expect(rewind.index, 0);
    expect(rewind.offset, const Duration(seconds: 6));
    final boundary = timeline.locate(const Duration(seconds: 8));
    expect(boundary.index, 1);
    expect(boundary.offset, Duration.zero);
    timeline.append(const Duration(seconds: 9));
    expect(timeline.duration, const Duration(seconds: 30));
    final end = timeline.locate(const Duration(seconds: 90));
    expect(end.index, 2);
    expect(end.offset, const Duration(seconds: 9));
    expect(timeline.locate(const Duration(seconds: -5)).offset, Duration.zero);
  });

  test('progressive playback reads real segment duration from WAV metadata', () async {
    final dir = await Directory.systemTemp.createTemp('chapterflow-duration-test');
    addTearDown(() => dir.delete(recursive: true));
    final file = File('${dir.path}/segment.wav');
    await file.writeAsBytes(_wav(List.filled(32000, 0), sampleRate: 16000));
    expect(await readNarrationDuration(file), const Duration(seconds: 1));
    await file.writeAsBytes([1, 2, 3]);
    await expectLater(readNarrationDuration(file), throwsFormatException);
  });


  test('speech chunks are bounded and preserve sentence text and Unicode', () {
    final source = List.filled(30, 'A sentence with a 🐉 dragon. Another sentence.').join(' ');
    final chunks = splitNarration(source, limit: 65);
    expect(chunks.length, greaterThan(1));
    expect(chunks.every((c) => c.length <= 65), isTrue);
    expect(chunks.join(' '), source);
    for (final chunk in splitNarration('x🐉🐉🐉x', limit: 2)) {
      expect(chunk.runes, isNot(contains(0xfffd)));
    }
    expect(splitNarration('  '), isEmpty);
  });

  test('a missing saved offline voice is never substituted', () {
    const voice = OfflineVoice(id: 'voice', locale: 'en-US', label: 'English', isDefault: true);
    const list = OfflineVoiceList('engine', [voice]);
    expect(list.choose(null), voice);
    expect(list.choose('engine::voice'), voice);
    expect(list.choose('other::voice'), isNull);
    expect(list.choose('engine::missing'), isNull);
  });

  test('WAV segments become a single seekable file with correct lengths', () async {
    final dir = await Directory.systemTemp.createTemp('chapterflow-wave-test');
    addTearDown(() => dir.delete(recursive: true));
    final first = File('${dir.path}/first.wav');
    final second = File('${dir.path}/second.wav');
    final output = File('${dir.path}/output.wav');
    await first.writeAsBytes(_wav([1, 2, 3, 4]));
    await second.writeAsBytes(_wav([5, 6, 7, 8]));
    final writer = NarrationWaveWriter(output);
    try {
      await writer.append(first);
      await writer.append(second);
      await writer.finish();
    } finally {
      await writer.close();
    }
    final result = await output.readAsBytes();
    expect(result.length, 52);
    expect(ByteData.sublistView(result).getUint32(4, Endian.little), 44);
    expect(ByteData.sublistView(result).getUint32(40, Endian.little), 8);
    expect(result.sublist(44), [1, 2, 3, 4, 5, 6, 7, 8]);
  });

  test('WAV assembly rejects incompatible segment formats', () async {
    final dir = await Directory.systemTemp.createTemp('chapterflow-wave-test');
    addTearDown(() => dir.delete(recursive: true));
    final first = File('${dir.path}/first.wav');
    final second = File('${dir.path}/second.wav');
    await first.writeAsBytes(_wav([1, 2, 3, 4]));
    await second.writeAsBytes(_wav([5, 6, 7, 8], sampleRate: 16000));
    final writer = NarrationWaveWriter(File('${dir.path}/output.wav'));
    try {
      await writer.append(first);
      await expectLater(writer.append(second), throwsFormatException);
    } finally {
      await writer.close();
    }
  });
}

Uint8List _wav(List<int> data, {int sampleRate = 22050}) {
  final result = Uint8List(44 + data.length);
  final header = ByteData.sublistView(result);
  result.setRange(0, 4, 'RIFF'.codeUnits);
  header.setUint32(4, result.length - 8, Endian.little);
  result.setRange(8, 16, 'WAVEfmt '.codeUnits);
  header.setUint32(16, 16, Endian.little);
  header.setUint16(20, 1, Endian.little);
  header.setUint16(22, 1, Endian.little);
  header.setUint32(24, sampleRate, Endian.little);
  header.setUint32(28, sampleRate * 2, Endian.little);
  header.setUint16(32, 2, Endian.little);
  header.setUint16(34, 16, Endian.little);
  result.setRange(36, 40, 'data'.codeUnits);
  header.setUint32(40, data.length, Endian.little);
  result.setRange(44, result.length, data);
  return result;
}
