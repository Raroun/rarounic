// SPDX-License-Identifier: AGPL-3.0-or-later

import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/models/friendica_models.dart';
import '../../core/state/app_providers.dart';

enum _DmGroupMode { conversation, contact }

class _DmGroup {
  _DmGroup({
    required this.key,
    required this.title,
    required this.peerName,
    required this.peerScreenName,
    required this.peerAvatar,
    required this.peerId,
    required this.messages,
    this.parentUri = '',
  });

  final String key;
  final String title;
  final String peerName;
  final String peerScreenName;
  final String peerAvatar;
  final int peerId;
  final String parentUri;
  final List<FriendicaDirectMessage> messages;

  FriendicaDirectMessage get latest => messages.last;
  int get unreadCount => messages.where((m) => !m.seen).length;
}

/// Native Friendica Private Messages with proper grouping:
/// - **Konversationen**: Grouped by `friendica_parent_uri` (loads full thread history on select!)
/// - **Kontakte**: Grouped by chat partner (Messenger style)
class MessagesView extends ConsumerStatefulWidget {
  const MessagesView({super.key});

  @override
  ConsumerState<MessagesView> createState() => _MessagesViewState();
}

class _MessagesViewState extends ConsumerState<MessagesView> {
  List<FriendicaDirectMessage> _messages = [];
  List<FriendicaDirectMessage>? _expandedConversationMessages;
  bool _loading = true;
  bool _loadingThread = false;
  bool _sending = false;
  String? _error;

  _DmGroupMode _groupMode = _DmGroupMode.conversation;
  String? _selectedGroupKey;
  final _searchCtrl = TextEditingController();
  final _replyCtrl = TextEditingController();
  final _chatScrollCtrl = ScrollController();

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _searchCtrl.dispose();
    _replyCtrl.dispose();
    _chatScrollCtrl.dispose();
    super.dispose();
  }

  void _scrollToLatest({bool animate = false}) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!_chatScrollCtrl.hasClients) return;
      final target = _chatScrollCtrl.position.maxScrollExtent;
      if (animate) {
        _chatScrollCtrl.animateTo(
          target,
          duration: const Duration(milliseconds: 220),
          curve: Curves.easeOut,
        );
      } else {
        _chatScrollCtrl.jumpTo(target);
      }
    });
  }

  Future<void> _load() async {
    final client = ref.read(apiClientProvider);
    if (client == null) return;
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final msgs = await client.getDirectMessages(count: 150);
      if (mounted) {
        setState(() {
          _messages = msgs;
          _expandedConversationMessages = null;
        });
        _scrollToLatest();
      }
    } catch (e) {
      if (mounted) setState(() => _error = e.toString());
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _search() async {
    final q = _searchCtrl.text.trim();
    if (q.isEmpty) {
      _load();
      return;
    }
    final client = ref.read(apiClientProvider);
    if (client == null) return;
    setState(() => _loading = true);
    try {
      final msgs = await client.searchDirectMessages(q);
      if (mounted) {
        setState(() {
          _messages = msgs;
          _expandedConversationMessages = null;
        });
        _scrollToLatest();
      }
    } catch (e) {
      if (mounted) setState(() => _error = e.toString());
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  List<_DmGroup> _buildGroups(String myUsername) {
    final buckets = <String, List<FriendicaDirectMessage>>{};
    for (final m in _messages) {
      final peer = m.peerFor(myUsername);
      final key = _groupMode == _DmGroupMode.contact
          ? 'peer:${peer.id != 0 ? peer.id : peer.screenName.toLowerCase()}'
          : (m.parentUri.isNotEmpty
              ? 'uri:${m.parentUri}'
              : 'subj:${peer.screenName.toLowerCase()}|${m.title.trim().toLowerCase()}');
      buckets.putIfAbsent(key, () => []).add(m);
    }

    final groups = <_DmGroup>[];
    for (final entry in buckets.entries) {
      final msgs = entry.value..sort((a, b) => a.createdAt.compareTo(b.createdAt));
      final latest = msgs.last;
      final peer = latest.peerFor(myUsername);
      final subject = msgs.firstWhere(
        (m) => m.title.trim().isNotEmpty,
        orElse: () => latest,
      ).title.trim();

      groups.add(
        _DmGroup(
          key: entry.key,
          title: _groupMode == _DmGroupMode.contact
              ? peer.name
              : (subject.isNotEmpty ? subject : peer.name),
          peerName: peer.name,
          peerScreenName: peer.screenName,
          peerAvatar: peer.avatar,
          peerId: peer.id,
          parentUri: latest.parentUri,
          messages: msgs,
        ),
      );
    }

    // Newest conversation on top
    groups.sort((a, b) => b.latest.createdAt.compareTo(a.latest.createdAt));
    return groups;
  }

  Future<void> _selectGroup(_DmGroup group) async {
    setState(() {
      _selectedGroupKey = group.key;
      _expandedConversationMessages = null;
    });
    _scrollToLatest();

    final client = ref.read(apiClientProvider);
    if (client == null) return;

    // Mark unread messages seen
    for (final m in group.messages.where((m) => !m.seen)) {
      client.markDirectMessageSeen(m.id);
    }

    // In conversation mode, load complete server thread via /api/direct_messages/conversation
    if (_groupMode == _DmGroupMode.conversation && group.parentUri.isNotEmpty) {
      setState(() => _loadingThread = true);
      try {
        final full = await client.getDirectMessageConversation(group.parentUri);
        full.sort((a, b) => a.createdAt.compareTo(b.createdAt));
        if (mounted && _selectedGroupKey == group.key && full.isNotEmpty) {
          setState(() => _expandedConversationMessages = full);
          _scrollToLatest();
        }
      } catch (_) {
        // Fallback silently to already loaded messages
      } finally {
        if (mounted) setState(() => _loadingThread = false);
      }
    }
  }

  Future<void> _sendReply(_DmGroup group, List<FriendicaDirectMessage> msgs) async {
    final text = _replyCtrl.text.trim();
    final client = ref.read(apiClientProvider);
    if (text.isEmpty || client == null || msgs.isEmpty) return;

    setState(() => _sending = true);
    try {
      await client.sendDirectMessage(
        recipientUserId: group.peerId,
        text: text,
        title: group.latest.title,
        replyToId: msgs.last.id,
      );
      _replyCtrl.clear();
      await _load();
      await _selectGroup(group);
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Fehler: $e')));
      }
    } finally {
      if (mounted) setState(() => _sending = false);
    }
  }

  Future<void> _newMessageDialog() async {
    final circles = await ref.read(circlesWithMembersProvider.future);
    final contactMap = <int, CircleContact>{};
    for (final c in circles) {
      for (final m in c.members) {
        contactMap[m.cid] = m;
      }
    }
    final contacts = contactMap.values.toList()
      ..sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));

    if (!mounted) return;
    CircleContact? selected = contacts.isNotEmpty ? contacts.first : null;
    final titleCtrl = TextEditingController();
    final bodyCtrl = TextEditingController();

    final sent = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setLocal) => AlertDialog(
          title: const Text('Neue private Nachricht'),
          content: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 460),
            child: SingleChildScrollView(
              child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (contacts.isNotEmpty)
                  DropdownButtonFormField<CircleContact>(
                    initialValue: selected,
                    isExpanded: true,
                    decoration: const InputDecoration(
                      labelText: 'Empfänger',
                      prefixIcon: Icon(Icons.person_outline),
                    ),
                    items: contacts
                        .map(
                          (c) => DropdownMenuItem(
                            value: c,
                            child: Text('${c.name} (@${c.screenName})',
                                overflow: TextOverflow.ellipsis),
                          ),
                        )
                        .toList(),
                    onChanged: (v) => setLocal(() => selected = v),
                  )
                else
                  const Text('Keine Kontakte in deinen Kreisen gefunden.'),
                const SizedBox(height: 12),
                TextField(
                  controller: titleCtrl,
                  decoration: const InputDecoration(
                    labelText: 'Betreff',
                    prefixIcon: Icon(Icons.subject_rounded),
                  ),
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: bodyCtrl,
                  minLines: 4,
                  maxLines: 8,
                  decoration: const InputDecoration(
                    labelText: 'Nachricht',
                    alignLabelWithHint: true,
                  ),
                ),
              ],
            ),
            ),
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Abbrechen')),
            FilledButton.icon(
              onPressed: selected == null
                  ? null
                  : () async {
                      if (bodyCtrl.text.trim().isEmpty) return;
                      final client = ref.read(apiClientProvider);
                      if (client == null) return;
                      await client.sendDirectMessage(
                        recipientUserId: selected!.cid,
                        title: titleCtrl.text.trim(),
                        text: bodyCtrl.text.trim(),
                      );
                      if (ctx.mounted) Navigator.pop(ctx, true);
                    },
              icon: const Icon(Icons.send_rounded, size: 17),
              label: const Text('Senden'),
            ),
          ],
        ),
      ),
    );
    if (sent == true) _load();
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final myUser = ref.watch(accountsProvider).activeAccount?.username ?? '';
    final groups = _buildGroups(myUser);
    final activeGroup = groups.isEmpty
        ? null
        : groups.firstWhere(
            (g) => g.key == _selectedGroupKey,
            orElse: () => groups.first,
          );
    final activeMsgs = (_selectedGroupKey == activeGroup?.key &&
            _expandedConversationMessages != null)
        ? _expandedConversationMessages!
        : (activeGroup?.messages ?? const <FriendicaDirectMessage>[]);
    final isWide = MediaQuery.of(context).size.width >= 820;

    return Column(
      children: [
        // Modern Elevated Header (compact on phones, full header on desktop)
        Container(
          padding: EdgeInsets.symmetric(
            horizontal: isWide ? 18 : 10,
            vertical: isWide ? 12 : 8,
          ),
          decoration: BoxDecoration(
            color: Theme.of(context).cardTheme.color,
            border: Border(bottom: BorderSide(color: cs.outlineVariant.withValues(alpha: 0.6))),
          ),
          child: isWide
              ? Wrap(
                  spacing: 12,
                  runSpacing: 8,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Container(
                          padding: const EdgeInsets.all(8),
                          decoration: BoxDecoration(
                            color: cs.primary.withValues(alpha: 0.14),
                            borderRadius: BorderRadius.circular(10),
                          ),
                          child: Icon(Icons.forum_rounded, color: cs.primary, size: 20),
                        ),
                        const SizedBox(width: 10),
                        Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              'Private Nachrichten',
                              style: Theme.of(context)
                                  .textTheme
                                  .titleMedium
                                  ?.copyWith(fontWeight: FontWeight.w800),
                            ),
                            Text(
                              '${groups.length} gruppierte ${_groupMode == _DmGroupMode.conversation ? "Konversationen" : "Kontakte"}',
                              style: Theme.of(context)
                                  .textTheme
                                  .labelSmall
                                  ?.copyWith(color: cs.onSurfaceVariant),
                            ),
                          ],
                        ),
                      ],
                    ),
                    SegmentedButton<_DmGroupMode>(
                      style: const ButtonStyle(visualDensity: VisualDensity.compact),
                      segments: const [
                        ButtonSegment(
                          value: _DmGroupMode.conversation,
                          icon: Icon(Icons.topic_outlined, size: 16),
                          label: Text('Konversationen'),
                        ),
                        ButtonSegment(
                          value: _DmGroupMode.contact,
                          icon: Icon(Icons.people_outline_rounded, size: 16),
                          label: Text('Kontakte'),
                        ),
                      ],
                      selected: {_groupMode},
                      onSelectionChanged: (s) => setState(() {
                        _groupMode = s.first;
                        _selectedGroupKey = null;
                        _expandedConversationMessages = null;
                      }),
                    ),
                    SizedBox(
                      width: 240,
                      child: TextField(
                        controller: _searchCtrl,
                        decoration: InputDecoration(
                          hintText: 'Nachrichten durchsuchen…',
                          prefixIcon: const Icon(Icons.search_rounded, size: 18),
                          isDense: true,
                          contentPadding: const EdgeInsets.symmetric(vertical: 8, horizontal: 10),
                          suffixIcon: _searchCtrl.text.isNotEmpty
                              ? IconButton(
                                  icon: const Icon(Icons.clear, size: 16),
                                  onPressed: () {
                                    _searchCtrl.clear();
                                    _load();
                                  },
                                )
                              : null,
                        ),
                        onSubmitted: (_) => _search(),
                      ),
                    ),
                    FilledButton.icon(
                      onPressed: _newMessageDialog,
                      icon: const Icon(Icons.add_comment_outlined, size: 17),
                      label: const Text('Neu'),
                    ),
                    IconButton(
                      tooltip: 'Aktualisieren',
                      onPressed: _load,
                      icon: const Icon(Icons.refresh_rounded),
                    ),
                  ],
                )
              : Column(
                  children: [
                    Row(
                      children: [
                        Expanded(
                          child: SegmentedButton<_DmGroupMode>(
                            showSelectedIcon: false,
                            style: const ButtonStyle(visualDensity: VisualDensity.compact),
                            segments: const [
                              ButtonSegment(
                                value: _DmGroupMode.conversation,
                                label: Text('Threads', style: TextStyle(fontSize: 12.5)),
                              ),
                              ButtonSegment(
                                value: _DmGroupMode.contact,
                                label: Text('Kontakte', style: TextStyle(fontSize: 12.5)),
                              ),
                            ],
                            selected: {_groupMode},
                            onSelectionChanged: (s) => setState(() {
                              _groupMode = s.first;
                              _selectedGroupKey = null;
                              _expandedConversationMessages = null;
                            }),
                          ),
                        ),
                        const SizedBox(width: 8),
                        FilledButton.tonalIcon(
                          style: FilledButton.styleFrom(
                            visualDensity: VisualDensity.compact,
                            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                          ),
                          onPressed: _newMessageDialog,
                          icon: const Icon(Icons.add_comment_outlined, size: 16),
                          label: const Text('Neu', style: TextStyle(fontSize: 12.5)),
                        ),
                        IconButton(
                          tooltip: 'Aktualisieren',
                          visualDensity: VisualDensity.compact,
                          onPressed: _load,
                          icon: const Icon(Icons.refresh_rounded, size: 20),
                        ),
                      ],
                    ),
                    const SizedBox(height: 6),
                    TextField(
                      controller: _searchCtrl,
                      decoration: InputDecoration(
                        hintText: 'Nachrichten durchsuchen…',
                        prefixIcon: const Icon(Icons.search_rounded, size: 18),
                        isDense: true,
                        contentPadding: const EdgeInsets.symmetric(vertical: 8, horizontal: 10),
                        suffixIcon: _searchCtrl.text.isNotEmpty
                            ? IconButton(
                                icon: const Icon(Icons.clear, size: 16),
                                onPressed: () {
                                  _searchCtrl.clear();
                                  _load();
                                },
                              )
                            : null,
                      ),
                      onSubmitted: (_) => _search(),
                    ),
                  ],
                ),
        ),
        if (_error != null)
          Padding(
            padding: const EdgeInsets.all(10),
            child: Text(_error!, style: TextStyle(color: cs.error)),
          ),
        Expanded(
          child: _loading
              ? const Center(child: CircularProgressIndicator())
              : groups.isEmpty
                  ? const Center(child: Text('Keine privaten Nachrichten vorhanden.'))
                  : isWide
                      ? Row(
                          children: [
                            SizedBox(
                              width: 340,
                              child: _buildGroupList(groups, activeGroup?.key),
                            ),
                            const VerticalDivider(width: 1),
                            Expanded(
                              child: activeGroup != null
                                  ? _buildChatPane(activeGroup, activeMsgs)
                                  : const SizedBox.shrink(),
                            ),
                          ],
                        )
                      : _buildGroupList(groups, activeGroup?.key, openPageOnTap: true),
        ),
      ],
    );
  }

  Widget _buildGroupList(
    List<_DmGroup> groups,
    String? activeKey, {
    bool openPageOnTap = false,
  }) {
    final cs = Theme.of(context).colorScheme;
    return ListView.separated(
      padding: const EdgeInsets.all(10),
      itemCount: groups.length,
      separatorBuilder: (_, _) => const SizedBox(height: 6),
      itemBuilder: (context, idx) {
        final g = groups[idx];
        final selected = g.key == activeKey;
        return Material(
          color: selected
              ? cs.primary.withValues(alpha: 0.12)
              : Theme.of(context).cardTheme.color,
          borderRadius: BorderRadius.circular(14),
          child: InkWell(
            borderRadius: BorderRadius.circular(14),
            onTap: () async {
              await _selectGroup(g);
              if (openPageOnTap && context.mounted) {
                Navigator.of(context).push(
                  MaterialPageRoute(
                    builder: (_) => Scaffold(
                      appBar: AppBar(title: Text(g.title)),
                      body: SafeArea(
                        child: _buildChatPane(
                          g,
                          _expandedConversationMessages ?? g.messages,
                        ),
                      ),
                    ),
                  ),
                );
              }
            },
            child: Container(
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(14),
                border: Border.all(
                  color: selected
                      ? cs.primary
                      : cs.outlineVariant.withValues(alpha: 0.55),
                  width: selected ? 1.5 : 1,
                ),
              ),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Stack(
                    children: [
                      CircleAvatar(
                        radius: 22,
                        backgroundImage: g.peerAvatar.isNotEmpty
                            ? CachedNetworkImageProvider(g.peerAvatar)
                            : null,
                        child: g.peerAvatar.isEmpty ? const Icon(Icons.person) : null,
                      ),
                      if (g.unreadCount > 0)
                        Positioned(
                          right: 0,
                          top: 0,
                          child: Container(
                            width: 12,
                            height: 12,
                            decoration: BoxDecoration(
                              color: cs.primary,
                              shape: BoxShape.circle,
                              border: Border.all(color: Colors.white, width: 2),
                            ),
                          ),
                        ),
                    ],
                  ),
                  const SizedBox(width: 11),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            Expanded(
                              child: Text(
                                g.title,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontWeight: g.unreadCount > 0 || selected
                                      ? FontWeight.w800
                                      : FontWeight.w700,
                                  fontSize: 13.5,
                                ),
                              ),
                            ),
                            const SizedBox(width: 6),
                            Text(
                              DateFormat('dd.MM.').format(g.latest.createdAt.toLocal()),
                              style: Theme.of(context)
                                  .textTheme
                                  .labelSmall
                                  ?.copyWith(color: cs.onSurfaceVariant),
                            ),
                          ],
                        ),
                        if (_groupMode == _DmGroupMode.conversation && g.title != g.peerName)
                          Text(
                            g.peerName,
                            style: TextStyle(
                              fontSize: 11.5,
                              color: cs.primary,
                              fontWeight: FontWeight.w600,
                            ),
                            overflow: TextOverflow.ellipsis,
                          ),
                        const SizedBox(height: 3),
                        Row(
                          children: [
                            Expanded(
                              child: Text(
                                g.latest.text.replaceAll('\n', ' '),
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                                style: Theme.of(context)
                                    .textTheme
                                    .bodySmall
                                    ?.copyWith(color: cs.onSurfaceVariant),
                              ),
                            ),
                            const SizedBox(width: 6),
                            Container(
                              padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                              decoration: BoxDecoration(
                                color: g.unreadCount > 0
                                    ? cs.primary
                                    : cs.surfaceContainerHighest,
                                borderRadius: BorderRadius.circular(10),
                              ),
                              child: Text(
                                '${g.messages.length}',
                                style: TextStyle(
                                  fontSize: 10.5,
                                  fontWeight: FontWeight.bold,
                                  color: g.unreadCount > 0 ? cs.onPrimary : cs.onSurfaceVariant,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }

  Widget _buildChatPane(_DmGroup group, List<FriendicaDirectMessage> msgs) {
    final cs = Theme.of(context).colorScheme;
    final myUser = ref.watch(accountsProvider).activeAccount?.username ?? '';
    return Column(
      children: [
        // Conversation Header
        Container(
          width: double.infinity,
          padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 12),
          decoration: BoxDecoration(
            color: Theme.of(context).cardTheme.color,
            border: Border(bottom: BorderSide(color: cs.outlineVariant.withValues(alpha: 0.6))),
          ),
          child: Row(
            children: [
              CircleAvatar(
                radius: 18,
                backgroundImage: group.peerAvatar.isNotEmpty
                    ? CachedNetworkImageProvider(group.peerAvatar)
                    : null,
                child: group.peerAvatar.isEmpty ? const Icon(Icons.person) : null,
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      group.title,
                      style: const TextStyle(fontWeight: FontWeight.w800, fontSize: 15),
                      overflow: TextOverflow.ellipsis,
                    ),
                    Text(
                      '${group.peerName} (@${group.peerScreenName}) • ${msgs.length} Nachrichten',
                      style: Theme.of(context)
                          .textTheme
                          .bodySmall
                          ?.copyWith(color: cs.onSurfaceVariant),
                    ),
                  ],
                ),
              ),
              if (_loadingThread)
                const SizedBox(
                  width: 18,
                  height: 18,
                  child: CircularProgressIndicator(strokeWidth: 2),
                ),
              IconButton(
                tooltip: 'Zur letzten Nachricht springen',
                onPressed: () => _scrollToLatest(animate: true),
                icon: const Icon(Icons.vertical_align_bottom_rounded, size: 20),
              ),
            ],
          ),
        ),
        Expanded(
          child: ListView.builder(
            controller: _chatScrollCtrl,
            padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 16),
            itemCount: msgs.length,
            itemBuilder: (context, i) {
              final m = msgs[i];
              final isMe = m.senderScreenName.toLowerCase() == myUser.toLowerCase();
              final prevDay = i > 0 ? DateFormat('yyyy-MM-dd').format(msgs[i - 1].createdAt.toLocal()) : null;
              final curDay = DateFormat('yyyy-MM-dd').format(m.createdAt.toLocal());
              final showDayDivider = prevDay != curDay;

              return Column(
                children: [
                  if (showDayDivider)
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: 10),
                      child: Container(
                        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
                        decoration: BoxDecoration(
                          color: cs.surfaceContainerHighest.withValues(alpha: 0.7),
                          borderRadius: BorderRadius.circular(12),
                        ),
                        child: Text(
                          DateFormat('dd.MM.yyyy').format(m.createdAt.toLocal()),
                          style: Theme.of(context)
                              .textTheme
                              .labelSmall
                              ?.copyWith(fontWeight: FontWeight.w600),
                        ),
                      ),
                    ),
                  Align(
                    alignment: isMe ? Alignment.centerRight : Alignment.centerLeft,
                    child: Container(
                      constraints: const BoxConstraints(maxWidth: 560),
                      margin: const EdgeInsets.symmetric(vertical: 4),
                      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                      decoration: BoxDecoration(
                        color: isMe
                            ? cs.primary
                            : Theme.of(context).cardTheme.color,
                        borderRadius: BorderRadius.only(
                          topLeft: const Radius.circular(16),
                          topRight: const Radius.circular(16),
                          bottomLeft: Radius.circular(isMe ? 16 : 4),
                          bottomRight: Radius.circular(isMe ? 4 : 16),
                        ),
                        border: isMe
                            ? null
                            : Border.all(color: cs.outlineVariant.withValues(alpha: 0.7)),
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          if (_groupMode == _DmGroupMode.contact && m.title.trim().isNotEmpty)
                            Padding(
                              padding: const EdgeInsets.only(bottom: 4),
                              child: Text(
                                m.title,
                                style: TextStyle(
                                  fontWeight: FontWeight.w700,
                                  fontSize: 12,
                                  color: isMe ? cs.onPrimary.withValues(alpha: 0.9) : cs.primary,
                                ),
                              ),
                            ),
                          SelectableText(
                            m.text,
                            style: TextStyle(
                              color: isMe ? cs.onPrimary : cs.onSurface,
                              height: 1.4,
                            ),
                          ),
                          const SizedBox(height: 4),
                          Align(
                            alignment: Alignment.bottomRight,
                            child: Text(
                              '${m.senderName} • ${DateFormat('HH:mm').format(m.createdAt.toLocal())}',
                              style: TextStyle(
                                fontSize: 10.5,
                                color: isMe
                                    ? cs.onPrimary.withValues(alpha: 0.75)
                                    : cs.onSurfaceVariant,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ],
              );
            },
          ),
        ),
        // Modern Pill Reply Bar
        Container(
          padding: const EdgeInsets.fromLTRB(16, 10, 16, 14),
          decoration: BoxDecoration(
            color: Theme.of(context).cardTheme.color,
            border: Border(top: BorderSide(color: cs.outlineVariant.withValues(alpha: 0.6))),
          ),
          child: Row(
            children: [
              Expanded(
                child: TextField(
                  controller: _replyCtrl,
                  minLines: 1,
                  maxLines: 4,
                  decoration: const InputDecoration(
                    hintText: 'Antwort schreiben…',
                    contentPadding: EdgeInsets.symmetric(horizontal: 16, vertical: 10),
                  ),
                ),
              ),
              const SizedBox(width: 10),
              FilledButton.icon(
                onPressed: _sending ? null : () => _sendReply(group, msgs),
                icon: _sending
                    ? const SizedBox(
                        width: 16,
                        height: 16,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Icon(Icons.send_rounded, size: 17),
                label: const Text('Senden'),
              ),
            ],
          ),
        ),
      ],
    );
  }
}
