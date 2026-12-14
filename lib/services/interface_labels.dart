import '../models/glossary_entry.dart';

/// Website controls are not story terminology. Exact standalone-line
/// matching avoids removing ordinary mentions within narrative or dialogue.
class InterfaceLabels {
  static String _key(String value) =>
      value.trim().replaceAll(RegExp(r'\s+'), ' ').toLowerCase();

  static bool isInterfaceLabel(GlossaryEntry entry) {
    final type = _key(entry.type.replaceAll(RegExp(r'[_-]'), ' '));
    return const {
      'interface label', 'interface labels', 'ui label', 'ui labels',
      'website interface label', 'website ui label', 'web interface label',
      'navigation label', 'website navigation label', 'website button label',
      'web page interface label', 'webpage interface label',
    }.contains(type);
  }

  static List<GlossaryEntry> forSource(
      String source, Iterable<GlossaryEntry> glossary) {
    final labels = glossary.where(isInterfaceLabel).toList();
    if (labels.isEmpty) return const [];
    final lines = source.split('\n').map(_key).toSet();
    return labels.where((e) => lines.contains(_key(e.source))).toList();
  }

  static String _strip(String text, Iterable<String> values) {
    final keys = values.map(_key).where((v) => v.isNotEmpty).toSet();
    if (keys.isEmpty) return text;
    final lines = text.split('\n');
    final kept = lines.where((line) => !keys.contains(_key(line))).toList();
    if (kept.length == lines.length) return text;
    return kept.join('\n').replaceAll(RegExp(r'\n{3,}'), '\n\n').trim();
  }

  static String stripSource(String source, Iterable<GlossaryEntry> glossary) =>
      _strip(source, forSource(source, glossary).map((e) => e.source));

  static String stripTranslation(
      String text, String source, Iterable<GlossaryEntry> glossary) {
    final matched = forSource(source, glossary);
    return _strip(text, matched.expand((e) => [e.english, e.source]));
  }
}
