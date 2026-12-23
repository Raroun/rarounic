// SPDX-License-Identifier: AGPL-3.0-or-later

import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';
import 'package:material_ui/material_ui.dart';

import '../../app/theme.dart';
import '../../core/l10n/app_l10n.dart';
import '../../core/models/friendica_models.dart';
import '../../core/state/app_providers.dart';
import '../profile/account_profile_dialog.dart';

class NotificationsView extends ConsumerStatefulWidget {
  const NotificationsView({super.key, required this.onSelectStatus});
  final ValueChanged<FriendicaStatus> onSelectStatus;

  @override
  ConsumerState<NotificationsView> createState() => _NotificationsViewState();
}

class _NotificationsViewState extends ConsumerState<NotificationsView> {
  List<FriendicaNotification> _notifications = [];
  List<FriendicaAccount> _followRequests = [];
  bool _loading = true;
  String? _error;
  String _filter = 'all'; // all | unread | mention | favourite | reblog | follow

  void _openProfile(FriendicaAccount account) {
    showAccountProfile(
      context,
      account,
      onSelectStatus: widget.onSelectStatus,
    );
  }

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final client = ref.read(apiClientProvider);
    if (client == null) return;
    final caps = ref.read(serverCapabilitiesProvider);
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final results = await Future.wait([
        client.getNotifications(includeAll: true, limit: 40),
        client.getNotifications(includeAll: false, limit: 40).catchError(
              (_) => const <FriendicaNotification>[],
            ),
        if (caps.isFriendica)
          client.getUnseenNativeNotifications()
        else
          Future.value(const <FriendicaNotification>[]),
        client.getFollowRequests().catchError((_) => const <FriendicaAccount>[]),
      ]);
      final allNotifs = results[0] as List<FriendicaNotification>;
      final unseenV1 = results[1] as List<FriendicaNotification>;
      final unseenNative = results[2] as List<FriendicaNotification>;
      final followReqs = results[3] as List<FriendicaAccount>;

      // Merge all + unseen-only lists so older unseen items and Friendica-native
      // unseen notifications always show up in the Unread tab and match the bell badge.
      final byId = <String, FriendicaNotification>{};
      for (final n in allNotifs) {
        byId[n.id] = n;
      }
      for (final n in unseenV1) {
        byId[n.id] = n;
      }
      for (final n in unseenNative) {
        final existing = byId[n.id];
        if (existing == null) {
          byId[n.id] = n;
        } else if (existing.dismissed) {
          // Native Friendica API still reports seen == 0 -> ensure it appears in Unread
          // so the tab always stays in sync with the sidebar bell badge.
          byId[n.id] = FriendicaNotification(
            id: existing.id,
            type: existing.type,
            createdAt: existing.createdAt,
            account: existing.account,
            status: existing.status,
            dismissed: false,
          );
        }
      }
      final merged = byId.values.toList()
        ..sort((a, b) => b.createdAt.compareTo(a.createdAt));

      if (mounted) {
        setState(() {
          _notifications = merged;
          _followRequests = followReqs;
        });
        ref.invalidate(unreadNotificationCountProvider);
      }
    } catch (e) {
      if (mounted) setState(() => _error = e.toString());
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _handleFollowRequest(FriendicaAccount req, String action) async {
    final client = ref.read(apiClientProvider);
    if (client == null) return;
    try {
      await client.handleFollowRequest(req.id, action);
      setState(() => _followRequests.removeWhere((a) => a.id == req.id));
      ref.invalidate(unreadNotificationCountProvider);
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(context.tr('Fehler: $e', 'Error: $e'))),
        );
      }
    }
  }

  Future<void> _dismiss(FriendicaNotification n) async {
    final client = ref.read(apiClientProvider);
    if (client == null) return;
    try {
      await client.dismissNotification(n.id);
      await _load();
    } catch (_) {}
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final filtered = _notifications.where((n) {
      return switch (_filter) {
        'unread' => !n.dismissed,
        'mention' => n.type == 'mention' || n.type == 'status',
        'favourite' => n.type == 'favourite',
        'reblog' => n.type == 'reblog',
        'follow' => n.type == 'follow' || n.type == 'follow_request',
        _ => true,
      };
    }).toList();

    final unreadTotal = _notifications.where((n) => !n.dismissed).length;
    final isWide = MediaQuery.sizeOf(context).width >= 820;

    return Column(
      children: [
        // Unified 56 px Full-Width Top Header (Desktop only — mobile uses AppBar title!)
        if (isWide)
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
                  child: Icon(Icons.notifications_rounded, color: cs.primary, size: 18),
                ),
                const SizedBox(width: 10),
                Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      context.tr('Benachrichtigungen', 'Notifications'),
                      style: Theme.of(context)
                          .textTheme
                          .titleMedium
                          ?.copyWith(fontWeight: FontWeight.w800),
                    ),
                    Text(
                      unreadTotal > 0
                          ? context.tr('$unreadTotal ungelesen', '$unreadTotal unread')
                          : context.tr('Alles auf dem neuesten Stand', 'All caught up'),
                      style: Theme.of(context)
                          .textTheme
                          .labelSmall
                          ?.copyWith(color: cs.onSurfaceVariant),
                    ),
                  ],
                ),
                const Spacer(),
                OutlinedButton.icon(
                  onPressed: () async {
                    final client = ref.read(apiClientProvider);
                    if (client == null) return;
                    await client.clearNotifications();
                    _load();
                  },
                  icon: const Icon(Icons.done_all_rounded, size: 17),
                  label: Text(context.tr('Alle gelesen', 'Mark all read')),
                ),
                const SizedBox(width: 4),
                IconButton(
                  tooltip: context.tr('Aktualisieren', 'Refresh'),
                  onPressed: _load,
                  icon: const Icon(Icons.refresh_rounded),
                ),
              ],
            ),
          ),
        // Filter Pill Bar (with compact mobile action icons so the list has maximum vertical space)
        Container(
          width: double.infinity,
          padding: EdgeInsets.symmetric(horizontal: isWide ? 18 : 10, vertical: 6),
          decoration: BoxDecoration(
            color: Theme.of(context).cardTheme.color?.withValues(alpha: 0.65),
            border: Border(bottom: BorderSide(color: cs.outlineVariant.withValues(alpha: 0.45))),
          ),
          child: Row(
            children: [
              Expanded(
                child: SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  child: Row(
                    children: [
                      for (final entry in [
                        ('all', context.tr('Alle', 'All'), Icons.all_inbox_outlined),
                        ('unread', context.tr('Ungelesen', 'Unread'), Icons.mark_email_unread_outlined),
                        ('mention', context.tr('Erwähnungen', 'Mentions'), Icons.alternate_email_rounded),
                        ('favourite', context.tr('Likes', 'Likes'), Icons.thumb_up_outlined),
                        ('reblog', context.tr('Geteilt', 'Shared'), Icons.repeat_rounded),
                        ('follow', context.tr('Folgen', 'Follows'), Icons.person_add_outlined),
                      ])
                        Padding(
                          padding: const EdgeInsets.only(right: 6),
                          child: ChoiceChip(
                            avatar: Icon(entry.$3, size: 15),
                            label: Text(entry.$2, style: const TextStyle(fontSize: 12)),
                            selected: _filter == entry.$1,
                            visualDensity: VisualDensity.compact,
                            onSelected: (_) => setState(() => _filter = entry.$1),
                          ),
                        ),
                    ],
                  ),
                ),
              ),
              if (!isWide) ...[
                IconButton(
                  tooltip: context.tr('Alle als gelesen markieren', 'Mark all as read'),
                  visualDensity: VisualDensity.compact,
                  onPressed: () async {
                    final client = ref.read(apiClientProvider);
                    if (client == null) return;
                    await client.clearNotifications();
                    _load();
                  },
                  icon: const Icon(Icons.done_all_rounded, size: 19),
                ),
                IconButton(
                  tooltip: context.tr('Aktualisieren', 'Refresh'),
                  visualDensity: VisualDensity.compact,
                  onPressed: _load,
                  icon: const Icon(Icons.refresh_rounded, size: 19),
                ),
              ],
            ],
          ),
        ),
        if (_error != null)
          Padding(
            padding: const EdgeInsets.all(12),
            child: Text(_error!, style: TextStyle(color: cs.error)),
          ),
        Expanded(
          child: _loading
              ? const Center(child: CircularProgressIndicator())
              : Center(
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 880),
                    child: ListView(
                      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
                      children: [
                        if (_followRequests.isNotEmpty) ...[
                          _SectionHeader(
                            title: context.tr(
                              'Kontaktanfragen (${_followRequests.length})',
                              'Follow requests (${_followRequests.length})',
                            ),
                            color: const Color(0xFFF59E0B),
                          ),
                          for (final req in _followRequests)
                            Card(
                              margin: const EdgeInsets.only(bottom: 8),
                              child: Padding(
                                padding: const EdgeInsets.all(12),
                                child: isWide
                                    ? Row(
                                        children: [
                                          Expanded(
                                            child: Tooltip(
                                              message: context.tr(
                                                'Profil & Beiträge ansehen',
                                                'View profile & posts',
                                              ),
                                              child: InkWell(
                                                borderRadius: BorderRadius.circular(10),
                                                onTap: () => _openProfile(req),
                                                child: Padding(
                                                  padding: const EdgeInsets.symmetric(
                                                    vertical: 2,
                                                    horizontal: 2,
                                                  ),
                                                  child: Row(
                                                    children: [
                                                      CircleAvatar(
                                                        radius: 22,
                                                        backgroundImage: req.avatar.isNotEmpty
                                                            ? CachedNetworkImageProvider(req.avatar)
                                                            : null,
                                                        child: req.avatar.isEmpty
                                                            ? const Icon(Icons.person)
                                                            : null,
                                                      ),
                                                      const SizedBox(width: 12),
                                                      Expanded(
                                                        child: Column(
                                                          crossAxisAlignment:
                                                              CrossAxisAlignment.start,
                                                          children: [
                                                            Text(
                                                              req.effectiveName,
                                                              style: const TextStyle(
                                                                fontWeight: FontWeight.w700,
                                                              ),
                                                              overflow: TextOverflow.ellipsis,
                                                            ),
                                                            Text(
                                                              '@${req.acct}',
                                                              style: Theme.of(context)
                                                                  .textTheme
                                                                  .bodySmall
                                                                  ?.copyWith(
                                                                    color: cs.onSurfaceVariant,
                                                                  ),
                                                              overflow: TextOverflow.ellipsis,
                                                            ),
                                                          ],
                                                        ),
                                                      ),
                                                    ],
                                                  ),
                                                ),
                                              ),
                                            ),
                                          ),
                                          const SizedBox(width: 8),
                                          Wrap(
                                            spacing: 6,
                                            children: [
                                              FilledButton.tonal(
                                                onPressed: () =>
                                                    _handleFollowRequest(req, 'authorize'),
                                                child: Text(context.tr('Annehmen', 'Accept')),
                                              ),
                                              OutlinedButton(
                                                onPressed: () =>
                                                    _handleFollowRequest(req, 'reject'),
                                                child: Text(context.tr('Ablehnen', 'Reject')),
                                              ),
                                              TextButton(
                                                onPressed: () =>
                                                    _handleFollowRequest(req, 'ignore'),
                                                child: Text(context.tr('Ignorieren', 'Ignore')),
                                              ),
                                            ],
                                          ),
                                        ],
                                      )
                                    : Column(
                                        crossAxisAlignment: CrossAxisAlignment.stretch,
                                        children: [
                                          InkWell(
                                            borderRadius: BorderRadius.circular(10),
                                            onTap: () => _openProfile(req),
                                            child: Row(
                                              children: [
                                                CircleAvatar(
                                                  radius: 20,
                                                  backgroundImage: req.avatar.isNotEmpty
                                                      ? CachedNetworkImageProvider(req.avatar)
                                                      : null,
                                                  child: req.avatar.isEmpty
                                                      ? const Icon(Icons.person)
                                                      : null,
                                                ),
                                                const SizedBox(width: 10),
                                                Expanded(
                                                  child: Column(
                                                    crossAxisAlignment: CrossAxisAlignment.start,
                                                    children: [
                                                      Text(
                                                        req.effectiveName,
                                                        style: const TextStyle(
                                                          fontWeight: FontWeight.w700,
                                                        ),
                                                        overflow: TextOverflow.ellipsis,
                                                      ),
                                                      Text(
                                                        '@${req.acct}',
                                                        style: Theme.of(context)
                                                            .textTheme
                                                            .bodySmall
                                                            ?.copyWith(color: cs.onSurfaceVariant),
                                                        overflow: TextOverflow.ellipsis,
                                                      ),
                                                    ],
                                                  ),
                                                ),
                                                Icon(
                                                  Icons.chevron_right_rounded,
                                                  size: 18,
                                                  color: cs.onSurfaceVariant,
                                                ),
                                              ],
                                            ),
                                          ),
                                          const SizedBox(height: 8),
                                          Wrap(
                                            spacing: 6,
                                            runSpacing: 6,
                                            children: [
                                              FilledButton.tonal(
                                                style: FilledButton.styleFrom(
                                                  visualDensity: VisualDensity.compact,
                                                ),
                                                onPressed: () =>
                                                    _handleFollowRequest(req, 'authorize'),
                                                child: Text(context.tr('Annehmen', 'Accept')),
                                              ),
                                              OutlinedButton(
                                                style: OutlinedButton.styleFrom(
                                                  visualDensity: VisualDensity.compact,
                                                ),
                                                onPressed: () =>
                                                    _handleFollowRequest(req, 'reject'),
                                                child: Text(context.tr('Ablehnen', 'Reject')),
                                              ),
                                              TextButton(
                                                style: TextButton.styleFrom(
                                                  visualDensity: VisualDensity.compact,
                                                ),
                                                onPressed: () =>
                                                    _handleFollowRequest(req, 'ignore'),
                                                child: Text(context.tr('Ignorieren', 'Ignore')),
                                              ),
                                            ],
                                          ),
                                        ],
                                      ),
                              ),
                            ),
                          const SizedBox(height: 12),
                        ],
                        if (filtered.isEmpty)
                          Padding(
                            padding: const EdgeInsets.all(48),
                            child: Center(
                              child: Text(
                                context.tr(
                                  'Keine Benachrichtigungen in dieser Ansicht.',
                                  'No notifications in this view.',
                                ),
                              ),
                            ),
                          )
                        else
                          ..._buildGroupedList(context, filtered),
                      ],
                    ),
                  ),
                ),
        ),
      ],
    );
  }

  List<Widget> _buildGroupedList(BuildContext context, List<FriendicaNotification> items) {
    final now = DateTime.now();
    final today = <FriendicaNotification>[];
    final thisWeek = <FriendicaNotification>[];
    final older = <FriendicaNotification>[];

    for (final n in items) {
      final diff = now.difference(n.createdAt.toLocal());
      if (diff.inHours < 24 && n.createdAt.toLocal().day == now.day) {
        today.add(n);
      } else if (diff.inDays < 7) {
        thisWeek.add(n);
      } else {
        older.add(n);
      }
    }

    final widgets = <Widget>[];
    void addSection(String title, List<FriendicaNotification> list) {
      if (list.isEmpty) return;
      widgets.add(_SectionHeader(title: title));
      for (final n in list) {
        widgets.add(_NotificationTile(
          notification: n,
          onDismiss: () => _dismiss(n),
          onOpenProfile: () => _openProfile(n.account),
          onTap: n.status != null
              ? () {
                  if (!n.dismissed) _dismiss(n);
                  widget.onSelectStatus(n.status!);
                }
              : () => _openProfile(n.account),
        ));
      }
      widgets.add(const SizedBox(height: 8));
    }

    addSection(context.tr('Heute', 'Today'), today);
    addSection(context.tr('Diese Woche', 'This week'), thisWeek);
    addSection(context.tr('Älter', 'Older'), older);
    return widgets;
  }
}

class _SectionHeader extends StatelessWidget {
  const _SectionHeader({required this.title, this.color});
  final String title;
  final Color? color;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.fromLTRB(4, 6, 4, 8),
      child: Text(
        title.toUpperCase(),
        style: TextStyle(
          fontSize: 11,
          letterSpacing: 0.9,
          fontWeight: FontWeight.w800,
          color: color ?? cs.onSurfaceVariant,
        ),
      ),
    );
  }
}

class _NotificationTile extends StatelessWidget {
  const _NotificationTile({
    required this.notification,
    required this.onDismiss,
    required this.onOpenProfile,
    this.onTap,
  });

  final FriendicaNotification notification;
  final VoidCallback onDismiss;
  final VoidCallback onOpenProfile;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final meta = _typeMeta(context, notification.type);
    final unread = !notification.dismissed;

    return Card(
      margin: const EdgeInsets.only(bottom: 8),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: Container(
          decoration: unread
              ? BoxDecoration(
                  color: cs.primary.withValues(alpha: 0.06),
                  border: Border(left: BorderSide(color: meta.color, width: 4)),
                )
              : null,
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              // Avatar with Semantic Colored Badge (clickable -> opens person's profile & posts!)
              Tooltip(
                message: context.tr('Profil & Beiträge ansehen', 'View profile & posts'),
                child: MouseRegion(
                  cursor: SystemMouseCursors.click,
                  child: GestureDetector(
                    onTap: onOpenProfile,
                    child: Stack(
                      clipBehavior: Clip.none,
                      children: [
                        CircleAvatar(
                          radius: 22,
                          backgroundImage: notification.account.avatar.isNotEmpty
                              ? CachedNetworkImageProvider(notification.account.avatar)
                              : null,
                          child: notification.account.avatar.isEmpty
                              ? const Icon(Icons.person)
                              : null,
                        ),
                        Positioned(
                          right: -3,
                          bottom: -3,
                          child: Container(
                            padding: const EdgeInsets.all(4),
                            decoration: BoxDecoration(
                              color: meta.color,
                              shape: BoxShape.circle,
                              border: Border.all(
                                color: Theme.of(context).cardTheme.color ?? cs.surface,
                                width: 2,
                              ),
                            ),
                            child: Icon(meta.icon, size: 11, color: Colors.white),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 14),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Expanded(
                          child: RichText(
                            text: TextSpan(
                              style: Theme.of(context).textTheme.bodyMedium,
                              children: [
                                TextSpan(
                                  text: notification.account.effectiveName,
                                  style: const TextStyle(fontWeight: FontWeight.w700),
                                ),
                                TextSpan(
                                  text: ' ${meta.label}',
                                  style: TextStyle(color: cs.onSurfaceVariant),
                                ),
                              ],
                            ),
                          ),
                        ),
                        const SizedBox(width: 8),
                        Text(
                          DateFormat('dd.MM.yy HH:mm')
                              .format(notification.createdAt.toLocal()),
                          style: Theme.of(context)
                              .textTheme
                              .labelSmall
                              ?.copyWith(color: cs.onSurfaceVariant),
                        ),
                      ],
                    ),
                    if (notification.status != null &&
                        notification.status!.previewPlainText.isNotEmpty) ...[
                      const SizedBox(height: 6),
                      Container(
                        width: double.infinity,
                        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
                        decoration: BoxDecoration(
                          color: cs.surfaceContainerHighest.withValues(alpha: 0.45),
                          borderRadius: BorderRadius.circular(10),
                        ),
                        child: Text(
                          notification.status!.previewPlainText,
                          maxLines: 3,
                          overflow: TextOverflow.ellipsis,
                          style: Theme.of(context)
                              .textTheme
                              .bodySmall
                              ?.copyWith(color: cs.onSurfaceVariant, height: 1.35),
                        ),
                      ),
                    ],
                  ],
                ),
              ),
              if (unread) ...[
                const SizedBox(width: 6),
                IconButton(
                  tooltip: context.tr('Als gelesen markieren', 'Mark as read'),
                  icon: Icon(Icons.check_circle_outline_rounded, color: cs.primary, size: 20),
                  onPressed: onDismiss,
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  static ({IconData icon, String label, Color color}) _typeMeta(
    BuildContext context,
    String type,
  ) =>
      switch (type) {
        'favourite' => (
            icon: Icons.thumb_up_rounded,
            label: context.tr('gefällt dein Beitrag', 'liked your post'),
            color: const Color(0xFFEC4899),
          ),
        'reblog' => (
            icon: Icons.repeat_rounded,
            label: context.tr('hat deinen Beitrag geteilt', 'shared your post'),
            color: const Color(0xFF10B981),
          ),
        'follow' => (
            icon: Icons.person_add_rounded,
            label: context.tr('folgt dir jetzt', 'followed you'),
            color: const Color(0xFF6366F1),
          ),
        'follow_request' => (
            icon: Icons.person_add_alt_1_rounded,
            label: context.tr('möchte dir folgen', 'wants to follow you'),
            color: const Color(0xFFF59E0B),
          ),
        'mention' => (
            icon: Icons.alternate_email_rounded,
            label: context.tr('hat dich erwähnt / geantwortet', 'mentioned / replied to you'),
            color: const Color(0xFF0EA5E9),
          ),
        'status' => (
            icon: Icons.campaign_rounded,
            label: context.tr('hat einen neuen Beitrag veröffentlicht', 'published a new post'),
            color: const Color(0xFF8B5CF6),
          ),
        _ => (
            icon: Icons.notifications_rounded,
            label: context.tr('Aktivität ($type)', 'Activity ($type)'),
            color: const Color(0xFF64748B),
          ),
      };
}
