/// Web documents can be opened manually from any host. Reader-owned links
/// must stay on the same origin and settle on the requested document.
Uri? webDocument(Object? value) {
  if (value is! String ||
      value.isEmpty ||
      value.contains(RegExp(r'[\x00-\x20\x7f\\]'))) {
    return null;
  }
  final uri = Uri.tryParse(value);
  if (uri == null ||
      (uri.scheme != 'https' && uri.scheme != 'http') ||
      uri.host.isEmpty ||
      uri.authority.contains('@') ||
      uri.port <= 0 ||
      uri.port > 65535) {
    return null;
  }
  return uri;
}

bool sameWebOrigin(Uri a, Uri b) =>
    a.scheme == b.scheme && a.host == b.host && a.port == b.port;

String? webLink(String base, Object? value) {
  final origin = webDocument(base);
  if (origin == null ||
      value is! String ||
      value.trim().isEmpty ||
      value.contains(RegExp(r'[\x00-\x20\x7f\\]'))) {
    return null;
  }
  final relative = Uri.tryParse(value);
  if (relative == null) return null;
  final target = webDocument(origin.resolveUri(relative).toString());
  if (target == null || !sameWebOrigin(origin, target)) return null;
  return target.removeFragment().toString();
}

bool isRequestedDocument(String target, Object? actual) {
  final expected = webDocument(target);
  final loaded = webDocument(actual);
  if (expected == null || loaded == null || !sameWebOrigin(expected, loaded)) {
    return false;
  }
  String canonicalPath(Uri uri) {
    final path = uri.path;
    return path.endsWith('/') ? path.substring(0, path.length - 1) : path;
  }

  return expected.query == loaded.query &&
      canonicalPath(expected) == canonicalPath(loaded);
}

bool canExtractPage(Map<String, dynamic> state) =>
    state['challenge'] != true &&
    state['accountPage'] != true &&
    ((state['responseStatus'] as num?) ?? 0) < 400;
