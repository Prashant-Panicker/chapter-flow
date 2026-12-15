Uri? webDocument(Object? value) {
  if (value is! String ||
      value.contains(RegExp(r'[\x00-\x20\x7f\\]')) ||
      value.contains(RegExp(r'%(?![\da-fA-F]{2})'))) {
    return null;
  }
  final authority = RegExp(
    r'^https?://([^/?#]+)',
    caseSensitive: false,
  ).firstMatch(value)?.group(1);
  if (authority == null ||
      authority.contains('%') ||
      authority.contains('@') ||
      authority.endsWith(':')) {
    return null;
  }
  final uri = Uri.tryParse(value);
  if (uri == null || uri.host.isEmpty || uri.port <= 0 || uri.port > 65535) {
    return null;
  }
  if (!uri.host.contains(':') &&
      !RegExp(
        r'^(?:[a-z\d](?:[a-z\d-]*[a-z\d])?\.)*[a-z\d](?:[a-z\d-]*[a-z\d])?\.?$',
        caseSensitive: false,
      ).hasMatch(uri.host)) {
    return null;
  }
  return uri;
}

/// Saved HTTP chapters remain readable offline with their original identities.
Uri? networkWebDocument(Object? value) {
  final uri = webDocument(value);
  return uri?.scheme == 'https' ? uri : null;
}

Uri? browserAddress(String value) {
  final input = value.trim();
  if (input.isEmpty ||
      input.startsWith('//') ||
      input.contains(RegExp(r'[\x00-\x1f\x7f\\]'))) {
    return null;
  }
  if (input.contains('://')) return networkWebDocument(input);
  final hostWithPort = RegExp(r'^(?:[^:/ ]+|\[[\da-fA-F:]+\]):\d+(?:[/?#]|$)');
  if (!hostWithPort.hasMatch(input) && Uri.tryParse(input)?.hasScheme == true) {
    return networkWebDocument(input);
  }
  if (!input.contains(' ') &&
      (input.contains('.') ||
          input.contains('/') ||
          input.startsWith('[') ||
          hostWithPort.hasMatch(input))) {
    return networkWebDocument('https://$input');
  }
  return Uri.https('www.google.com', '/search', {'q': input});
}

bool sameWebOrigin(Uri a, Uri b) =>
    a.scheme == b.scheme && a.host == b.host && a.port == b.port;

String? webLink(String base, Object? value) {
  final origin = webDocument(base);
  if (origin == null ||
      value is! String ||
      value.trim().isEmpty ||
      value.contains(RegExp(r'[\x00-\x20\x7f\\]')) ||
      value.contains(RegExp(r'%(?![\da-fA-F]{2})'))) {
    return null;
  }
  final relative = Uri.tryParse(value);
  if (relative == null) return null;
  final target = webDocument(origin.resolveUri(relative).toString());
  if (target == null || !sameWebOrigin(origin, target)) return null;
  return target.removeFragment().toString();
}

String _withoutTrailingSlash(String path) =>
    path.endsWith('/') ? path.substring(0, path.length - 1) : path;

bool isRequestedDocument(String target, Object? actual) {
  final expected = webDocument(target);
  final loaded = webDocument(actual);
  return expected != null &&
      loaded != null &&
      sameWebOrigin(expected, loaded) &&
      expected.query == loaded.query &&
      _withoutTrailingSlash(expected.path) ==
          _withoutTrailingSlash(loaded.path);
}

/// Permit common chapter URL spellings such as /chapter-7.html and /chapter-7.
/// Extraction still matches JS to the actual loaded document and checks status.
bool isChapterDestination(String target, Object? actual) {
  if (isRequestedDocument(target, actual)) return true;
  final expected = networkWebDocument(target);
  final loaded = networkWebDocument(actual);
  if (expected == null ||
      loaded == null ||
      !sameWebOrigin(expected, loaded) ||
      expected.query != loaded.query) {
    return false;
  }
  String stem(String path) => _withoutTrailingSlash(
    path,
  ).replaceFirst(RegExp(r'\.html?$', caseSensitive: false), '');
  final expectedStem = stem(expected.path);
  return expectedStem.isNotEmpty &&
      !expectedStem.endsWith('/') &&
      expectedStem == stem(loaded.path);
}

bool allowsWebNavigation(
  Object? value, {
  String? automaticTarget,
  bool chapterRedirect = false,
}) {
  if (networkWebDocument(value) == null) return false;
  if (automaticTarget == null) return true;
  return chapterRedirect
      ? isChapterDestination(automaticTarget, value)
      : isRequestedDocument(automaticTarget, value);
}

bool matchesChapterDocument(
  String expected,
  Object? actual,
  Map<String, dynamic> data,
) =>
    isRequestedDocument(expected, actual) &&
    isRequestedDocument(expected, data['url']) &&
    canExtractPage(data);

bool canExtractPage(Map<String, dynamic> state) =>
    state['challenge'] != true &&
    state['accountPage'] != true &&
    ((state['responseStatus'] as num?) ?? 0) < 400;
