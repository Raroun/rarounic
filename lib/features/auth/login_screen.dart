// SPDX-License-Identifier: AGPL-3.0-or-later

import 'dart:io';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/auth/auth_service.dart';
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

  bool _loading = false;
  bool _obscurePassword = true;
  String? _error;
  FriendicaInstance? _probedInstance;
  OAuthPendingSession? _oobPending;

  @override
  void initState() {
    super.initState();
    _tabController = TabController(length: 2, vsync: this);
  }

  @override
  void dispose() {
    _tabController.dispose();
    _instanceController.dispose();
    _usernameController.dispose();
    _passwordController.dispose();
    _oobCodeController.dispose();
    super.dispose();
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
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final result =
          await ref.read(authServiceProvider).loginWithDesktopOAuth(_instanceController.text);
      await ref.read(accountsProvider.notifier).addSession(result);
      if (mounted && widget.isModal) Navigator.of(context).pop(true);
    } catch (e) {
      if (mounted) setState(() => _error = 'OAuth-Anmeldung fehlgeschlagen: $e');
    } finally {
      if (mounted) setState(() => _loading = false);
    }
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
      appBar: widget.isModal ? AppBar(title: const Text('Konto hinzufügen')) : null,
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
                                'Nativer Friendica-Client (AGPL-3.0)',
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
                            decoration: const InputDecoration(
                              labelText: 'Friendica-Instanz',
                              hintText: 'friendica.example.org',
                              prefixIcon: Icon(Icons.dns_outlined),
                              border: OutlineInputBorder(),
                            ),
                            onSubmitted: (_) => _probeInstance(),
                          ),
                        ),
                        const SizedBox(width: 8),
                        IconButton.filledTonal(
                          tooltip: 'Instanz prüfen',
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
                      tabs: const [
                        Tab(text: 'OAuth2 (Empfohlen)'),
                        Tab(text: 'Direkt-Login'),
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
                                'Meldet dich sicher über deinen Browser an — unterstützt E-Mail-Login, 2FA, Leseposition-Sync (Markers) und Push.',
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
                                  label: const Text('Im Browser anmelden (Automatisch)'),
                                ),
                                const SizedBox(height: 10),
                                OutlinedButton.icon(
                                  onPressed: _loading ? null : _startOobOAuth,
                                  icon: const Icon(Icons.key_outlined),
                                  label: const Text('Mit OAuth-Code anmelden (OOB)'),
                                ),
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
                                  label: const Text('Im Browser anmelden & Code holen'),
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
                                        '1. Im Browser anmelden & Zugriff erlauben.\n'
                                        '2. Den angezeigten Code kopieren und hier einfügen:',
                                        style: Theme.of(context)
                                            .textTheme
                                            .bodySmall
                                            ?.copyWith(height: 1.4),
                                      ),
                                      const SizedBox(height: 10),
                                      TextField(
                                        controller: _oobCodeController,
                                        decoration: InputDecoration(
                                          labelText: 'OAuth-Code einfügen',
                                          hintText: 'Code aus dem Browser…',
                                          border: const OutlineInputBorder(),
                                          suffixIcon: IconButton(
                                            tooltip: 'Aus Zwischenablage einfügen',
                                            icon: const Icon(Icons.content_paste_rounded, size: 19),
                                            onPressed: () async {
                                              final clip = await Clipboard.getData(
                                                Clipboard.kTextPlain,
                                              );
                                              final text = clip?.text?.trim();
                                              if (text != null && text.isNotEmpty) {
                                                _oobCodeController.text = text;
                                              }
                                            },
                                          ),
                                        ),
                                        onSubmitted: (_) => _completeOobOAuth(),
                                      ),
                                      const SizedBox(height: 10),
                                      FilledButton.icon(
                                        onPressed: _loading ? null : _completeOobOAuth,
                                        icon: const Icon(Icons.check_rounded, size: 18),
                                        label: const Text('Code bestätigen & anmelden'),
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
                              decoration: const InputDecoration(
                                labelText: 'Nickname (nicht E-Mail)',
                                hintText: 'z. B. raroun',
                                prefixIcon: Icon(Icons.person_outline),
                                border: OutlineInputBorder(),
                                isDense: true,
                              ),
                            ),
                            const SizedBox(height: 12),
                            TextField(
                              controller: _passwordController,
                              obscureText: _obscurePassword,
                              decoration: InputDecoration(
                                labelText: 'Passwort / 2FA-App-Passwort',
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
                              label: const Text('Anmelden'),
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
