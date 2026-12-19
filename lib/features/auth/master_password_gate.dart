// SPDX-License-Identifier: AGPL-3.0-or-later

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/auth/master_password_service.dart';
import '../../core/l10n/app_l10n.dart';
import '../../core/state/app_providers.dart';

/// Startup gate that checks whether a Master Password needs to be set up
/// (first run of Portable Mode) or unlocked before mounting the authenticated app.
class MasterPasswordGate extends ConsumerStatefulWidget {
  const MasterPasswordGate({super.key, required this.child});
  final Widget child;

  @override
  ConsumerState<MasterPasswordGate> createState() => _MasterPasswordGateState();
}

class _MasterPasswordGateState extends ConsumerState<MasterPasswordGate> {
  final _service = MasterPasswordService();
  final _passCtrl = TextEditingController();
  final _confirmCtrl = TextEditingController();

  MasterPasswordStatus? _status;
  bool _busy = false;
  bool _obscure = true;
  String? _error;

  @override
  void initState() {
    super.initState();
    _check();
  }

  @override
  void dispose() {
    _passCtrl.dispose();
    _confirmCtrl.dispose();
    super.dispose();
  }

  Future<void> _check() async {
    final status = await _service.checkStatus();
    if (mounted) {
      setState(() => _status = status);
    }
  }

  Future<void> _handleSetup() async {
    final p1 = _passCtrl.text;
    final p2 = _confirmCtrl.text;
    if (p1.length < 6) {
      setState(() => _error = 'Bitte mindestens 6 Zeichen für das Master-Kennwort wählen.');
      return;
    }
    if (p1 != p2) {
      setState(() => _error = 'Die beiden Kennwörter stimmen nicht überein.');
      return;
    }

    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await _service.setupMasterPassword(
        p1,
        database: ref.read(localDatabaseProvider),
      );
      if (mounted) {
        setState(() {
          _busy = false;
          _status = MasterPasswordStatus.unlocked;
        });
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _busy = false;
          _error = 'Einrichtung fehlgeschlagen: $e';
        });
      }
    }
  }

  Future<void> _handleUnlock() async {
    final p = _passCtrl.text;
    if (p.isEmpty) {
      setState(() => _error = 'Bitte Master-Kennwort eingeben.');
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    final ok = await _service.unlock(
      p,
      database: ref.read(localDatabaseProvider),
    );
    if (!mounted) return;
    if (ok) {
      setState(() {
        _busy = false;
        _status = MasterPasswordStatus.unlocked;
      });
    } else {
      setState(() {
        _busy = false;
        _error = 'Falsches Master-Kennwort. Bitte erneut versuchen.';
      });
    }
  }

  Future<void> _handleSkip() async {
    setState(() => _busy = true);
    await _service.skipPortableSetup();
    if (mounted) {
      setState(() {
        _busy = false;
        _status = MasterPasswordStatus.notRequired;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final status = _status;
    if (status == null) {
      return const Scaffold(body: Center(child: CircularProgressIndicator()));
    }
    if (status == MasterPasswordStatus.unlocked || status == MasterPasswordStatus.notRequired) {
      return widget.child;
    }

    final cs = Theme.of(context).colorScheme;
    final isSetup = status == MasterPasswordStatus.needsSetup;

    return Scaffold(
      body: Center(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(24),
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 490),
            child: Card(
              elevation: 4,
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
              child: Padding(
                padding: const EdgeInsets.all(28),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Center(
                      child: Container(
                        padding: const EdgeInsets.all(14),
                        decoration: BoxDecoration(
                          color: cs.primary.withValues(alpha: 0.14),
                          shape: BoxShape.circle,
                        ),
                        child: Icon(
                          isSetup ? Icons.enhanced_encryption_rounded : Icons.lock_rounded,
                          size: 36,
                          color: cs.primary,
                        ),
                      ),
                    ),
                    const SizedBox(height: 16),
                    Text(
                      isSetup
                          ? context.tr('Master-Kennwort festlegen', 'Set master password')
                          : context.tr(
                              'Rarounic Portable entsperren',
                              'Unlock Rarounic Portable',
                            ),
                      textAlign: TextAlign.center,
                      style: Theme.of(context)
                          .textTheme
                          .headlineSmall
                          ?.copyWith(fontWeight: FontWeight.w800),
                    ),
                    const SizedBox(height: 12),
                    if (isSetup)
                      Container(
                        padding: const EdgeInsets.all(14),
                        decoration: BoxDecoration(
                          color: cs.primary.withValues(alpha: 0.08),
                          borderRadius: BorderRadius.circular(14),
                          border: Border.all(color: cs.primary.withValues(alpha: 0.25)),
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              context.tr(
                                'Warum braucht die Portable-Version ein Master-Kennwort?',
                                'Why does the portable version need a master password?',
                              ),
                              style: Theme.of(context).textTheme.labelLarge?.copyWith(
                                    fontWeight: FontWeight.w800,
                                    color: cs.primary,
                                  ),
                            ),
                            const SizedBox(height: 6),
                            Text(
                              context.tr(
                                'Im Portable-Modus speichert Rarounic alle Daten im Ordner „RarounicData“ direkt neben der EXE (z. B. auf einem USB-Stick). '
                                    'Damit niemand bei Verlust oder Weitergabe des Sticks deine Logins auslesen kann – und damit du deine Daten trotzdem nahtlos an verschiedenen PCs nutzen kannst – werden deine Zugangsdaten, XMPP-Passwörter und privaten OMEMO-Schlüssel mit diesem Master-Kennwort (PBKDF2-SHA256 + AES-256-GCM) verschlüsselt.',
                                'In portable mode, Rarounic stores all data in the "RarounicData" folder right next to the EXE (e.g. on a USB drive). '
                                    'To prevent anyone from reading your logins if the drive is lost — while still letting you move seamlessly between PCs — your credentials, XMPP passwords, and private OMEMO keys are encrypted with this master password (PBKDF2-SHA256 + AES-256-GCM).',
                              ),
                              style: Theme.of(context)
                                  .textTheme
                                  .bodySmall
                                  ?.copyWith(color: cs.onSurfaceVariant, height: 1.45),
                            ),
                            const SizedBox(height: 8),
                            Row(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Icon(Icons.info_outline_rounded, size: 15, color: cs.primary),
                                const SizedBox(width: 6),
                                Expanded(
                                  child: Text(
                                    context.tr(
                                      'Das Kennwort wird niemals gespeichert. Bitte gut merken – ohne das Kennwort lassen sich die verschlüsselten Logins nicht entsperren.',
                                      'This password is never stored. Please remember it — encrypted logins cannot be unlocked without it.',
                                    ),
                                    style: Theme.of(context).textTheme.bodySmall?.copyWith(
                                          fontSize: 11.5,
                                          fontWeight: FontWeight.w600,
                                          color: cs.onSurface,
                                          height: 1.35,
                                        ),
                                  ),
                                ),
                              ],
                            ),
                          ],
                        ),
                      )
                    else
                      Text(
                        context.tr(
                          'Gib dein Master-Kennwort ein, um deine verschlüsselten Zugangsdaten und OMEMO-Schlüssel im Portable-Tresor freizugeben.',
                          'Enter your master password to unlock your encrypted credentials and OMEMO keys in the portable vault.',
                        ),
                        textAlign: TextAlign.center,
                        style: Theme.of(context)
                            .textTheme
                            .bodySmall
                            ?.copyWith(color: cs.onSurfaceVariant, height: 1.4),
                      ),
                    const SizedBox(height: 20),
                    TextField(
                      controller: _passCtrl,
                      autofocus: true,
                      obscureText: _obscure,
                      enabled: !_busy,
                      decoration: InputDecoration(
                        labelText: context.tr('Master-Kennwort', 'Master password'),
                        prefixIcon: const Icon(Icons.key_rounded),
                        suffixIcon: IconButton(
                          icon: Icon(
                            _obscure ? Icons.visibility_outlined : Icons.visibility_off_outlined,
                          ),
                          onPressed: () => setState(() => _obscure = !_obscure),
                        ),
                      ),
                      onSubmitted: (_) {
                        if (!isSetup && !_busy) _handleUnlock();
                      },
                    ),
                    if (isSetup) ...[
                      const SizedBox(height: 12),
                      TextField(
                        controller: _confirmCtrl,
                        obscureText: _obscure,
                        enabled: !_busy,
                        decoration: InputDecoration(
                          labelText: context.tr(
                            'Master-Kennwort wiederholen',
                            'Confirm master password',
                          ),
                          prefixIcon: const Icon(Icons.verified_user_outlined),
                        ),
                        onSubmitted: (_) {
                          if (!_busy) _handleSetup();
                        },
                      ),
                    ],
                    if (_error != null) ...[
                      const SizedBox(height: 12),
                      Container(
                        padding: const EdgeInsets.all(10),
                        decoration: BoxDecoration(
                          color: cs.errorContainer,
                          borderRadius: BorderRadius.circular(10),
                        ),
                        child: Text(
                          _error!,
                          style: TextStyle(color: cs.onErrorContainer, fontSize: 12.5),
                        ),
                      ),
                    ],
                    const SizedBox(height: 20),
                    FilledButton.icon(
                      onPressed: _busy ? null : (isSetup ? _handleSetup : _handleUnlock),
                      icon: _busy
                          ? const SizedBox(
                              width: 16,
                              height: 16,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            )
                          : Icon(isSetup ? Icons.shield_rounded : Icons.lock_open_rounded, size: 18),
                      label: Text(
                        _busy
                            ? context.tr('Schlüssel wird berechnet…', 'Deriving key…')
                            : (isSetup
                                ? context.tr('Master-Kennwort aktivieren', 'Enable master password')
                                : context.tr('Entsperren', 'Unlock')),
                      ),
                    ),
                    if (isSetup) ...[
                      const SizedBox(height: 8),
                      TextButton(
                        onPressed: _busy ? null : _handleSkip,
                        child: Text(
                          context.tr(
                            'Ohne Master-Kennwort fortfahren',
                            'Continue without master password',
                          ),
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
    );
  }
}
