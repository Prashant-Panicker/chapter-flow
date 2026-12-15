import 'package:flutter/material.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';

import '../main.dart' show browserNavigationUrl, rootTabIndex;
import '../services/extraction_js.dart';
import '../services/js_result.dart';
import '../services/storage_service.dart';
import '../services/web_navigation.dart';
import '../services/web_view_settings.dart';
import '../theme/app_theme.dart';
import 'reader_screen.dart';

class BrowserScreen extends StatefulWidget {
  const BrowserScreen({super.key});

  @override
  State<BrowserScreen> createState() => _BrowserScreenState();
}

class _BrowserScreenState extends State<BrowserScreen> {
  InAppWebViewController? _controller;
  final TextEditingController _addressController = TextEditingController();
  final FocusNode _addressFocusNode = FocusNode();
  final ValueNotifier<double> _progress = ValueNotifier(0);
  String _currentUrl = 'about:blank';
  bool _loading = false;
  bool _extracting = false;
  bool _startUrlReady = false;
  String _startUrl = 'about:blank';
  bool _canGoBack = false;
  bool _canGoForward = false;

  /// Main-frame load failure for the navigation in flight. Held back until
  /// the page settles, because a bad status often still renders a usable
  /// page (bot checks) or is immediately superseded by a redirect.
  String? _pendingError;
  String? _failedMainFrameUrl;

  String? _automaticTarget;
  bool _chapterRedirect = false;
  int _documentVersion = 0;

  bool _allows(String? url) => allowsWebNavigation(
        url,
        automaticTarget: _automaticTarget,
        chapterRedirect: _chapterRedirect,
      );

  void _startManualNavigation() {
    _automaticTarget = null;
    _chapterRedirect = false;
    _documentVersion++;
  }

  void _acceptBrowserGesture(String? url, {
    required bool? hasGesture,
    required bool? isRedirect,
  }) {
    if (_automaticTarget != null &&
        hasGesture == true &&
        isRedirect != true &&
        networkWebDocument(url) != null &&
        mounted && ModalRoute.of(context)?.isCurrent == true) {
      _startManualNavigation();
    }
  }

  Future<void> _loadAutomaticPage(String url, {required bool chapter}) async {
    final controller = _controller;
    if (controller == null || networkWebDocument(url) == null) {
      throw StateError('Reader page could not be opened');
    }
    _automaticTarget = url;
    _chapterRedirect = chapter;
    _documentVersion++;
    await controller.loadUrl(urlRequest: URLRequest(url: WebUri(url)));
  }

  Future<void> _reload() async {
    if (networkWebDocument(_currentUrl) == null) return;
    _startManualNavigation();
    await _controller?.reload();
  }

  @override
  void initState() {
    super.initState();
    browserNavigationUrl.addListener(_loadRequestedUrl);
    _restoreLastUrl();
  }

  @override
  void dispose() {
    browserNavigationUrl.removeListener(_loadRequestedUrl);
    _addressController.dispose();
    _addressFocusNode.dispose();
    _progress.dispose();
    super.dispose();
  }

  Future<void> _loadRequestedUrl() async {
    final target = browserNavigationUrl.value;
    final controller = _controller;
    if (target == null || controller == null) return;
    browserNavigationUrl.value = null;
    if (networkWebDocument(target) == null) {
      _showSnack('Could not open chapter in Browser.');
      return;
    }
    _startManualNavigation();
    try {
      await controller.loadUrl(
        urlRequest: URLRequest(url: WebUri(target)),
      );
    } catch (_) {
      _showSnack('Could not open chapter in Browser.');
    }
  }

  Future<void> _restoreLastUrl() async {
    final last = await StorageService.instance.getLastUrl();
    if (!mounted) return;
    setState(() {
      _startUrl = networkWebDocument(last)?.toString() ?? 'about:blank';
      _currentUrl = _startUrl;
      _addressController.text = _startUrl == 'about:blank' ? '' : _startUrl;
      _startUrlReady = true;
    });
  }

  void _updateAddressBar(String? newUrl) {
    // Only sync the field while the user isn't actively editing it.
    if (newUrl == null || _addressFocusNode.hasFocus) return;
    _addressController.text = newUrl;
  }

  Future<void> _updateNav() async {
    final c = _controller;
    if (c == null) return;
    final back = await c.canGoBack();
    final forward = await c.canGoForward();
    if (!mounted) return;
    setState(() {
      _canGoBack = back;
      _canGoForward = forward;
    });
  }

  Future<void> _go(String input) async {
    if (input.trim().isEmpty) return;
    final url = browserAddress(input);
    if (url == null) {
      _showSnack('Enter a valid HTTPS address.');
      return;
    }
    _startManualNavigation();
    try {
      await _controller?.loadUrl(
        urlRequest: URLRequest(url: WebUri(url.toString())),
      );
    } catch (_) {
      _showSnack('Could not open address.');
    }
  }

  Future<void> _enterReader() async {
    final controller = _controller;
    if (controller == null || _loading || _extracting) return;
    setState(() => _extracting = true);
    final version = _documentVersion;
    try {
      final extractionUrl = (await controller.getUrl())?.toString();
      if (extractionUrl == null || !_allows(extractionUrl)) return;
      final pageState = parseExtractResult(
        await controller.evaluateJavascript(source: kPageStateJs),
      );
      if (!mounted || version != _documentVersion ||
          !isRequestedDocument(extractionUrl, pageState['url'])) {
        return;
      }
      if (pageState['challenge'] == true) {
        _showSnack('Complete the site verification before opening Reader.');
        return;
      }
      if (!canExtractPage(pageState) || _pageFailed(extractionUrl)) {
        _showSnack('Open a chapter page before entering Reader.');
        return;
      }
      final raw =
          await controller.evaluateJavascript(source: kExtractChapterJs);
      final currentUrl = (await controller.getUrl())?.toString();
      final data = parseExtractResult(raw);
      if (!mounted || version != _documentVersion ||
          !matchesChapterDocument(extractionUrl, currentUrl, data) ||
          _pageFailed(extractionUrl)) {
        _showSnack('Page changed. Try again.');
        return;
      }
      final bodyText = (data['bodyText'] as String? ?? '').trim();

      if (bodyText.length < 40 || data['chapterEvidence'] != true) {
        _showSnack(
          'No chapter text found.',
        );
        return;
      }

      if (!mounted) return;
      await Navigator.of(context).push(
        MaterialPageRoute(
          builder: (_) => ReaderScreen(
            url: extractionUrl,
            pageTitle: data['pageTitle'] as String? ?? '',
            bodyText: bodyText,
            bookTitle: data['bookTitle'] as String?,
            chapterTitle: data['chapterTitle'] as String?,
            chapterNumber: data['chapterNumber'] as String?,
            prevUrl: webLink(extractionUrl, data['prevUrl']),
            nextUrl: webLink(extractionUrl, data['nextUrl']),
            tocUrl: webLink(extractionUrl, data['tocUrl']),
            webViewController: controller,
            pageFailed: _pageFailed,
            loadAutomaticPage: _loadAutomaticPage,
          ),
        ),
      );
    } catch (_) {
      _showSnack('Could not open reader.');
    } finally {
      if (mounted) setState(() => _extracting = false);
    }
  }

  void _showSnack(String message, {bool withRetry = false}) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      // Without this, a multi-hop navigation queues several snackbars and
      // they keep reappearing long after the page has recovered.
      ..removeCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          content: Text(message),
          duration: Duration(seconds: withRetry ? 6 : 4),
          action: withRetry
              ? SnackBarAction(
                  label: 'Retry',
                  onPressed: _reload,
                )
              : null,
        ),
      );
  }

  /// Decides whether the failure recorded during this navigation is worth
  /// telling the user about, now that the page has finished loading.
  Future<void> _resolvePendingError(InAppWebViewController controller) async {
    final message = _pendingError;
    _pendingError = null;
    if (message == null || !mounted) return;

    try {
      final state = parseExtractResult(
        await controller.evaluateJavascript(source: kPageStateJs),
      );
      // A bot check is a working page the user has to complete, not an error.
      if (state['challenge'] == true) return;
      // The status was bad but the site rendered real content anyway.
      if (((state['textLength'] as num?) ?? 0) >= 400) return;
    } catch (_) {
      // Probe failed, so the page really is unusable — fall through.
    }

    if (!mounted) return;
    _showSnack(message, withRetry: true);
  }

  bool _pageFailed(String url) => isRequestedDocument(url, _failedMainFrameUrl);

  bool get _isHttps => Uri.tryParse(_currentUrl)?.scheme == 'https';

  @override
  Widget build(BuildContext context) {
    return PopScope(
      canPop: rootTabIndex.value != 0 || !_canGoBack,
      onPopInvokedWithResult: (didPop, result) async {
        if (didPop) return;
        if (rootTabIndex.value == 0 && _canGoBack) {
          _startManualNavigation();
          await _controller?.goBack();
          await _updateNav();
        }
      },
      child: Scaffold(
        backgroundColor: AppTheme.bg,
        appBar: AppBar(
          titleSpacing: 8,
          title: Container(
            height: 40,
            decoration: BoxDecoration(
              color: AppTheme.surfaceAlt,
              borderRadius: BorderRadius.circular(12),
              border: Border.all(color: AppTheme.border),
            ),
            padding: const EdgeInsets.symmetric(horizontal: 10),
            child: Row(
              children: [
                Icon(
                  _isHttps ? Icons.lock_rounded : Icons.lock_open_rounded,
                  size: 14,
                  color: _isHttps ? AppTheme.accent : AppTheme.textSecondary,
                ),
              const SizedBox(width: 8),
              Expanded(
                child: TextField(
                  controller: _addressController,
                  focusNode: _addressFocusNode,
                  style: const TextStyle(
                    color: AppTheme.textPrimary,
                    fontSize: 13.5,
                  ),
                  decoration: const InputDecoration(
                    hintText: 'Novel site URL',
                    border: InputBorder.none,
                    enabledBorder: InputBorder.none,
                    focusedBorder: InputBorder.none,
                    isDense: true,
                    contentPadding: EdgeInsets.zero,
                    filled: false,
                  ),
                  textInputAction: TextInputAction.go,
                  keyboardType: TextInputType.url,
                  onSubmitted: _go,
                ),
              ),
              ValueListenableBuilder<TextEditingValue>(
                valueListenable: _addressController,
                builder: (context, value, _) => SizedBox(
                  width: 32,
                  height: 32,
                  child: value.text.isEmpty
                      ? null
                      : IconButton(
                          tooltip: 'Clear address',
                          onPressed: _addressController.clear,
                          visualDensity: VisualDensity.compact,
                          padding: EdgeInsets.zero,
                          icon: const Icon(
                            Icons.close_rounded,
                            size: 17,
                            color: AppTheme.textSecondary,
                          ),
                        ),
                ),
              ),
              InkWell(
                onTap: () => _go(_addressController.text),
                borderRadius: BorderRadius.circular(8),
                child: const Padding(
                  padding: EdgeInsets.all(4),
                  child: Icon(Icons.arrow_forward_rounded,
                      size: 18, color: AppTheme.accent),
                ),
              ),
            ],
          ),
        ),
        actions: [
          IconButton(
            tooltip: 'Back',
            icon: Icon(
              Icons.arrow_back_ios_new,
              size: 16,
              color: _canGoBack ? AppTheme.textPrimary : AppTheme.textSecondary.withValues(alpha: 0.35),
            ),
            onPressed: _canGoBack
                ? () async {
                    _startManualNavigation();
                    await _controller?.goBack();
                    await _updateNav();
                  }
                : null,
          ),
          IconButton(
            tooltip: 'Forward',
            icon: Icon(
              Icons.arrow_forward_ios,
              size: 16,
              color: _canGoForward ? AppTheme.textPrimary : AppTheme.textSecondary.withValues(alpha: 0.35),
            ),
            onPressed: _canGoForward
                ? () async {
                    _startManualNavigation();
                    await _controller?.goForward();
                    await _updateNav();
                  }
                : null,
          ),
          IconButton(
            tooltip: 'Reload',
            icon: const Icon(Icons.refresh_rounded, size: 20),
            onPressed: _reload,
          ),
        ],
      ),
      body: Column(
        children: [
          ValueListenableBuilder<double>(
            valueListenable: _progress,
            builder: (context, progress, _) => AnimatedContainer(
              duration: const Duration(milliseconds: 150),
              height: _loading ? 2 : 0,
              child: LinearProgressIndicator(
                value: progress == 0 ? null : progress,
                minHeight: 2,
                backgroundColor: AppTheme.surface,
              ),
            ),
          ),
          Expanded(
            child: !_startUrlReady
                ? const Center(child: CircularProgressIndicator())
                : InAppWebView(
                      initialUrlRequest: networkWebDocument(_startUrl) == null
                          ? null : URLRequest(url: WebUri(_startUrl)),
                      initialSettings: chapterWebViewSettings(
                          userAgent: mobileChromeUserAgent),
                      shouldOverrideUrlLoading: (_, action) async {
                        if (!action.isForMainFrame) {
                          return NavigationActionPolicy.ALLOW;
                        }
                        final url = action.request.url?.toString();
                        _acceptBrowserGesture(url,
                            hasGesture: action.hasGesture,
                            isRedirect: action.isRedirect);
                        return _allows(url)
                            ? NavigationActionPolicy.ALLOW
                            : NavigationActionPolicy.CANCEL;
                      },
                      shouldInterceptRequest: (_, request) async {
                        if (request.isForMainFrame == true) {
                          _acceptBrowserGesture(request.url.toString(),
                              hasGesture: request.hasGesture,
                              isRedirect: request.isRedirect);
                        }
                        return blockAutomaticRequest(request,
                            target: _automaticTarget,
                            chapterRedirect: _chapterRedirect);
                      },
                      onWebViewCreated: (controller) {
                        _controller = controller;
                        _loadRequestedUrl();
                      },
                      onLoadStart: (controller, url) async {
                        if (!mounted) return;
                        final value = url?.toString();
                        if (value == 'about:blank' && _currentUrl == value) return;
                        final version = ++_documentVersion;
                        if (value == null || !_allows(value)) {
                          final actual = (await controller.getUrl())?.toString();
                          if (!mounted || version != _documentVersion) return;
                          if (value != null && isRequestedDocument(value, actual)) {
                            await controller.stopLoading();
                          }
                          if (mounted && version == _documentVersion) {
                            setState(() => _loading = false);
                          }
                          return;
                        }
                        _pendingError = null;
                        _failedMainFrameUrl = null;
                        ScaffoldMessenger.of(context).removeCurrentSnackBar();
                        setState(() {
                          _loading = true;
                          _currentUrl = value;
                          _updateAddressBar(value);
                        });
                      },
                      onProgressChanged: (controller, progress) {
                        if (mounted) _progress.value = progress / 100;
                      },
                      onLoadStop: (controller, url) async {
                        if (!mounted) return;
                        final version = _documentVersion;
                        final value = url?.toString();
                        final current = (await controller.getUrl())?.toString();
                        if (!mounted || version != _documentVersion ||
                            value == null || !_allows(value) ||
                            !isRequestedDocument(value, current)) {
                          return;
                        }
                        setState(() {
                          _loading = false;
                          _currentUrl = value;
                          _updateAddressBar(value);
                        });
                        if (!_pageFailed(value)) {
                          await StorageService.instance.setLastUrl(value);
                        }
                        if (!mounted || version != _documentVersion) return;
                        await _updateNav();
                        if (mounted && version == _documentVersion) {
                          await _resolvePendingError(controller);
                        }
                      },
                      onUpdateVisitedHistory: (controller, url, isReload) async {
                        final value = url?.toString();
                        if (!mounted || value == null || !_allows(value)) return;
                        final version = _documentVersion;
                        final current = (await controller.getUrl())?.toString();
                        if (!mounted || version != _documentVersion ||
                            !isRequestedDocument(value, current)) {
                          return;
                        }
                        if (!_loading && value != _currentUrl) {
                          _documentVersion++;
                          setState(() {
                            _currentUrl = value;
                            _updateAddressBar(value);
                          });
                          if (!_pageFailed(value)) {
                            await StorageService.instance.setLastUrl(value);
                          }
                        }
                        await _updateNav();
                      },
                      onReceivedError: (controller, request, error) {
                        if (!mounted) return;
                        if (!(request.isForMainFrame ?? false)) return;
                        // A cancelled load is normal during redirect chains.
                        if (error.type
                            .toString()
                            .toUpperCase()
                            .contains('CANCEL')) {
                          return;
                        }
                        setState(() => _loading = false);
                        _failedMainFrameUrl = request.url.toString();
                        _pendingError = 'Page failed to load.';
                      },
                      onReceivedHttpError: (controller, request, response) {
                        if (!mounted) return;
                        final code = response.statusCode ?? 0;
                        if (!(request.isForMainFrame ?? false) || code < 400) {
                          return;
                        }
                        setState(() => _loading = false);
                        _failedMainFrameUrl = request.url.toString();
                        _pendingError = 'Page error ($code).';
                      },
                    ),
            ),
          ],
        ),
        floatingActionButton: FloatingActionButton.extended(
          onPressed: _extracting || _loading ? null : _enterReader,
          icon: _extracting
              ? const SizedBox(
                  width: 18,
                  height: 18,
                  child: CircularProgressIndicator(
                    strokeWidth: 2,
                    color: Color(0xFF0B0D12),
                  ),
                )
              : const Icon(Icons.menu_book_rounded),
          label: Text(
            _extracting ? 'Extracting…' : 'Enter Reader',
            style: const TextStyle(fontWeight: FontWeight.w700),
          ),
        ),
      ),
    );
  }
}
