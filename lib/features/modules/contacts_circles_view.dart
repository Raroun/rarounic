// SPDX-License-Identifier: AGPL-3.0-or-later

import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../app/theme.dart';
import '../../core/l10n/app_l10n.dart';
import '../../core/models/friendica_models.dart';
import '../../core/state/app_providers.dart';
import '../../shared/responsive_dialog.dart';
import '../profile/account_profile_dialog.dart';

enum _AddFilterMode { notInThisCircle, uncategorized, all }

/// Native Friendica Circles, Contacts, Directory & Scheduled Posts Manager.
///
/// Features a full interactive Circle Workbench:
/// - Master-Detail split view on desktop (horizontal circle pills on mobile)
/// - Multi-select circles for bulk deletion
/// - Multi-select circle members to batch-remove, batch-copy, or batch-move
///   between circles in single API calls
/// - Spacious multi-select "Add People to Circle" dialog with full following
///   sync, live search, and "Not in any circle" filter
class ContactsCirclesView extends ConsumerStatefulWidget {
  const ContactsCirclesView({
    super.key,
    required this.onOpenCircleStream,
    this.onAddCircleToDeck,
    required this.onSelectStatus,
    required this.onOpenHashtag,
  });

  final ValueChanged<FriendicaCircle> onOpenCircleStream;
  final ValueChanged<FriendicaCircle>? onAddCircleToDeck;
  final ValueChanged<FriendicaStatus> onSelectStatus;
  final ValueChanged<String> onOpenHashtag;

  @override
  ConsumerState<ContactsCirclesView> createState() => _ContactsCirclesViewState();
}

class _ContactsCirclesViewState extends ConsumerState<ContactsCirclesView>
    with SingleTickerProviderStateMixin {
  late final TabController _tabs;
  final _memberSearchCtrl = TextEditingController();

  // Circle workbench state
  int? _selectedCircleGid;
  bool _circleBulkMode = false;
  final Set<int> _selectedCircleGids = {};
  final Set<int> _selectedMemberCids = {};
  bool _sortAscending = true;
  bool _busy = false;
  String? _busyMessage;

  // Cached full following list for fast "Add people" dialog
  List<FriendicaAccount>? _cachedFollowing;

  // Extra tabs state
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
    _memberSearchCtrl.dispose();
    super.dispose();
  }

  void _refreshCircles() {
    ref.invalidate(circlesWithMembersProvider);
    ref.invalidate(listsProvider);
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

  Future<void> _runMutation(String message, Future<void> Function() action) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _busyMessage = message;
    });
    try {
      await action();
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(context.tr('Fehler: $e', 'Error: $e'))),
        );
      }
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
          _busyMessage = null;
        });
      }
    }
  }

  // ---------------------------------------------------------------------------
  // Circle CRUD & Bulk Circle Deletion
  // ---------------------------------------------------------------------------

  Future<void> _createCircleDialog() async {
    final ctrl = TextEditingController();
    String? name;
    try {
      name = await showDialog<String>(
        context: context,
        builder: (ctx) => AlertDialog(
          insetPadding: responsiveDialogInsetPadding(ctx),
          title: Text(ctx.tr('Neuen Kreis erstellen', 'Create new circle')),
          content: ResponsiveDialogContent(
            size: DialogSize.compact,
            child: TextField(
              controller: ctrl,
              autofocus: true,
              decoration: InputDecoration(
                labelText: ctx.tr('Kreisname', 'Circle name'),
                hintText: ctx.tr('z. B. Familie, Fotografie, Lokal…', 'e.g. Family, Photography, Local…'),
              ),
              onSubmitted: (v) => Navigator.pop(ctx, v),
            ),
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx), child: Text(ctx.tr('Abbrechen', 'Cancel'))),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, ctrl.text),
              child: Text(ctx.tr('Erstellen', 'Create')),
            ),
          ],
        ),
      );
    } finally {
      ctrl.dispose();
    }
    if (name == null || name.trim().isEmpty) return;
    final client = ref.read(apiClientProvider);
    if (client == null) return;
    final clean = name.trim();
    await _runMutation(
      AppL10n.tr('Erstelle Kreis „$clean“…', 'Creating circle "$clean"…'),
      () async {
        await client.createCircle(clean);
        _refreshCircles();
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text(context.tr('Kreis „$clean“ erstellt.', 'Circle "$clean" created.'))),
          );
        }
      },
    );
  }

  Future<void> _renameCircleDialog(FriendicaCircle c) async {
    final ctrl = TextEditingController(text: c.name);
    String? next;
    try {
      next = await showDialog<String>(
        context: context,
        builder: (ctx) => AlertDialog(
          insetPadding: responsiveDialogInsetPadding(ctx),
          title: Text(ctx.tr('Kreis umbenennen', 'Rename circle')),
          content: ResponsiveDialogContent(
            size: DialogSize.compact,
            child: TextField(
              controller: ctrl,
              autofocus: true,
              decoration: InputDecoration(labelText: ctx.tr('Neuer Kreisname', 'New circle name')),
              onSubmitted: (v) => Navigator.pop(ctx, v),
            ),
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx), child: Text(ctx.tr('Abbrechen', 'Cancel'))),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, ctrl.text),
              child: Text(ctx.tr('Speichern', 'Save')),
            ),
          ],
        ),
      );
    } finally {
      ctrl.dispose();
    }
    if (next == null || next.trim().isEmpty || next.trim() == c.name) return;
    final client = ref.read(apiClientProvider);
    if (client == null) return;
    final clean = next.trim();
    await _runMutation(
      AppL10n.tr('Benenne Kreis um…', 'Renaming circle…'),
      () async {
        await client.renameCircle(c.gid.toString(), clean);
        _refreshCircles();
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text(context.tr('Kreis in „$clean“ umbenannt.', 'Circle renamed to "$clean".'))),
          );
        }
      },
    );
  }

  Future<void> _deleteCircles(List<FriendicaCircle> targets) async {
    if (targets.isEmpty) return;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        insetPadding: responsiveDialogInsetPadding(ctx),
        title: Text(
          targets.length == 1
              ? ctx.tr('Kreis „${targets.first.name}“ löschen?', 'Delete circle "${targets.first.name}"?')
              : ctx.tr('${targets.length} Kreise löschen?', 'Delete ${targets.length} circles?'),
        ),
        content: ResponsiveDialogContent(
          size: DialogSize.compact,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                ctx.tr(
                  'Deine Kontakte selbst bleiben vollständig erhalten — es werden nur die ausgewählten Kreise entfernt.',
                  'Your contacts themselves remain completely intact — only the selected circles will be removed.',
                ),
              ),
              if (targets.length > 1) ...[
                const SizedBox(height: 10),
                Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  children: targets
                      .map(
                        (c) => Chip(
                          visualDensity: VisualDensity.compact,
                          label: Text('${c.name} (${c.members.length})'),
                        ),
                      )
                      .toList(),
                ),
              ],
            ],
          ),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: Text(ctx.tr('Abbrechen', 'Cancel'))),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: Theme.of(ctx).colorScheme.error),
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(
              targets.length == 1
                  ? ctx.tr('Löschen', 'Delete')
                  : ctx.tr('${targets.length} Kreise löschen', 'Delete ${targets.length} circles'),
            ),
          ),
        ],
      ),
    );
    if (ok != true) return;
    final client = ref.read(apiClientProvider);
    if (client == null) return;

    await _runMutation(
      targets.length == 1
          ? AppL10n.tr('Lösche Kreis „${targets.first.name}“…', 'Deleting circle "${targets.first.name}"…')
          : AppL10n.tr('Lösche ${targets.length} Kreise…', 'Deleting ${targets.length} circles…'),
      () async {
        for (final c in targets) {
          await client.deleteCircle(c.gid.toString());
        }
        final deletedGids = targets.map((c) => c.gid).toSet();
        if (mounted) {
          setState(() {
            _selectedCircleGids.removeAll(deletedGids);
            if (_selectedCircleGid != null && deletedGids.contains(_selectedCircleGid)) {
              _selectedCircleGid = null;
              _selectedMemberCids.clear();
            }
            if (_selectedCircleGids.isEmpty) _circleBulkMode = false;
          });
        }
        _refreshCircles();
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text(
                targets.length == 1
                    ? context.tr('Kreis „${targets.first.name}“ gelöscht.', 'Circle "${targets.first.name}" deleted.')
                    : context.tr('${targets.length} Kreise gelöscht.', '${targets.length} circles deleted.'),
              ),
            ),
          );
        }
      },
    );
  }

  // ---------------------------------------------------------------------------
  // Member Management: Remove, Copy, Move & Add People
  // ---------------------------------------------------------------------------

  Future<void> _removeMembers(
    FriendicaCircle circle,
    List<CircleContact> members, {
    bool confirm = true,
  }) async {
    if (members.isEmpty) return;
    if (confirm) {
      final ok = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          insetPadding: responsiveDialogInsetPadding(ctx),
          title: Text(
            members.length == 1
                ? ctx.tr('Kontakt aus „${circle.name}“ entfernen?', 'Remove contact from "${circle.name}"?')
                : ctx.tr('${members.length} Personen aus „${circle.name}“ entfernen?', 'Remove ${members.length} people from "${circle.name}"?'),
          ),
          content: ResponsiveDialogContent(
            size: DialogSize.compact,
            child: Text(
              members.length == 1
                  ? ctx.tr(
                      '„${members.first.name}“ wird nur aus dem Kreis „${circle.name}“ entfernt. Du folgst der Person weiterhin.',
                      '"${members.first.name}" will only be removed from the circle "${circle.name}". You will continue following this person.',
                    )
                  : ctx.tr(
                      'Die ${members.length} ausgewählten Personen werden aus „${circle.name}“ entfernt. Deine Freundschaften/Follows bleiben bestehen.',
                      'The ${members.length} selected people will be removed from "${circle.name}". Your friendships/follows remain intact.',
                    ),
            ),
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx, false), child: Text(ctx.tr('Abbrechen', 'Cancel'))),
            FilledButton(
              style: FilledButton.styleFrom(backgroundColor: Theme.of(ctx).colorScheme.error),
              onPressed: () => Navigator.pop(ctx, true),
              child: Text(ctx.tr('Entfernen', 'Remove')),
            ),
          ],
        ),
      );
      if (ok != true) return;
    }

    final client = ref.read(apiClientProvider);
    if (client == null) return;
    final ids = members.map((m) => m.cid.toString()).toList();
    await _runMutation(
      AppL10n.tr('Entferne ${ids.length} Person(en) aus „${circle.name}“…', 'Removing ${ids.length} person(s) from "${circle.name}"…'),
      () async {
        await client.removeAccountsFromCircle(circle.gid.toString(), ids);
        if (mounted) {
          setState(() {
            for (final m in members) {
              _selectedMemberCids.remove(m.cid);
            }
          });
        }
        _refreshCircles();
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text(
                members.length == 1
                    ? context.tr('„${members.first.name}“ aus „${circle.name}“ entfernt.', '"${members.first.name}" removed from "${circle.name}".')
                    : context.tr('${members.length} Personen aus „${circle.name}“ entfernt.', '${members.length} people removed from "${circle.name}".'),
              ),
            ),
          );
        }
      },
    );
  }

  Future<void> _copyOrMoveMembers({
    required FriendicaCircle sourceCircle,
    required List<FriendicaCircle> allCircles,
    required List<CircleContact> members,
    required bool move,
  }) async {
    if (members.isEmpty) return;
    final targets = allCircles.where((c) => c.gid != sourceCircle.gid).toList();
    if (targets.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            context.tr(
              'Erstelle zuerst einen weiteren Kreis als Ziel.',
              'Create another circle as a target first.',
            ),
          ),
        ),
      );
      return;
    }

    FriendicaCircle chosen = targets.first;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setLocal) => AlertDialog(
          insetPadding: responsiveDialogInsetPadding(ctx),
          title: Text(
            move
                ? ctx.tr('${members.length} Person(en) in anderen Kreis verschieben', 'Move ${members.length} person(s) to another circle')
                : ctx.tr('${members.length} Person(en) in anderen Kreis kopieren', 'Copy ${members.length} person(s) to another circle'),
          ),
          content: ResponsiveDialogContent(
            size: DialogSize.compact,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(
                  move
                      ? ctx.tr(
                          'Ausgewählte Personen werden zum Ziel-Kreis hinzugefügt und aus „${sourceCircle.name}“ entfernt.',
                          'Selected people will be added to the target circle and removed from "${sourceCircle.name}".',
                        )
                      : ctx.tr(
                          'Ausgewählte Personen werden zusätzlich zum Ziel-Kreis hinzugefügt (bleiben auch in „${sourceCircle.name}“).',
                          'Selected people will also be added to the target circle (and remain in "${sourceCircle.name}").',
                        ),
                  style: Theme.of(ctx).textTheme.bodySmall,
                ),
                const SizedBox(height: 12),
                DropdownButtonFormField<FriendicaCircle>(
                  initialValue: chosen,
                  isExpanded: true,
                  decoration: InputDecoration(
                    labelText: ctx.tr('Ziel-Kreis', 'Target circle'),
                    prefixIcon: const Icon(Icons.donut_large_rounded),
                  ),
                  items: targets
                      .map(
                        (c) => DropdownMenuItem(
                          value: c,
                          child: Text('${c.name} (${c.members.length})'),
                        ),
                      )
                      .toList(),
                  onChanged: (v) {
                    if (v != null) setLocal(() => chosen = v);
                  },
                ),
              ],
            ),
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx, false), child: Text(ctx.tr('Abbrechen', 'Cancel'))),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: Text(move ? ctx.tr('Verschieben', 'Move') : ctx.tr('Kopieren', 'Copy')),
            ),
          ],
        ),
      ),
    );

    if (confirmed != true) return;
    final client = ref.read(apiClientProvider);
    if (client == null) return;
    final ids = members.map((m) => m.cid.toString()).toList();

    await _runMutation(
      move
          ? AppL10n.tr('Verschiebe ${ids.length} Person(en) nach „${chosen.name}“…', 'Moving ${ids.length} person(s) to "${chosen.name}"…')
          : AppL10n.tr('Kopiere ${ids.length} Person(en) nach „${chosen.name}“…', 'Copying ${ids.length} person(s) to "${chosen.name}"…'),
      () async {
        await client.addAccountsToCircle(chosen.gid.toString(), ids);
        if (move) {
          await client.removeAccountsFromCircle(sourceCircle.gid.toString(), ids);
        }
        if (mounted) {
          setState(() => _selectedMemberCids.clear());
        }
        _refreshCircles();
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text(
                move
                    ? context.tr(
                        '${members.length} Person(en) von „${sourceCircle.name}“ nach „${chosen.name}“ verschoben.',
                        '${members.length} person(s) moved from "${sourceCircle.name}" to "${chosen.name}".',
                      )
                    : context.tr(
                        '${members.length} Person(en) zu „${chosen.name}“ hinzugefügt.',
                        '${members.length} person(s) added to "${chosen.name}".',
                      ),
              ),
            ),
          );
        }
      },
    );
  }

  Future<void> _openAddMembersDialog(
    FriendicaCircle circle,
    List<FriendicaCircle> allCircles,
  ) async {
    final client = ref.read(apiClientProvider);
    final active = ref.read(accountsProvider).activeAccount;
    if (client == null) return;

    final selectedIds = await showDialog<List<String>>(
      context: context,
      builder: (ctx) => _AddMembersToCircleDialog(
        circle: circle,
        allCircles: allCircles,
        cachedFollowing: _cachedFollowing,
        onLoadFollowing: () async {
          final accId = active?.accountId ?? '';
          final list = await client.getAllFollowing(accId);
          _cachedFollowing = list;
          return list;
        },
      ),
    );

    if (selectedIds == null || selectedIds.isEmpty) return;
    await _runMutation(
      AppL10n.tr(
        'Füge ${selectedIds.length} Person(en) zu „${circle.name}“ hinzu…',
        'Adding ${selectedIds.length} person(s) to "${circle.name}"…',
      ),
      () async {
        await client.addAccountsToCircle(circle.gid.toString(), selectedIds);
        _refreshCircles();
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text(
                context.tr(
                  '${selectedIds.length} Person(en) zu „${circle.name}“ hinzugefügt.',
                  '${selectedIds.length} person(s) added to "${circle.name}".',
                ),
              ),
            ),
          );
        }
      },
    );
  }

  Future<void> _openMemberProfile(CircleContact member) async {
    final client = ref.read(apiClientProvider);
    FriendicaAccount account = FriendicaAccount(
      id: member.cid.toString(),
      username: member.screenName.split('@').first,
      acct: member.screenName,
      displayName: member.name,
      avatar: member.avatarUrl,
      url: member.profileUrl,
    );
    if (client != null && member.cid > 0) {
      try {
        account = await client.getAccount(member.cid.toString());
      } catch (_) {}
    }
    if (!mounted) return;
    await showAccountProfile(
      context,
      account,
      onSelectStatus: widget.onSelectStatus,
      onOpenHashtag: widget.onOpenHashtag,
    );
  }

  // ---------------------------------------------------------------------------
  // Build
  // ---------------------------------------------------------------------------

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final circlesAsync = ref.watch(circlesWithMembersProvider);
    final isWideScreen = MediaQuery.sizeOf(context).width >= 820;

    return Column(
      children: [
        if (isWideScreen)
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
                    context.tr(
                      'Kreise, Kontakte & Geplante Posts',
                      'Circles, Contacts & Scheduled Posts',
                    ),
                    style: Theme.of(context)
                        .textTheme
                        .titleMedium
                        ?.copyWith(fontWeight: FontWeight.w800),
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                FilledButton.icon(
                  onPressed: _busy ? null : _createCircleDialog,
                  icon: const Icon(Icons.add_rounded, size: 17),
                  label: Text(context.tr('Neuer Kreis', 'New circle')),
                ),
                const SizedBox(width: 4),
                IconButton(
                  tooltip: context.tr('Aktualisieren', 'Refresh'),
                  onPressed: _busy
                      ? null
                      : () {
                          _cachedFollowing = null;
                          _refreshCircles();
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
            tabs: isWideScreen
                ? [
                    Tab(
                      icon: const Icon(Icons.donut_large_rounded),
                      text: context.tr('Kreise & Kontakte', 'Circles & Contacts'),
                    ),
                    Tab(
                      icon: const Icon(Icons.explore_outlined),
                      text: context.tr('Entdecken & Verzeichnis', 'Discover & Directory'),
                    ),
                    Tab(
                      icon: const Icon(Icons.schedule_send_outlined),
                      text: context.tr('Geplant (${_scheduled.length})', 'Scheduled (${_scheduled.length})'),
                    ),
                  ]
                : [
                    Tab(height: 40, text: context.tr('Kreise', 'Circles')),
                    Tab(height: 40, text: context.tr('Entdecken', 'Discover')),
                    Tab(
                      height: 40,
                      text: context.tr('Geplant (${_scheduled.length})', 'Scheduled (${_scheduled.length})'),
                    ),
                  ],
          ),
        ),
        if (_busy)
          Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const LinearProgressIndicator(minHeight: 3),
              if (_busyMessage != null)
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
                  color: cs.primaryContainer.withValues(alpha: 0.3),
                  child: Text(
                    _busyMessage!,
                    style: TextStyle(fontSize: 12, color: cs.primary, fontWeight: FontWeight.w600),
                  ),
                ),
            ],
          ),
        Expanded(
          child: TabBarView(
            controller: _tabs,
            children: [
              // Tab 1: Pro Circles & Members Workbench
              circlesAsync.when(
                loading: () => const Center(child: CircularProgressIndicator()),
                error: (e, _) => Center(child: Text(context.tr('Fehler: $e', 'Error: $e'))),
                data: (circles) => _buildCirclesWorkbench(context, circles),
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
                              Text(
                                context.tr('Kontaktvorschläge', 'Suggested contacts'),
                                style: const TextStyle(fontWeight: FontWeight.w800, fontSize: 15),
                              ),
                              const SizedBox(height: 8),
                              for (final acc in _suggestions) _accountRow(acc),
                              const SizedBox(height: 18),
                            ],
                            Text(
                              context.tr('Verzeichnis', 'Directory'),
                              style: const TextStyle(fontWeight: FontWeight.w800, fontSize: 15),
                            ),
                            const SizedBox(height: 8),
                            for (final acc in _directory) _accountRow(acc),
                          ],
                        ),
                      ),
                    ),

              // Tab 3: Scheduled Statuses
              _scheduled.isEmpty
                  ? Center(
                      child: Text(
                        context.tr('Keine geplanten Beiträge vorhanden.', 'No scheduled posts.'),
                      ),
                    )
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
                                title: Text(
                                  text.isNotEmpty
                                      ? text
                                      : context.tr('(Medienbeitrag)', '(Media post)'),
                                  maxLines: 3,
                                  overflow: TextOverflow.ellipsis,
                                ),
                                subtitle: Text(context.tr('Geplant für: $at', 'Scheduled for: $at')),
                                trailing: IconButton(
                                  tooltip: context.tr('Geplanten Beitrag abbrechen', 'Cancel scheduled post'),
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

  Widget _buildCirclesWorkbench(BuildContext context, List<FriendicaCircle> circles) {
    final cs = Theme.of(context).colorScheme;
    if (circles.isEmpty) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.donut_large_rounded, size: 52, color: cs.onSurfaceVariant.withValues(alpha: 0.5)),
            const SizedBox(height: 12),
            Text(context.tr('Du hast noch keine Kreise angelegt.', 'You haven\'t created any circles yet.')),
            const SizedBox(height: 12),
            FilledButton.icon(
              onPressed: _createCircleDialog,
              icon: const Icon(Icons.add_rounded),
              label: Text(context.tr('Ersten Kreis erstellen', 'Create first circle')),
            ),
          ],
        ),
      );
    }

    // Resolve active circle safely
    final FriendicaCircle activeCircle = circles.firstWhere(
      (c) => c.gid == _selectedCircleGid,
      orElse: () => circles.first,
    );

    // Prune stale selected member IDs not belonging to activeCircle
    final validCids = activeCircle.members.map((m) => m.cid).toSet();
    _selectedMemberCids.removeWhere((id) => !validCids.contains(id));

    return LayoutBuilder(
      builder: (context, constraints) {
        final isWide = constraints.maxWidth >= 820;

        if (isWide) {
          return Row(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              SizedBox(
                width: 300,
                child: _buildDesktopCircleSidebar(context, circles, activeCircle),
              ),
              VerticalDivider(width: 1, color: cs.outlineVariant.withValues(alpha: 0.6)),
              Expanded(
                child: _buildCircleDetailPane(context, activeCircle, circles, isWide: true),
              ),
            ],
          );
        }

        // Mobile / narrow layout: horizontal circle selector strip + full-width workbench
        return Column(
          children: [
            _buildMobileCircleStrip(context, circles, activeCircle),
            Divider(height: 1, color: cs.outlineVariant.withValues(alpha: 0.5)),
            Expanded(
              child: _buildCircleDetailPane(context, activeCircle, circles, isWide: false),
            ),
          ],
        );
      },
    );
  }

  Widget _buildDesktopCircleSidebar(
    BuildContext context,
    List<FriendicaCircle> circles,
    FriendicaCircle activeCircle,
  ) {
    final cs = Theme.of(context).colorScheme;
    final selectedCircles =
        circles.where((c) => _selectedCircleGids.contains(c.gid)).toList();

    return Container(
      color: Theme.of(context).cardTheme.color?.withValues(alpha: 0.35),
      child: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(14, 10, 10, 8),
            child: Row(
              children: [
                Text(
                  context.tr('Deine Kreise (${circles.length})', 'Your circles (${circles.length})'),
                  style: const TextStyle(fontWeight: FontWeight.w800, fontSize: 13.5),
                ),
                const Spacer(),
                TextButton.icon(
                  style: TextButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                    padding: const EdgeInsets.symmetric(horizontal: 8),
                  ),
                  onPressed: () => setState(() {
                    _circleBulkMode = !_circleBulkMode;
                    if (!_circleBulkMode) _selectedCircleGids.clear();
                  }),
                  icon: Icon(
                    _circleBulkMode ? Icons.close_rounded : Icons.checklist_rounded,
                    size: 16,
                  ),
                  label: Text(
                    _circleBulkMode ? context.tr('Fertig', 'Done') : context.tr('Mehrere', 'Select'),
                    style: const TextStyle(fontSize: 12),
                  ),
                ),
              ],
            ),
          ),
          if (_circleBulkMode)
            Container(
              width: double.infinity,
              margin: const EdgeInsets.fromLTRB(10, 0, 10, 8),
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
              decoration: BoxDecoration(
                color: cs.errorContainer.withValues(alpha: 0.35),
                borderRadius: BorderRadius.circular(10),
                border: Border.all(color: cs.error.withValues(alpha: 0.35)),
              ),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      context.tr('${selectedCircles.length} ausgewählt', '${selectedCircles.length} selected'),
                      style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600),
                    ),
                  ),
                  FilledButton.tonalIcon(
                    style: FilledButton.styleFrom(
                      backgroundColor: cs.errorContainer,
                      foregroundColor: cs.onErrorContainer,
                      visualDensity: VisualDensity.compact,
                      padding: const EdgeInsets.symmetric(horizontal: 10),
                    ),
                    onPressed: selectedCircles.isEmpty || _busy
                        ? null
                        : () => _deleteCircles(selectedCircles),
                    icon: const Icon(Icons.delete_outline_rounded, size: 15),
                    label: Text(context.tr('Löschen', 'Delete'), style: const TextStyle(fontSize: 12)),
                  ),
                ],
              ),
            ),
          Expanded(
            child: ListView.builder(
              padding: const EdgeInsets.fromLTRB(8, 0, 8, 12),
              itemCount: circles.length,
              itemBuilder: (ctx, idx) {
                final c = circles[idx];
                final isActive = c.gid == activeCircle.gid;
                final isChecked = _selectedCircleGids.contains(c.gid);
                return Padding(
                  padding: const EdgeInsets.only(bottom: 4),
                  child: Material(
                    color: isActive
                        ? cs.primaryContainer.withValues(alpha: 0.42)
                        : Colors.transparent,
                    borderRadius: BorderRadius.circular(12),
                    child: InkWell(
                      borderRadius: BorderRadius.circular(12),
                      onTap: () {
                        if (_circleBulkMode) {
                          setState(() {
                            if (isChecked) {
                              _selectedCircleGids.remove(c.gid);
                            } else {
                              _selectedCircleGids.add(c.gid);
                            }
                          });
                        } else {
                          setState(() {
                            _selectedCircleGid = c.gid;
                            _selectedMemberCids.clear();
                          });
                        }
                      },
                      child: Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 10),
                        child: Row(
                          children: [
                            if (_circleBulkMode)
                              Checkbox(
                                visualDensity: VisualDensity.compact,
                                value: isChecked,
                                onChanged: (v) => setState(() {
                                  if (v == true) {
                                    _selectedCircleGids.add(c.gid);
                                  } else {
                                    _selectedCircleGids.remove(c.gid);
                                  }
                                }),
                              )
                            else
                              CircleAvatar(
                                radius: 16,
                                backgroundColor: isActive
                                    ? cs.primary.withValues(alpha: 0.22)
                                    : cs.surfaceContainerHighest,
                                child: Icon(
                                  Icons.donut_large_rounded,
                                  size: 16,
                                  color: isActive ? cs.primary : cs.onSurfaceVariant,
                                ),
                              ),
                            const SizedBox(width: 10),
                            Expanded(
                              child: Text(
                                c.name,
                                style: TextStyle(
                                  fontWeight: isActive ? FontWeight.w800 : FontWeight.w600,
                                  fontSize: 13.5,
                                ),
                                overflow: TextOverflow.ellipsis,
                              ),
                            ),
                            Container(
                              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                              decoration: BoxDecoration(
                                color: isActive
                                    ? cs.primary.withValues(alpha: 0.18)
                                    : cs.surfaceContainerHighest.withValues(alpha: 0.7),
                                borderRadius: BorderRadius.circular(12),
                              ),
                              child: Text(
                                '${c.members.length}',
                                style: TextStyle(
                                  fontSize: 11.5,
                                  fontWeight: FontWeight.w700,
                                  color: isActive ? cs.primary : cs.onSurfaceVariant,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                );
              },
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildMobileCircleStrip(
    BuildContext context,
    List<FriendicaCircle> circles,
    FriendicaCircle activeCircle,
  ) {
    final cs = Theme.of(context).colorScheme;
    final selectedCircles =
        circles.where((c) => _selectedCircleGids.contains(c.gid)).toList();

    return Container(
      width: double.infinity,
      padding: const EdgeInsets.fromLTRB(10, 8, 10, 8),
      color: Theme.of(context).cardTheme.color?.withValues(alpha: 0.4),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: Row(
              children: [
                for (final c in circles) ...[
                  FilterChip(
                    avatar: _circleBulkMode
                        ? null
                        : Icon(
                            Icons.donut_large_rounded,
                            size: 15,
                            color: c.gid == activeCircle.gid ? cs.primary : cs.onSurfaceVariant,
                          ),
                    label: Text('${c.name} (${c.members.length})'),
                    selected: _circleBulkMode
                        ? _selectedCircleGids.contains(c.gid)
                        : c.gid == activeCircle.gid,
                    onSelected: (_) {
                      if (_circleBulkMode) {
                        setState(() {
                          if (_selectedCircleGids.contains(c.gid)) {
                            _selectedCircleGids.remove(c.gid);
                          } else {
                            _selectedCircleGids.add(c.gid);
                          }
                        });
                      } else {
                        setState(() {
                          _selectedCircleGid = c.gid;
                          _selectedMemberCids.clear();
                        });
                      }
                    },
                  ),
                  const SizedBox(width: 6),
                ],
                ActionChip(
                  avatar: Icon(
                    _circleBulkMode ? Icons.close_rounded : Icons.checklist_rounded,
                    size: 15,
                  ),
                  label: Text(
                    _circleBulkMode
                        ? context.tr('Abbrechen', 'Cancel')
                        : context.tr('Kreise löschen', 'Delete circles'),
                  ),
                  onPressed: () => setState(() {
                    _circleBulkMode = !_circleBulkMode;
                    if (!_circleBulkMode) _selectedCircleGids.clear();
                  }),
                ),
              ],
            ),
          ),
          if (_circleBulkMode && selectedCircles.isNotEmpty) ...[
            const SizedBox(height: 6),
            FilledButton.tonalIcon(
              style: FilledButton.styleFrom(
                backgroundColor: cs.errorContainer,
                foregroundColor: cs.onErrorContainer,
                visualDensity: VisualDensity.compact,
              ),
              onPressed: _busy ? null : () => _deleteCircles(selectedCircles),
              icon: const Icon(Icons.delete_outline_rounded, size: 16),
              label: Text(
                context.tr(
                  '${selectedCircles.length} ausgewählte Kreise löschen',
                  'Delete ${selectedCircles.length} selected circles',
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildCircleDetailPane(
    BuildContext context,
    FriendicaCircle circle,
    List<FriendicaCircle> allCircles, {
    required bool isWide,
  }) {
    final cs = Theme.of(context).colorScheme;
    final deckCols = ref.watch(deckColumnsProvider);
    final circleCacheKey = 'list:${circle.gid}';
    final isInDeck = deckCols.any((col) => col.cacheKey == circleCacheKey);
    final q = _memberSearchCtrl.text.trim().toLowerCase();

    final visibleMembers = circle.members.where((m) {
      if (q.isEmpty) return true;
      return m.name.toLowerCase().contains(q) ||
          m.screenName.toLowerCase().contains(q) ||
          m.network.toLowerCase().contains(q);
    }).toList()
      ..sort((a, b) {
        final cmp = a.name.toLowerCase().compareTo(b.name.toLowerCase());
        return _sortAscending ? cmp : -cmp;
      });

    final selectedMembers =
        circle.members.where((m) => _selectedMemberCids.contains(m.cid)).toList();
    final allVisibleSelected = visibleMembers.isNotEmpty &&
        visibleMembers.every((m) => _selectedMemberCids.contains(m.cid));

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // Circle Header & Search (compact single-row header on Mobile so the list gets max space!)
        Container(
          padding: EdgeInsets.fromLTRB(isWide ? 18 : 10, isWide ? 14 : 8, isWide ? 18 : 10, isWide ? 12 : 8),
          decoration: BoxDecoration(
            color: Theme.of(context).cardTheme.color?.withValues(alpha: 0.5),
            border: Border(bottom: BorderSide(color: cs.outlineVariant.withValues(alpha: 0.45))),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (isWide)
                Wrap(
                  spacing: 10,
                  runSpacing: 8,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  alignment: WrapAlignment.spaceBetween,
                  children: [
                    Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(Icons.donut_large_rounded, color: cs.primary, size: 22),
                        const SizedBox(width: 8),
                        Flexible(
                          child: Text(
                            circle.name,
                            style: Theme.of(context)
                                .textTheme
                                .titleLarge
                                ?.copyWith(fontWeight: FontWeight.w800),
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                        const SizedBox(width: 8),
                        Container(
                          padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 3),
                          decoration: BoxDecoration(
                            color: cs.primary.withValues(alpha: 0.14),
                            borderRadius: BorderRadius.circular(12),
                          ),
                          child: Text(
                            context.tr(
                              '${circle.members.length} Mitglieder',
                              '${circle.members.length} members',
                            ),
                            style: TextStyle(
                              fontSize: 12,
                              fontWeight: FontWeight.w700,
                              color: cs.primary,
                            ),
                          ),
                        ),
                      ],
                    ),
                    Wrap(
                      spacing: 6,
                      runSpacing: 6,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        FilledButton.icon(
                          onPressed:
                              _busy ? null : () => _openAddMembersDialog(circle, allCircles),
                          icon: const Icon(Icons.person_add_alt_1_rounded, size: 17),
                          label: Text(context.tr('Personen hinzufügen', 'Add people')),
                        ),
                        OutlinedButton.icon(
                          onPressed: () => widget.onOpenCircleStream(circle),
                          icon: const Icon(Icons.dynamic_feed_rounded, size: 16),
                          label: const Text('Stream'),
                        ),
                        if (widget.onAddCircleToDeck != null)
                          OutlinedButton.icon(
                            onPressed: () => widget.onAddCircleToDeck!(circle),
                            icon: Icon(
                              isInDeck ? Icons.check_rounded : Icons.view_column_outlined,
                              size: 16,
                            ),
                            label: Text(isInDeck ? context.tr('Im Deck', 'In deck') : '+ Multi-Deck'),
                          ),
                        IconButton.outlined(
                          tooltip: context.tr('Kreis umbenennen', 'Rename circle'),
                          onPressed: _busy ? null : () => _renameCircleDialog(circle),
                          icon: const Icon(Icons.edit_outlined, size: 18),
                        ),
                        IconButton.outlined(
                          tooltip: context.tr('Kreis löschen', 'Delete circle'),
                          onPressed: _busy ? null : () => _deleteCircles([circle]),
                          icon: Icon(Icons.delete_outline_rounded, size: 18, color: cs.error),
                        ),
                      ],
                    ),
                  ],
                )
              else
                Row(
                  children: [
                    Icon(Icons.donut_large_rounded, color: cs.primary, size: 18),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text(
                        '${circle.name} (${circle.members.length})',
                        style: const TextStyle(fontWeight: FontWeight.w800, fontSize: 15),
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    FilledButton.tonalIcon(
                      style: FilledButton.styleFrom(
                        visualDensity: VisualDensity.compact,
                        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                      ),
                      onPressed: _busy ? null : () => _openAddMembersDialog(circle, allCircles),
                      icon: const Icon(Icons.person_add_alt_1_rounded, size: 16),
                      label: Text(
                        context.tr('Hinzufügen', 'Add'),
                        style: const TextStyle(fontSize: 12),
                      ),
                    ),
                    PopupMenuButton<String>(
                      tooltip: context.tr('Kreis-Aktionen', 'Circle actions'),
                      padding: EdgeInsets.zero,
                      icon: const Icon(Icons.more_vert_rounded, size: 20),
                      onSelected: (v) {
                        switch (v) {
                          case 'stream':
                            widget.onOpenCircleStream(circle);
                          case 'new':
                            _createCircleDialog();
                          case 'rename':
                            _renameCircleDialog(circle);
                          case 'delete':
                            _deleteCircles([circle]);
                          case 'refresh':
                            _cachedFollowing = null;
                            _refreshCircles();
                        }
                      },
                      itemBuilder: (ctx) => [
                        PopupMenuItem(value: 'stream', child: Text(ctx.tr('Stream öffnen', 'Open stream'))),
                        PopupMenuItem(value: 'new', child: Text(ctx.tr('Neuen Kreis erstellen', 'Create new circle'))),
                        PopupMenuItem(value: 'rename', child: Text(ctx.tr('Kreis umbenennen', 'Rename circle'))),
                        PopupMenuItem(value: 'refresh', child: Text(ctx.tr('Aktualisieren', 'Refresh'))),
                        const PopupMenuDivider(),
                        PopupMenuItem(value: 'delete', child: Text(ctx.tr('Kreis löschen', 'Delete circle'))),
                      ],
                    ),
                  ],
                ),
              SizedBox(height: isWide ? 12 : 6),

              // Search, Select All & Sort Bar
              Row(
                children: [
                  Checkbox(
                    visualDensity: VisualDensity.compact,
                    value: allVisibleSelected,
                    tristate: false,
                    onChanged: visibleMembers.isEmpty
                        ? null
                        : (v) => setState(() {
                              if (v == true) {
                                for (final m in visibleMembers) {
                                  _selectedMemberCids.add(m.cid);
                                }
                              } else {
                                for (final m in visibleMembers) {
                                  _selectedMemberCids.remove(m.cid);
                                }
                              }
                            }),
                  ),
                  Expanded(
                    child: TextField(
                      controller: _memberSearchCtrl,
                      onChanged: (_) => setState(() {}),
                      decoration: InputDecoration(
                        hintText: isWide
                            ? context.tr(
                                'Mitglieder in „${circle.name}“ suchen (Name, @Handle)…',
                                'Search members in "${circle.name}" (name, @handle)…',
                              )
                            : context.tr('Mitglieder filtern…', 'Filter members…'),
                        prefixIcon: const Icon(Icons.search_rounded, size: 18),
                        suffixIcon: q.isNotEmpty
                            ? IconButton(
                                tooltip: context.tr('Suche leeren', 'Clear search'),
                                icon: const Icon(Icons.clear_rounded, size: 17),
                                onPressed: () => setState(() => _memberSearchCtrl.clear()),
                              )
                            : null,
                        isDense: true,
                        contentPadding: const EdgeInsets.symmetric(vertical: 8, horizontal: 10),
                      ),
                    ),
                  ),
                  const SizedBox(width: 6),
                  IconButton.filledTonal(
                    visualDensity: VisualDensity.compact,
                    tooltip: _sortAscending
                        ? context.tr('Sortierung: A–Z', 'Sort: A–Z')
                        : context.tr('Sortierung: Z–A', 'Sort: Z–A'),
                    onPressed: () => setState(() => _sortAscending = !_sortAscending),
                    icon: Icon(
                      _sortAscending
                          ? Icons.sort_by_alpha_rounded
                          : Icons.swap_vert_rounded,
                      size: 18,
                    ),
                  ),
                ],
              ),

              // Desktop Bulk Member Actions Bar (inline above list when wide)
              if (isWide && selectedMembers.isNotEmpty) ...[
                const SizedBox(height: 10),
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                  decoration: BoxDecoration(
                    color: cs.primaryContainer.withValues(alpha: 0.38),
                    borderRadius: BorderRadius.circular(12),
                    border: Border.all(color: cs.primary.withValues(alpha: 0.4)),
                  ),
                  child: Wrap(
                    spacing: 8,
                    runSpacing: 6,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      Text(
                        context.tr(
                          '${selectedMembers.length} ausgewählt',
                          '${selectedMembers.length} selected',
                        ),
                        style: TextStyle(
                          fontWeight: FontWeight.w800,
                          color: cs.primary,
                          fontSize: 13,
                        ),
                      ),
                      TextButton(
                        onPressed: () => setState(() => _selectedMemberCids.clear()),
                        child: Text(context.tr('Auswahl aufheben', 'Clear selection')),
                      ),
                      if (allCircles.length > 1) ...[
                        FilledButton.tonalIcon(
                          onPressed: _busy
                              ? null
                              : () => _copyOrMoveMembers(
                                    sourceCircle: circle,
                                    allCircles: allCircles,
                                    members: selectedMembers,
                                    move: false,
                                  ),
                          icon: const Icon(Icons.copy_all_rounded, size: 16),
                          label: Text(context.tr('In Kreis kopieren', 'Copy to circle')),
                        ),
                        FilledButton.tonalIcon(
                          onPressed: _busy
                              ? null
                              : () => _copyOrMoveMembers(
                                    sourceCircle: circle,
                                    allCircles: allCircles,
                                    members: selectedMembers,
                                    move: true,
                                  ),
                          icon: const Icon(Icons.drive_file_move_outlined, size: 16),
                          label: Text(context.tr('Verschieben', 'Move')),
                        ),
                      ],
                      FilledButton.icon(
                        style: FilledButton.styleFrom(
                          backgroundColor: cs.error,
                          foregroundColor: cs.onError,
                        ),
                        onPressed: _busy
                            ? null
                            : () => _removeMembers(circle, selectedMembers, confirm: true),
                        icon: const Icon(Icons.person_remove_rounded, size: 16),
                        label: Text(
                          context.tr(
                            'Aus Kreis entfernen (${selectedMembers.length})',
                            'Remove from circle (${selectedMembers.length})',
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ],
          ),
        ),

        // Member List
        Expanded(
          child: visibleMembers.isEmpty
              ? Center(
                  child: Padding(
                    padding: const EdgeInsets.all(24),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          circle.members.isEmpty
                              ? Icons.group_add_outlined
                              : Icons.search_off_rounded,
                          size: 46,
                          color: cs.onSurfaceVariant.withValues(alpha: 0.5),
                        ),
                        const SizedBox(height: 10),
                        Text(
                          circle.members.isEmpty
                              ? context.tr(
                                  'In „${circle.name}“ sind noch keine Personen.',
                                  'No people in "${circle.name}" yet.',
                                )
                              : context.tr(
                                  'Keine Treffer für „${_memberSearchCtrl.text.trim()}“.',
                                  'No matches for "${_memberSearchCtrl.text.trim()}".',
                                ),
                          style: TextStyle(color: cs.onSurfaceVariant),
                        ),
                        if (circle.members.isEmpty) ...[
                          const SizedBox(height: 12),
                          FilledButton.icon(
                            onPressed: _busy
                                ? null
                                : () => _openAddMembersDialog(circle, allCircles),
                            icon: const Icon(Icons.person_add_alt_1_rounded, size: 17),
                            label: Text(context.tr('Personen hinzufügen', 'Add people')),
                          ),
                        ],
                      ],
                    ),
                  ),
                )
              : ListView.separated(
                  padding: const EdgeInsets.fromLTRB(16, 10, 16, 20),
                  itemCount: visibleMembers.length,
                  separatorBuilder: (_, _) => const SizedBox(height: 4),
                  itemBuilder: (ctx, idx) {
                    final m = visibleMembers[idx];
                    final checked = _selectedMemberCids.contains(m.cid);
                    return Material(
                      color: checked
                          ? cs.primaryContainer.withValues(alpha: 0.28)
                          : (Theme.of(ctx).cardTheme.color ?? cs.surfaceContainerLow),
                      borderRadius: BorderRadius.circular(12),
                      child: InkWell(
                        borderRadius: BorderRadius.circular(12),
                        onTap: () => setState(() {
                          if (checked) {
                            _selectedMemberCids.remove(m.cid);
                          } else {
                            _selectedMemberCids.add(m.cid);
                          }
                        }),
                        child: Container(
                          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                          decoration: BoxDecoration(
                            borderRadius: BorderRadius.circular(12),
                            border: Border.all(
                              color: checked
                                  ? cs.primary.withValues(alpha: 0.45)
                                  : cs.outlineVariant.withValues(alpha: 0.4),
                            ),
                          ),
                          child: Row(
                            children: [
                              Checkbox(
                                visualDensity: VisualDensity.compact,
                                value: checked,
                                onChanged: (v) => setState(() {
                                  if (v == true) {
                                    _selectedMemberCids.add(m.cid);
                                  } else {
                                    _selectedMemberCids.remove(m.cid);
                                  }
                                }),
                              ),
                              const SizedBox(width: 4),
                              CircleAvatar(
                                radius: 19,
                                backgroundImage: m.avatarUrl.isNotEmpty
                                    ? CachedNetworkImageProvider(m.avatarUrl)
                                    : null,
                                child: m.avatarUrl.isEmpty
                                    ? const Icon(Icons.person, size: 18)
                                    : null,
                              ),
                              const SizedBox(width: 12),
                              Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Text(
                                      m.name,
                                      style: const TextStyle(
                                        fontWeight: FontWeight.w700,
                                        fontSize: 13.5,
                                      ),
                                      overflow: TextOverflow.ellipsis,
                                    ),
                                    Text(
                                      '@${m.screenName}${m.network.isNotEmpty ? " • ${m.network}" : ""}',
                                      style: TextStyle(
                                        fontSize: 12,
                                        color: cs.onSurfaceVariant,
                                      ),
                                      overflow: TextOverflow.ellipsis,
                                    ),
                                  ],
                                ),
                              ),
                              IconButton(
                                tooltip: ctx.tr('Profil öffnen', 'Open profile'),
                                visualDensity: VisualDensity.compact,
                                icon: const Icon(Icons.person_outline_rounded, size: 19),
                                onPressed: () => _openMemberProfile(m),
                              ),
                              IconButton(
                                tooltip: ctx.tr(
                                  'Aus „${circle.name}“ entfernen',
                                  'Remove from "${circle.name}"',
                                ),
                                visualDensity: VisualDensity.compact,
                                icon: Icon(
                                  Icons.close_rounded,
                                  size: 19,
                                  color: cs.onSurfaceVariant,
                                ),
                                onPressed: _busy
                                    ? null
                                    : () => _removeMembers(circle, [m], confirm: false),
                              ),
                            ],
                          ),
                        ),
                      ),
                    );
                  },
                ),
        ),

        // Mobile Sticky Single-Row Bottom Selection Bar (keeps member list tall & scrollable!)
        if (!isWide && selectedMembers.isNotEmpty)
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
            decoration: BoxDecoration(
              color: Theme.of(context).cardTheme.color,
              border: Border(top: BorderSide(color: cs.primary.withValues(alpha: 0.45))),
              boxShadow: const [
                BoxShadow(color: Colors.black26, blurRadius: 8, offset: Offset(0, -2)),
              ],
            ),
            child: SafeArea(
              top: false,
              child: Row(
                children: [
                  IconButton(
                    tooltip: context.tr('Auswahl aufheben', 'Clear selection'),
                    visualDensity: VisualDensity.compact,
                    onPressed: () => setState(() => _selectedMemberCids.clear()),
                    icon: const Icon(Icons.close_rounded, size: 19),
                  ),
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                    decoration: BoxDecoration(
                      color: cs.primary.withValues(alpha: 0.16),
                      borderRadius: BorderRadius.circular(10),
                    ),
                    child: Text(
                      '${selectedMembers.length}',
                      style: TextStyle(
                        fontWeight: FontWeight.w800,
                        color: cs.primary,
                        fontSize: 13,
                      ),
                    ),
                  ),
                  const Spacer(),
                  if (allCircles.length > 1) ...[
                    IconButton.filledTonal(
                      tooltip: context.tr('In anderen Kreis kopieren', 'Copy to another circle'),
                      visualDensity: VisualDensity.compact,
                      onPressed: _busy
                          ? null
                          : () => _copyOrMoveMembers(
                                sourceCircle: circle,
                                allCircles: allCircles,
                                members: selectedMembers,
                                move: false,
                              ),
                      icon: const Icon(Icons.copy_all_rounded, size: 18),
                    ),
                    const SizedBox(width: 6),
                    IconButton.filledTonal(
                      tooltip: context.tr('In anderen Kreis verschieben', 'Move to another circle'),
                      visualDensity: VisualDensity.compact,
                      onPressed: _busy
                          ? null
                          : () => _copyOrMoveMembers(
                                sourceCircle: circle,
                                allCircles: allCircles,
                                members: selectedMembers,
                                move: true,
                              ),
                      icon: const Icon(Icons.drive_file_move_outlined, size: 18),
                    ),
                    const SizedBox(width: 6),
                  ],
                  FilledButton.icon(
                    style: FilledButton.styleFrom(
                      backgroundColor: cs.error,
                      foregroundColor: cs.onError,
                      visualDensity: VisualDensity.compact,
                      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                    ),
                    onPressed: _busy
                        ? null
                        : () => _removeMembers(circle, selectedMembers, confirm: true),
                    icon: const Icon(Icons.person_remove_rounded, size: 16),
                    label: Text(
                      context.tr('Entfernen', 'Remove'),
                      style: const TextStyle(fontSize: 12),
                    ),
                  ),
                ],
              ),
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

// =============================================================================
// Spacious Multi-Select "Add People to Circle" Dialog
// =============================================================================

class _CandidateContact {
  const _CandidateContact({
    required this.id,
    required this.name,
    required this.acct,
    required this.avatar,
    required this.circleNames,
    required this.alreadyInTarget,
  });

  final String id;
  final String name;
  final String acct;
  final String avatar;
  final List<String> circleNames;
  final bool alreadyInTarget;
}

class _AddMembersToCircleDialog extends StatefulWidget {
  const _AddMembersToCircleDialog({
    required this.circle,
    required this.allCircles,
    required this.cachedFollowing,
    required this.onLoadFollowing,
  });

  final FriendicaCircle circle;
  final List<FriendicaCircle> allCircles;
  final List<FriendicaAccount>? cachedFollowing;
  final Future<List<FriendicaAccount>> Function() onLoadFollowing;

  @override
  State<_AddMembersToCircleDialog> createState() => _AddMembersToCircleDialogState();
}

class _AddMembersToCircleDialogState extends State<_AddMembersToCircleDialog> {
  final _searchCtrl = TextEditingController();
  final Set<String> _selectedIds = {};
  _AddFilterMode _mode = _AddFilterMode.notInThisCircle;
  List<FriendicaAccount> _following = const [];
  bool _loadingFollowing = false;

  @override
  void initState() {
    super.initState();
    if (widget.cachedFollowing != null) {
      _following = widget.cachedFollowing!;
    } else {
      _loadFollowing();
    }
  }

  @override
  void dispose() {
    _searchCtrl.dispose();
    super.dispose();
  }

  Future<void> _loadFollowing() async {
    setState(() => _loadingFollowing = true);
    try {
      final list = await widget.onLoadFollowing();
      if (mounted) {
        setState(() {
          _following = list;
          _loadingFollowing = false;
        });
      }
    } catch (_) {
      if (mounted) setState(() => _loadingFollowing = false);
    }
  }

  List<_CandidateContact> _buildCandidates() {
    // Map each account ID -> which circles it belongs to
    final circlesById = <String, List<String>>{};
    final contactMap = <String, ({String name, String acct, String avatar})>{};

    for (final c in widget.allCircles) {
      for (final m in c.members) {
        final id = m.cid.toString();
        if (id == '0') continue;
        circlesById.putIfAbsent(id, () => []).add(c.name);
        contactMap.putIfAbsent(
          id,
          () => (name: m.name, acct: m.screenName, avatar: m.avatarUrl),
        );
      }
    }

    for (final acc in _following) {
      if (acc.id.isEmpty) continue;
      contactMap[acc.id] = (
        name: acc.effectiveName,
        acct: acc.acct.isNotEmpty ? acc.acct : acc.username,
        avatar: acc.avatar,
      );
    }

    final targetMemberIds = widget.circle.members.map((m) => m.cid.toString()).toSet();
    final q = _searchCtrl.text.trim().toLowerCase();

    final list = <_CandidateContact>[];
    for (final entry in contactMap.entries) {
      final id = entry.key;
      final info = entry.value;
      final inTarget = targetMemberIds.contains(id);
      final belongsTo = circlesById[id] ?? const <String>[];

      if (_mode == _AddFilterMode.notInThisCircle && inTarget) continue;
      if (_mode == _AddFilterMode.uncategorized && belongsTo.isNotEmpty) continue;

      if (q.isNotEmpty &&
          !info.name.toLowerCase().contains(q) &&
          !info.acct.toLowerCase().contains(q)) {
        continue;
      }

      list.add(
        _CandidateContact(
          id: id,
          name: info.name,
          acct: info.acct,
          avatar: info.avatar,
          circleNames: belongsTo,
          alreadyInTarget: inTarget,
        ),
      );
    }

    list.sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));
    return list;
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final candidates = _buildCandidates();
    final selectableVisible = candidates.where((c) => !c.alreadyInTarget).toList();
    final allSelectableChecked = selectableVisible.isNotEmpty &&
        selectableVisible.every((c) => _selectedIds.contains(c.id));

    return AlertDialog(
      insetPadding: responsiveDialogInsetPadding(context),
      title: Row(
        children: [
          Icon(Icons.person_add_alt_1_rounded, color: cs.primary, size: 22),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              context.tr(
                'Personen zu „${widget.circle.name}“ hinzufügen',
                'Add people to "${widget.circle.name}"',
              ),
              overflow: TextOverflow.ellipsis,
            ),
          ),
        ],
      ),
      content: ResponsiveDialogContent(
        size: DialogSize.large,
        desktopHeight: 540,
        mobileHeight: 420,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            TextField(
              controller: _searchCtrl,
              autofocus: true,
              onChanged: (_) => setState(() {}),
              decoration: InputDecoration(
                hintText: context.tr(
                  'Kontakte suchen (Name oder @Handle)…',
                  'Search contacts (name or @handle)…',
                ),
                prefixIcon: const Icon(Icons.search_rounded),
                suffixIcon: _searchCtrl.text.isNotEmpty
                    ? IconButton(
                        icon: const Icon(Icons.clear_rounded, size: 18),
                        onPressed: () => setState(() => _searchCtrl.clear()),
                      )
                    : null,
                isDense: true,
              ),
            ),
            const SizedBox(height: 10),
            Wrap(
              spacing: 6,
              runSpacing: 6,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                ChoiceChip(
                  label: Text(context.tr('Noch nicht im Kreis', 'Not in this circle')),
                  selected: _mode == _AddFilterMode.notInThisCircle,
                  onSelected: (_) => setState(() => _mode = _AddFilterMode.notInThisCircle),
                ),
                ChoiceChip(
                  label: Text(context.tr('Ohne Kreis', 'No circle')),
                  selected: _mode == _AddFilterMode.uncategorized,
                  onSelected: (_) => setState(() => _mode = _AddFilterMode.uncategorized),
                ),
                ChoiceChip(
                  label: Text(context.tr('Alle Kontakte', 'All contacts')),
                  selected: _mode == _AddFilterMode.all,
                  onSelected: (_) => setState(() => _mode = _AddFilterMode.all),
                ),
                if (selectableVisible.isNotEmpty)
                  TextButton(
                    onPressed: () => setState(() {
                      if (allSelectableChecked) {
                        for (final c in selectableVisible) {
                          _selectedIds.remove(c.id);
                        }
                      } else {
                        for (final c in selectableVisible) {
                          _selectedIds.add(c.id);
                        }
                      }
                    }),
                    child: Text(
                      allSelectableChecked
                          ? context.tr('Sichtbare abwählen', 'Deselect visible')
                          : context.tr(
                              'Alle sichtbaren (${selectableVisible.length})',
                              'Select all visible (${selectableVisible.length})',
                            ),
                    ),
                  ),
              ],
            ),
            if (_loadingFollowing) ...[
              const SizedBox(height: 8),
              const LinearProgressIndicator(minHeight: 2),
              const SizedBox(height: 4),
              Text(
                context.tr(
                  'Lade alle deine gefolgten Kontakte…',
                  'Loading all your followed contacts…',
                ),
                style: TextStyle(fontSize: 11.5, color: cs.onSurfaceVariant),
              ),
            ],
            const SizedBox(height: 8),
            Expanded(
              child: candidates.isEmpty
                  ? Center(
                      child: Text(
                        _loadingFollowing
                            ? context.tr('Kontakte werden geladen…', 'Loading contacts…')
                            : context.tr(
                                'Keine passenden Kontakte gefunden.',
                                'No matching contacts found.',
                              ),
                        style: TextStyle(color: cs.onSurfaceVariant),
                      ),
                    )
                  : ListView.separated(
                      itemCount: candidates.length,
                      separatorBuilder: (_, _) => const SizedBox(height: 4),
                      itemBuilder: (ctx, idx) {
                        final c = candidates[idx];
                        final checked = _selectedIds.contains(c.id);
                        return Material(
                          color: checked
                              ? cs.primaryContainer.withValues(alpha: 0.35)
                              : cs.surfaceContainerHighest.withValues(alpha: 0.25),
                          borderRadius: BorderRadius.circular(10),
                          child: InkWell(
                            borderRadius: BorderRadius.circular(10),
                            onTap: c.alreadyInTarget
                                ? null
                                : () => setState(() {
                                      if (checked) {
                                        _selectedIds.remove(c.id);
                                      } else {
                                        _selectedIds.add(c.id);
                                      }
                                    }),
                            child: Padding(
                              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
                              child: Row(
                                children: [
                                  Checkbox(
                                    visualDensity: VisualDensity.compact,
                                    value: c.alreadyInTarget ? true : checked,
                                    onChanged: c.alreadyInTarget
                                        ? null
                                        : (v) => setState(() {
                                              if (v == true) {
                                                _selectedIds.add(c.id);
                                              } else {
                                                _selectedIds.remove(c.id);
                                              }
                                            }),
                                  ),
                                  CircleAvatar(
                                    radius: 17,
                                    backgroundImage: c.avatar.isNotEmpty
                                        ? CachedNetworkImageProvider(c.avatar)
                                        : null,
                                    child: c.avatar.isEmpty
                                        ? const Icon(Icons.person, size: 16)
                                        : null,
                                  ),
                                  const SizedBox(width: 10),
                                  Expanded(
                                    child: Column(
                                      crossAxisAlignment: CrossAxisAlignment.start,
                                      children: [
                                        Text(
                                          c.name,
                                          style: const TextStyle(
                                            fontWeight: FontWeight.w700,
                                            fontSize: 13,
                                          ),
                                          overflow: TextOverflow.ellipsis,
                                        ),
                                        Text(
                                          '@${c.acct}',
                                          style: TextStyle(
                                            fontSize: 11.5,
                                            color: cs.onSurfaceVariant,
                                          ),
                                          overflow: TextOverflow.ellipsis,
                                        ),
                                      ],
                                    ),
                                  ),
                                  if (c.alreadyInTarget)
                                    Container(
                                      padding: const EdgeInsets.symmetric(
                                          horizontal: 8, vertical: 2),
                                      decoration: BoxDecoration(
                                        color: const Color(0xFF22C55E).withValues(alpha: 0.16),
                                        borderRadius: BorderRadius.circular(8),
                                      ),
                                      child: Text(
                                        ctx.tr('Bereits im Kreis', 'Already in circle'),
                                        style: const TextStyle(
                                          fontSize: 11,
                                          fontWeight: FontWeight.w700,
                                          color: Color(0xFF22C55E),
                                        ),
                                      ),
                                    )
                                  else if (c.circleNames.isNotEmpty)
                                    ConstrainedBox(
                                      constraints: const BoxConstraints(maxWidth: 190),
                                      child: Text(
                                        c.circleNames.join(', '),
                                        style: TextStyle(
                                          fontSize: 11,
                                          color: cs.onSurfaceVariant,
                                        ),
                                        overflow: TextOverflow.ellipsis,
                                      ),
                                    ),
                                ],
                              ),
                            ),
                          ),
                        );
                      },
                    ),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: Text(context.tr('Abbrechen', 'Cancel')),
        ),
        FilledButton.icon(
          onPressed: _selectedIds.isEmpty
              ? null
              : () => Navigator.pop(context, _selectedIds.toList()),
          icon: const Icon(Icons.check_rounded, size: 17),
          label: Text(
            _selectedIds.isEmpty
                ? context.tr('Hinzufügen', 'Add')
                : context.tr(
                    '${_selectedIds.length} Person(en) hinzufügen',
                    'Add ${_selectedIds.length} person(s)',
                  ),
          ),
        ),
      ],
    );
  }
}
