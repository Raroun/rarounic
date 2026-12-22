// SPDX-License-Identifier: AGPL-3.0-or-later

import 'dart:io';

import 'package:cached_network_image/cached_network_image.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pasteboard/pasteboard.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../../core/l10n/app_l10n.dart';
import '../../core/models/friendica_models.dart';
import '../../core/state/app_providers.dart';
import '../../shared/file_drop_zone.dart';
import '../../shared/responsive_dialog.dart';
import '../composer/bbcode_preview.dart';
import '../composer/composer_dialog.dart';
import '../modules/photos_view.dart';
import '../timeline/widgets/friendica_html_body.dart';
import '../timeline/widgets/status_card.dart';

/// Own Friendica Profile screen:
/// - Change Avatar (`POST /api/account/update_profile_image`)
/// - Change Header Banner, Display Name, Bio, Privacy (`PATCH /api/v1/accounts/update_credentials`)
/// - Integrated tabs: Eigene Beiträge, Fotos & Alben, Profil-Infos (`/api/friendica/profile/show`)
class ProfileView extends ConsumerStatefulWidget {
  const ProfileView({super.key, required this.onSelectStatus});
  final ValueChanged<FriendicaStatus> onSelectStatus;

  /// Filters account statuses fetched with `exclude_replies=false` (required on
  /// Friendica so `post-timeline-view` includes `ANNOUNCE` reshares/reblogs).
  ///
  /// When [includeReplies] is `false`, keeps all top-level posts AND all shared
  /// posts (`status.reblog != null`), while hiding standalone replies/comments.
  static List<FriendicaStatus> filterProfileStatuses(
    List<FriendicaStatus> statuses, {
    required bool includeReplies,
  }) {
    if (includeReplies) return statuses;
    return statuses.where((s) {
      if (s.reblog != null) return true;
      final parentId = s.inReplyToId;
      return parentId == null || parentId.isEmpty;
    }).toList();
  }

  @override
  ConsumerState<ProfileView> createState() => _ProfileViewState();
}

class _ProfileViewState extends ConsumerState<ProfileView> with SingleTickerProviderStateMixin {
  late final TabController _tabs;
  FriendicaAccount? _account;
  List<FriendicaStatus> _ownStatuses = [];
  String? _statusesNextMaxId;
  bool _loadingMoreStatuses = false;
  bool _showReplies = false;
  Map<String, dynamic> _friendicaProfile = const {};
  bool _loading = true;
  bool _saving = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _tabs = TabController(length: 3, vsync: this);
    _load();
  }

  @override
  void dispose() {
    _tabs.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    final client = ref.read(apiClientProvider);
    if (client == null) return;
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final acc = await client.verifyCredentials();
      // Use excludeReplies: false so Friendica queries `post-timeline-view`
      // and includes our own reshares (`ANNOUNCE` / reblogs). Replies are
      // filtered client-side via `ProfileView.filterProfileStatuses`.
      var statusesPage = await client.getAccountStatuses(
        acc.id,
        order: TimelineOrder.created,
        limit: 40,
        excludeReplies: false,
      );
      var collected = List<FriendicaStatus>.from(statusesPage.items);
      var nextCursor = statusesPage.nextCursor;

      // If the user recently wrote many comments, top up once so the default
      // "Posts & Shares" tab is never unexpectedly sparse.
      if (!_showReplies &&
          nextCursor != null &&
          ProfileView.filterProfileStatuses(collected, includeReplies: false).length < 5) {
        try {
          final extra = await client.getAccountStatuses(
            acc.id,
            order: TimelineOrder.created,
            limit: 40,
            excludeReplies: false,
            maxId: nextCursor,
          );
          final seen = collected.map((s) => s.id).toSet();
          for (final item in extra.items) {
            if (seen.add(item.id)) collected.add(item);
          }
          nextCursor = extra.nextCursor;
        } catch (_) {}
      }

      Map<String, dynamic> rawProfile = const {};
      try {
        rawProfile = await client.getFriendicaProfileRaw();
      } catch (_) {}

      if (mounted) {
        setState(() {
          _account = acc;
          _ownStatuses = collected;
          _statusesNextMaxId = nextCursor;
          _friendicaProfile = rawProfile;
        });
      }
    } catch (e) {
      if (mounted) setState(() => _error = e.toString());
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _loadMoreStatuses() async {
    final client = ref.read(apiClientProvider);
    final acc = _account;
    if (client == null || acc == null || _loadingMoreStatuses || _statusesNextMaxId == null) {
      return;
    }
    setState(() => _loadingMoreStatuses = true);
    try {
      final page = await client.getAccountStatuses(
        acc.id,
        order: TimelineOrder.created,
        limit: 40,
        excludeReplies: false,
        maxId: _statusesNextMaxId,
      );
      if (!mounted) return;
      final seen = _ownStatuses.map((s) => s.id).toSet();
      final fresh = page.items.where((s) => seen.add(s.id)).toList();
      setState(() {
        _ownStatuses = [..._ownStatuses, ...fresh];
        _statusesNextMaxId = page.nextCursor;
      });
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('${context.tr('Fehler', 'Error')}: $e')),
        );
      }
    } finally {
      if (mounted) setState(() => _loadingMoreStatuses = false);
    }
  }

  void _replaceOwnStatus(FriendicaStatus updated) {
    final updatedTarget = updated.displayStatus;
    setState(() {
      _ownStatuses = _ownStatuses.map((item) {
        if (item.id == updated.id) return updated;
        if (item.reblog != null && item.reblog!.id == updatedTarget.id) {
          return item.copyWith(reblog: updatedTarget);
        }
        return item;
      }).toList();
    });
  }

  Future<void> _toggleFavourite(FriendicaStatus outer) async {
    final client = ref.read(apiClientProvider);
    if (client == null) return;
    final target = outer.displayStatus;
    try {
      final updated = await client.toggleFavourite(target.id, favourite: !target.favourited);
      if (mounted) _replaceOwnStatus(updated);
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('${context.tr('Fehler', 'Error')}: $e')),
        );
      }
    }
  }

  Future<void> _toggleDislike(FriendicaStatus outer) async {
    final client = ref.read(apiClientProvider);
    if (client == null) return;
    final target = outer.displayStatus;
    final disliked = target.friendica?.disliked ?? false;
    try {
      final updated = await client.toggleDislike(target.id, dislike: !disliked);
      if (mounted) _replaceOwnStatus(updated);
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('${context.tr('Fehler', 'Error')}: $e')),
        );
      }
    }
  }

  Future<void> _toggleReblog(FriendicaStatus outer) async {
    final client = ref.read(apiClientProvider);
    if (client == null) return;
    final target = outer.displayStatus;
    final willReblog = !target.reblogged;
    try {
      final updated = await client.toggleReblog(target.id, reblog: willReblog);
      if (!mounted) return;
      if (!willReblog && outer.reblog != null) {
        // Removing own reshare from "My posts"
        setState(() {
          _ownStatuses = _ownStatuses.where((s) => s.id != outer.id).toList();
        });
      } else {
        _replaceOwnStatus(updated);
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('${context.tr('Fehler', 'Error')}: $e')),
        );
      }
    }
  }

  Future<void> _toggleBookmark(FriendicaStatus outer) async {
    final client = ref.read(apiClientProvider);
    if (client == null) return;
    final target = outer.displayStatus;
    try {
      final updated = await client.toggleBookmark(target.id, bookmark: !target.bookmarked);
      if (mounted) _replaceOwnStatus(updated);
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('${context.tr('Fehler', 'Error')}: $e')),
        );
      }
    }
  }

  Future<void> _editOwnStatus(FriendicaStatus status) async {
    final edited = await showComposerDialog(context, editStatus: status);
    if (edited != null && mounted) {
      _replaceOwnStatus(edited);
      ref.read(statusSyncProvider.notifier).notifyUpdated(edited);
    }
  }

  Future<void> _deleteOwnStatus(FriendicaStatus status) async {
    final client = ref.read(apiClientProvider);
    if (client == null) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(ctx.tr('Beitrag löschen?', 'Delete post?')),
        content: Text(
          ctx.tr(
            'Möchtest du diesen Beitrag wirklich dauerhaft löschen?',
            'Do you really want to permanently delete this post?',
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: Text(ctx.tr('Abbrechen', 'Cancel')),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(ctx.tr('Löschen', 'Delete')),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    try {
      await client.deleteStatus(status.id);
      if (mounted) {
        setState(() {
          _ownStatuses = _ownStatuses.where((s) => s.id != status.id).toList();
        });
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('${context.tr('Fehler', 'Error')}: $e')),
        );
      }
    }
  }

  Future<void> _changeAvatar() async {
    final client = ref.read(apiClientProvider);
    if (client == null) return;
    final picked = await FilePicker.pickFiles(type: FileType.image);
    if (picked.isEmpty || picked.first.path == null) return;
    if (!mounted) return;

    final file = File(picked.first.path!);
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        insetPadding: responsiveDialogInsetPadding(ctx),
        title: Text(ctx.tr('Profilbild ändern?', 'Change profile picture?')),
        content: ResponsiveDialogContent(
          size: DialogSize.compact,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              ClipRRect(
                borderRadius: BorderRadius.circular(12),
                child: SizedBox(
                  height: 180,
                  child: Image.file(file, fit: BoxFit.contain),
                ),
              ),
              const SizedBox(height: 12),
              Text(
                ctx.tr(
                  '„${p.basename(file.path)}“ ersetzt dein aktuelles Profilbild. '
                  'Das neue Bild ist sofort für alle sichtbar, die dein Profil sehen.',
                  '“${p.basename(file.path)}” will replace your current profile picture. '
                  'The new image will be immediately visible to everyone who can see your profile.',
                ),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: Text(ctx.tr('Abbrechen', 'Cancel')),
          ),
          FilledButton.icon(
            onPressed: () => Navigator.pop(ctx, true),
            icon: const Icon(Icons.account_circle_outlined, size: 17),
            label: Text(ctx.tr('Profilbild ändern', 'Change profile picture')),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;

    setState(() => _saving = true);
    try {
      final oldUrl = _account?.avatar;
      final updated = await client.updateProfileImage(file);
      if (oldUrl != null && oldUrl.isNotEmpty) {
        await CachedNetworkImage.evictFromCache(oldUrl);
      }
      await CachedNetworkImage.evictFromCache(updated.avatar);
      await ref.read(accountsProvider.notifier).refreshActiveAccount(updated);
      if (mounted) {
        setState(() => _account = updated);
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              context.tr(
                'Profilbild erfolgreich aktualisiert!',
                'Profile picture updated successfully!',
              ),
            ),
          ),
        );
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              context.tr(
                'Profilbild konnte nicht geändert werden: $e',
                'Could not update profile picture: $e',
              ),
            ),
          ),
        );
      }
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Future<void> _changeHeader() async {
    final client = ref.read(apiClientProvider);
    if (client == null) return;
    final picked = await FilePicker.pickFiles(type: FileType.image);
    if (picked.isEmpty || picked.first.path == null) return;

    setState(() => _saving = true);
    try {
      final oldUrl = _account?.header;
      final updated = await client.updateCredentials(headerFile: File(picked.first.path!));
      if (oldUrl != null && oldUrl.isNotEmpty) {
        await CachedNetworkImage.evictFromCache(oldUrl);
      }
      await CachedNetworkImage.evictFromCache(updated.header);
      if (mounted) {
        setState(() => _account = updated);
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              context.tr(
                'Titelbild erfolgreich aktualisiert!',
                'Header image updated successfully!',
              ),
            ),
          ),
        );
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              context.tr(
                'Titelbild konnte nicht geändert werden: $e',
                'Could not update header image: $e',
              ),
            ),
          ),
        );
      }
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Future<void> _editProfileDialog() async {
    final acc = _account;
    final client = ref.read(apiClientProvider);
    if (acc == null || client == null) return;

    final profiles = _friendicaProfile['profiles'];
    String plainBio = '';
    if (profiles is List && profiles.isNotEmpty && profiles.first is Map) {
      plainBio = (profiles.first as Map)['description']?.toString() ?? '';
    }

    final isWide = MediaQuery.sizeOf(context).width >= 760;
    final bool? saved;
    if (isWide) {
      saved = await showDialog<bool>(
        context: context,
        builder: (ctx) => _EditProfileDialog(
          account: acc,
          initialBio: plainBio,
          isFullscreen: false,
          onSaved: (updated) {
            if (mounted) setState(() => _account = updated);
          },
        ),
      );
    } else {
      saved = await Navigator.of(context).push<bool>(
        MaterialPageRoute(
          fullscreenDialog: true,
          builder: (ctx) => _EditProfileDialog(
            account: acc,
            initialBio: plainBio,
            isFullscreen: true,
            onSaved: (updated) {
              if (mounted) setState(() => _account = updated);
            },
          ),
        ),
      );
    }
    if (saved == true) _load();
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    if (_loading && _account == null) {
      return const Center(child: CircularProgressIndicator());
    }
    if (_error != null && _account == null) {
      return Center(
        child: Text(
          context.tr('Fehler: $_error', 'Error: $_error'),
          style: TextStyle(color: cs.error),
        ),
      );
    }
    final acc = _account;
    if (acc == null) return const SizedBox.shrink();
    final accState = ref.watch(accountsProvider);
    final activeSession = accState.activeAccount;
    final authHeader = accState.activeAuthHeader;
    final isWide = MediaQuery.sizeOf(context).width >= 720;

    return Column(
      children: [
        // Profile Hero Card (Header Banner + Avatar + Actions)
        Container(
          color: Theme.of(context).cardTheme.color,
          child: Column(
            children: [
              Stack(
                clipBehavior: Clip.none,
                children: [
                  // Header Banner
                  SizedBox(
                    height: isWide ? 150 : 104,
                    width: double.infinity,
                    child: acc.header.isNotEmpty
                        ? CachedNetworkImage(
                            imageUrl: acc.header,
                            httpHeaders: activeSession?.authHeadersForUrl(
                              acc.header,
                              authHeader,
                            ),
                            fit: BoxFit.cover,
                            errorWidget: (_, _, _) => Container(
                              decoration: BoxDecoration(
                                gradient: LinearGradient(
                                  colors: [cs.primary, cs.secondary],
                                ),
                              ),
                            ),
                          )
                        : Container(
                            decoration: BoxDecoration(
                              gradient: LinearGradient(
                                colors: [cs.primary, cs.secondary],
                              ),
                            ),
                          ),
                  ),
                  // Change Header Button
                  Positioned(
                    right: isWide ? 14 : 10,
                    top: isWide ? 12 : 8,
                    child: FilledButton.tonalIcon(
                      style: isWide
                          ? null
                          : FilledButton.styleFrom(
                              visualDensity: VisualDensity.compact,
                              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                            ),
                      onPressed: _saving ? null : _changeHeader,
                      icon: const Icon(Icons.photo_camera_outlined, size: 15),
                      label: Text(
                        isWide
                            ? context.tr('Titelbild ändern', 'Change header')
                            : context.tr('Titelbild', 'Header'),
                        style: TextStyle(fontSize: isWide ? 13 : 12),
                      ),
                    ),
                  ),
                  // Avatar with Camera Overlay
                  Positioned(
                    left: isWide ? 24 : 16,
                    bottom: isWide ? -42 : -32,
                    child: Stack(
                      children: [
                        Container(
                          padding: const EdgeInsets.all(3.5),
                          decoration: BoxDecoration(
                            shape: BoxShape.circle,
                            color: Theme.of(context).cardTheme.color,
                          ),
                          child: CircleAvatar(
                            radius: isWide ? 44 : 34,
                            backgroundImage: acc.avatar.isNotEmpty
                                ? CachedNetworkImageProvider(
                                    acc.avatar,
                                    headers: activeSession?.authHeadersForUrl(
                                      acc.avatar,
                                      authHeader,
                                    ),
                                  )
                                : null,
                            child: acc.avatar.isEmpty
                                ? Icon(Icons.person, size: isWide ? 40 : 30)
                                : null,
                          ),
                        ),
                        Positioned(
                          right: 0,
                          bottom: 0,
                          child: Tooltip(
                            message: context.tr('Profilbild ändern', 'Change profile picture'),
                            child: Material(
                              color: cs.primary,
                              shape: const CircleBorder(),
                              elevation: 2,
                              child: InkWell(
                                customBorder: const CircleBorder(),
                                onTap: _saving ? null : _changeAvatar,
                                child: Padding(
                                  padding: EdgeInsets.all(isWide ? 7 : 5.5),
                                  child: Icon(
                                    Icons.camera_alt_rounded,
                                    size: isWide ? 16 : 14,
                                    color: Colors.white,
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),

              // Profile Identity & Actions (adaptive Desktop row vs Mobile stack)
              if (isWide)
                Padding(
                  padding: const EdgeInsets.fromLTRB(132, 12, 20, 12),
                  child: Row(
                    children: [
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              acc.effectiveName,
                              style: Theme.of(context)
                                  .textTheme
                                  .titleLarge
                                  ?.copyWith(fontWeight: FontWeight.w800),
                              overflow: TextOverflow.ellipsis,
                            ),
                            Text(
                              context.tr(
                                '@${acc.acct} • ${acc.statusesCount} Beiträge • ${acc.followersCount} Follower • ${acc.followingCount} Folge ich',
                                '@${acc.acct} • ${acc.statusesCount} Posts • ${acc.followersCount} Followers • ${acc.followingCount} Following',
                              ),
                              style: Theme.of(context)
                                  .textTheme
                                  .bodySmall
                                  ?.copyWith(color: cs.onSurfaceVariant),
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(width: 12),
                      Wrap(
                        spacing: 8,
                        runSpacing: 6,
                        children: [
                          OutlinedButton.icon(
                            onPressed: _saving ? null : _changeAvatar,
                            icon: const Icon(Icons.account_circle_outlined, size: 17),
                            label: Text(context.tr('Profilbild ändern', 'Change avatar')),
                          ),
                          FilledButton.icon(
                            onPressed: _saving ? null : _editProfileDialog,
                            icon: const Icon(Icons.edit_outlined, size: 17),
                            label: Text(context.tr('Profil bearbeiten', 'Edit profile')),
                          ),
                        ],
                      ),
                    ],
                  ),
                )
              else
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 40, 16, 10),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Text(
                        acc.effectiveName,
                        style: Theme.of(context)
                            .textTheme
                            .titleMedium
                            ?.copyWith(fontWeight: FontWeight.w800),
                        overflow: TextOverflow.ellipsis,
                      ),
                      const SizedBox(height: 2),
                      Text(
                        '@${acc.acct}',
                        style: Theme.of(context)
                            .textTheme
                            .bodySmall
                            ?.copyWith(color: cs.onSurfaceVariant),
                        overflow: TextOverflow.ellipsis,
                      ),
                      const SizedBox(height: 4),
                      Text(
                        context.tr(
                          '${acc.statusesCount} Beiträge • ${acc.followersCount} Follower • ${acc.followingCount} Folge ich',
                          '${acc.statusesCount} Posts • ${acc.followersCount} Followers • ${acc.followingCount} Following',
                        ),
                        style: Theme.of(context)
                            .textTheme
                            .labelSmall
                            ?.copyWith(color: cs.onSurfaceVariant),
                      ),
                      const SizedBox(height: 10),
                      Row(
                        children: [
                          Expanded(
                            child: OutlinedButton.icon(
                              style: OutlinedButton.styleFrom(
                                visualDensity: VisualDensity.compact,
                                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                              ),
                              onPressed: _saving ? null : _changeAvatar,
                              icon: const Icon(Icons.account_circle_outlined, size: 16),
                              label: Text(
                                context.tr('Profilbild', 'Avatar'),
                                overflow: TextOverflow.ellipsis,
                              ),
                            ),
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: FilledButton.icon(
                              style: FilledButton.styleFrom(
                                visualDensity: VisualDensity.compact,
                                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                              ),
                              onPressed: _saving ? null : _editProfileDialog,
                              icon: const Icon(Icons.edit_outlined, size: 16),
                              label: Text(
                                context.tr('Bearbeiten', 'Edit'),
                                overflow: TextOverflow.ellipsis,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
              if (_saving) const LinearProgressIndicator(minHeight: 2),
              TabBar(
                controller: _tabs,
                tabs: [
                  Tab(
                    icon: const Icon(Icons.article_outlined, size: 20),
                    text: isWide
                        ? context.tr('Meine Beiträge', 'My posts')
                        : context.tr('Beiträge', 'Posts'),
                  ),
                  Tab(
                    icon: const Icon(Icons.photo_library_outlined, size: 20),
                    text: isWide
                        ? context.tr('Fotos & Alben', 'Photos & Albums')
                        : context.tr('Fotos', 'Photos'),
                  ),
                  Tab(
                    icon: const Icon(Icons.info_outline_rounded, size: 20),
                    text: isWide
                        ? context.tr('Profil-Details', 'Profile details')
                        : context.tr('Details', 'Details'),
                  ),
                ],
              ),
            ],
          ),
        ),

        Expanded(
          child: TabBarView(
            controller: _tabs,
            children: [
              // Tab 1: Own Posts & Shares
              Center(
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 840),
                  child: Builder(
                    builder: (context) {
                      final visibleStatuses = ProfileView.filterProfileStatuses(
                        _ownStatuses,
                        includeReplies: _showReplies,
                      );
                      return Column(
                        children: [
                          Padding(
                            padding: const EdgeInsets.fromLTRB(12, 8, 12, 2),
                            child: Row(
                              children: [
                                Expanded(
                                  child: Wrap(
                                    spacing: 8,
                                    runSpacing: 6,
                                    children: [
                                      ChoiceChip(
                                        label: Text(
                                          context.tr('Beiträge & Geteiltes', 'Posts & Shares'),
                                        ),
                                        selected: !_showReplies,
                                        visualDensity: VisualDensity.compact,
                                        onSelected: (_) => setState(() => _showReplies = false),
                                      ),
                                      ChoiceChip(
                                        label: Text(
                                          context.tr('Mit Antworten', 'With replies'),
                                        ),
                                        selected: _showReplies,
                                        visualDensity: VisualDensity.compact,
                                        onSelected: (_) => setState(() => _showReplies = true),
                                      ),
                                    ],
                                  ),
                                ),
                                IconButton(
                                  tooltip: context.tr('Aktualisieren', 'Refresh'),
                                  icon: const Icon(Icons.refresh_rounded, size: 20),
                                  onPressed: _loading ? null : _load,
                                ),
                              ],
                            ),
                          ),
                          Expanded(
                            child: RefreshIndicator(
                              onRefresh: _load,
                              child: visibleStatuses.isEmpty
                                  ? ListView(
                                      physics: const AlwaysScrollableScrollPhysics(),
                                      children: [
                                        Padding(
                                          padding: const EdgeInsets.symmetric(
                                            vertical: 48,
                                            horizontal: 16,
                                          ),
                                          child: Center(
                                            child: Column(
                                              mainAxisSize: MainAxisSize.min,
                                              children: [
                                                Text(
                                                  context.tr(
                                                    'Keine eigenen Beiträge geladen.',
                                                    'No own posts loaded.',
                                                  ),
                                                ),
                                                if (_statusesNextMaxId != null) ...[
                                                  const SizedBox(height: 12),
                                                  OutlinedButton.icon(
                                                    onPressed: _loadingMoreStatuses
                                                        ? null
                                                        : _loadMoreStatuses,
                                                    icon: const Icon(Icons.expand_more_rounded),
                                                    label: Text(
                                                      context.tr('Mehr laden', 'Load more'),
                                                    ),
                                                  ),
                                                ],
                                              ],
                                            ),
                                          ),
                                        ),
                                      ],
                                    )
                                  : ListView.builder(
                                      physics: const AlwaysScrollableScrollPhysics(),
                                      padding: const EdgeInsets.symmetric(vertical: 8),
                                      itemCount: visibleStatuses.length +
                                          (_statusesNextMaxId != null ? 1 : 0),
                                      itemBuilder: (context, idx) {
                                        if (idx >= visibleStatuses.length) {
                                          return Padding(
                                            padding: const EdgeInsets.symmetric(vertical: 14),
                                            child: Center(
                                              child: OutlinedButton.icon(
                                                onPressed: _loadingMoreStatuses
                                                    ? null
                                                    : _loadMoreStatuses,
                                                icon: _loadingMoreStatuses
                                                    ? const SizedBox(
                                                        width: 15,
                                                        height: 15,
                                                        child: CircularProgressIndicator(
                                                          strokeWidth: 2,
                                                        ),
                                                      )
                                                    : const Icon(
                                                        Icons.expand_more_rounded,
                                                        size: 18,
                                                      ),
                                                label: Text(
                                                  context.tr(
                                                    'Ältere Beiträge laden',
                                                    'Load older posts',
                                                  ),
                                                ),
                                              ),
                                            ),
                                          );
                                        }
                                        final status = visibleStatuses[idx];
                                        final isOwnPost = status.isAuthoredBy(
                                          accountId: acc.id,
                                          acct: acc.acct,
                                        );
                                        return StatusCard(
                                          status: status,
                                          onTap: () => widget.onSelectStatus(status),
                                          onToggleFavourite: () => _toggleFavourite(status),
                                          onToggleDislike: () => _toggleDislike(status),
                                          onToggleReblog: () => _toggleReblog(status),
                                          onToggleBookmark: () => _toggleBookmark(status),
                                          onEdit: isOwnPost ? () => _editOwnStatus(status) : null,
                                          onDelete:
                                              isOwnPost ? () => _deleteOwnStatus(status) : null,
                                        );
                                      },
                                    ),
                            ),
                          ),
                        ],
                      );
                    },
                  ),
                ),
              ),
              // Tab 2: Photos & Photoalbums right inside Profile!
              PhotosView(
                embedded: true,
                onSelectStatus: widget.onSelectStatus,
              ),
              // Tab 3: Bio & Custom Fields
              Center(
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 840),
                  child: ListView(
                    padding: const EdgeInsets.all(16),
                    children: [
                      if (acc.note.trim().isNotEmpty)
                        Card(
                          child: Padding(
                            padding: const EdgeInsets.all(16),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  context.tr('Über mich', 'About me'),
                                  style: const TextStyle(fontWeight: FontWeight.w800, fontSize: 15),
                                ),
                                const SizedBox(height: 8),
                                FriendicaHtmlBody(html: acc.note),
                              ],
                            ),
                          ),
                        ),
                      if (acc.fields.isNotEmpty) ...[
                        const SizedBox(height: 12),
                        Card(
                          child: Padding(
                            padding: const EdgeInsets.all(16),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  context.tr('Profilfelder', 'Profile fields'),
                                  style: const TextStyle(fontWeight: FontWeight.w800, fontSize: 15),
                                ),
                                const SizedBox(height: 8),
                                for (final f in acc.fields)
                                  ListTile(
                                    dense: true,
                                    contentPadding: EdgeInsets.zero,
                                    title: Text(f.name,
                                        style: const TextStyle(fontWeight: FontWeight.w600)),
                                    subtitle: FriendicaHtmlBody(html: f.value),
                                  ),
                              ],
                            ),
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }
}

enum _ProfileEditMode { write, split, preview }

class _EditProfileDialog extends ConsumerStatefulWidget {
  const _EditProfileDialog({
    required this.account,
    required this.initialBio,
    required this.onSaved,
    this.isFullscreen = false,
  });

  final FriendicaAccount account;
  final String initialBio;
  final ValueChanged<FriendicaAccount> onSaved;
  final bool isFullscreen;

  @override
  ConsumerState<_EditProfileDialog> createState() => _EditProfileDialogState();
}

class _EditProfileDialogState extends ConsumerState<_EditProfileDialog> {
  late final TextEditingController _nameCtrl;
  late final TextEditingController _bioCtrl;
  late final FocusNode _bioFocusNode;

  late bool _locked;
  late bool _discoverable;
  _ProfileEditMode _viewMode = _ProfileEditMode.write;
  bool _uploading = false;
  bool _saving = false;
  String? _uploadStatus;
  String? _error;

  @override
  void initState() {
    super.initState();
    _nameCtrl = TextEditingController(text: widget.account.displayName);
    _bioCtrl = TextEditingController(text: widget.initialBio);
    _bioFocusNode = FocusNode(onKeyEvent: _handleBioKeyEvent);
    _locked = widget.account.locked;
    _discoverable = widget.account.discoverable;
  }

  @override
  void dispose() {
    _nameCtrl.dispose();
    _bioCtrl.dispose();
    _bioFocusNode.dispose();
    super.dispose();
  }

  KeyEventResult _handleBioKeyEvent(FocusNode node, KeyEvent event) {
    if (event is KeyDownEvent &&
        event.logicalKey == LogicalKeyboardKey.keyV &&
        (HardwareKeyboard.instance.isControlPressed ||
            HardwareKeyboard.instance.isMetaPressed) &&
        !HardwareKeyboard.instance.isAltPressed) {
      _handleSmartPaste();
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  void _insertTextAtCursor(String insertion) {
    final text = _bioCtrl.text;
    final sel = _bioCtrl.selection;
    final start = sel.isValid && sel.start >= 0 ? sel.start : text.length;
    final end = sel.isValid && sel.end >= 0 ? sel.end : text.length;
    final updated = text.replaceRange(start, end, insertion);
    _bioCtrl.value = TextEditingValue(
      text: updated,
      selection: TextSelection.collapsed(offset: start + insertion.length),
    );
    if (mounted) setState(() {});
  }

  void _wrapSelection(String prefix, String suffix, {String placeholder = 'Text'}) {
    final text = _bioCtrl.text;
    final sel = _bioCtrl.selection;
    final start = sel.isValid && sel.start >= 0 ? sel.start : text.length;
    final end = sel.isValid && sel.end >= 0 ? sel.end : text.length;
    final selected = start == end ? placeholder : text.substring(start, end);
    final updated = text.replaceRange(start, end, '$prefix$selected$suffix');
    _bioCtrl.value = TextEditingValue(
      text: updated,
      selection: TextSelection.collapsed(offset: start + prefix.length + selected.length),
    );
    if (mounted) setState(() {});
  }

  Future<void> _handleSmartPaste() async {
    if (_uploading) return;
    final handled = await _pasteImageFromClipboard(showEmptyMessage: false);
    if (handled) return;
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    final plain = data?.text;
    if (plain != null && plain.isNotEmpty) {
      _insertTextAtCursor(plain);
    }
  }

  Future<bool> _pasteImageFromClipboard({bool showEmptyMessage = true}) async {
    if (_uploading) return false;
    final files = <({File file, bool deleteAfter})>[];
    try {
      final clipFiles = await Pasteboard.files();
      for (final path in clipFiles) {
        final ext = p.extension(path).toLowerCase();
        if (FileDropZone.imageExtensions.contains(ext)) {
          final f = File(path);
          if (await f.exists()) {
            files.add((file: f, deleteAfter: false));
          }
        }
      }
      if (files.isEmpty) {
        final bytes = await Pasteboard.image;
        if (bytes != null && bytes.isNotEmpty) {
          final tmpDir = await getTemporaryDirectory();
          final stamp = DateFormat('yyyyMMdd_HHmmss_SSS').format(DateTime.now());
          final tmpFile = File(p.join(tmpDir.path, 'profile_clip_$stamp.png'));
          await tmpFile.writeAsBytes(bytes, flush: true);
          files.add((file: tmpFile, deleteAfter: true));
        }
      }
    } catch (_) {}

    if (files.isEmpty) {
      if (showEmptyMessage && mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              context.tr(
                'Kein Bild in der Zwischenablage gefunden.',
                'No image found in clipboard.',
              ),
            ),
          ),
        );
      }
      return false;
    }

    await _uploadImagesAndInsert(
      files,
      sourceLabel: AppL10n.tr('Zwischenablage', 'Clipboard'),
    );
    return true;
  }

  Future<void> _pickAndInsertImages() async {
    if (_uploading) return;
    final picked = await FilePicker.pickFiles(type: FileType.image);
    final files = picked
        .where((f) => f.path != null)
        .map((f) => (file: File(f.path!), deleteAfter: false))
        .toList();
    if (files.isEmpty) return;
    await _uploadImagesAndInsert(files, sourceLabel: AppL10n.tr('Datei', 'File'));
  }

  Future<void> _uploadImagesAndInsert(
    List<({File file, bool deleteAfter})> items, {
    required String sourceLabel,
  }) async {
    final client = ref.read(apiClientProvider);
    if (client == null || items.isEmpty) return;

    setState(() {
      _uploading = true;
      _error = null;
      _uploadStatus = items.length == 1
          ? AppL10n.tr(
              'Bild ($sourceLabel) wird hochgeladen…',
              'Uploading image ($sourceLabel)…',
            )
          : AppL10n.tr(
              '${items.length} Bilder ($sourceLabel) werden hochgeladen…',
              'Uploading ${items.length} images ($sourceLabel)…',
            );
    });

    int inserted = 0;
    try {
      for (final item in items) {
        final media = await client.uploadMedia(item.file);
        if (media.url.isNotEmpty) {
          final needsNewline = _bioCtrl.text.isNotEmpty &&
              !_bioCtrl.text.endsWith('\n') &&
              !_bioCtrl.text.endsWith(' ');
          _insertTextAtCursor('${needsNewline ? '\n' : ''}${media.bbcode}\n');
          inserted++;
        }
      }
      if (mounted && inserted > 0) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              inserted == 1
                  ? context.tr(
                      'Bild hochgeladen & ins Profil eingefügt.',
                      'Image uploaded & inserted into profile.',
                    )
                  : context.tr(
                      '$inserted Bilder hochgeladen & ins Profil eingefügt.',
                      '$inserted images uploaded & inserted into profile.',
                    ),
            ),
          ),
        );
      }
    } catch (e) {
      if (mounted) {
        setState(
          () => _error = context.tr(
            'Bild-Upload fehlgeschlagen: $e',
            'Image upload failed: $e',
          ),
        );
      }
    } finally {
      for (final item in items) {
        if (item.deleteAfter) {
          try {
            if (await item.file.exists()) await item.file.delete();
          } catch (_) {}
        }
      }
      if (mounted) {
        setState(() {
          _uploading = false;
          _uploadStatus = null;
        });
      }
    }
  }

  Future<void> _save() async {
    final client = ref.read(apiClientProvider);
    if (client == null || _saving) return;
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      final updated = await client.updateCredentials(
        displayName: _nameCtrl.text.trim(),
        note: _bioCtrl.text.trim().isNotEmpty ? _bioCtrl.text.trim() : null,
        locked: _locked,
        discoverable: _discoverable,
      );
      await ref.read(accountsProvider.notifier).refreshActiveAccount(updated);
      widget.onSaved(updated);
      if (mounted) Navigator.pop(context, true);
    } catch (e) {
      if (mounted) {
        setState(() {
          _saving = false;
          _error = context.tr('Speichern fehlgeschlagen: $e', 'Failed to save: $e');
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final size = MediaQuery.sizeOf(context);
    final isWide = size.width >= 820;
    final canSplit = size.width >= 960;
    final effectiveMode =
        (!canSplit && _viewMode == _ProfileEditMode.split) ? _ProfileEditMode.preview : _viewMode;
    final authHeader = ref.watch(accountsProvider).activeAuthHeader;
    final imageHeaders = authHeader != null ? {'Authorization': authHeader} : null;

    final editor = TextField(
      controller: _bioCtrl,
      focusNode: _bioFocusNode,
      expands: true,
      maxLines: null,
      minLines: null,
      textAlignVertical: TextAlignVertical.top,
      onChanged: (_) => setState(() {}),
      decoration: InputDecoration(
        labelText: context.tr(
          'Über mich (Bio / BBCode & Markdown)',
          'About me (Bio / BBCode & Markdown)',
        ),
        hintText: context.tr('Erzähle etwas über dich…', 'Tell something about yourself…'),
        alignLabelWithHint: true,
        border: const OutlineInputBorder(),
        contentPadding: const EdgeInsets.all(14),
      ),
    );

    final preview = ListenableBuilder(
      listenable: _bioCtrl,
      builder: (context, _) => Container(
        width: double.infinity,
        padding: const EdgeInsets.all(14),
        decoration: BoxDecoration(
          color: Theme.of(context).cardTheme.color,
          borderRadius: BorderRadius.circular(10),
          border: Border.all(color: cs.outlineVariant.withValues(alpha: 0.7)),
        ),
        child: _bioCtrl.text.trim().isEmpty
            ? Center(
                child: Text(
                  context.tr(
                    'Live-Vorschau deines Profiltextes',
                    'Live preview of your profile bio',
                  ),
                  style: TextStyle(color: cs.onSurfaceVariant, fontSize: 13),
                ),
              )
            : SingleChildScrollView(
                child: FriendicaHtmlBody(
                  html: FriendicaBbcodePreview.toHtml(_bioCtrl.text),
                  imageHeaders: imageHeaders,
                  livePreview: true,
                ),
              ),
      ),
    );

    final editorBody = Expanded(
      child: LayoutBuilder(
        builder: (context, constraints) {
          final tightHeight = constraints.maxHeight < 320;
          final fieldsAndToolbar = <Widget>[
            // Display name + privacy toggles in one compact adaptive row
            if (isWide)
              Row(
                children: [
                  Expanded(
                    flex: 2,
                    child: TextField(
                      controller: _nameCtrl,
                      decoration: InputDecoration(
                        labelText: context.tr('Anzeigename', 'Display name'),
                        prefixIcon: const Icon(Icons.badge_outlined, size: 19),
                        isDense: true,
                      ),
                    ),
                  ),
                  const SizedBox(width: 12),
                  FilterChip(
                    avatar: Icon(
                      _locked ? Icons.lock_rounded : Icons.lock_open_rounded,
                      size: 16,
                    ),
                    label: Text(
                      context.tr('Anfragen manuell bestätigen', 'Approve requests manually'),
                    ),
                    selected: _locked,
                    onSelected: (v) => setState(() => _locked = v),
                  ),
                  const SizedBox(width: 8),
                  FilterChip(
                    avatar: const Icon(Icons.travel_explore_rounded, size: 16),
                    label: Text(
                      context.tr('Im Verzeichnis auffindbar', 'Discoverable in directory'),
                    ),
                    selected: _discoverable,
                    onSelected: (v) => setState(() => _discoverable = v),
                  ),
                ],
              )
            else ...[
              TextField(
                controller: _nameCtrl,
                decoration: InputDecoration(
                  labelText: context.tr('Anzeigename', 'Display name'),
                  prefixIcon: const Icon(Icons.badge_outlined, size: 19),
                  isDense: true,
                ),
              ),
              const SizedBox(height: 8),
              Wrap(
                spacing: 6,
                runSpacing: 6,
                children: [
                  FilterChip(
                    visualDensity: VisualDensity.compact,
                    label: Text(
                      context.tr('Anfragen bestätigen', 'Approve requests'),
                      style: const TextStyle(fontSize: 12),
                    ),
                    selected: _locked,
                    onSelected: (v) => setState(() => _locked = v),
                  ),
                  FilterChip(
                    visualDensity: VisualDensity.compact,
                    label: Text(
                      context.tr('Verzeichnis', 'Directory'),
                      style: const TextStyle(fontSize: 12),
                    ),
                    selected: _discoverable,
                    onSelected: (v) => setState(() => _discoverable = v),
                  ),
                ],
              ),
            ],
            const SizedBox(height: 10),

            // BBCode Formatting + Image + Preview Toolbar
            Wrap(
              spacing: 2,
              runSpacing: 6,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                IconButton(
                  tooltip: context.tr('Fett ([b])', 'Bold ([b])'),
                  visualDensity: VisualDensity.compact,
                  onPressed: () => _wrapSelection('[b]', '[/b]'),
                  icon: const Icon(Icons.format_bold, size: 19),
                ),
                IconButton(
                  tooltip: context.tr('Kursiv ([i])', 'Italic ([i])'),
                  visualDensity: VisualDensity.compact,
                  onPressed: () => _wrapSelection('[i]', '[/i]'),
                  icon: const Icon(Icons.format_italic, size: 19),
                ),
                IconButton(
                  tooltip: context.tr('Unterstrichen ([u])', 'Underline ([u])'),
                  visualDensity: VisualDensity.compact,
                  onPressed: () => _wrapSelection('[u]', '[/u]'),
                  icon: const Icon(Icons.format_underlined, size: 19),
                ),
                IconButton(
                  tooltip: context.tr('Link ([url=...])', 'Link ([url=...])'),
                  visualDensity: VisualDensity.compact,
                  onPressed: () => _wrapSelection('[url=https://]', '[/url]', placeholder: 'Link'),
                  icon: const Icon(Icons.link_rounded, size: 19),
                ),
                IconButton(
                  tooltip: context.tr('Zitat ([quote])', 'Quote ([quote])'),
                  visualDensity: VisualDensity.compact,
                  onPressed: () => _wrapSelection('[quote]', '[/quote]'),
                  icon: const Icon(Icons.format_quote_rounded, size: 19),
                ),
                IconButton(
                  tooltip: context.tr('Spoiler ([spoiler=...])', 'Spoiler ([spoiler=...])'),
                  visualDensity: VisualDensity.compact,
                  onPressed: () => _wrapSelection('[spoiler=Mehr]', '[/spoiler]'),
                  icon: const Icon(Icons.visibility_off_outlined, size: 19),
                ),
                const SizedBox(width: 4),
                OutlinedButton.icon(
                  style: OutlinedButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                  ),
                  onPressed: _uploading ? null : _pickAndInsertImages,
                  icon: const Icon(Icons.image_outlined, size: 16),
                  label: Text(
                    context.tr('Bild', 'Image'),
                    style: const TextStyle(fontSize: 12),
                  ),
                ),
                const SizedBox(width: 4),
                OutlinedButton.icon(
                  style: OutlinedButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                  ),
                  onPressed: _uploading ? null : () => _pasteImageFromClipboard(),
                  icon: const Icon(Icons.content_paste_go_rounded, size: 16),
                  label: Text(
                    isMobilePlatform
                        ? context.tr('Einfügen', 'Paste')
                        : context.tr('Strg+V', 'Ctrl+V'),
                    style: const TextStyle(fontSize: 12),
                  ),
                ),
                const SizedBox(width: 6),
                SegmentedButton<_ProfileEditMode>(
                  showSelectedIcon: false,
                  style: const ButtonStyle(
                    visualDensity: VisualDensity.compact,
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  ),
                  segments: [
                    ButtonSegment(
                      value: _ProfileEditMode.write,
                      icon: const Icon(Icons.edit_outlined, size: 15),
                      label: Text(
                        context.tr('Schreiben', 'Write'),
                        style: const TextStyle(fontSize: 12),
                      ),
                    ),
                    if (canSplit)
                      const ButtonSegment(
                        value: _ProfileEditMode.split,
                        icon: Icon(Icons.vertical_split_rounded, size: 15),
                        label: Text('Split', style: TextStyle(fontSize: 12)),
                      ),
                    ButtonSegment(
                      value: _ProfileEditMode.preview,
                      icon: const Icon(Icons.visibility_outlined, size: 15),
                      label: Text(
                        context.tr('Vorschau', 'Preview'),
                        style: const TextStyle(fontSize: 12),
                      ),
                    ),
                  ],
                  selected: {effectiveMode},
                  onSelectionChanged: (s) => setState(() => _viewMode = s.first),
                ),
              ],
            ),
            const SizedBox(height: 10),
          ];

          final Widget mainEditorArea = switch (effectiveMode) {
            _ProfileEditMode.write => editor,
            _ProfileEditMode.preview => preview,
            _ProfileEditMode.split => Row(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Expanded(child: editor),
                  const SizedBox(width: 12),
                  Expanded(child: preview),
                ],
              ),
          };

          if (tightHeight) {
            return SingleChildScrollView(
              padding: EdgeInsets.fromLTRB(isWide ? 18 : 14, 12, isWide ? 18 : 14, 16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  ...fieldsAndToolbar,
                  SizedBox(height: 240, child: mainEditorArea),
                ],
              ),
            );
          }

          return Padding(
            padding: EdgeInsets.fromLTRB(isWide ? 18 : 14, 12, isWide ? 18 : 14, 16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                ...fieldsAndToolbar,
                Expanded(child: mainEditorArea),
              ],
            ),
          );
        },
      ),
    );

    final statusBanners = <Widget>[
      if (_uploading)
        Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const LinearProgressIndicator(),
            if (_uploadStatus != null)
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
                child: Text(
                  _uploadStatus!,
                  style: TextStyle(fontSize: 12, color: cs.primary),
                ),
              ),
          ],
        ),
      if (_error != null)
        Container(
          width: double.infinity,
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
          color: cs.errorContainer,
          child: Text(_error!, style: TextStyle(color: cs.onErrorContainer, fontSize: 12.5)),
        ),
    ];

    if (widget.isFullscreen) {
      return Scaffold(
        appBar: AppBar(
          leading: IconButton(
            tooltip: context.tr('Abbrechen', 'Cancel'),
            icon: const Icon(Icons.close_rounded),
            onPressed: _saving ? null : () => Navigator.pop(context, false),
          ),
          title: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                context.tr('Profil bearbeiten', 'Edit profile'),
                style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w700),
              ),
              Text(
                context.tr('${_bioCtrl.text.length} Zeichen', '${_bioCtrl.text.length} characters'),
                style: TextStyle(fontSize: 11.5, color: cs.onSurfaceVariant),
              ),
            ],
          ),
          actions: [
            Padding(
              padding: const EdgeInsets.only(right: 10),
              child: FilledButton.icon(
                style: FilledButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                ),
                onPressed: (_saving || _uploading) ? null : _save,
                icon: _saving
                    ? const SizedBox(
                        width: 14,
                        height: 14,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Icon(Icons.save_rounded, size: 17),
                label: Text(context.tr('Speichern', 'Save')),
              ),
            ),
          ],
        ),
        body: SafeArea(
          child: Column(
            children: [
              ...statusBanners,
              editorBody,
            ],
          ),
        ),
      );
    }

    return Dialog(
      insetPadding: const EdgeInsets.symmetric(horizontal: 36, vertical: 24),
      clipBehavior: Clip.antiAlias,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(18)),
      child: SizedBox(
        width: (size.width * 0.82).clamp(760, 1080),
        height: (size.height * 0.86).clamp(560, 860),
        child: FileDropZone(
          enabled: !_uploading && !_saving,
          overlayText: context.tr(
            'Bilder hier ablegen zum Einfügen ins Profil',
            'Drop images here to insert into profile',
          ),
          onFilesDropped: (files) => _uploadImagesAndInsert(
            files.map((f) => (file: f, deleteAfter: false)).toList(),
            sourceLabel: 'Drag & Drop',
          ),
          child: Column(
            children: [
              // Desktop Top Header
              Container(
                padding: const EdgeInsets.fromLTRB(18, 12, 12, 12),
                decoration: BoxDecoration(
                  color: Theme.of(context).cardTheme.color,
                  border: Border(
                    bottom: BorderSide(color: cs.outlineVariant.withValues(alpha: 0.6)),
                  ),
                ),
                child: Row(
                  children: [
                    Icon(Icons.edit_note_rounded, color: cs.primary, size: 22),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            context.tr('Profil bearbeiten', 'Edit profile'),
                            style: Theme.of(context)
                                .textTheme
                                .titleMedium
                                ?.copyWith(fontWeight: FontWeight.w800),
                          ),
                          Text(
                            context.tr(
                              '${_bioCtrl.text.length} Zeichen',
                              '${_bioCtrl.text.length} characters',
                            ),
                            style: Theme.of(context)
                                .textTheme
                                .labelSmall
                                ?.copyWith(color: cs.onSurfaceVariant),
                          ),
                        ],
                      ),
                    ),
                    TextButton(
                      onPressed: _saving ? null : () => Navigator.pop(context, false),
                      child: Text(context.tr('Abbrechen', 'Cancel')),
                    ),
                    const SizedBox(width: 6),
                    FilledButton.icon(
                      onPressed: (_saving || _uploading) ? null : _save,
                      icon: _saving
                          ? const SizedBox(
                              width: 15,
                              height: 15,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            )
                          : const Icon(Icons.save_rounded, size: 18),
                      label: Text(context.tr('Speichern', 'Save')),
                    ),
                  ],
                ),
              ),
              ...statusBanners,
              editorBody,
            ],
          ),
        ),
      ),
    );
  }
}
