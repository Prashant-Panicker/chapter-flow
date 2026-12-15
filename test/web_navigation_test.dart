import 'package:chapterflow/services/web_navigation.dart';
import 'package:chapterflow/services/web_view_settings.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('Browser addresses default to HTTPS and preserve ordinary search', () {
    expect(
      browserAddress('novel.invalid/chapter-2')?.toString(),
      'https://novel.invalid/chapter-2',
    );
    expect(browserAddress('novel.invalid:8443/chapter-2')?.port, 8443);
    expect(browserAddress('novel title')?.queryParameters['q'], 'novel title');
    expect(networkWebDocument('https://novel.invalid/')?.host, 'novel.invalid');
    expect(networkWebDocument('http://novel.invalid/'), isNull);
    expect(webDocument('http://novel.invalid/')?.host, 'novel.invalid');
  });

  test('malformed and non-web addresses are rejected', () {
    for (final url in [
      'ftp://novel.invalid/chapter',
      'file:///reader-fixture.txt',
      '//novel.invalid/chapter',
      'https://',
      'https://novel.invalid:99999/',
      'https://novel.invalid:/',
      'https://username@novel.invalid/',
      'https://novel..invalid/',
      'https://novel.invalid/%xx',
      'https ://novel.invalid/',
      'http://novel.invalid/',
    ]) {
      expect(browserAddress(url), isNull, reason: url);
      expect(allowsWebNavigation(url), isFalse, reason: url);
    }
  });

  test(
    'manual HTTPS browsing and chapter-owned redirects have distinct policies',
    () {
      const requested = 'https://novel.invalid/book/chapter-5.html';
      expect(allowsWebNavigation('https://account.invalid/sign-in'), isTrue);
      expect(allowsWebNavigation('https://novel.invalid/sign-in'), isTrue);
      expect(
        allowsWebNavigation(
          'https://novel.invalid/book/chapter-5/',
          automaticTarget: requested,
          chapterRedirect: true,
        ),
        isTrue,
      );
      for (final location in [
        'https://novel.invalid/account',
        'https://novel.invalid/book/chapter-6',
        'https://novel.invalid:8443/book/chapter-5.html',
        'https://novel.invalid/book/chapter-5.html?chapter=8',
        'https://elsewhere.invalid/book/chapter-5.html',
        'http://novel.invalid/book/chapter-5.html',
      ]) {
        expect(
          allowsWebNavigation(
            location,
            automaticTarget: requested,
            chapterRedirect: true,
          ),
          isFalse,
          reason: location,
        );
      }
    },
  );

  test(
    'chapter extraction checks committed and JS document identity plus status',
    () {
      const expected = 'https://novel.invalid/book/chapter-4';
      const data = {'url': expected, 'responseStatus': 200};
      expect(matchesChapterDocument(expected, expected, data), isTrue);
      expect(matchesChapterDocument(expected, '$expected.html', data), isFalse);
      expect(
        matchesChapterDocument(expected, expected, {...data, 'url': '/login'}),
        isFalse,
      );
      expect(
        matchesChapterDocument(expected, expected, {
          ...data,
          'accountPage': true,
        }),
        isFalse,
      );
      expect(
        matchesChapterDocument(expected, expected, {
          ...data,
          'responseStatus': 404,
        }),
        isFalse,
      );
    },
  );

  test('automatic main-frame requests are restricted to the selected GET', () {
    const target = 'https://novel.invalid/chapter-5';
    WebResourceRequest request(String url, String method, {bool main = true}) =>
        WebResourceRequest(
          url: WebUri(url),
          method: method,
          isForMainFrame: main,
        );
    expect(
      blockAutomaticRequest(request(target, 'GET'), target: target),
      isNull,
    );
    expect(
      blockAutomaticRequest(
        request(target, 'POST'),
        target: target,
      )?.statusCode,
      403,
    );
    expect(
      blockAutomaticRequest(request(target, 'POST'), target: null),
      isNull,
    );
    expect(
      blockAutomaticRequest(
        request('https://another.invalid/', 'GET'),
        target: target,
      )?.statusCode,
      403,
    );
    expect(
      blockAutomaticRequest(
        request('https://another.invalid/resource', 'GET', main: false),
        target: target,
      ),
      isNull,
    );
  });

  test('Browser and headless views share restrictive WebView settings', () {
    final settings = chapterWebViewSettings(userAgent: mobileChromeUserAgent);
    expect(settings.useShouldOverrideUrlLoading, isTrue);
    expect(settings.javaScriptEnabled, isTrue);
    expect(settings.domStorageEnabled, isTrue);
    expect(settings.thirdPartyCookiesEnabled, isFalse);
    expect(settings.javaScriptBridgeEnabled, isFalse);
    expect(settings.allowFileAccess, isFalse);
    expect(settings.allowContentAccess, isFalse);
    expect(settings.allowFileAccessFromFileURLs, isFalse);
    expect(settings.allowUniversalAccessFromFileURLs, isFalse);
    expect(
      settings.mixedContentMode,
      MixedContentMode.MIXED_CONTENT_NEVER_ALLOW,
    );
  });
}
