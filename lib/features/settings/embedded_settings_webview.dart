// SPDX-License-Identifier: AGPL-3.0-or-later

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:webview_flutter/webview_flutter.dart' as wv_mob;
import 'package:webview_windows/webview_windows.dart' as wv_win;

/// Cross-platform embedded WebView for accessing all 100+ native Friendica
/// server & addon settings directly inside Rarounic without leaving the app.
///
/// - **Windows**: GPU-accelerated Edge WebView2 (`webview_windows`) with
///   persistent cookie/session storage in Application Support.
/// - **Android / iOS**: Native WebView / WKWebView (`webview_flutter`).
/// - **Linux / fallback**: Clean handoff card opening the exact URL externally.
///
/// When the active account uses Basic Auth (`Authorization: Basic ...`), the
/// WebView automatically establishes a persistent Friendica web session once if
/// the instance redirects to `/login` (strictly scoped to the exact instance
/// origin, never looping when 2FA is required).
class EmbeddedSettingsWebView extends StatefulWidget {
  const EmbeddedSettingsWebView({
    super.key,
    required this.url,
    required this.sectionTitle,
    this.instanceUrl,
    this.authorizationHeader,
    this.backgroundColor,
  });

  final String url;
  final String sectionTitle;
  final String? instanceUrl;
  final String? authorizationHeader;
  final Color? backgroundColor;

  @override
  State<EmbeddedSettingsWebView> createState() => _EmbeddedSettingsWebViewState();
}

class _EmbeddedSettingsWebViewState extends State<EmbeddedSettingsWebView> {
  static bool _winEnvInitialized = false;

  // Windows WebView2 state
  wv_win.WebviewController? _winController;
  final List<StreamSubscription<dynamic>> _winSubs = [];
  bool _winReady = false;
  String? _winError;

  // Mobile WebView state
  wv_mob.WebViewController? _mobController;

  // Shared toolbar & auto-login state
  String _currentUrl = '';
  bool _isLoading = true;
  bool _autoLoggingIn = false;
  bool _autoLoginAttempted = false;
  bool _canGoBack = false;
  bool _canGoForward = false;

  bool get _isWindows => Platform.isWindows;
  bool get _isMobile => Platform.isAndroid || Platform.isIOS || Platform.isMacOS;

  @override
  void initState() {
    super.initState();
    _currentUrl = widget.url;
    if (_isWindows) {
      _initWindowsWebView();
    } else if (_isMobile) {
      _initMobileWebView();
    } else {
      _isLoading = false;
    }
  }

  @override
  void didUpdateWidget(covariant EmbeddedSettingsWebView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.instanceUrl != widget.instanceUrl ||
        oldWidget.authorizationHeader != widget.authorizationHeader) {
      _autoLoginAttempted = false;
    }
    if (oldWidget.url != widget.url) {
      _navigateTo(widget.url);
    }
  }

  ({String username, String password})? _decodeBasicAuth() {
    final header = widget.authorizationHeader;
    if (header == null || !header.startsWith('Basic ')) return null;
    try {
      final decoded = utf8.decode(base64Decode(header.substring(6).trim()));
      final idx = decoded.indexOf(':');
      if (idx <= 0) return null;
      return (
        username: decoded.substring(0, idx),
        password: decoded.substring(idx + 1),
      );
    } catch (_) {
      return null;
    }
  }

  bool _isSameInstanceOrigin(String url) {
    final inst = widget.instanceUrl;
    if (inst == null || inst.isEmpty) return false;
    final a = Uri.tryParse(url);
    final b = Uri.tryParse(inst);
    if (a == null || b == null) return false;
    return a.scheme == b.scheme && a.host == b.host && a.port == b.port;
  }

  String _desiredReturnPath() {
    final target = Uri.tryParse(widget.url);
    if (target == null) return 'settings/account';
    final path = target.path.replaceFirst(RegExp(r'^/+'), '');
    if (path.isEmpty) return 'settings/account';
    return target.hasQuery ? '$path?${target.query}' : path;
  }

  String _buildAutoLoginJs(String username, String password, String returnPath) {
    final uJson = jsonEncode(username);
    final pJson = jsonEncode(password);
    final rJson = jsonEncode(returnPath);
    return '''
(function() {
  try {
    var form = document.querySelector('form#login-form') ||
               document.querySelector('form[action*="login"]');
    if (!form) return 'no_form';
    var userInput = form.querySelector('input[name="username"]');
    var passInput = form.querySelector('input[name="password"]');
    if (!userInput || !passInput) return 'no_inputs';

    userInput.value = $uJson;
    userInput.dispatchEvent(new Event('input', { bubbles: true }));
    passInput.value = $pJson;
    passInput.dispatchEvent(new Event('input', { bubbles: true }));

    var remember = form.querySelector('input[name="remember"]');
    if (remember && remember.type === 'checkbox') {
      remember.checked = true;
    }

    var ret = form.querySelector('input[name="return_path"]');
    if (!ret) {
      ret = document.createElement('input');
      ret.type = 'hidden';
      ret.name = 'return_path';
      form.appendChild(ret);
    }
    if (!ret.value) {
      ret.value = $rJson;
    }

    var btn = form.querySelector('#login-submit-button, button[type="submit"], input[type="submit"]');
    if (btn) {
      btn.click();
    } else {
      form.submit();
    }
    return 'submitted';
  } catch (e) {
    return 'error';
  }
})();
''';
  }

  Future<void> _maybeAutoLogin(String loadedUrl) async {
    if (_autoLoginAttempted) return;
    if (!_isSameInstanceOrigin(loadedUrl)) return;
    final creds = _decodeBasicAuth();
    if (creds == null) return;

    final js = _buildAutoLoginJs(creds.username, creds.password, _desiredReturnPath());
    try {
      dynamic result;
      if (_isWindows && _winController != null) {
        result = await _winController!.executeScript(js);
      } else if (_isMobile && _mobController != null) {
        result = await _mobController!.runJavaScriptReturningResult(js);
      }
      final resStr = result?.toString().replaceAll('"', '') ?? '';
      if (resStr == 'submitted') {
        _autoLoginAttempted = true;
        if (mounted) setState(() => _autoLoggingIn = true);
      }
    } catch (_) {
      // Never block manual interaction if JS injection fails.
    }
  }

  static const String _hideHeaderScript = r'''
(function() {
  function applyChromeCleanup() {
    var styleId = 'rarounic-clean-settings-chrome';
    var style = document.getElementById(styleId);
    if (!style) {
      style = document.createElement('style');
      style.id = styleId;
      (document.head || document.documentElement).appendChild(style);
    }
    var secondBar = document.getElementById('topbar-second');
    var hasSubTabs = !!(secondBar && secondBar.querySelector('a, button, li'));
    style.textContent =
      ':root { --topbar-first-size: 0px !important; }' +
      '#topbar-first, body > nav.navbar, nav#nav-bar, header#top-banner { display: none !important; }' +
      (hasSubTabs
        ? '#topbar-second { top: 0 !important; } body { padding-top: 56px !important; }'
        : '#topbar-second { display: none !important; } body { padding-top: 12px !important; }') +
      'main { margin-top: 0 !important; padding-top: 0 !important; }';
  }
  applyChromeCleanup();
  if (document.readyState === 'loading') {
    document.addEventListener('DOMContentLoaded', applyChromeCleanup, { once: true });
  }
})();
''';

  Future<void> _injectCleanChrome() async {
    try {
      if (_isWindows && _winController != null) {
        await _winController!.executeScript(_hideHeaderScript);
      } else if (_isMobile && _mobController != null) {
        await _mobController!.runJavaScript(_hideHeaderScript);
      }
    } catch (_) {}
  }

  Future<void> _initWindowsWebView() async {
    try {
      if (!_winEnvInitialized) {
        final supportDir = await getApplicationSupportDirectory();
        final profileDir = Directory(p.join(supportDir.path, 'webview2_profile'));
        if (!profileDir.existsSync()) {
          profileDir.createSync(recursive: true);
        }
        try {
          await wv_win.WebviewController.initializeEnvironment(
            userDataPath: profileDir.path,
          );
        } catch (_) {
          // Environment may already be initialized in this process.
        }
        _winEnvInitialized = true;
      }

      final controller = wv_win.WebviewController();
      await controller.initialize();
      await controller.setPopupWindowPolicy(wv_win.WebviewPopupWindowPolicy.sameWindow);
      await controller.addScriptToExecuteOnDocumentCreated(_hideHeaderScript);
      if (widget.backgroundColor != null) {
        await controller.setBackgroundColor(widget.backgroundColor!);
      }

      _winSubs.add(
        controller.url.listen((u) {
          if (mounted) setState(() => _currentUrl = u);
        }),
      );
      _winSubs.add(
        controller.loadingState.listen((s) {
          if (!mounted) return;
          final loading = s == wv_win.LoadingState.loading;
          setState(() {
            _isLoading = loading;
            if (!loading && _autoLoggingIn) {
              _autoLoggingIn = false;
            }
          });
          if (s == wv_win.LoadingState.navigationCompleted) {
            _injectCleanChrome();
            _maybeAutoLogin(_currentUrl);
          }
        }),
      );
      _winSubs.add(
        controller.historyChanged.listen((h) {
          if (mounted) {
            setState(() {
              _canGoBack = h.canGoBack;
              _canGoForward = h.canGoForward;
            });
          }
        }),
      );

      await controller.loadUrl(widget.url);

      if (!mounted) {
        await controller.dispose();
        return;
      }
      setState(() {
        _winController = controller;
        _winReady = true;
      });
    } catch (e) {
      if (mounted) {
        setState(() {
          _winError = '$e';
          _isLoading = false;
        });
      }
    }
  }

  void _initMobileWebView() {
    final controller = wv_mob.WebViewController()
      ..setJavaScriptMode(wv_mob.JavaScriptMode.unrestricted)
      ..setNavigationDelegate(
        wv_mob.NavigationDelegate(
          onPageStarted: (url) {
            if (mounted) {
              setState(() {
                _currentUrl = url;
                _isLoading = true;
              });
            }
          },
          onPageFinished: (url) async {
            final back = await _mobController?.canGoBack() ?? false;
            final fwd = await _mobController?.canGoForward() ?? false;
            if (mounted) {
              setState(() {
                _currentUrl = url;
                _isLoading = false;
                _canGoBack = back;
                _canGoForward = fwd;
                if (_autoLoggingIn) {
                  _autoLoggingIn = false;
                }
              });
            }
            await _injectCleanChrome();
            await _maybeAutoLogin(url);
          },
        ),
      );
    if (widget.backgroundColor != null) {
      controller.setBackgroundColor(widget.backgroundColor!);
    }
    controller.loadRequest(Uri.parse(widget.url));
    _mobController = controller;
  }

  Future<void> _navigateTo(String url) async {
    setState(() {
      _currentUrl = url;
      _isLoading = true;
    });
    if (_isWindows && _winReady && _winController != null) {
      await _winController!.loadUrl(url);
    } else if (_isMobile && _mobController != null) {
      await _mobController!.loadRequest(Uri.parse(url));
    } else {
      setState(() => _isLoading = false);
    }
  }

  Future<void> _goBack() async {
    if (_isWindows && _winController != null) {
      await _winController!.goBack();
    } else if (_isMobile && _mobController != null && await _mobController!.canGoBack()) {
      await _mobController!.goBack();
    }
  }

  Future<void> _goForward() async {
    if (_isWindows && _winController != null) {
      await _winController!.goForward();
    } else if (_isMobile && _mobController != null && await _mobController!.canGoForward()) {
      await _mobController!.goForward();
    }
  }

  Future<void> _reload() async {
    if (_isWindows && _winController != null) {
      await _winController!.reload();
    } else if (_isMobile && _mobController != null) {
      await _mobController!.reload();
    }
  }

  Future<void> _openExternally() async {
    final uri = Uri.tryParse(_currentUrl.isNotEmpty ? _currentUrl : widget.url);
    if (uri != null) {
      await launchUrl(uri, mode: LaunchMode.externalApplication);
    }
  }

  @override
  void dispose() {
    for (final s in _winSubs) {
      s.cancel();
    }
    _winController?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;

    return Column(
      children: [
        // Compact browser control bar
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
          decoration: BoxDecoration(
            color: cs.surfaceContainerLow,
            border: Border(
              bottom: BorderSide(color: cs.outlineVariant.withValues(alpha: 0.4)),
            ),
          ),
          child: Row(
            children: [
              IconButton(
                tooltip: 'Zurück',
                visualDensity: VisualDensity.compact,
                onPressed: _canGoBack ? _goBack : null,
                icon: const Icon(Icons.arrow_back_rounded, size: 18),
              ),
              IconButton(
                tooltip: 'Vorwärts',
                visualDensity: VisualDensity.compact,
                onPressed: _canGoForward ? _goForward : null,
                icon: const Icon(Icons.arrow_forward_rounded, size: 18),
              ),
              IconButton(
                tooltip: 'Neu laden',
                visualDensity: VisualDensity.compact,
                onPressed: (_isWindows || _isMobile) ? _reload : null,
                icon: const Icon(Icons.refresh_rounded, size: 18),
              ),
              const SizedBox(width: 6),
              Expanded(
                child: Container(
                  padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                  decoration: BoxDecoration(
                    color: cs.surfaceContainerHighest.withValues(alpha: 0.55),
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: Row(
                    children: [
                      Icon(Icons.lock_rounded, size: 14, color: cs.primary),
                      const SizedBox(width: 6),
                      Expanded(
                        child: Text(
                          _autoLoggingIn
                              ? 'Stelle Friendica-Sitzung automatisch her…'
                              : (_currentUrl.isNotEmpty ? _currentUrl : widget.url),
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 12,
                            color: _autoLoggingIn ? cs.primary : cs.onSurfaceVariant,
                            fontFamily: _autoLoggingIn ? null : 'monospace',
                            fontWeight: _autoLoggingIn ? FontWeight.w600 : FontWeight.normal,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              const SizedBox(width: 6),
              Tooltip(
                message: 'Im Systembrowser öffnen',
                child: TextButton.icon(
                  onPressed: _openExternally,
                  icon: const Icon(Icons.open_in_new_rounded, size: 16),
                  label: const Text('Browser', style: TextStyle(fontSize: 12)),
                ),
              ),
            ],
          ),
        ),
        if (_isLoading || _autoLoggingIn) const LinearProgressIndicator(minHeight: 2),
        Expanded(child: _buildWebViewBody(cs)),
      ],
    );
  }

  Widget _buildWebViewBody(ColorScheme cs) {
    if (_isWindows) {
      if (_winError != null) {
        return _FallbackCard(
          title: 'WebView2 konnte nicht gestartet werden',
          message:
              'Fehler: $_winError\n\nStelle sicher, dass die Microsoft Edge WebView2-Laufzeit installiert ist, oder öffne die Einstellung direkt im Browser.',
          url: widget.url,
          onOpenExternal: _openExternally,
        );
      }
      if (!_winReady || _winController == null) {
        return Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const CircularProgressIndicator(),
              const SizedBox(height: 14),
              Text(
                'Lade ${widget.sectionTitle} in WebView2…',
                style: TextStyle(color: cs.onSurfaceVariant),
              ),
            ],
          ),
        );
      }
      return wv_win.Webview(
        _winController!,
        permissionRequested: (url, kind, isUserInitiated) async =>
            wv_win.WebviewPermissionDecision.allow,
      );
    }

    if (_isMobile && _mobController != null) {
      return wv_mob.WebViewWidget(controller: _mobController!);
    }

    return _FallbackCard(
      title: widget.sectionTitle,
      message:
          'Auf dieser Plattform ist kein eingebettetes WebView aktiv. Klicke unten, um diese Friendica-Einstellungsseite direkt in deinem Systembrowser zu öffnen.',
      url: widget.url,
      onOpenExternal: _openExternally,
    );
  }
}

class _FallbackCard extends StatelessWidget {
  const _FallbackCard({
    required this.title,
    required this.message,
    required this.url,
    required this.onOpenExternal,
  });

  final String title;
  final String message;
  final String url;
  final VoidCallback onOpenExternal;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 460),
        child: Card(
          child: Padding(
            padding: const EdgeInsets.all(24),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(Icons.tune_rounded, size: 44, color: cs.primary),
                const SizedBox(height: 12),
                Text(title, style: Theme.of(context).textTheme.titleMedium),
                const SizedBox(height: 8),
                Text(
                  message,
                  textAlign: TextAlign.center,
                  style: TextStyle(color: cs.onSurfaceVariant),
                ),
                const SizedBox(height: 16),
                FilledButton.icon(
                  onPressed: onOpenExternal,
                  icon: const Icon(Icons.open_in_new_rounded, size: 18),
                  label: const Text('Im Systembrowser öffnen'),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
