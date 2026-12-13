// SPDX-License-Identifier: AGPL-3.0-or-later

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/l10n/app_l10n.dart';
import '../../core/models/friendica_models.dart';
import '../../core/state/app_providers.dart';

class PaletteAction {
  const PaletteAction({
    required this.title,
    required this.subtitle,
    required this.icon,
    required this.onRun,
    this.badge,
  });

  final String title;
  final String subtitle;
  final IconData icon;
  final String? badge;
  final VoidCallback onRun;
}

/// Instant Spotlight Command Palette (`Strg+K`) for power navigation & live offline FTS5 search.
Future<void> showCommandPalette(
  BuildContext context, {
  required List<PaletteAction> actions,
  required ValueChanged<FriendicaStatus> onSelectStatus,
}) {
  return showDialog<void>(
    context: context,
    barrierColor: Colors.black54,
    builder: (_) => Dialog(
      alignment: Alignment.topCenter,
      insetPadding: const EdgeInsets.only(top: 64, left: 24, right: 24),
      clipBehavior: Clip.antiAlias,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(18)),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 620, maxHeight: 520),
        child: _CommandPaletteBody(
          actions: actions,
          onSelectStatus: onSelectStatus,
        ),
      ),
    ),
  );
}

class _CommandPaletteBody extends ConsumerStatefulWidget {
  const _CommandPaletteBody({
    required this.actions,
    required this.onSelectStatus,
  });

  final List<PaletteAction> actions;
  final ValueChanged<FriendicaStatus> onSelectStatus;

  @override
  ConsumerState<_CommandPaletteBody> createState() => _CommandPaletteBodyState();
}

class _CommandPaletteBodyState extends ConsumerState<_CommandPaletteBody> {
  final _ctrl = TextEditingController();
  List<FriendicaStatus> _ftsHits = const [];

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  Future<void> _onQueryChanged(String raw) async {
    setState(() {});
    final q = raw.trim();
    if (q.length < 2) {
      if (_ftsHits.isNotEmpty) setState(() => _ftsHits = const []);
      return;
    }
    final acc = ref.read(accountsProvider).activeAccount;
    if (acc == null) return;
    final hits = await ref.read(localDatabaseProvider).searchCachedStatuses(acc.id, q);
    if (mounted && _ctrl.text.trim() == q) {
      setState(() => _ftsHits = hits.take(6).toList());
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final q = _ctrl.text.trim().toLowerCase();
    final filtered = q.isEmpty
        ? widget.actions
        : widget.actions
            .where((a) =>
                a.title.toLowerCase().contains(q) || a.subtitle.toLowerCase().contains(q))
            .toList();

    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 14, 12, 10),
          child: Row(
            children: [
              Icon(Icons.bolt_rounded, color: cs.primary),
              const SizedBox(width: 10),
              Expanded(
                child: TextField(
                  controller: _ctrl,
                  autofocus: true,
                  onChanged: _onQueryChanged,
                  onSubmitted: (_) {
                    if (filtered.isNotEmpty) {
                      Navigator.of(context).pop();
                      filtered.first.onRun();
                    }
                  },
                  decoration: InputDecoration(
                    hintText: context.tr(
                      'Schnellstart: Kreis, Forum, Aktion oder Offline-Suche…',
                      'Quick jump: circle, forum, action, or offline search…',
                    ),
                    border: InputBorder.none,
                    enabledBorder: InputBorder.none,
                    focusedBorder: InputBorder.none,
                    filled: false,
                    isDense: true,
                  ),
                ),
              ),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
                decoration: BoxDecoration(
                  color: cs.surfaceContainerHighest,
                  borderRadius: BorderRadius.circular(6),
                ),
                child: const Text('ESC', style: TextStyle(fontSize: 10.5, fontWeight: FontWeight.w700)),
              ),
            ],
          ),
        ),
        const Divider(height: 1),
        Flexible(
          child: ListView(
            shrinkWrap: true,
            padding: const EdgeInsets.symmetric(vertical: 6),
            children: [
              if (filtered.isNotEmpty) ...[
                for (final a in filtered.take(12))
                  ListTile(
                    dense: true,
                    leading: Icon(a.icon, color: cs.primary, size: 20),
                    title: Text(a.title, style: const TextStyle(fontWeight: FontWeight.w600)),
                    subtitle: Text(a.subtitle, style: const TextStyle(fontSize: 11.5)),
                    trailing: a.badge != null
                        ? Chip(
                            label: Text(a.badge!, style: const TextStyle(fontSize: 10.5)),
                            visualDensity: VisualDensity.compact,
                          )
                        : null,
                    onTap: () {
                      Navigator.of(context).pop();
                      a.onRun();
                    },
                  ),
              ],
              if (_ftsHits.isNotEmpty) ...[
                const Divider(height: 14),
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
                  child: Text(
                    context.tr('OFFLINE-CACHE TREFFER (FTS5)', 'OFFLINE CACHE MATCHES (FTS5)'),
                    style: TextStyle(
                      fontSize: 10.5,
                      letterSpacing: 0.9,
                      fontWeight: FontWeight.w800,
                      color: cs.primary,
                    ),
                  ),
                ),
                for (final s in _ftsHits)
                  ListTile(
                    dense: true,
                    leading: const Icon(Icons.offline_bolt_outlined, size: 18),
                    title: Text(
                      s.displayStatus.effectiveTitle.isNotEmpty
                          ? s.displayStatus.effectiveTitle
                          : s.displayStatus.account.effectiveName,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(fontWeight: FontWeight.w600),
                    ),
                    subtitle: Text(
                      s.displayStatus.plainText,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                    onTap: () {
                      Navigator.of(context).pop();
                      widget.onSelectStatus(s.displayStatus);
                    },
                  ),
              ],
              if (filtered.isEmpty && _ftsHits.isEmpty)
                const Padding(
                  padding: EdgeInsets.all(24),
                  child: Center(child: Text('Keine passenden Aktionen oder Beiträge gefunden.')),
                ),
            ],
          ),
        ),
      ],
    );
  }
}
