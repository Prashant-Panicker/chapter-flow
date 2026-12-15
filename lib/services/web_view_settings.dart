import 'package:flutter_inappwebview/flutter_inappwebview.dart';

import 'web_navigation.dart';

const mobileChromeUserAgent =
    'Mozilla/5.0 (Linux; Android 14; Pixel 8) AppleWebKit/537.36 '
    '(KHTML, like Gecko) Chrome/126.0.0.0 Mobile Safari/537.36';

InAppWebViewSettings chapterWebViewSettings({String? userAgent}) =>
    InAppWebViewSettings(
      userAgent: userAgent,
      javaScriptEnabled: true,
      javaScriptCanOpenWindowsAutomatically: false,
      javaScriptBridgeEnabled: false,
      useShouldOverrideUrlLoading: true,
      useShouldInterceptRequest: true,
      cacheEnabled: true,
      domStorageEnabled: true,
      thirdPartyCookiesEnabled: false,
      mixedContentMode: MixedContentMode.MIXED_CONTENT_NEVER_ALLOW,
      mediaPlaybackRequiresUserGesture: true,
      allowFileAccess: false,
      allowContentAccess: false,
      allowFileAccessFromFileURLs: false,
      allowUniversalAccessFromFileURLs: false,
      geolocationEnabled: false,
    );

/// Android does not send POST navigations to shouldOverrideUrlLoading.
/// Automatic chapter and contents loads only need main-frame GET requests.
WebResourceResponse? blockAutomaticRequest(
  WebResourceRequest request, {
  required String? target,
  bool chapterRedirect = false,
}) {
  if (target == null || request.isForMainFrame != true) return null;
  if (request.method?.toUpperCase() == 'GET' &&
      allowsWebNavigation(
        request.url.toString(),
        automaticTarget: target,
        chapterRedirect: chapterRedirect,
      )) {
    return null;
  }
  return WebResourceResponse(
    contentType: 'text/plain',
    contentEncoding: 'UTF-8',
    statusCode: 403,
    reasonPhrase: 'Forbidden',
  );
}
