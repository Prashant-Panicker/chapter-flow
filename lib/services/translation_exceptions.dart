class TranslationCancelledException implements Exception {
  @override
  String toString() => 'Translation cancelled by user';
}

class TranslationChunkFailure implements Exception {
  final int chunkIndex; // 0-based
  final int chunkTotal;
  final String message;
  TranslationChunkFailure(this.chunkIndex, this.chunkTotal, this.message);
  @override
  String toString() =>
      'Chunk ${chunkIndex + 1}/$chunkTotal failed: $message';
}

class MissingApiKeyException implements Exception {
  @override
  String toString() =>
      'No API key found. Add your key in Settings.';
}

class ApiKeyValidationException implements Exception {
  ApiKeyValidationException(this.message);

  final String message;

  @override
  String toString() => message;
}

/// How chapter text is rendered by the translator.
enum TranslationMode {
  /// Full paragraph-by-paragraph literary translation.
  full,

  /// Condensed narrative: events, dialogue, and context kept; filler cut.
  gist,

  /// Plot-focused narrative, approximately a quarter of full length.
  rapid,
}

extension TranslationModeLabels on TranslationMode {
  String get label => switch (this) {
    TranslationMode.full => 'Full translation',
    TranslationMode.gist => 'Condensed',
    TranslationMode.rapid => 'Rapid Read',
  };

  String get detail => switch (this) {
    TranslationMode.full => '100% · Complete narrative',
    TranslationMode.gist => 'About 50% · Less filler',
    TranslationMode.rapid => 'About 25–30% · Main story',
  };

  static TranslationMode fromId(String? id) => TranslationMode.values.firstWhere(
    (mode) => mode.name == id, orElse: () => TranslationMode.full,
  );
}
