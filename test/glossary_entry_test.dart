import 'package:chapterflow/models/glossary_entry.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('GlossaryEntry.tryParse', () {
    test('accepts Latin-script source terms', () {
      final entry = GlossaryEntry.tryParse({
        'source': 'Señor de la Espada',
        'english': 'Lord of the Sword',
        'style': 'english',
        'type': 'title',
      });

      expect(entry, isNotNull);
      expect(entry!.source, 'Señor de la Espada');
      expect(entry.style, GlossaryStyle.english);
    });

    test('parses the multilingual transliteration style', () {
      final entry = GlossaryEntry.tryParse({
        'source': 'Иван',
        'english': 'Ivan',
        'style': 'transliteration',
        'type': 'character',
      });

      expect(entry, isNotNull);
      expect(entry!.style, GlossaryStyle.transliteration);
    });

    test('keeps legacy pinyin glossary rows compatible', () {
      final entry = GlossaryEntry.tryParse({
        'source': '青云',
        'english': 'Qingyun',
        'style': 'pinyin',
        'type': 'character',
      });

      expect(entry, isNotNull);
      expect(entry!.style, GlossaryStyle.transliteration);
    });

    test('rejects punctuation-only source terms', () {
      final entry = GlossaryEntry.tryParse({
        'source': '---',
        'english': 'divider',
        'style': 'english',
        'type': 'formatting',
      });

      expect(entry, isNull);
    });
  });
}
