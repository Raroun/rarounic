// SPDX-License-Identifier: AGPL-3.0-or-later

import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../app/theme.dart';
import '../../core/models/friendica_models.dart';
import '../../core/state/app_providers.dart';
import '../../shared/responsive_dialog.dart';
import '../profile/account_profile_dialog.dart';

/// Native Friendica Circles, Contacts, Directory & Scheduled Posts Manager.
class ContactsCirclesView extends ConsumerStatefulWidget {
  const ContactsCirclesView({
    super.key,
    required this.onOpenCircleStream,
    required this.onSelectStatus,
    required this.onOpenHashtag,
  });

  final ValueChanged<FriendicaCircle> onOpenCircleStream;
  final ValueChanged<FriendicaStatus> onSelectStatus;
  final ValueChanged<String> onOpenHashtag;

  @override
  ConsumerState<ContactsCirclesView> createState() => _ContactsCirclesViewState();
}

class _ContactsCirclesViewState extends ConsumerState<ContactsCirclesView>
    with SingleTickerProviderStateMixin {
  late final TabController _tabs;
  final _filterCtrl = TextEditingController();

  List<FriendicaAccount> _directory = [];
  List<FriendicaAccount> _suggestions = [];
  List<Map<String, dynamic>> _scheduled = [];
  bool _loadingExtra = false;

  @override
  void initState() {
    super.initState();
    _tabs = TabController(length: 3, vsync: this);
    _loadExtras();
  }

  @override
  void dispose() {
    _tabs.dispose();
    _filterCtrl.dispose();
    super.dispose();
  }

  Future<void> _loadExtras() async {
    final client = ref.read(apiClientProvider);
    if (client == null) return;
    setState(() => _loadingExtra = true);
    try {
      final res = await Future.wait([
        client.getDirectory(limit: 40).catchError((_) => const <FriendicaAccount>[]),
        client.getSuggestions(limit: 25).catchError((_) => const <FriendicaAccount>[]),
        client.getScheduledStatuses().catchError((_) => const <Map<String, dynamic>>[]),
      ]);
      if (mounted) {
        setState(() {
          _directory = res[0] as List<FriendicaAccount>;
          _suggestions = res[1] as List<FriendicaAccount>;
          _scheduled = res[2] as List<Map<String, dynamic>>;
        });
      }
    } finally {
      if (mounted) setState(() => _loadingExtra = false);
    }
  }

  Future<void> _createCircleDialog() async {
    final ctrl = TextEditingController();
    final name = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        insetPadding: responsiveDialogInsetPadding(ctx),
        title: const Text('Neuen Kreis erstellen'),
        content: ResponsiveDialogContent(
          size: DialogSize.compact,
          child: TextField(
            controller: ctrl,
            autofocus: true,
            decoration: const InputDecoration(labelText: 'Kreisname', hintText: 'z. B. Familie'),
            onSubmitted: (v) => Navigator.pop(ctx, v),
          ),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Abbrechen')),
          FilledButton(onPressed: () => Navigator.pop(ctx, ctrl.text), child: const Text('Erstellen')),
        ],
      ),
    );
    if (name == null || name.trim().isEmpty) return;
    final client = ref.read(apiClientProvider);
    if (client == null) return;
    await client.createCircle(name.trim());
    ref.invalidate(listsProvider);
    ref.invalidate(circlesWithMembersProvider);
  }

  Future<void> _renameCircleDialog(FriendicaCircle c) async {
    final ctrl = TextEditingController(text: c.name);
    final next = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        insetPadding: responsiveDialogInsetPadding(ctx),
        title: const Text('Kreis umbenennen'),
        content: ResponsiveDialogContent(
          size: DialogSize.compact,
          child: TextField(
            controller: ctrl,
            autofocus: true,
            decoration: const InputDecoration(labelText: 'Neuer Kreisname'),
            onSubmitted: (v) => Navigator.pop(ctx, v),
          ),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Abbrechen')),
          FilledButton(onPressed: () => Navigator.pop(ctx, ctrl.text), child: const Text('Speichern')),
        ],
      ),
    );
    if (next == null || next.trim().isEmpty || next.trim() == c.name) return;
    final client = ref.read(apiClientProvider);
    if (client == null) return;
    await client.renameCircle(c.gid.toString(), next.trim());
    ref.invalidate(listsProvider);
    ref.invalidate(circlesWithMembersProvider);
  }

  Future<void> _deleteCircle(FriendicaCircle c) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('Kreis „${c.name}“ löschen?'),
        content: const Text('Kontakte selbst bleiben erhalten, nur der Kreis wird entfernt.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Abbrechen')),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Löschen')),
        ],
      ),
    );
    if (ok != true) return;
    final client = ref.read(apiClientProvider);
    if (client == null) return;
    await client.deleteCircle(c.gid.toString());
    ref.invalidate(listsProvider);
    ref.invalidate(circlesWithMembersProvider);
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final circlesAsync = ref.watch(circlesWithMembersProvider);

    return Column(
      children: [
        Container(
          width: double.infinity,
          height: RarounicTheme.topBarHeight,
          padding: const EdgeInsets.fromLTRB(18, 0, 14, 0),
          decoration: BoxDecoration(
            color: Theme.of(context).cardTheme.color,
            border: Border(bottom: BorderSide(color: cs.outlineVariant.withValues(alpha: 0.6))),
          ),
          child: Row(
            children: [
              Container(
                padding: const EdgeInsets.all(7),
                decoration: BoxDecoration(
                  color: cs.primary.withValues(alpha: 0.14),
                  borderRadius: BorderRadius.circular(9),
                ),
                child: Icon(Icons.groups_rounded, color: cs.primary, size: 18),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  'Kreise, Kontakte & Geplante Posts',
                  style: Theme.of(context)
                      .textTheme
                      .titleMedium
                      ?.copyWith(fontWeight: FontWeight.w800),
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              FilledButton.icon(
                onPressed: _createCircleDialog,
                icon: const Icon(Icons.add_rounded, size: 17),
                label: const Text('Neuer Kreis'),
              ),
              const SizedBox(width: 4),
              IconButton(
                tooltip: 'Aktualisieren',
                onPressed: () {
                  ref.invalidate(circlesWithMembersProvider);
                  ref.invalidate(listsProvider);
                  _loadExtras();
                },
                icon: const Icon(Icons.refresh_rounded),
              ),
            ],
          ),
        ),
        Container(
          width: double.infinity,
          decoration: BoxDecoration(
            color: Theme.of(context).cardTheme.color?.withValues(alpha: 0.65),
            border: Border(bottom: BorderSide(color: cs.outlineVariant.withValues(alpha: 0.45))),
          ),
          child: TabBar(
            controller: _tabs,
            tabs: [
              const Tab(icon: Icon(Icons.donut_large_rounded), text: 'Kreise & Kontakte'),
              const Tab(icon: Icon(Icons.explore_outlined), text: 'Entdecken & Verzeichnis'),
              Tab(
                icon: const Icon(Icons.schedule_send_outlined),
                text: 'Geplant (${_scheduled.length})',
              ),
            ],
          ),
        ),
        Expanded(
          child: TabBarView(
            controller: _tabs,
            children: [
              // Tab 1: Circles & Members
              circlesAsync.when(
                loading: () => const Center(child: CircularProgressIndicator()),
                error: (e, _) => Center(child: Text('Fehler: $e')),
                data: (circles) {
                  final q = _filterCtrl.text.trim().toLowerCase();
                  return Center(
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 900),
                      child: ListView(
                        padding: const EdgeInsets.all(16),
                        children: [
                          TextField(
                            controller: _filterCtrl,
                            onChanged: (_) => setState(() {}),
                            decoration: const InputDecoration(
                              hintText: 'Kontakte oder Kreise filtern…',
                              prefixIcon: Icon(Icons.search_rounded),
                              isDense: true,
                            ),
                          ),
                          const SizedBox(height: 12),
                          for (final c in circles)
                            Card(
                              margin: const EdgeInsets.only(bottom: 10),
                              child: ExpansionTile(
                                leading: CircleAvatar(
                                  backgroundColor: cs.primary.withValues(alpha: 0.14),
                                  child: Icon(Icons.donut_large_rounded, color: cs.primary, size: 19),
                                ),
                                title: Text(
                                  '${c.name} (${c.members.length})',
                                  style: const TextStyle(fontWeight: FontWeight.w700),
                                ),
                                trailing: Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    TextButton.icon(
                                      onPressed: () => widget.onOpenCircleStream(c),
                                      icon: const Icon(Icons.dynamic_feed_rounded, size: 16),
                                      label: const Text('Stream'),
                                    ),
                                    IconButton(
                                      tooltip: 'Umbenennen',
                                      icon: const Icon(Icons.edit_outlined, size: 18),
                                      onPressed: () => _renameCircleDialog(c),
                                    ),
                                    IconButton(
                                      tooltip: 'Löschen',
                                      icon: const Icon(Icons.delete_outline, size: 18),
                                      onPressed: () => _deleteCircle(c),
                                    ),
                                  ],
                                ),
                                children: c.members
                                    .where((m) =>
                                        q.isEmpty ||
                                        m.name.toLowerCase().contains(q) ||
                                        m.screenName.toLowerCase().contains(q))
                                    .map(
                                      (m) => ListTile(
                                        dense: true,
                                        leading: CircleAvatar(
                                          radius: 16,
                                          backgroundImage: m.avatarUrl.isNotEmpty
                                              ? CachedNetworkImageProvider(m.avatarUrl)
                                              : null,
                                          child: m.avatarUrl.isEmpty
                                              ? const Icon(Icons.person, size: 16)
                                              : null,
                                        ),
                                        title: Text(m.name),
                                        subtitle: Text(
                                            '@${m.screenName}${m.network.isNotEmpty ? " • ${m.network}" : ""}'),
                                      ),
                                    )
                                    .toList(),
                              ),
                            ),
                        ],
                      ),
                    ),
                  );
                },
              ),

              // Tab 2: Directory & Suggestions
              _loadingExtra
                  ? const Center(child: CircularProgressIndicator())
                  : Center(
                      child: ConstrainedBox(
                        constraints: const BoxConstraints(maxWidth: 900),
                        child: ListView(
                          padding: const EdgeInsets.all(16),
                          children: [
                            if (_suggestions.isNotEmpty) ...[
                              const Text(
                                'Kontaktvorschläge',
                                style: TextStyle(fontWeight: FontWeight.w800, fontSize: 15),
                              ),
                              const SizedBox(height: 8),
                              for (final acc in _suggestions) _accountRow(acc),
                              const SizedBox(height: 18),
                            ],
                            const Text(
                              'Verzeichnis',
                              style: TextStyle(fontWeight: FontWeight.w800, fontSize: 15),
                            ),
                            const SizedBox(height: 8),
                            for (final acc in _directory) _accountRow(acc),
                          ],
                        ),
                      ),
                    ),

              // Tab 3: Scheduled Statuses
              _scheduled.isEmpty
                  ? const Center(child: Text('Keine geplanten Beiträge vorhanden.'))
                  : Center(
                      child: ConstrainedBox(
                        constraints: const BoxConstraints(maxWidth: 840),
                        child: ListView.builder(
                          padding: const EdgeInsets.all(16),
                          itemCount: _scheduled.length,
                          itemBuilder: (context, idx) {
                            final item = _scheduled[idx];
                            final id = item['id']?.toString() ?? '';
                            final at = item['scheduled_at']?.toString() ?? '';
                            final params = item['params'] as Map<String, dynamic>? ?? const {};
                            final text = params['text']?.toString() ?? '';
                            return Card(
                              margin: const EdgeInsets.only(bottom: 10),
                              child: ListTile(
                                leading: Icon(Icons.schedule_send_rounded, color: cs.primary),
                                title: Text(text.isNotEmpty ? text : '(Medienbeitrag)',
                                    maxLines: 3, overflow: TextOverflow.ellipsis),
                                subtitle: Text('Geplant für: $at'),
                                trailing: IconButton(
                                  tooltip: 'Geplanten Beitrag abbrechen',
                                  icon: const Icon(Icons.delete_outline_rounded),
                                  onPressed: () async {
                                    final client = ref.read(apiClientProvider);
                                    if (client == null || id.isEmpty) return;
                                    await client.deleteScheduledStatus(id);
                                    _loadExtras();
                                  },
                                ),
                              ),
                            );
                          },
                        ),
                      ),
                    ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _accountRow(FriendicaAccount acc) {
    return Card(
      margin: const EdgeInsets.only(bottom: 8),
      child: ListTile(
        leading: CircleAvatar(
          backgroundImage:
              acc.avatar.isNotEmpty ? CachedNetworkImageProvider(acc.avatar) : null,
          child: acc.avatar.isEmpty ? const Icon(Icons.person) : null,
        ),
        title: Text(acc.effectiveName, style: const TextStyle(fontWeight: FontWeight.w700)),
        subtitle: Text('@${acc.acct}'),
        trailing: const Icon(Icons.chevron_right_rounded),
        onTap: () => showAccountProfile(
          context,
          acc,
          onSelectStatus: widget.onSelectStatus,
          onOpenHashtag: widget.onOpenHashtag,
        ),
      ),
    );
  }
}
