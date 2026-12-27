// SPDX-License-Identifier: AGPL-3.0-or-later

import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../core/l10n/app_l10n.dart';
import '../../core/models/friendica_models.dart';
import '../../core/spellcheck/rarounic_spell_check.dart';
import '../../core/state/app_providers.dart';
import '../../shared/album_photo_picker.dart';
import '../../shared/emoji_picker_sheet.dart';
import '../../shared/photo_lightbox.dart';
import '../../shared/responsive_dialog.dart';
import '../../shared/status_reactions_popup.dart';
import '../composer/composer_dialog.dart';
import '../timeline/widgets/friendica_html_body.dart';
import '../timeline/widgets/status_card.dart';
import 'profile_view.dart';

/// Opens a rich Friendica user/forum/page profile modal (Dialog on Desktop, Page on Mobile).
Future<void> showAccountProfile(
  BuildContext context,
  FriendicaAccount account, {
  ValueChanged<FriendicaStatus>? onSelectStatus,
  ValueChanged<String>? onOpenHashtag,
}) {
  final isWide = MediaQuery.of(context).size.width >= 780;
  if (isWide) {
    return showDialog<void>(
      context: context,
      builder: (_) => Dialog(
        insetPadding: const EdgeInsets.all(24),
        clipBehavior: Clip.antiAlias,
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 780, maxHeight: 780),
          child: AccountProfileView(
            initialAccount: account,
            onSelectStatus: onSelectStatus,
            onOpenHashtag: onOpenHashtag,
            isDialog: true,
          ),
        ),
      ),
    );
  }
  return Navigator.of(context).push<void>(
    MaterialPageRoute(
      builder: (_) => Scaffold(
        body: SafeArea(
          child: AccountProfileView(
            initialAccount: account,
            onSelectStatus: onSelectStatus,
            onOpenHashtag: onOpenHashtag,
          ),
        ),
      ),
    ),
  );
}

class AccountProfileView extends ConsumerStatefulWidget {
  const AccountProfileView({
    super.key,
    required this.initialAccount,
    this.onSelectStatus,
    this.onOpenHashtag,
    this.isDialog = false,
  });

  final FriendicaAccount initialAccount;
  final ValueChanged<FriendicaStatus>? onSelectStatus;
  final ValueChanged<String>? onOpenHashtag;
  final bool isDialog;

  /// Determines whether the user may send a Friendica Direct Message to
  /// [account], matching Friendica's `ACL::getValidMessageRecipientsForUser`
  /// rules (Friendica server, non-group contact with an active follow/follower
  /// relationship, not blocked, and not the user's own profile).
  static bool canSendDirectMessage({
    required ServerCapabilities capabilities,
    required FriendicaAccount account,
    required Map<String, dynamic> relationship,
    String? ownAccountId,
    String? ownAcct,
  }) {
    if (!capabilities.supportsDirectMessages) return false;
    if (account.group) return false;
    final recipientId = int.tryParse(account.id);
    if (recipientId == null || recipientId <= 0) return false;
    if (ownAccountId != null && ownAccountId.isNotEmpty && account.id == ownAccountId) {
      return false;
    }
    if (ownAcct != null &&
        ownAcct.isNotEmpty &&
        account.acct.trim().toLowerCase() == ownAcct.trim().toLowerCase()) {
      return false;
    }
    if (relationship['blocking'] == true || relationship['blocked_by'] == true) {
      return false;
    }
    return relationship['following'] == true || relationship['followed_by'] == true;
  }

  @override
  ConsumerState<AccountProfileView> createState() => _AccountProfileViewState();
}

class _AccountProfileViewState extends ConsumerState<AccountProfileView> {
  late FriendicaAccount _account;
  Map<String, dynamic> _relationship = const {};
  List<FriendicaStatus> _statuses = [];
  String? _statusesNextMaxId;
  bool _loadingMoreStatuses = false;
  bool _showReplies = false;
  List<FriendicaStatus> _mediaStatuses = [];
  String? _mediaNextMaxId;
  bool _mediaLoaded = false;
  bool _loadingMedia = false;
  bool _loadingMoreMedia = false;
  int _activeTab = 0; // 0 = Posts, 1 = Photos & Media
  Set<String> _memberCircleIds = {};
  bool _loading = true;
  bool _busy = false;
  final _noteCtrl = TextEditingController();

  @override
  void initState() {
    super.initState();
    _account = widget.initialAccount;
    _load();
  }

  @override
  void dispose() {
    _noteCtrl.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    final client = ref.read(apiClientProvider);
    if (client == null || _account.id.isEmpty) {
      setState(() => _loading = false);
      return;
    }
    setState(() => _loading = true);
    try {
      final results = await Future.wait([
        client.getAccount(_account.id).catchError((_) => _account),
        client.getRelationship(_account.id).catchError((_) => const <String, dynamic>{}),
        client
            .getAccountStatuses(
              _account.id,
              order: TimelineOrder.created,
              limit: 40,
              excludeReplies: false,
            )
            .catchError((_) => const PageResult<FriendicaStatus>(items: [])),
        client.getAccountLists(_account.id).catchError((_) => const <FriendicaList>[]),
      ]);
      if (!mounted) return;
      final rel = results[1] as Map<String, dynamic>;
      final statusesPage = results[2] as PageResult<FriendicaStatus>;
      final lists = results[3] as List<FriendicaList>;
      setState(() {
        _account = results[0] as FriendicaAccount;
        _relationship = rel;
        _noteCtrl.text = rel['note']?.toString() ?? '';
        _statuses = statusesPage.items;
        _statusesNextMaxId = statusesPage.nextCursor;
        _memberCircleIds =
            lists.where((l) => l.kind == FriendicaListKind.circle).map((l) => l.id).toSet();
      });
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _loadMoreStatuses() async {
    final client = ref.read(apiClientProvider);
    if (client == null ||
        _account.id.isEmpty ||
        _loadingMoreStatuses ||
        _statusesNextMaxId == null) {
      return;
    }
    setState(() => _loadingMoreStatuses = true);
    try {
      final page = await client.getAccountStatuses(
        _account.id,
        order: TimelineOrder.created,
        limit: 40,
        excludeReplies: false,
        maxId: _statusesNextMaxId,
      );
      if (!mounted) return;
      final seen = _statuses.map((s) => s.id).toSet();
      final fresh = page.items.where((s) => seen.add(s.id)).toList();
      setState(() {
        _statuses = [..._statuses, ...fresh];
        _statusesNextMaxId = page.nextCursor;
      });
    } catch (_) {
    } finally {
      if (mounted) setState(() => _loadingMoreStatuses = false);
    }
  }

  Future<void> _loadMedia({bool loadMore = false}) async {
    final client = ref.read(apiClientProvider);
    if (client == null || _account.id.isEmpty) return;
    if (loadMore) {
      if (_loadingMoreMedia || _mediaNextMaxId == null) return;
      setState(() => _loadingMoreMedia = true);
    } else {
      if (_loadingMedia) return;
      setState(() => _loadingMedia = true);
    }
    try {
      final page = await client.getAccountStatuses(
        _account.id,
        order: TimelineOrder.created,
        limit: 30,
        onlyMedia: true,
        maxId: loadMore ? _mediaNextMaxId : null,
      );
      if (!mounted) return;
      setState(() {
        if (loadMore) {
          final existing = _mediaStatuses.map((s) => s.id).toSet();
          final fresh = page.items.where((s) => !existing.contains(s.id));
          _mediaStatuses = [..._mediaStatuses, ...fresh];
        } else {
          _mediaStatuses = page.items;
        }
        _mediaNextMaxId = page.nextCursor;
        _mediaLoaded = true;
      });
    } catch (_) {
      if (mounted) setState(() => _mediaLoaded = true);
    } finally {
      if (mounted) {
        setState(() {
          _loadingMedia = false;
          _loadingMoreMedia = false;
        });
      }
    }
  }

  List<({MediaAttachment media, FriendicaStatus status})> _collectMediaItems() {
    final items = <({MediaAttachment media, FriendicaStatus status})>[];
    final seenUrls = <String>{};
    for (final status in _mediaStatuses) {
      final target = status.displayStatus;
      for (final m in target.mediaAttachments) {
        if (m.type != 'image' || m.url.isEmpty) continue;
        if (seenUrls.add(m.url)) {
          items.add((media: m, status: target));
        }
      }
    }
    return items;
  }

  void _openMediaLightbox(
    List<({MediaAttachment media, FriendicaStatus status})> gallery,
    int initialIndex,
  ) {
    showPhotoLightbox(
      context,
      items: gallery.map((entry) {
        final m = entry.media;
        final s = entry.status;
        return LightboxItem(
          url: m.url,
          thumbUrl: (m.previewUrl?.isNotEmpty == true) ? m.previewUrl : m.url,
          title: _account.effectiveName,
          description: (m.description?.trim().isNotEmpty == true)
              ? m.description!.trim()
              : (s.plainText.trim().isNotEmpty ? s.plainText.trim() : null),
          openExternalUrl: m.url,
          onOpenPost: widget.onSelectStatus == null
              ? null
              : () {
                  Navigator.of(context).pop();
                  widget.onSelectStatus!(s);
                },
        );
      }).toList(),
      initialIndex: initialIndex,
    );
  }

  Future<void> _toggleFollow() async {
    final client = ref.read(apiClientProvider);
    if (client == null) return;
    final following = _relationship['following'] == true;
    setState(() => _busy = true);
    try {
      final rel = following
          ? await client.unfollowAccount(_account.id)
          : await client.followAccount(_account.id);
      if (mounted) setState(() => _relationship = rel);
    } catch (e) {
      _toast(AppL10n.tr('Fehler: $e', 'Error: $e'));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _toggleMute() async {
    final client = ref.read(apiClientProvider);
    if (client == null) return;
    final muting = _relationship['muting'] == true;
    setState(() => _busy = true);
    try {
      final rel = muting
          ? await client.unmuteAccount(_account.id)
          : await client.muteAccount(_account.id);
      if (mounted) setState(() => _relationship = rel);
      _toast(
        muting
            ? AppL10n.tr('Stummschaltung aufgehoben.', 'Unmuted.')
            : AppL10n.tr('Konto stummgeschaltet.', 'Account muted.'),
      );
    } catch (e) {
      _toast(AppL10n.tr('Fehler: $e', 'Error: $e'));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _toggleBlock() async {
    final client = ref.read(apiClientProvider);
    if (client == null) return;
    final blocking = _relationship['blocking'] == true;
    setState(() => _busy = true);
    try {
      final rel = blocking
          ? await client.unblockAccount(_account.id)
          : await client.blockAccount(_account.id);
      if (mounted) setState(() => _relationship = rel);
      _toast(
        blocking
            ? AppL10n.tr('Blockierung aufgehoben.', 'Unblocked.')
            : AppL10n.tr('Konto blockiert.', 'Account blocked.'),
      );
    } catch (e) {
      _toast(AppL10n.tr('Fehler: $e', 'Error: $e'));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _toggleCircle(FriendicaList circle) async {
    final client = ref.read(apiClientProvider);
    if (client == null) return;
    final inCircle = _memberCircleIds.contains(circle.id);
    try {
      if (inCircle) {
        await client.removeAccountsFromCircle(circle.id, [_account.id]);
        setState(() => _memberCircleIds.remove(circle.id));
      } else {
        await client.addAccountsToCircle(circle.id, [_account.id]);
        setState(() => _memberCircleIds.add(circle.id));
      }
      ref.invalidate(circlesWithMembersProvider);
    } catch (e) {
      _toast(AppL10n.tr('Kreis-Änderung fehlgeschlagen: $e', 'Failed to update circle: $e'));
    }
  }

  Future<void> _saveNote() async {
    final client = ref.read(apiClientProvider);
    if (client == null) return;
    try {
      await client.updateAccountNote(_account.id, _noteCtrl.text.trim());
      _toast(AppL10n.tr('Private Notiz gespeichert.', 'Private note saved.'));
    } catch (e) {
      _toast(AppL10n.tr('Fehler: $e', 'Error: $e'));
    }
  }

  void _toast(String msg) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(msg)));
  }

  Future<void> _openDirectMessageDialog() async {
    final recipientId = int.tryParse(_account.id);
    if (recipientId == null || recipientId <= 0) return;

    final createdMessage = await showDialog<FriendicaDirectMessage>(
      context: context,
      builder: (_) => _ProfileDirectMessageDialog(
        account: _account,
        recipientId: recipientId,
      ),
    );

    if (createdMessage != null && mounted) {
      ref.read(cachedDirectMessagesProvider.notifier).mergeMessages([createdMessage]);
      _toast(
        AppL10n.tr(
          'Private Nachricht an ${_account.effectiveName} gesendet.',
          'Private message sent to ${_account.effectiveName}.',
        ),
      );
    }
  }

  void _applyStatusUpdateLocally(FriendicaStatus updated) {
    if (!mounted) return;
    setState(() {
      _statuses = _statuses.map((s) {
        if (s.id == updated.id) return updated;
        if (s.reblog?.id == updated.id) return s.copyWith(reblog: updated);
        return s;
      }).toList();
    });
  }

  void _applyStatusDeleteLocally(String statusId) {
    if (!mounted) return;
    setState(() {
      _statuses = _statuses
          .where((s) => s.id != statusId && s.displayStatus.id != statusId)
          .toList();
    });
  }

  void _replaceStatusInList(FriendicaStatus updated) {
    _applyStatusUpdateLocally(updated);
    ref.read(statusSyncProvider.notifier).notifyUpdated(updated);
  }

  Future<void> _toggleFavourite(FriendicaStatus outer) async {
    final client = ref.read(apiClientProvider);
    if (client == null) return;
    final target = outer.displayStatus;
    try {
      final updated = await client.toggleFavourite(target.id, favourite: !target.favourited);
      _replaceStatusInList(updated);
    } catch (e) {
      _toast('${AppL10n.tr('Fehler', 'Error')}: $e');
    }
  }

  Future<void> _toggleDislike(FriendicaStatus outer) async {
    final client = ref.read(apiClientProvider);
    if (client == null) return;
    final target = outer.displayStatus;
    final currentlyDisliked = target.friendica?.disliked ?? false;
    try {
      final updated = await client.toggleDislike(target.id, dislike: !currentlyDisliked);
      _replaceStatusInList(updated);
    } catch (e) {
      _toast('${AppL10n.tr('Fehler', 'Error')}: $e');
    }
  }

  Future<void> _toggleReblog(FriendicaStatus outer) async {
    final client = ref.read(apiClientProvider);
    if (client == null) return;
    final target = outer.displayStatus;
    try {
      final updated = await client.toggleReblog(target.id, reblog: !target.reblogged);
      _replaceStatusInList(updated);
    } catch (e) {
      _toast('${AppL10n.tr('Fehler', 'Error')}: $e');
    }
  }

  Future<void> _toggleBookmark(FriendicaStatus outer) async {
    final client = ref.read(apiClientProvider);
    if (client == null) return;
    final target = outer.displayStatus;
    try {
      final updated = await client.toggleBookmark(target.id, bookmark: !target.bookmarked);
      _replaceStatusInList(updated);
    } catch (e) {
      _toast('${AppL10n.tr('Fehler', 'Error')}: $e');
    }
  }

  Future<void> _showReactionsDialog(FriendicaStatus target) async {
    final client = ref.read(apiClientProvider);
    if (client == null) return;
    await showStatusReactionsDialog(
      context: context,
      client: client,
      status: target,
      showDislikes: ref.read(serverCapabilitiesProvider).supportsDislikes,
      onAccountTap: (acc) => showAccountProfile(
        context,
        acc,
        onSelectStatus: widget.onSelectStatus,
        onOpenHashtag: widget.onOpenHashtag,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    ref.listen<StatusSyncEvent?>(statusSyncProvider, (_, event) {
      if (event == null || !mounted) return;
      if (event.updatedStatus != null) {
        _applyStatusUpdateLocally(event.updatedStatus!);
      } else if (event.deletedStatusId != null) {
        _applyStatusDeleteLocally(event.deletedStatusId!);
      }
    });

    final cs = Theme.of(context).colorScheme;
    final caps = ref.watch(serverCapabilitiesProvider);
    final activeAcc = ref.watch(accountsProvider).activeAccount;
    final following = _relationship['following'] == true;
    final followedBy = _relationship['followed_by'] == true;
    final muting = _relationship['muting'] == true;
    final blocking = _relationship['blocking'] == true;
    final canDm = AccountProfileView.canSendDirectMessage(
      capabilities: caps,
      account: _account,
      relationship: _relationship,
      ownAccountId: activeAcc?.accountId,
      ownAcct: activeAcc?.acct,
    );
    final listsAsync = ref.watch(listsProvider);
    final circles = (listsAsync.asData?.value ?? const <FriendicaList>[])
        .where((l) => l.kind == FriendicaListKind.circle)
        .toList();

    return Stack(
      children: [
        ListView(
          padding: EdgeInsets.zero,
          children: [
            // Top Header + Banner (scrolls smoothly out of the way!)
            Stack(
              clipBehavior: Clip.none,
              children: [
                SizedBox(
                  height: 135,
                  width: double.infinity,
                  child: _account.header.isNotEmpty
                      ? CachedNetworkImage(
                          imageUrl: _account.header,
                          fit: BoxFit.cover,
                          errorWidget: (_, _, _) => Container(
                            decoration: BoxDecoration(
                              gradient: LinearGradient(colors: [cs.primary, cs.secondary]),
                            ),
                          ),
                        )
                      : Container(
                          decoration: BoxDecoration(
                            gradient: LinearGradient(colors: [cs.primary, cs.secondary]),
                          ),
                        ),
                ),
                Positioned(
                  left: 20,
                  bottom: -36,
                  child: Container(
                    padding: const EdgeInsets.all(3),
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      color: Theme.of(context).cardTheme.color,
                    ),
                    child: CircleAvatar(
                      radius: 38,
                      backgroundImage: _account.avatar.isNotEmpty
                          ? CachedNetworkImageProvider(_account.avatar)
                          : null,
                      child: _account.avatar.isEmpty ? const Icon(Icons.person, size: 34) : null,
                    ),
                  ),
                ),
              ],
            ),

        // Identity + Actions (responsive: stacked full-width identity on phones
        // so long handles & stats never wrap character-by-character beside buttons)
        LayoutBuilder(
          builder: (context, constraints) {
            final isWideHeader = constraints.maxWidth >= 600;
            final identityBlock = Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Wrap(
                  spacing: 6,
                  runSpacing: 4,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    Text(
                      _account.effectiveName,
                      style: Theme.of(context)
                          .textTheme
                          .titleMedium
                          ?.copyWith(fontWeight: FontWeight.w800),
                    ),
                    if (_account.group)
                      Chip(
                        label: Text(
                          context.tr('Forum/Gruppe', 'Forum/Group'),
                          style: const TextStyle(fontSize: 10.5),
                        ),
                        visualDensity: VisualDensity.compact,
                      ),
                    if (followedBy)
                      Container(
                        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                        decoration: BoxDecoration(
                          color: cs.primary.withValues(alpha: 0.16),
                          borderRadius: BorderRadius.circular(6),
                        ),
                        child: Text(
                          context.tr('Folgt dir', 'Follows you'),
                          style: TextStyle(
                            fontSize: 10.5,
                            fontWeight: FontWeight.w700,
                            color: cs.primary,
                          ),
                        ),
                      ),
                  ],
                ),
                const SizedBox(height: 2),
                Text(
                  '@${_account.acct}',
                  style: Theme.of(context)
                      .textTheme
                      .bodySmall
                      ?.copyWith(color: cs.onSurfaceVariant),
                ),
                const SizedBox(height: 2),
                Text(
                  context.tr(
                    '${_account.statusesCount} Beiträge • ${_account.followersCount} Follower',
                    '${_account.statusesCount} Posts • ${_account.followersCount} Followers',
                  ),
                  style: Theme.of(context)
                      .textTheme
                      .labelSmall
                      ?.copyWith(color: cs.onSurfaceVariant),
                ),
              ],
            );

            final actionsRow = Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (canDm) ...[
                  IconButton.filledTonal(
                    tooltip: context.tr(
                      'Private Nachricht schreiben',
                      'Send private message',
                    ),
                    visualDensity: isWideHeader ? null : VisualDensity.compact,
                    onPressed: _busy ? null : _openDirectMessageDialog,
                    icon: const Icon(Icons.mail_outline_rounded, size: 19),
                  ),
                  const SizedBox(width: 6),
                ],
                FilledButton.icon(
                  onPressed: _busy ? null : _toggleFollow,
                  style: FilledButton.styleFrom(
                    visualDensity: isWideHeader ? null : VisualDensity.compact,
                    backgroundColor: following ? cs.surfaceContainerHighest : null,
                    foregroundColor: following ? cs.onSurface : null,
                  ),
                  icon: Icon(
                    following ? Icons.person_remove_outlined : Icons.person_add_alt_1_rounded,
                    size: 17,
                  ),
                  label: Text(
                    following ? context.tr('Entfolgen', 'Unfollow') : context.tr('Folgen', 'Follow'),
                  ),
                ),
                const SizedBox(width: 2),
                PopupMenuButton<String>(
                  padding: EdgeInsets.zero,
                  onSelected: (v) {
                    if (v == 'mute') _toggleMute();
                    if (v == 'block') _toggleBlock();
                  },
                  itemBuilder: (_) => [
                    PopupMenuItem(
                      value: 'mute',
                      child: Text(
                        muting
                            ? context.tr('Stummschaltung aufheben', 'Unmute')
                            : context.tr('Stummschalten', 'Mute'),
                      ),
                    ),
                    PopupMenuItem(
                      value: 'block',
                      child: Text(
                        blocking
                            ? context.tr('Blockierung aufheben', 'Unblock')
                            : context.tr('Blockieren', 'Block'),
                      ),
                    ),
                  ],
                ),
              ],
            );

            if (isWideHeader) {
              return Padding(
                padding: const EdgeInsets.fromLTRB(112, 10, 16, 12),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Expanded(child: identityBlock),
                    const SizedBox(width: 12),
                    actionsRow,
                  ],
                ),
              );
            }

            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(108, 6, 8, 4),
                  child: Align(
                    alignment: Alignment.centerRight,
                    child: actionsRow,
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 4, 16, 12),
                  child: identityBlock,
                ),
              ],
            );
          },
        ),
        const Divider(height: 1),

        // Body: Bio + Circles Assignment + Private Note + Posts
        if (_loading)
          const Padding(
            padding: EdgeInsets.symmetric(vertical: 48),
            child: Center(child: CircularProgressIndicator()),
          )
        else
          Padding(
            padding: const EdgeInsets.all(14),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                    if (_account.note.trim().isNotEmpty) ...[
                      Card(
                        child: Padding(
                          padding: const EdgeInsets.all(14),
                          child: FriendicaHtmlBody(
                            html: _account.note,
                            onHashtagTap: (t) {
                              Navigator.of(context).pop();
                              widget.onOpenHashtag?.call(t);
                            },
                          ),
                        ),
                      ),
                      const SizedBox(height: 10),
                    ],

                    // Native Friendica Circle Membership Chips!
                    if (following && circles.isNotEmpty) ...[
                      Card(
                        child: Padding(
                          padding: const EdgeInsets.all(12),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                context.tr('Kreis-Zuordnung', 'Circle assignment'),
                                style: const TextStyle(fontWeight: FontWeight.w700, fontSize: 13),
                              ),
                              const SizedBox(height: 6),
                              Wrap(
                                spacing: 6,
                                runSpacing: 4,
                                children: circles
                                    .map(
                                      (c) => FilterChip(
                                        label: Text(c.title, style: const TextStyle(fontSize: 12)),
                                        selected: _memberCircleIds.contains(c.id),
                                        visualDensity: VisualDensity.compact,
                                        onSelected: (_) => _toggleCircle(c),
                                      ),
                                    )
                                    .toList(),
                              ),
                            ],
                          ),
                        ),
                      ),
                      const SizedBox(height: 10),
                    ],

                    // Private Contact Note
                    Card(
                      child: Padding(
                        padding: const EdgeInsets.all(12),
                        child: Row(
                          children: [
                            Expanded(
                              child: TextField(
                                controller: _noteCtrl,
                                decoration: InputDecoration(
                                  labelText: context.tr(
                                    'Private Notiz zu diesem Kontakt',
                                    'Private note for this contact',
                                  ),
                                  isDense: true,
                                ),
                              ),
                            ),
                            const SizedBox(width: 8),
                            FilledButton.tonal(
                              onPressed: _saveNote,
                              child: Text(context.tr('Speichern', 'Save')),
                            ),
                          ],
                        ),
                      ),
                    ),
                    const SizedBox(height: 12),

                    // Tab switcher: Posts vs Photos & Media gallery
                    Builder(
                      builder: (context) {
                        final visibleStatuses = ProfileView.filterProfileStatuses(
                          _statuses,
                          includeReplies: _showReplies,
                        );
                        return Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            Wrap(
                              spacing: 8,
                              runSpacing: 6,
                              crossAxisAlignment: WrapCrossAlignment.center,
                              children: [
                                ChoiceChip(
                                  avatar: const Icon(Icons.article_outlined, size: 16),
                                  label: Text(
                                    context.tr(
                                      'Beiträge (${visibleStatuses.length})',
                                      'Posts (${visibleStatuses.length})',
                                    ),
                                  ),
                                  selected: _activeTab == 0,
                                  onSelected: (_) => setState(() => _activeTab = 0),
                                ),
                                ChoiceChip(
                                  avatar: const Icon(Icons.photo_library_outlined, size: 16),
                                  label: Text(
                                    _mediaLoaded
                                        ? context.tr(
                                            'Fotos & Medien (${_collectMediaItems().length})',
                                            'Photos & Media (${_collectMediaItems().length})',
                                          )
                                        : context.tr('Fotos & Medien', 'Photos & Media'),
                                  ),
                                  selected: _activeTab == 1,
                                  onSelected: (_) {
                                    setState(() => _activeTab = 1);
                                    if (!_mediaLoaded && !_loadingMedia) {
                                      _loadMedia();
                                    }
                                  },
                                ),
                                if (_activeTab == 0)
                                  FilterChip(
                                    label: Text(
                                      context.tr('Antworten', 'Replies'),
                                      style: const TextStyle(fontSize: 12),
                                    ),
                                    selected: _showReplies,
                                    visualDensity: VisualDensity.compact,
                                    onSelected: (v) => setState(() => _showReplies = v),
                                  ),
                              ],
                            ),
                            const SizedBox(height: 10),
                            if (_activeTab == 0) ...[
                              if (visibleStatuses.isEmpty)
                                Padding(
                                  padding: const EdgeInsets.symmetric(vertical: 28),
                                  child: Center(
                                    child: Text(
                                      context.tr('Keine Beiträge gefunden.', 'No posts found.'),
                                      style: TextStyle(color: cs.onSurfaceVariant),
                                    ),
                                  ),
                                )
                              else
                                for (final s in visibleStatuses)
                                  StatusCard(
                                    status: s,
                                    isCompact: true,
                                    showDislike: caps.supportsDislikes,
                                    onTap: () {
                                      Navigator.of(context).pop();
                                      widget.onSelectStatus?.call(s.displayStatus);
                                    },
                                    onReply: () async {
                                      await showComposerDialog(context, replyTo: s.displayStatus);
                                    },
                                    onQuote: () async {
                                      await showComposerDialog(
                                        context,
                                        quoteStatus: s.displayStatus,
                                      );
                                    },
                                    onToggleFavourite: () => _toggleFavourite(s),
                                    onToggleDislike: () => _toggleDislike(s),
                                    onToggleReblog: () => _toggleReblog(s),
                                    onToggleBookmark: () => _toggleBookmark(s),
                                    onShowReactions: () => _showReactionsDialog(s.displayStatus),
                                    onHashtagTap: widget.onOpenHashtag == null
                                        ? null
                                        : (tag) {
                                            Navigator.of(context).pop();
                                            widget.onOpenHashtag!(tag);
                                          },
                                    onAccountTap: (acc) => showAccountProfile(
                                      context,
                                      acc,
                                      onSelectStatus: widget.onSelectStatus,
                                      onOpenHashtag: widget.onOpenHashtag,
                                    ),
                                  ),
                              if (_statusesNextMaxId != null) ...[
                                const SizedBox(height: 10),
                                Center(
                                  child: OutlinedButton.icon(
                                    onPressed: _loadingMoreStatuses ? null : _loadMoreStatuses,
                                    icon: _loadingMoreStatuses
                                        ? const SizedBox(
                                            width: 15,
                                            height: 15,
                                            child: CircularProgressIndicator(strokeWidth: 2),
                                          )
                                        : const Icon(Icons.expand_more_rounded, size: 18),
                                    label: Text(
                                      context.tr('Mehr Beiträge laden', 'Load more posts'),
                                    ),
                                  ),
                                ),
                              ],
                            ] else
                              _buildMediaGalleryTab(context, cs),
                          ],
                        );
                      },
                    ),
                  ],
                ),
              ),
          ],
        ),
        // Floating top-right Close & Open-in-Browser actions remain reachable while scrolling
        Positioned(
          right: 10,
          top: 10,
          child: Row(
            children: [
              if (_account.url.isNotEmpty)
                IconButton.filledTonal(
                  tooltip: context.tr('Im Browser öffnen', 'Open in browser'),
                  icon: const Icon(Icons.open_in_new_rounded, size: 18),
                  onPressed: () =>
                      launchUrl(Uri.parse(_account.url), mode: LaunchMode.externalApplication),
                ),
              const SizedBox(width: 6),
              IconButton.filledTonal(
                tooltip: context.tr('Schließen', 'Close'),
                icon: const Icon(Icons.close_rounded, size: 19),
                onPressed: () => Navigator.of(context).pop(),
              ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildMediaGalleryTab(BuildContext context, ColorScheme cs) {
    if (_loadingMedia && !_mediaLoaded) {
      return const Padding(
        padding: EdgeInsets.symmetric(vertical: 40),
        child: Center(child: CircularProgressIndicator()),
      );
    }

    final gallery = _collectMediaItems();
    if (gallery.isEmpty) {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 36),
        child: Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.photo_library_outlined, size: 40, color: cs.onSurfaceVariant),
              const SizedBox(height: 8),
              Text(
                context.tr('Keine öffentlichen Fotos gefunden.', 'No photos found.'),
                style: TextStyle(color: cs.onSurfaceVariant),
              ),
            ],
          ),
        ),
      );
    }

    final isWide = MediaQuery.sizeOf(context).width >= 600;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        GridView.builder(
          shrinkWrap: true,
          physics: const NeverScrollableScrollPhysics(),
          gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
            crossAxisCount: isWide ? 4 : 3,
            mainAxisSpacing: 6,
            crossAxisSpacing: 6,
            childAspectRatio: 1.0,
          ),
          itemCount: gallery.length,
          itemBuilder: (ctx, idx) {
            final entry = gallery[idx];
            final m = entry.media;
            final thumb = (m.previewUrl?.isNotEmpty == true) ? m.previewUrl! : m.url;
            final hasAlt = m.description != null && m.description!.trim().isNotEmpty;

            return GestureDetector(
              onTap: () => _openMediaLightbox(gallery, idx),
              child: ClipRRect(
                borderRadius: BorderRadius.circular(10),
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    CachedNetworkImage(
                      imageUrl: thumb,
                      fit: BoxFit.cover,
                      memCacheWidth: 360,
                      placeholder: (_, _) => Container(
                        color: cs.surfaceContainerHighest,
                        child: const Center(
                          child: SizedBox(
                            width: 18,
                            height: 18,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          ),
                        ),
                      ),
                      errorWidget: (_, _, _) => Container(
                        color: cs.surfaceContainerHighest,
                        child: const Icon(Icons.broken_image_outlined),
                      ),
                    ),
                    if (hasAlt)
                      Positioned(
                        left: 5,
                        bottom: 5,
                        child: Container(
                          padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1.5),
                          decoration: BoxDecoration(
                            color: Colors.black.withValues(alpha: 0.72),
                            borderRadius: BorderRadius.circular(4),
                          ),
                          child: const Text(
                            'ALT',
                            style: TextStyle(
                              color: Colors.white,
                              fontSize: 9.5,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            );
          },
        ),
        if (_mediaNextMaxId != null) ...[
          const SizedBox(height: 12),
          Center(
            child: OutlinedButton.icon(
              onPressed: _loadingMoreMedia ? null : () => _loadMedia(loadMore: true),
              icon: _loadingMoreMedia
                  ? const SizedBox(
                      width: 15,
                      height: 15,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Icon(Icons.expand_more_rounded, size: 18),
              label: Text(context.tr('Mehr Fotos laden', 'Load more photos')),
            ),
          ),
        ],
      ],
    );
  }
}

class _ProfileDirectMessageDialog extends ConsumerStatefulWidget {
  const _ProfileDirectMessageDialog({
    required this.account,
    required this.recipientId,
  });

  final FriendicaAccount account;
  final int recipientId;

  @override
  ConsumerState<_ProfileDirectMessageDialog> createState() =>
      _ProfileDirectMessageDialogState();
}

class _ProfileDirectMessageDialogState extends ConsumerState<_ProfileDirectMessageDialog> {
  final _titleCtrl = TextEditingController();
  final _bodyCtrl = TextEditingController();
  bool _sending = false;
  String? _inlineError;

  @override
  void dispose() {
    _titleCtrl.dispose();
    _bodyCtrl.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    final text = _bodyCtrl.text.trim();
    if (text.isEmpty || _sending) return;
    final client = ref.read(apiClientProvider);
    if (client == null) return;
    setState(() {
      _sending = true;
      _inlineError = null;
    });
    try {
      final created = await client.sendDirectMessage(
        recipientUserId: widget.recipientId,
        title: _titleCtrl.text.trim(),
        text: text,
      );
      if (!mounted) return;
      if (created == null) {
        setState(() {
          _sending = false;
          _inlineError = context.tr(
            'Nachricht konnte nicht gesendet werden — dieses Konto akzeptiert möglicherweise keine Privaten Nachrichten.',
            'Could not send message — this account may not accept direct messages.',
          );
        });
        return;
      }
      Navigator.of(context).pop(created);
    } catch (e) {
      if (mounted) {
        setState(() {
          _sending = false;
          _inlineError = '${context.tr('Fehler', 'Error')}: $e';
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final csDialog = Theme.of(context).colorScheme;
    final isDesktop = isDesktopDialogViewport(context);
    final caps = ref.watch(serverCapabilitiesProvider);

    return AlertDialog(
      insetPadding: responsiveDialogInsetPadding(context),
      title: Row(
        children: [
          CircleAvatar(
            radius: 16,
            backgroundImage: widget.account.avatar.isNotEmpty
                ? CachedNetworkImageProvider(widget.account.avatar)
                : null,
            child: widget.account.avatar.isEmpty ? const Icon(Icons.person, size: 16) : null,
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  context.tr(
                    'Private Nachricht an ${widget.account.effectiveName}',
                    'Private message to ${widget.account.effectiveName}',
                  ),
                  style: Theme.of(context)
                      .textTheme
                      .titleMedium
                      ?.copyWith(fontWeight: FontWeight.w700),
                  overflow: TextOverflow.ellipsis,
                ),
                Text(
                  '@${widget.account.acct}',
                  style: Theme.of(context)
                      .textTheme
                      .bodySmall
                      ?.copyWith(color: csDialog.onSurfaceVariant),
                  overflow: TextOverflow.ellipsis,
                ),
              ],
            ),
          ),
        ],
      ),
      content: ResponsiveDialogContent(
        size: DialogSize.medium,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              TextField(
                controller: _titleCtrl,
                enabled: !_sending,
                cursorOpacityAnimates: false,
                decoration: InputDecoration(
                  labelText: context.tr('Betreff (optional)', 'Subject (optional)'),
                  prefixIcon: const Icon(Icons.subject_rounded),
                ),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: _bodyCtrl,
                enabled: !_sending,
                autofocus: true,
                minLines: isDesktop ? 6 : 4,
                maxLines: isDesktop ? 12 : 8,
                cursorOpacityAnimates: false,
                spellCheckConfiguration: RarounicSpellCheck.configuration(
                  context,
                  enabled: ref.watch(spellCheckEnabledProvider),
                ),
                contextMenuBuilder: RarounicSpellCheck.contextMenuBuilder,
                onChanged: (_) => setState(() {}),
                decoration: InputDecoration(
                  labelText: context.tr('Nachricht', 'Message'),
                  alignLabelWithHint: true,
                ),
              ),
              const SizedBox(height: 6),
              Wrap(
                spacing: 4,
                children: [
                  IconButton(
                    tooltip: context.tr('Emoji einfügen', 'Insert emoji'),
                    visualDensity: VisualDensity.compact,
                    onPressed: _sending
                        ? null
                        : () async {
                            final picked = await showEmojiPicker(context);
                            if (picked != null && mounted) {
                              insertEmojiAtCursor(_bodyCtrl, picked);
                              setState(() {});
                            }
                          },
                    icon: const Icon(Icons.emoji_emotions_outlined, size: 20),
                  ),
                  if (caps.supportsPhotoAlbums)
                    TextButton.icon(
                      onPressed: _sending
                          ? null
                          : () async {
                              final photos = await showAlbumPhotoPicker(context);
                              if (photos == null || photos.isEmpty || !mounted) return;
                              final cur = _bodyCtrl.text;
                              final needsNl =
                                  cur.isNotEmpty && !cur.endsWith('\n') && !cur.endsWith(' ');
                              final snippet = photos.map((p) => p.bbcode).join('\n');
                              insertEmojiAtCursor(
                                _bodyCtrl,
                                '${needsNl ? '\n' : ''}$snippet\n',
                              );
                              setState(() {});
                            },
                      icon: const Icon(Icons.photo_library_outlined, size: 17),
                      label: Text(context.tr('Aus Fotoalben', 'From albums')),
                    ),
                ],
              ),
              if (_inlineError != null) ...[
                const SizedBox(height: 8),
                Text(
                  _inlineError!,
                  style: TextStyle(color: csDialog.error, fontSize: 12.5),
                ),
              ],
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: _sending ? null : () => Navigator.of(context).pop(),
          child: Text(context.tr('Abbrechen', 'Cancel')),
        ),
        FilledButton.icon(
          onPressed: (_sending || _bodyCtrl.text.trim().isEmpty) ? null : _submit,
          icon: _sending
              ? const SizedBox(
                  width: 15,
                  height: 15,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : const Icon(Icons.send_rounded, size: 16),
          label: Text(context.tr('Senden', 'Send')),
        ),
      ],
    );
  }
}
