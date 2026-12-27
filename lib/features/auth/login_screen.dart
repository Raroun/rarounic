// SPDX-License-Identifier: AGPL-3.0-or-later

import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:pasteboard/pasteboard.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../core/auth/auth_service.dart';
import '../../core/l10n/app_l10n.dart';
import '../../core/models/friendica_models.dart';
import '../../core/state/app_providers.dart';

class LoginScreen extends ConsumerStatefulWidget {
  const LoginScreen({super.key, this.isModal = false});

  final bool isModal;

  @override
  ConsumerState<LoginScreen> createState() => _LoginScreenState();
}

class _LoginScreenState extends ConsumerState<LoginScreen> with SingleTickerProviderStateMixin {
  late final TabController _tabController;
  final _instanceController = TextEditingController(text: 'friendica.opensocial.space');
  final _usernameController = TextEditingController();
  final _passwordController = TextEditingController();
  final _oobCodeController = TextEditingController();
  final _oobCodeFocusNode = FocusNode();

  bool _loading = false;
  bool _obscurePassword = true;
  String? _error;
  FriendicaInstance? _probedInstance;
  OAuthPendingSession? _oobPending;
  Uri? _pendingDesktopAuthUri;
  Completer<void>? _desktopOAuthCancel;

  @override
  void initState() {
    super.initState();
    _tabController = TabController(length: 2, vsync: this);
  }

  @override
  void dispose() {
    if (_desktopOAuthCancel != null && !_desktopOAuthCancel!.isCompleted) {
      _desktopOAuthCancel!.complete();
    }
    _tabController.dispose();
    _instanceController.dispose();
    _usernameController.dispose();
    _passwordController.dispose();
    _oobCodeController.dispose();
    _oobCodeFocusNode.dispose();
    super.dispose();
  }

  Future<void> _pasteOobCode() async {
    String? text;
    try {
      final clip = await Clipboard.getData(Clipboard.kTextPlain);
      final candidate = clip?.text?.trim();
      if (candidate != null && candidate.isNotEmpty) {
        text = candidate;
      }
    } catch (_) {
      // Ignore platform clipboard errors (e.g. iOS paste denial) and try fallback.
    }
    if (text == null) {
      try {
        final fallback = (await Pasteboard.text)?.trim();
        if (fallback != null && fallback.isNotEmpty) {
          text = fallback;
        }
      } catch (_) {}
    }

    if (!mounted) return;
    if (text != null && text.isNotEmpty) {
      _oobCodeController.value = TextEditingValue(
        text: text,
        selection: TextSelection.collapsed(offset: text.length),
      );
      setState(() => _error = null);
      _oobCodeFocusNode.requestFocus();
    } else {
      _oobCodeFocusNode.requestFocus();
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(
          SnackBar(
            duration: const Duration(seconds: 4),
            content: Text(
              context.tr(
                'Zwischenablage ist leer oder nicht freigegeben — tippe zum Einfügen direkt ins Code-Feld.',
                'Clipboard is empty or not allowed — tap directly inside the code field to paste.',
              ),
            ),
          ),
        );
    }
  }

  Future<void> _probeInstance() async {
    setState(() {
      _loading = true;
      _error = null;
      _probedInstance = null;
    });
    try {
      final info = await ref.read(authServiceProvider).probeInstance(_instanceController.text);
      if (mounted) {
        setState(() => _probedInstance = info);
      }
    } catch (e) {
      if (mounted) setState(() => _error = 'Instanz nicht erreichbar: $e');
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _loginDesktopOAuth() async {
    final cancel = Completer<void>();
    setState(() {
      _loading = true;
      _error = null;
      _pendingDesktopAuthUri = null;
      _desktopOAuthCancel = cancel;
    });
    try {
      final result = await ref.read(authServiceProvider).loginWithDesktopOAuth(
            _instanceController.text,
            onAuthorizeUri: (uri) {
              if (mounted) setState(() => _pendingDesktopAuthUri = uri);
            },
            cancelSignal: cancel.future,
          );
      await ref.read(accountsProvider.notifier).addSession(result);
      if (mounted && widget.isModal) Navigator.of(context).pop(true);
    } on OAuthCancelledException {
      // User cancelled cleanly — return immediately without showing an error banner.
    } catch (e) {
      if (mounted) setState(() => _error = 'OAuth-Anmeldung fehlgeschlagen: $e');
    } finally {
      if (mounted) {
        setState(() {
          _loading = false;
          _pendingDesktopAuthUri = null;
          _desktopOAuthCancel = null;
        });
      }
    }
  }

  void _cancelDesktopOAuth() {
    final cancel = _desktopOAuthCancel;
    if (cancel != null && !cancel.isCompleted) {
      cancel.complete();
    }
  }

  Future<void> _reopenPendingBrowserUri(Uri uri) async {
    await launchUrl(uri, mode: LaunchMode.externalApplication);
  }

  Future<void> _copyPendingAuthUri(Uri uri) async {
    await Clipboard.setData(ClipboardData(text: uri.toString()));
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          duration: const Duration(seconds: 3),
          content: Text(
            context.tr(
              'OAuth-Link kopiert — einfach in deinen bereits angemeldeten Browser-Tab (z. B. Container) einfügen.',
              'OAuth link copied — paste it directly into your already signed-in browser tab (e.g. container).',
            ),
          ),
        ),
      );
  }

  Future<void> _startOobOAuth() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final pending = await ref.read(authServiceProvider).startOobOAuth(_instanceController.text);
      if (mounted) setState(() => _oobPending = pending);
    } catch (e) {
      if (mounted) setState(() => _error = 'OAuth-Start fehlgeschlagen: $e');
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _completeOobOAuth() async {
    final pending = _oobPending;
    if (pending == null || _oobCodeController.text.trim().isEmpty) return;
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final result = await ref
          .read(authServiceProvider)
          .completeOobOAuth(pending, _oobCodeController.text);
      await ref.read(accountsProvider.notifier).addSession(result);
      if (mounted && widget.isModal) Navigator.of(context).pop(true);
    } catch (e) {
      if (mounted) setState(() => _error = 'Code-Bestätigung fehlgeschlagen: $e');
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _loginBasicAuth() async {
    if (_usernameController.text.trim().isEmpty || _passwordController.text.isEmpty) {
      setState(() => _error = 'Bitte Nickname und Passwort (oder App-Passwort) eingeben.');
      return;
    }
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final result = await ref.read(authServiceProvider).loginWithBasicAuth(
            rawInstanceUrl: _instanceController.text,
            username: _usernameController.text,
            password: _passwordController.text,
          );
      await ref.read(accountsProvider.notifier).addSession(result);
      if (mounted && widget.isModal) Navigator.of(context).pop(true);
    } catch (e) {
      if (mounted) {
        setState(() => _error =
            'Anmeldung fehlgeschlagen: $e\nHinweis: Friendica BasicAuth erwartet deinen Nickname (nicht deine E-Mail) und bei aktivem 2FA ein App-Passwort oder den OAuth2-Login.');
      }
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final isDesktop = Platform.isWindows || Platform.isLinux || Platform.isMacOS;
    final isCompact = MediaQuery.sizeOf(context).width < 520;

    return Scaffold(
      appBar: widget.isModal ? AppBar(title: Text(context.tr('Konto hinzufügen', 'Add account'))) : null,
      body: SafeArea(
        child: Center(
          child: SingleChildScrollView(
            padding: EdgeInsets.all(isCompact ? 12 : 24),
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 500),
              child: Card(
                elevation: 2,
                child: Padding(
                  padding: EdgeInsets.all(isCompact ? 18 : 28),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Row(
                      children: [
                        ClipRRect(
                          borderRadius: BorderRadius.circular(14),
                          child: Image.asset(
                            'assets/icon/rarounic_logo.png',
                            width: 54,
                            height: 54,
                            fit: BoxFit.cover,
                          ),
                        ),
                        const SizedBox(width: 14),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                'Rarounic',
                                style: Theme.of(context)
                                    .textTheme
                                    .headlineSmall
                                    ?.copyWith(fontWeight: FontWeight.bold),
                              ),
                              Text(
                                context.tr(
                                  'Nativer Friendica-Client (AGPL-3.0)',
                                  'Native Friendica client (AGPL-3.0)',
                                ),
                                style: Theme.of(context)
                                    .textTheme
                                    .bodySmall
                                    ?.copyWith(color: cs.onSurfaceVariant),
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 24),
                    Row(
                      children: [
                        Expanded(
                          child: TextField(
                            controller: _instanceController,
                            decoration: InputDecoration(
                              labelText: context.tr('Friendica-Instanz', 'Friendica instance'),
                              hintText: 'friendica.example.org',
                              prefixIcon: const Icon(Icons.dns_outlined),
                              border: const OutlineInputBorder(),
                            ),
                            onSubmitted: (_) => _probeInstance(),
                          ),
                        ),
                        const SizedBox(width: 8),
                        IconButton.filledTonal(
                          tooltip: context.tr('Instanz prüfen', 'Check instance'),
                          onPressed: _loading ? null : _probeInstance,
                          icon: const Icon(Icons.check_circle_outline),
                        ),
                      ],
                    ),
                    if (_probedInstance != null) ...[
                      const SizedBox(height: 12),
                      Container(
                        padding: const EdgeInsets.all(12),
                        decoration: BoxDecoration(
                          color: cs.secondaryContainer.withValues(alpha: 0.45),
                          borderRadius: BorderRadius.circular(10),
                        ),
                        child: Row(
                          children: [
                            Icon(Icons.verified_outlined, color: cs.primary),
                            const SizedBox(width: 10),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    _probedInstance!.title,
                                    style: const TextStyle(fontWeight: FontWeight.w600),
                                  ),
                                  Text(
                                    'Friendica ${_probedInstance!.friendicaVersion} '
                                    '„${_probedInstance!.friendicaCodename}“ • '
                                    'Max. ${_probedInstance!.maxCharacters} Zeichen',
                                    style: Theme.of(context).textTheme.bodySmall,
                                  ),
                                ],
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                    const SizedBox(height: 18),
                    TabBar(
                      controller: _tabController,
                      onTap: (_) => setState(() {}),
                      tabs: [
                        Tab(text: context.tr('OAuth2 (Empfohlen)', 'OAuth2 (Recommended)')),
                        Tab(text: context.tr('Direkt-Login', 'Direct login')),
                      ],
                    ),
                    const SizedBox(height: 16),
                    AnimatedBuilder(
                      animation: _tabController,
                      builder: (context, _) {
                        if (_tabController.index == 0) {
                          // Tab 1: OAuth2 (grows naturally — never clips description or code field!)
                          return Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              Text(
                                context.tr(
                                  'Meldet dich sicher über deinen Browser an — unterstützt E-Mail-Login, 2FA, Leseposition-Sync (Markers) und Push.',
                                  'Signs you in securely via your browser — supports email login, 2FA, reading position sync (Markers), and push.',
                                ),
                                style: Theme.of(context)
                                    .textTheme
                                    .bodySmall
                                    ?.copyWith(color: cs.onSurfaceVariant, height: 1.4),
                              ),
                              const SizedBox(height: 14),
                              if (isDesktop) ...[
                                FilledButton.icon(
                                  onPressed: _loading ? null : _loginDesktopOAuth,
                                  icon: _loading
                                      ? const SizedBox(
                                          width: 18,
                                          height: 18,
                                          child: CircularProgressIndicator(strokeWidth: 2),
                                        )
                                      : const Icon(Icons.open_in_browser),
                                  label: Text(
                                    context.tr(
                                      'Im Browser anmelden (Automatisch)',
                                      'Sign in via browser (Automatic)',
                                    ),
                                  ),
                                ),
                                const SizedBox(height: 10),
                                OutlinedButton.icon(
                                  onPressed: _loading ? null : _startOobOAuth,
                                  icon: const Icon(Icons.key_outlined),
                                  label: Text(
                                    context.tr(
                                      'Mit OAuth-Code anmelden (OOB)',
                                      'Sign in with OAuth code (OOB)',
                                    ),
                                  ),
                                ),
                                if (_pendingDesktopAuthUri != null) ...[
                                  const SizedBox(height: 14),
                                  Container(
                                    padding: const EdgeInsets.all(12),
                                    decoration: BoxDecoration(
                                      color: cs.primaryContainer.withValues(alpha: 0.25),
                                      borderRadius: BorderRadius.circular(12),
                                      border: Border.all(
                                        color: cs.primary.withValues(alpha: 0.4),
                                      ),
                                    ),
                                    child: Column(
                                      crossAxisAlignment: CrossAxisAlignment.stretch,
                                      children: [
                                        Text(
                                          context.tr(
                                            'Warte auf Bestätigung im Browser…\n'
                                                'Tipp (bei 2FA): Falls dein Browser nach dem 2FA-Code auf der Startseite deiner Instanz landet statt auf der Freigabe-Seite, klicke einfach auf „Erneut öffnen“ — deine Anmeldung ist dort jetzt aktiv.',
                                            'Waiting for browser confirmation…\n'
                                                'Tip (2FA): If your browser lands on your instance home page after 2FA instead of the authorize screen, just click “Re-open in browser” — your session is now active.',
                                          ),
                                          style: Theme.of(context)
                                              .textTheme
                                              .bodySmall
                                              ?.copyWith(height: 1.4),
                                        ),
                                        const SizedBox(height: 10),
                                        Wrap(
                                          spacing: 8,
                                          runSpacing: 8,
                                          children: [
                                            FilledButton.tonalIcon(
                                              onPressed: () => _reopenPendingBrowserUri(
                                                _pendingDesktopAuthUri!,
                                              ),
                                              icon: const Icon(
                                                Icons.open_in_browser_rounded,
                                                size: 17,
                                              ),
                                              label: Text(
                                                context.tr(
                                                  'Erneut öffnen',
                                                  'Re-open in browser',
                                                ),
                                              ),
                                            ),
                                            OutlinedButton.icon(
                                              onPressed: () => _copyPendingAuthUri(
                                                _pendingDesktopAuthUri!,
                                              ),
                                              icon: const Icon(Icons.copy_rounded, size: 17),
                                              label: Text(
                                                context.tr('Link kopieren', 'Copy link'),
                                              ),
                                            ),
                                            OutlinedButton.icon(
                                              onPressed: _cancelDesktopOAuth,
                                              icon: const Icon(Icons.close_rounded, size: 17),
                                              label: Text(
                                                context.tr('Abbrechen', 'Cancel'),
                                              ),
                                            ),
                                          ],
                                        ),
                                      ],
                                    ),
                                  ),
                                ],
                              ] else
                                FilledButton.icon(
                                  onPressed: _loading ? null : _startOobOAuth,
                                  icon: _loading
                                      ? const SizedBox(
                                          width: 18,
                                          height: 18,
                                          child: CircularProgressIndicator(strokeWidth: 2),
                                        )
                                      : const Icon(Icons.open_in_browser_rounded),
                                  label: Text(
                                    context.tr(
                                      'Im Browser anmelden & Code holen',
                                      'Sign in via browser & get code',
                                    ),
                                  ),
                                ),
                              if (_oobPending != null) ...[
                                const SizedBox(height: 14),
                                Container(
                                  padding: const EdgeInsets.all(12),
                                  decoration: BoxDecoration(
                                    color: cs.primaryContainer.withValues(alpha: 0.25),
                                    borderRadius: BorderRadius.circular(12),
                                    border: Border.all(
                                      color: cs.primary.withValues(alpha: 0.4),
                                    ),
                                  ),
                                  child: Column(
                                    crossAxisAlignment: CrossAxisAlignment.stretch,
                                    children: [
                                      Text(
                                        context.tr(
                                          '1. Im Browser anmelden & Zugriff erlauben.\n'
                                              '2. Den angezeigten Code kopieren und hier einfügen:',
                                          '1. Sign in via your browser & authorize access.\n'
                                              '2. Copy the displayed code and paste it here:',
                                        ),
                                        style: Theme.of(context)
                                            .textTheme
                                            .bodySmall
                                            ?.copyWith(height: 1.4),
                                      ),
                                      const SizedBox(height: 10),
                                      TextField(
                                        controller: _oobCodeController,
                                        focusNode: _oobCodeFocusNode,
                                        autocorrect: false,
                                        enableSuggestions: false,
                                        decoration: InputDecoration(
                                          labelText: context.tr(
                                            'OAuth-Code einfügen',
                                            'Paste OAuth code',
                                          ),
                                          hintText: context.tr(
                                            'Code aus dem Browser…',
                                            'Code from browser…',
                                          ),
                                          border: const OutlineInputBorder(),
                                          suffixIcon: IconButton(
                                            tooltip: context.tr(
                                              'Aus Zwischenablage einfügen',
                                              'Paste from clipboard',
                                            ),
                                            icon: const Icon(Icons.content_paste_rounded, size: 19),
                                            onPressed: _pasteOobCode,
                                          ),
                                        ),
                                        onSubmitted: (_) => _completeOobOAuth(),
                                      ),
                                      const SizedBox(height: 10),
                                      FilledButton.icon(
                                        onPressed: _loading ? null : _completeOobOAuth,
                                        icon: const Icon(Icons.check_rounded, size: 18),
                                        label: Text(
                                          context.tr(
                                            'Code bestätigen & anmelden',
                                            'Confirm code & sign in',
                                          ),
                                        ),
                                      ),
                                      const SizedBox(height: 6),
                                      Wrap(
                                        spacing: 8,
                                        runSpacing: 4,
                                        alignment: WrapAlignment.center,
                                        children: [
                                          TextButton.icon(
                                            onPressed: _loading
                                                ? null
                                                : () => _reopenPendingBrowserUri(
                                                      _oobPending!.authorizeUri,
                                                    ),
                                            icon: const Icon(
                                              Icons.open_in_browser_rounded,
                                              size: 16,
                                            ),
                                            label: Text(
                                              context.tr(
                                                'Erneut öffnen',
                                                'Re-open link',
                                              ),
                                            ),
                                          ),
                                          TextButton.icon(
                                            onPressed: _loading
                                                ? null
                                                : () => _copyPendingAuthUri(
                                                      _oobPending!.authorizeUri,
                                                    ),
                                            icon: const Icon(Icons.copy_rounded, size: 16),
                                            label: Text(
                                              context.tr('Link kopieren', 'Copy link'),
                                            ),
                                          ),
                                        ],
                                      ),
                                    ],
                                  ),
                                ),
                              ],
                            ],
                          );
                        }

                        // Tab 2: BasicAuth / App-Password
                        return Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            TextField(
                              controller: _usernameController,
                              decoration: InputDecoration(
                                labelText: context.tr(
                                  'Nickname (nicht E-Mail)',
                                  'Username (not email)',
                                ),
                                hintText: context.tr('z. B. raroun', 'e.g. raroun'),
                                prefixIcon: const Icon(Icons.person_outline),
                                border: const OutlineInputBorder(),
                                isDense: true,
                              ),
                            ),
                            const SizedBox(height: 12),
                            TextField(
                              controller: _passwordController,
                              obscureText: _obscurePassword,
                              decoration: InputDecoration(
                                labelText: context.tr(
                                  'Passwort / 2FA-App-Passwort',
                                  'Password / 2FA app password',
                                ),
                                prefixIcon: const Icon(Icons.lock_outline),
                                border: const OutlineInputBorder(),
                                isDense: true,
                                suffixIcon: IconButton(
                                  icon: Icon(
                                    _obscurePassword
                                        ? Icons.visibility_outlined
                                        : Icons.visibility_off_outlined,
                                  ),
                                  onPressed: () =>
                                      setState(() => _obscurePassword = !_obscurePassword),
                                ),
                              ),
                              onSubmitted: (_) => _loginBasicAuth(),
                            ),
                            const SizedBox(height: 14),
                            FilledButton.icon(
                              onPressed: _loading ? null : _loginBasicAuth,
                              icon: _loading
                                  ? const SizedBox(
                                      width: 18,
                                      height: 18,
                                      child: CircularProgressIndicator(strokeWidth: 2),
                                    )
                                  : const Icon(Icons.login),
                              label: Text(context.tr('Anmelden', 'Sign in')),
                            ),
                          ],
                        );
                      },
                    ),
                    if (_error != null) ...[
                      const SizedBox(height: 12),
                      Container(
                        padding: const EdgeInsets.all(10),
                        decoration: BoxDecoration(
                          color: cs.errorContainer,
                          borderRadius: BorderRadius.circular(8),
                        ),
                        child: Text(
                          _error!,
                          style: TextStyle(color: cs.onErrorContainer, fontSize: 13),
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
      ),
    );
  }
}
