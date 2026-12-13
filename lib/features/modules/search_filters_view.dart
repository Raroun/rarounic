// SPDX-License-Identifier: AGPL-3.0-or-later

import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';

import '../../app/theme.dart';
import '../../core/l10n/app_l10n.dart';
import '../../core/models/friendica_models.dart';
import '../../core/state/app_providers.dart';
import '../../shared/responsive_dialog.dart';
import '../composer/composer_dialog.dart';
import '../timeline/widgets/status_card.dart';

/// Combines Rarounic's key advantages over Friendica Web:
/// 1. Instant Offline SQLite FTS5 Full-Text Search
/// 2. Live Friendica Server Search v2 + Local/Global Trends
/// 3. Local Client-Side Filter Rules (closing Friendica's unimplemented /api/v2/filters)
/// 4. Offline Persistent Drafts Manager
class SearchFiltersView extends ConsumerStatefulWidget {
  const SearchFiltersView({
    super.key,
    required this.onSelectStatus,
    required this.onOpenHashtag,
  });

  final ValueChanged<FriendicaStatus> onSelectStatus;
  final ValueChanged<String> onOpenHashtag;

  @override
  ConsumerState<SearchFiltersView> createState() => _SearchFiltersViewState();
}

class _SearchFiltersViewState extends ConsumerState<SearchFiltersView>
    with SingleTickerProviderStateMixin {
  late final TabController _tabs;
  final _queryCtrl = TextEditingController();

  List<FriendicaStatus> _offlineResults = [];
  List<FriendicaStatus> _serverStatuses = [];
  List<FriendicaAccount> _serverAccounts = [];
  List<String> _localTrends = [];
  List<String> _globalTrends = [];
  bool _searching = false;

  @override
  void initState() {
    super.initState();
    _tabs = TabController(length: 3, vsync: this);
    _loadTrends();
  }

  @override
  void dispose() {
    _tabs.dispose();
    _queryCtrl.dispose();
    super.dispose();
  }

  Future<void> _loadTrends() async {
    final client = ref.read(apiClientProvider);
    if (client == null) return;
    try {
      final res = await Future.wait([
        client.getTrendingTags(friendicaLocal: true),
        client.getTrendingTags(friendicaLocal: false),
      ]);
      if (mounted) {
        setState(() {
          _localTrends = res[0];
          _globalTrends = res[1];
        });
      }
    } catch (_) {}
  }

  Future<void> _runSearch() async {
    final q = _queryCtrl.text.trim();
    if (q.isEmpty) return;
    final acc = ref.read(accountsProvider).activeAccount;
    final db = ref.read(localDatabaseProvider);
    final client = ref.read(apiClientProvider);

    setState(() => _searching = true);
    try {
      if (acc != null) {
        final local = await db.searchCachedStatuses(acc.id, q);
        if (mounted) setState(() => _offlineResults = local);
      }
      if (client != null) {
        final remote = await client.searchV2(q);
        if (mounted) {
          setState(() {
            _serverStatuses = remote.statuses;
            _serverAccounts = remote.accounts;
          });
        }
      }
    } finally {
      if (mounted) setState(() => _searching = false);
    }
  }

  Future<void> _addFilterDialog() async {
    final nameCtrl = TextEditingController();
    final patternCtrl = TextEditingController();
    String target = 'content';
    bool isRegex = false;

    final save = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setLocal) => AlertDialog(
          insetPadding: responsiveDialogInsetPadding(ctx),
          title: Text(ctx.tr('Neue lokale Filterregel', 'New local filter rule')),
          content: ResponsiveDialogContent(
            size: DialogSize.medium,
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  TextField(
                    controller: nameCtrl,
                    autofocus: true,
                    decoration: InputDecoration(
                      labelText: ctx.tr('Bezeichnung', 'Name'),
                      hintText: ctx.tr(
                        'z. B. Keine RSS-Feeds / Politik ausblenden',
                        'e.g. No RSS feeds / Hide politics',
                      ),
                      border: const OutlineInputBorder(),
                    ),
                  ),
                  const SizedBox(height: 12),
                  TextField(
                    controller: patternCtrl,
                    decoration: InputDecoration(
                      labelText: ctx.tr('Suchwort / Regex', 'Keyword / Regex'),
                      border: const OutlineInputBorder(),
                    ),
                  ),
                  const SizedBox(height: 12),
                  DropdownButtonFormField<String>(
                    initialValue: target,
                    isExpanded: true,
                    decoration: InputDecoration(
                      labelText: ctx.tr('Anwenden auf', 'Apply to'),
                      border: const OutlineInputBorder(),
                    ),
                    items: [
                      DropdownMenuItem(
                        value: 'content',
                        child: Text(ctx.tr('Beitragstext & Titel', 'Post text & title')),
                      ),
                      DropdownMenuItem(
                        value: 'author',
                        child: Text(ctx.tr('Autor / Handle', 'Author / Handle')),
                      ),
                      DropdownMenuItem(
                        value: 'network',
                        child: Text(
                          ctx.tr(
                            'Netzwerk / Plattform (z. B. RSS, Bluesky)',
                            'Network / Platform (e.g. RSS, Bluesky)',
                          ),
                        ),
                      ),
                    ],
                    onChanged: (v) => setLocal(() => target = v ?? 'content'),
                  ),
                  const SizedBox(height: 6),
                  CheckboxListTile(
                    contentPadding: EdgeInsets.zero,
                    value: isRegex,
                    title: Text(
                      ctx.tr(
                        'Als Regulären Ausdruck (Regex) auswerten',
                        'Evaluate as regular expression (Regex)',
                      ),
                    ),
                    onChanged: (v) => setLocal(() => isRegex = v ?? false),
                  ),
                ],
              ),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: Text(ctx.tr('Abbrechen', 'Cancel')),
            ),
            FilledButton(
              onPressed: () {
                if (patternCtrl.text.trim().isEmpty) return;
                Navigator.pop(ctx, true);
              },
              child: Text(ctx.tr('Speichern', 'Save')),
            ),
          ],
        ),
      ),
    );
    if (save == true) {
      await ref.read(localFiltersProvider.notifier).addOrUpdate(
            LocalFilterRule(
              id: 'flt_${DateTime.now().millisecondsSinceEpoch}',
              name: nameCtrl.text.trim().isNotEmpty ? nameCtrl.text.trim() : patternCtrl.text.trim(),
              pattern: patternCtrl.text.trim(),
              isRegex: isRegex,
              target: target,
            ),
          );
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final filters = ref.watch(localFiltersProvider);
    final drafts = ref.watch(draftsProvider);
    final isDesktop = MediaQuery.sizeOf(context).width >= 960;

    return Column(
      children: [
        if (isDesktop)
          Container(
            width: double.infinity,
            height: RarounicTheme.topBarHeight,
            padding: const EdgeInsets.symmetric(horizontal: 18),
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
                  child: Icon(Icons.manage_search_rounded, color: cs.primary, size: 18),
                ),
                const SizedBox(width: 10),
                Text(
                  context.tr('Suche, Filter & Entwürfe', 'Search, Filters & Drafts'),
                  style: Theme.of(context)
                      .textTheme
                      .titleMedium
                      ?.copyWith(fontWeight: FontWeight.w800),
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
            tabs: isDesktop
                ? [
                    Tab(
                      icon: const Icon(Icons.search),
                      text: context.tr('Suche & Trends', 'Search & Trends'),
                    ),
                    Tab(
                      icon: const Icon(Icons.filter_alt_outlined),
                      text: context.tr('Filter (${filters.length})', 'Filters (${filters.length})'),
                    ),
                    Tab(
                      icon: const Icon(Icons.drafts_outlined),
                      text: context.tr('Entwürfe (${drafts.length})', 'Drafts (${drafts.length})'),
                    ),
                  ]
                : [
                    Tab(height: 40, text: context.tr('Suche', 'Search')),
                    Tab(
                      height: 40,
                      text: context.tr('Filter (${filters.length})', 'Filters (${filters.length})'),
                    ),
                    Tab(
                      height: 40,
                      text: context.tr('Entwürfe (${drafts.length})', 'Drafts (${drafts.length})'),
                    ),
                  ],
          ),
        ),
        Expanded(
          child: TabBarView(
            controller: _tabs,
            children: [
              // Tab 1: Offline FTS5 + Server Search + Trends
              ListView(
                padding: const EdgeInsets.all(14),
                children: [
                  Row(
                    children: [
                      Expanded(
                        child: TextField(
                          controller: _queryCtrl,
                          decoration: InputDecoration(
                            labelText: isDesktop
                                ? context.tr(
                                    'Suche (Offline-FTS5 + Friendica-Server)',
                                    'Search (Offline FTS5 + Friendica Server)',
                                  )
                                : context.tr(
                                    'Suchen (Offline & Server)…',
                                    'Search (Offline & Server)…',
                                  ),
                            prefixIcon: const Icon(Icons.search),
                            border: const OutlineInputBorder(),
                            isDense: !isDesktop,
                          ),
                          onSubmitted: (_) => _runSearch(),
                        ),
                      ),
                      const SizedBox(width: 8),
                      FilledButton(
                        onPressed: _searching ? null : _runSearch,
                        child: Text(context.tr('Suchen', 'Search')),
                      ),
                    ],
                  ),
                  if (_searching) ...[
                    const SizedBox(height: 8),
                    const LinearProgressIndicator(),
                  ],
                  if (_offlineResults.isNotEmpty) ...[
                    const SizedBox(height: 16),
                    Text(
                      context.tr(
                        'Offline-Cache Treffer (${_offlineResults.length} — SQLite FTS5)',
                        'Offline cache results (${_offlineResults.length} — SQLite FTS5)',
                      ),
                      style: const TextStyle(fontWeight: FontWeight.bold),
                    ),
                    for (final s in _offlineResults)
                      StatusCard(
                        status: s,
                        isCompact: true,
                        onTap: () => widget.onSelectStatus(s),
                      ),
                  ],
                  if (_serverAccounts.isNotEmpty) ...[
                    const SizedBox(height: 16),
                    Text(
                      context.tr('Gefundene Konten', 'Found accounts'),
                      style: const TextStyle(fontWeight: FontWeight.bold),
                    ),
                    for (final a in _serverAccounts)
                      ListTile(
                        title: Text(a.effectiveName),
                        subtitle: Text('@${a.acct}'),
                        trailing: const Icon(Icons.person_outline),
                      ),
                  ],
                  if (_serverStatuses.isNotEmpty) ...[
                    const SizedBox(height: 16),
                    Text(
                      context.tr(
                        'Server-Treffer (${_serverStatuses.length})',
                        'Server results (${_serverStatuses.length})',
                      ),
                      style: const TextStyle(fontWeight: FontWeight.bold),
                    ),
                    for (final s in _serverStatuses)
                      StatusCard(
                        status: s,
                        isCompact: true,
                        onTap: () => widget.onSelectStatus(s),
                      ),
                  ],
                  if (_localTrends.isNotEmpty) ...[
                    const SizedBox(height: 18),
                    Text(
                      context.tr(
                        'Lokale Trends auf deiner Instanz',
                        'Local trends on your instance',
                      ),
                      style: const TextStyle(fontWeight: FontWeight.bold),
                    ),
                    const SizedBox(height: 6),
                    Wrap(
                      spacing: 6,
                      runSpacing: 6,
                      children: _localTrends
                          .map((t) => ActionChip(
                                label: Text('#$t'),
                                onPressed: () => widget.onOpenHashtag(t),
                              ))
                          .toList(),
                    ),
                  ],
                  if (_globalTrends.isNotEmpty) ...[
                    const SizedBox(height: 18),
                    Text(
                      context.tr(
                        'Globale Trends im Fediverse',
                        'Global trends in the Fediverse',
                      ),
                      style: const TextStyle(fontWeight: FontWeight.bold),
                    ),
                    const SizedBox(height: 6),
                    Wrap(
                      spacing: 6,
                      runSpacing: 6,
                      children: _globalTrends
                          .map((t) => ActionChip(
                                label: Text('#$t'),
                                onPressed: () => widget.onOpenHashtag(t),
                              ))
                          .toList(),
                    ),
                  ],
                ],
              ),

              // Tab 2: Local Filter Rules
              Column(
                children: [
                  Padding(
                    padding: const EdgeInsets.all(12),
                    child: Row(
                      children: [
                        Expanded(
                          child: Text(
                            context.tr(
                              'Lokale Filterregeln (schließt Friendicas fehlende Server-Filter-API)',
                              "Local filter rules (fills in for Friendica's missing server filter API)",
                            ),
                            style: const TextStyle(fontWeight: FontWeight.w600),
                          ),
                        ),
                        FilledButton.icon(
                          onPressed: _addFilterDialog,
                          icon: const Icon(Icons.add, size: 18),
                          label: Text(context.tr('Regel hinzufügen', 'Add rule')),
                        ),
                      ],
                    ),
                  ),
                  Expanded(
                    child: filters.isEmpty
                        ? Center(
                            child: Text(
                              context.tr(
                                'Noch keine lokalen Filter angelegt.',
                                'No local filters created yet.',
                              ),
                            ),
                          )
                        : ListView.builder(
                            itemCount: filters.length,
                            itemBuilder: (context, idx) {
                              final f = filters[idx];
                              return ListTile(
                                title: Text(f.name),
                                subtitle: Text(
                                  context.tr(
                                    'Ziel: ${f.target} • ${f.isRegex ? "Regex" : "Text"}: „${f.pattern}“',
                                    'Target: ${f.target} • ${f.isRegex ? "Regex" : "Text"}: "${f.pattern}"',
                                  ),
                                ),
                                trailing: Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Switch(
                                      value: f.enabled,
                                      onChanged: (v) => ref
                                          .read(localFiltersProvider.notifier)
                                          .addOrUpdate(LocalFilterRule(
                                            id: f.id,
                                            name: f.name,
                                            pattern: f.pattern,
                                            isRegex: f.isRegex,
                                            target: f.target,
                                            enabled: v,
                                          )),
                                    ),
                                    IconButton(
                                      icon: const Icon(Icons.delete_outline),
                                      onPressed: () =>
                                          ref.read(localFiltersProvider.notifier).remove(f.id),
                                    ),
                                  ],
                                ),
                              );
                            },
                          ),
                  ),
                ],
              ),

              // Tab 3: Offline Drafts
              drafts.isEmpty
                  ? Center(
                      child: Text(
                        context.tr(
                          'Keine lokal gespeicherten Entwürfe.',
                          'No locally saved drafts.',
                        ),
                      ),
                    )
                  : ListView.builder(
                      padding: const EdgeInsets.all(12),
                      itemCount: drafts.length,
                      itemBuilder: (context, idx) {
                        final d = drafts[idx];
                        return Card(
                          child: ListTile(
                            title: Text(
                              d.title.isNotEmpty
                                  ? d.title
                                  : context.tr('(Ohne Titel)', '(Untitled)'),
                            ),
                            subtitle: Text(
                              context.tr(
                                '${d.body}\nGespeichert: ${DateFormat('dd.MM.yy HH:mm').format(d.updatedAt)}',
                                '${d.body}\nSaved: ${DateFormat('dd.MM.yy HH:mm').format(d.updatedAt)}',
                              ),
                              maxLines: 3,
                              overflow: TextOverflow.ellipsis,
                            ),
                            trailing: IconButton(
                              icon: const Icon(Icons.delete_outline),
                              onPressed: () =>
                                  ref.read(draftsProvider.notifier).remove(d.id),
                            ),
                            onTap: () => showComposerDialog(context, draft: d),
                          ),
                        );
                      },
                    ),
            ],
          ),
        ),
      ],
    );
  }
}
