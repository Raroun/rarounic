// SPDX-License-Identifier: AGPL-3.0-or-later

import 'dart:async';

import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';
import 'package:material_ui/material_ui.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../../app/theme.dart';
import '../../../core/l10n/app_l10n.dart';
import '../../../core/models/friendica_models.dart';
import '../../../core/state/app_providers.dart';
import '../../../shared/event_rsvp_bar.dart';
import '../../../shared/native_video_player.dart';
import '../../../shared/photo_lightbox.dart';
import '../../../shared/platform_logo.dart';
import '../../../shared/status_reactions_popup.dart';
import 'friendica_html_body.dart';

class StatusCard extends ConsumerStatefulWidget {
  const StatusCard({
    super.key,
    required this.status,
    this.isSelected = false,
    this.isCompact = false,
    this.showDislike,
    this.onTap,
    this.onReply,
    this.onQuote,
    this.onToggleFavourite,
    this.onToggleDislike,
    this.onToggleReblog,
    this.onToggleBookmark,
    this.onHashtagTap,
    this.onAccountTap,
    this.onDelete,
    this.onEdit,
    this.onTogglePin,
    this.onToggleMute,
    this.onShowReactions,
  });

  final FriendicaStatus status;
  final bool isSelected;
  final bool isCompact;
  final bool? showDislike;
  final VoidCallback? onTap;
  final VoidCallback? onReply;
  final VoidCallback? onQuote;
  final VoidCallback? onToggleFavourite;
  final VoidCallback? onToggleDislike;
  final VoidCallback? onToggleReblog;
  final VoidCallback? onToggleBookmark;
  final ValueChanged<String>? onHashtagTap;
  final ValueChanged<FriendicaAccount>? onAccountTap;
  final VoidCallback? onDelete;
  final VoidCallback? onEdit;
  final VoidCallback? onTogglePin;
  final VoidCallback? onToggleMute;
  final VoidCallback? onShowReactions;

  /// Determines whether the live federation delivery progress bar should be
  /// shown for [status].
  ///
  /// Hides automatically once complete, after 30 minutes when >= 90% of target
  /// servers have already been reached (avoiding eternal `169/170` bars caused
  /// by a single offline remote server), and always after 2 hours.
  static bool shouldShowDeliveryTracker(FriendicaStatus status, {DateTime? now}) {
    final data = status.friendica?.deliveryData;
    if (data == null || data.queueCount <= 0 || data.isComplete) return false;
    final referenceTime = status.editedAt ?? status.createdAt;
    final age = (now ?? DateTime.now()).difference(referenceTime);
    if (age >= const Duration(hours: 2)) return false;
    if (age >= const Duration(minutes: 30) && data.progress >= 0.90) return false;
    return true;
  }

  /// Filters out image/gif attachments already rendered inline inside `s.richHtml`.
  static List<MediaAttachment> filterNonInlineAttachments(FriendicaStatus s) =>
      _StatusCardState.filterNonInlineAttachments(s);

  @override
  ConsumerState<StatusCard> createState() => _StatusCardState();
}

class _StatusCardState extends ConsumerState<StatusCard> {
  bool _cwExpanded = false;
  bool _sensitiveMediaRevealed = false;
  bool _hovered = false;
  DateTime? _lastCardTapAt;

  void _handleCardTap() {
    final cb = widget.onTap;
    if (cb == null) return;
    final now = DateTime.now();
    if (_lastCardTapAt != null && now.difference(_lastCardTapAt!).inMilliseconds < 250) {
      return;
    }
    _lastCardTapAt = now;
    cb();
  }

  static String? _extractRemoteDomain(FriendicaAccount account, String? ownInstanceUrl) {
    String? domain;
    final acct = account.acct.trim().toLowerCase();
    if (acct.contains('@')) {
      final candidate = acct.split('@').last.trim();
      if (candidate.isNotEmpty) domain = candidate;
    }
    domain ??= Uri.tryParse(account.url)?.host.trim().toLowerCase();
    if (domain == null || domain.isEmpty) return null;
    final ownHost = Uri.tryParse(ownInstanceUrl ?? '')?.host.trim().toLowerCase();
    if (ownHost != null && ownHost.isNotEmpty && domain == ownHost) {
      return null;
    }
    return domain;
  }

  Future<void> _confirmMuteAccount(FriendicaAccount account) async {
    final client = ref.read(apiClientProvider);
    if (client == null) return;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(
          ctx.tr(
            '${account.effectiveName} stummschalten?',
            'Mute ${account.effectiveName}?',
          ),
        ),
        content: Text(
          ctx.tr(
            'Beiträge von @${account.acct} werden in deinen Timelines ausgeblendet. Die Person wird darüber nicht informiert.',
            'Posts from @${account.acct} will be hidden from your timelines. They will not be notified.',
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: Text(ctx.tr('Abbrechen', 'Cancel')),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(ctx.tr('Stummschalten', 'Mute')),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    try {
      await client.muteAccount(account.id);
      ref.read(statusSyncProvider.notifier).notifyAccountHidden(account.id);
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              context.tr(
                '${account.effectiveName} stummgeschaltet.',
                'Muted ${account.effectiveName}.',
              ),
            ),
          ),
        );
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('${context.tr('Fehler', 'Error')}: $e')),
        );
      }
    }
  }

  Future<void> _confirmBlockAccount(FriendicaAccount account) async {
    final client = ref.read(apiClientProvider);
    if (client == null) return;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(
          ctx.tr(
            '${account.effectiveName} blockieren?',
            'Block ${account.effectiveName}?',
          ),
        ),
        content: Text(
          ctx.tr(
            'Du siehst keine Beiträge oder Benachrichtigungen von @${account.acct} mehr, und bestehende Verbindungen werden getrennt.',
            'You will no longer see posts or notifications from @${account.acct}, and existing follow relationships will be removed.',
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: Text(ctx.tr('Abbrechen', 'Cancel')),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: Theme.of(ctx).colorScheme.error,
              foregroundColor: Theme.of(ctx).colorScheme.onError,
            ),
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(ctx.tr('Blockieren', 'Block')),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    try {
      await client.blockAccount(account.id);
      ref.read(statusSyncProvider.notifier).notifyAccountHidden(account.id);
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              context.tr(
                '${account.effectiveName} blockiert.',
                'Blocked ${account.effectiveName}.',
              ),
            ),
          ),
        );
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('${context.tr('Fehler', 'Error')}: $e')),
        );
      }
    }
  }

  Future<void> _confirmBlockDomain(String domain) async {
    final client = ref.read(apiClientProvider);
    if (client == null) return;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(
          ctx.tr(
            'Server „$domain“ blockieren?',
            'Block server “$domain”?',
          ),
        ),
        content: Text(
          ctx.tr(
            'Alle Beiträge und Interaktionen von Konten auf $domain werden für dein Konto ausgeblendet.',
            'All posts and interactions from accounts on $domain will be hidden for your account.',
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: Text(ctx.tr('Abbrechen', 'Cancel')),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: Theme.of(ctx).colorScheme.error,
              foregroundColor: Theme.of(ctx).colorScheme.onError,
            ),
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(ctx.tr('Server blockieren', 'Block server')),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    try {
      await client.blockDomain(domain);
      ref.read(statusSyncProvider.notifier).notifyDomainBlocked(domain);
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              context.tr(
                'Server $domain blockiert.',
                'Blocked server $domain.',
              ),
            ),
          ),
        );
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('${context.tr('Fehler', 'Error')}: $e')),
        );
      }
    }
  }

  Future<void> _showReportDialog(FriendicaStatus target, {String? remoteDomain}) async {
    final client = ref.read(apiClientProvider);
    if (client == null) return;
    var reason = '';
    var forward = false;
    final submitted = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDialogState) => AlertDialog(
          title: Text(ctx.tr('Beitrag melden', 'Report post')),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                ctx.tr(
                  'Melde diesen Beitrag von ${target.account.effectiveName} (@${target.account.acct}) an die Moderation deines Servers.',
                  'Report this post by ${target.account.effectiveName} (@${target.account.acct}) to your server moderators.',
                ),
                style: Theme.of(ctx).textTheme.bodyMedium,
              ),
              const SizedBox(height: 12),
              TextField(
                maxLines: 3,
                decoration: InputDecoration(
                  labelText: ctx.tr('Grund (optional)', 'Reason (optional)'),
                  hintText: ctx.tr(
                    'z. B. Spam, Belästigung, Regelverstoß…',
                    'e.g. spam, harassment, rule violation…',
                  ),
                  border: const OutlineInputBorder(),
                ),
                onChanged: (v) => reason = v,
              ),
              if (remoteDomain != null) ...[
                const SizedBox(height: 8),
                CheckboxListTile(
                  contentPadding: EdgeInsets.zero,
                  dense: true,
                  value: forward,
                  onChanged: (v) => setDialogState(() => forward = v ?? false),
                  title: Text(
                    ctx.tr(
                      'Auch an $remoteDomain weiterleiten',
                      'Also forward to $remoteDomain',
                    ),
                    style: const TextStyle(fontSize: 13),
                  ),
                ),
              ],
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: Text(ctx.tr('Abbrechen', 'Cancel')),
            ),
            FilledButton(
              style: FilledButton.styleFrom(
                backgroundColor: Theme.of(ctx).colorScheme.error,
                foregroundColor: Theme.of(ctx).colorScheme.onError,
              ),
              onPressed: () => Navigator.pop(ctx, true),
              child: Text(ctx.tr('Melden', 'Report')),
            ),
          ],
        ),
      ),
    );
    if (submitted != true || !mounted) return;
    try {
      await client.reportStatus(
        accountId: target.account.id,
        statusId: target.id,
        comment: reason,
        forward: forward,
      );
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              context.tr(
                'Beitrag wurde an die Moderation gemeldet.',
                'Post reported to moderators.',
              ),
            ),
          ),
        );
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('${context.tr('Fehler', 'Error')}: $e')),
        );
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final caps = ref.watch(serverCapabilitiesProvider);
    final accState = ref.watch(accountsProvider);
    final activeAcc = accState.activeAccount;
    final activeAuthHeader = accState.activeAuthHeader;
    Map<String, String>? hostScopedImageHeaders(String url) =>
        activeAcc?.authHeadersForUrl(url, activeAuthHeader);
    final effectiveShowDislike = widget.showDislike ?? caps.supportsDislikes;
    final isMastodon = !effectiveShowDislike;
    final cs = Theme.of(context).colorScheme;
    final outer = widget.status;
    final isBoost = outer.reblog != null;
    final s = outer.displayStatus;
    final ext = s.friendica;
    final hasTrueCw = s.effectiveContentWarning.isNotEmpty;
    final hasTitle = s.effectiveTitle.isNotEmpty;

    final isReply = s.inReplyToId != null && s.inReplyToId!.isNotEmpty;
    final hasAnyActivity = s.repliesCount > 0 ||
        s.favouritesCount > 0 ||
        s.reblogsCount > 0 ||
        (ext?.dislikesCount ?? 0) > 0;
    final commentedAfterCreated = !isReply &&
        hasAnyActivity &&
        ext?.commentedAt != null &&
        ext!.commentedAt!.toUtc().difference(s.createdAt.toUtc()).inMinutes >= 2;
    final platformColor = RarounicTheme.platformColor(ext?.platform ?? ext?.network);
    final compact = widget.isCompact || MediaQuery.sizeOf(context).width < 600;

    return MouseRegion(
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 140),
        margin: EdgeInsets.symmetric(
          horizontal: compact ? 8 : 12,
          vertical: compact ? 4 : 6,
        ),
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(16),
          color: widget.isSelected
              ? cs.primary.withValues(alpha: 0.10)
              : Theme.of(context).cardTheme.color,
          border: Border.all(
            color: widget.isSelected
                ? cs.primary
                : _hovered
                    ? cs.primary.withValues(alpha: 0.45)
                    : cs.outlineVariant.withValues(alpha: 0.65),
            width: widget.isSelected ? 1.8 : 1,
          ),
          boxShadow: _hovered
              ? [
                  BoxShadow(
                    color: cs.primary.withValues(alpha: 0.08),
                    blurRadius: 14,
                    offset: const Offset(0, 4),
                  ),
                ]
              : null,
        ),
        clipBehavior: Clip.antiAlias,
        child: Material(
          color: Colors.transparent,
          child: InkWell(
            borderRadius: BorderRadius.circular(16),
            onTap: widget.onTap == null ? null : _handleCardTap,
            child: Container(
              decoration: commentedAfterCreated
                  ? BoxDecoration(
                      border: Border(left: BorderSide(color: cs.primary, width: 3.5)),
                    )
                  : null,
              padding: EdgeInsets.all(compact ? 12 : 16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  // Reshare / Boost Banner
                  if (isBoost) ...[
                    Row(
                      children: [
                        Icon(Icons.repeat_rounded, size: 14, color: cs.primary),
                        const SizedBox(width: 6),
                        Expanded(
                          child: InkWell(
                            onTap: () => widget.onAccountTap?.call(outer.account),
                            child: Text(
                              isMastodon
                                  ? context.tr(
                                      '${outer.account.effectiveName} hat dies geboostet',
                                      '${outer.account.effectiveName} boosted this',
                                    )
                                  : context.tr(
                                      '${outer.account.effectiveName} hat dies geteilt',
                                      '${outer.account.effectiveName} shared this',
                                    ),
                              style: Theme.of(context)
                                  .textTheme
                                  .labelMedium
                                  ?.copyWith(color: cs.primary, fontWeight: FontWeight.w600),
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 8),
                  ],

                  // Author Header (with Frio-style overlapping dual avatar on reshares + Protocol icon!)
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.center,
                    children: [
                      GestureDetector(
                        onTap: () => widget.onAccountTap?.call(s.account),
                        child: Stack(
                          clipBehavior: Clip.none,
                          children: [
                            CircleAvatar(
                              radius: compact ? 18 : 21,
                              backgroundImage: s.account.avatar.isNotEmpty
                                  ? CachedNetworkImageProvider(s.account.avatar)
                                  : null,
                              child: s.account.avatar.isEmpty ? const Icon(Icons.person) : null,
                            ),
                            if (isBoost && outer.account.avatar.isNotEmpty)
                              Positioned(
                                right: -4,
                                bottom: -3,
                                child: Container(
                                  padding: const EdgeInsets.all(1.5),
                                  decoration: BoxDecoration(
                                    shape: BoxShape.circle,
                                    color: Theme.of(context).cardTheme.color,
                                  ),
                                  child: CircleAvatar(
                                    radius: 9,
                                    backgroundImage:
                                        CachedNetworkImageProvider(outer.account.avatar),
                                  ),
                                ),
                              ),
                          ],
                        ),
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Row(
                              children: [
                                Flexible(
                                  child: InkWell(
                                    onTap: () => widget.onAccountTap?.call(s.account),
                                    child: Text(
                                      isBoost
                                          ? '${s.account.effectiveName} via ${outer.account.effectiveName}'
                                          : s.account.effectiveName,
                                      style: const TextStyle(
                                          fontWeight: FontWeight.w700, fontSize: 14.5),
                                      overflow: TextOverflow.ellipsis,
                                    ),
                                  ),
                                ),
                                if (s.pinned) ...[
                                  const SizedBox(width: 5),
                                  Icon(Icons.push_pin_rounded, size: 14, color: cs.primary),
                                ],
                                if (s.account.group) ...[
                                  const SizedBox(width: 5),
                                  _SmallBadge(
                                    icon: Icons.forum_outlined,
                                    label: 'Forum',
                                    color: cs.tertiaryContainer,
                                    textColor: cs.onTertiaryContainer,
                                  ),
                                ] else if (s.account.bot) ...[
                                  const SizedBox(width: 5),
                                  _SmallBadge(
                                    icon: Icons.smart_toy_outlined,
                                    label: 'Feed/Bot',
                                    color: cs.secondaryContainer,
                                    textColor: cs.onSecondaryContainer,
                                  ),
                                ],
                              ],
                            ),
                            Row(
                              children: [
                                Flexible(
                                  child: Text(
                                    '@${s.account.acct} • ${_relativeTime(context, s.createdAt)}',
                                    style: Theme.of(context)
                                        .textTheme
                                        .bodySmall
                                        ?.copyWith(color: cs.onSurfaceVariant),
                                    overflow: TextOverflow.ellipsis,
                                  ),
                                ),
                                if (commentedAfterCreated) ...[
                                  const SizedBox(width: 6),
                                  Tooltip(
                                    message: context.tr(
                                      'Letzte Aktivität in diesem Thread (Kommentar, Like, Teilen): ${DateFormat('dd.MM.yyyy HH:mm').format(ext.commentedAt!.toLocal())}',
                                      'Last activity in this thread (comment, like, share): ${DateFormat('yyyy-MM-dd HH:mm').format(ext.commentedAt!.toLocal())}',
                                    ),
                                    child: Container(
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 6,
                                        vertical: 2,
                                      ),
                                      decoration: BoxDecoration(
                                        color: cs.primary.withValues(alpha: 0.14),
                                        borderRadius: BorderRadius.circular(6),
                                      ),
                                      child: Row(
                                        mainAxisSize: MainAxisSize.min,
                                        children: [
                                          Icon(
                                            Icons.update_rounded,
                                            size: 11,
                                            color: cs.primary,
                                          ),
                                          const SizedBox(width: 4),
                                          Text(
                                            context.tr(
                                              'Letzte Aktivität ${_relativeTime(context, ext.commentedAt!)}',
                                              'Last activity ${_relativeTime(context, ext.commentedAt!)}',
                                            ),
                                            style: TextStyle(
                                              fontSize: 10,
                                              color: cs.primary,
                                              fontWeight: FontWeight.w700,
                                            ),
                                          ),
                                        ],
                                      ),
                                    ),
                                  ),
                                ],
                              ],
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(width: 8),
                      // Protocol & Visibility Badge in top-right (Frio-inspired!)
                      Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(_visibilityIcon(s.visibility),
                              size: 14, color: cs.onSurfaceVariant),
                          if ((ext?.platform ?? ext?.network ?? '').isNotEmpty) ...[
                            const SizedBox(width: 6),
                            Tooltip(
                              message:
                                  '${ext?.platform ?? ext?.network}${ext?.sitename?.isNotEmpty == true ? " • ${ext!.sitename}" : ""}',
                              child: Container(
                                padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
                                decoration: BoxDecoration(
                                  color: platformColor.withValues(alpha: 0.14),
                                  borderRadius: BorderRadius.circular(8),
                                ),
                                child: Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    PlatformLogo(
                                      platform: ext?.platform,
                                      network: ext?.network,
                                      size: 14,
                                      showTooltip: false,
                                    ),
                                    const SizedBox(width: 5),
                                    Text(
                                      ext?.platform ?? ext?.network ?? '',
                                      style: TextStyle(
                                        fontSize: 10.5,
                                        fontWeight: FontWeight.w700,
                                        color: platformColor,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                          ],
                        ],
                      ),
                    ],
                  ),

              // Native Friendica Post Title (ALWAYS shown as headline, NEVER hidden as CW!)
              if (hasTitle) ...[
                const SizedBox(height: 10),
                Text(
                  s.effectiveTitle,
                  style: Theme.of(context)
                      .textTheme
                      .titleMedium
                      ?.copyWith(fontWeight: FontWeight.w700),
                ),
              ],

              // True Content Warning (collapsed only when genuine CW exists)
              if (hasTrueCw) ...[
                const SizedBox(height: 8),
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                  decoration: BoxDecoration(
                    color: cs.errorContainer.withValues(alpha: 0.45),
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: Row(
                    children: [
                      Icon(Icons.warning_amber_rounded, size: 18, color: cs.error),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          s.effectiveContentWarning,
                          style: TextStyle(fontWeight: FontWeight.w600, color: cs.onErrorContainer),
                        ),
                      ),
                      TextButton(
                        onPressed: () => setState(() => _cwExpanded = !_cwExpanded),
                        child: Text(
                          _cwExpanded
                              ? context.tr('Verbergen', 'Hide')
                              : context.tr('Anzeigen', 'Show'),
                        ),
                      ),
                    ],
                  ),
                ),
              ],

              if (!hasTrueCw || _cwExpanded) ...[
                if (s.richHtml.trim().isNotEmpty) ...[
                  const SizedBox(height: 8),
                  FriendicaHtmlBody(
                    html: s.richHtml,
                    onHashtagTap: widget.onHashtagTap,
                    onBodyTap: widget.onTap == null ? null : _handleCardTap,
                    imageHeadersBuilder: hostScopedImageHeaders,
                  ),
                ],

                // Media Attachments (excluding images already rendered inline in Friendica HTML)
                if (_nonInlineAttachments(s).isNotEmpty) ...[
                  const SizedBox(height: 10),
                  _buildMediaSection(
                    context,
                    s,
                    _nonInlineAttachments(s),
                    headersForUrl: hostScopedImageHeaders,
                  ),
                ],

                // Native Quoted Post
                if (s.quotedStatus != null) ...[
                  const SizedBox(height: 10),
                  _QuotedStatusPreview(
                    quoted: s.quotedStatus!,
                    onTap: widget.onTap == null ? null : _handleCardTap,
                    imageHeadersBuilder: hostScopedImageHeaders,
                  ),
                ],

                // Link Preview Card
                if (s.card != null && s.mediaAttachments.isEmpty) ...[
                  const SizedBox(height: 10),
                  _LinkPreviewCard(card: s.card!),
                ],

                // Interactive / Read-Only Poll Display (auto-detects server support via /api/v2/instance)
                if (s.poll != null) ...[
                  const SizedBox(height: 10),
                  _PollDisplay(
                    key: ValueKey('poll_${s.id}_${s.poll!.id}'),
                    status: s,
                    poll: s.poll!,
                  ),
                ],

                // Native Friendica Event RSVP Bar (Attend / Maybe / Decline)
                if (caps.isFriendica && s.isEventStatus)
                  EventRsvpBar.forStatus(
                    key: ValueKey('status_rsvp_${s.id}'),
                    statusId: s.id,
                    compact: compact,
                  ),

                // Clickable Hashtag Pills (only for tags not already written inline in the body)
                if (_nonInlineTags(s).isNotEmpty) ...[
                  const SizedBox(height: 10),
                  Wrap(
                    spacing: 6,
                    runSpacing: 4,
                    children: _nonInlineTags(s)
                        .take(8)
                        .map(
                          (tag) => InkWell(
                            borderRadius: BorderRadius.circular(8),
                            onTap: () => widget.onHashtagTap?.call(tag),
                            child: Container(
                              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                              decoration: BoxDecoration(
                                color: cs.surfaceContainerHighest.withValues(alpha: 0.55),
                                borderRadius: BorderRadius.circular(8),
                                border: Border.all(
                                    color: cs.outlineVariant.withValues(alpha: 0.6)),
                              ),
                              child: Text(
                                '#$tag',
                                style: TextStyle(
                                  fontSize: 11.5,
                                  fontWeight: FontWeight.w600,
                                  color: cs.primary,
                                ),
                              ),
                            ),
                          ),
                        )
                        .toList(),
                  ),
                ],
              ],

              // Own Post Live Federation Delivery Tracker (`friendica.delivery_data`)
              // Only show while federation is actively in progress; auto-hide once
              // complete or stale (e.g. stuck on 169/170 due to an offline server).
              if (StatusCard.shouldShowDeliveryTracker(s))
                _DeliveryTracker(
                  statusId: s.id,
                  initialData: ext!.deliveryData!,
                ),

              const SizedBox(height: 8),
              // Native Friendica Action Bar (with Dislike!)
              Row(
                children: [
                  _ActionButton(
                    icon: Icons.chat_bubble_outline_rounded,
                    count: s.repliesCount,
                    tooltip: context.tr('Antworten / Thread öffnen', 'Reply / Open thread'),
                    onPressed: widget.onReply ?? widget.onTap,
                  ),
                  ReactionActionButton(
                    status: s,
                    kind: StatusReactionKind.reblog,
                    icon: Icons.repeat_rounded,
                    count: s.reblogsCount,
                    showDislikes: effectiveShowDislike,
                    active: s.reblogged,
                    activeColor: Colors.green,
                    tooltip: isMastodon
                        ? context.tr('Boosten (Boost)', 'Boost')
                        : context.tr('Teilen (Reshare)', 'Share (Reshare)'),
                    onToggle: widget.onToggleReblog,
                    onAccountTap: widget.onAccountTap,
                  ),
                  _ActionButton(
                    icon: Icons.format_quote_rounded,
                    tooltip: context.tr('Zitieren (Quote-Post)', 'Quote post'),
                    onPressed: widget.onQuote,
                  ),
                  ReactionActionButton(
                    status: s,
                    kind: StatusReactionKind.like,
                    icon: isMastodon
                        ? (s.favourited ? Icons.star_rounded : Icons.star_outline_rounded)
                        : (s.favourited ? Icons.thumb_up_rounded : Icons.thumb_up_outlined),
                    count: s.favouritesCount,
                    showDislikes: effectiveShowDislike,
                    active: s.favourited,
                    activeColor: isMastodon ? const Color(0xFFF59E0B) : cs.primary,
                    tooltip: isMastodon
                        ? context.tr('Favorit', 'Favourite')
                        : context.tr('Gefällt mir', 'Like'),
                    onToggle: widget.onToggleFavourite,
                    onAccountTap: widget.onAccountTap,
                  ),
                  if (effectiveShowDislike)
                    ReactionActionButton(
                      status: s,
                      kind: StatusReactionKind.dislike,
                      icon: (ext?.disliked ?? false)
                          ? Icons.thumb_down_rounded
                          : Icons.thumb_down_outlined,
                      count: ext?.dislikesCount ?? 0,
                      showDislikes: effectiveShowDislike,
                      active: ext?.disliked ?? false,
                      activeColor: cs.error,
                      tooltip: context.tr(
                        'Gefällt mir nicht (Friendica Dislike)',
                        'Dislike (Friendica Dislike)',
                      ),
                      onToggle: widget.onToggleDislike,
                      onAccountTap: widget.onAccountTap,
                    ),
                  const Spacer(),
                  IconButton(
                    iconSize: 19,
                    visualDensity: VisualDensity.compact,
                    tooltip: context.tr('Lesezeichen', 'Bookmark'),
                    icon: Icon(
                      s.bookmarked ? Icons.bookmark_rounded : Icons.bookmark_border_rounded,
                      color: s.bookmarked ? cs.primary : cs.onSurfaceVariant,
                    ),
                    onPressed: widget.onToggleBookmark,
                  ),
                  PopupMenuButton<String>(
                    iconSize: 19,
                    padding: EdgeInsets.zero,
                    itemBuilder: (context) {
                      PopupMenuItem<String> entry({
                        required String value,
                        required IconData icon,
                        required String label,
                        Color? color,
                      }) =>
                          PopupMenuItem<String>(
                            value: value,
                            height: 40,
                            child: Row(
                              children: [
                                SizedBox(
                                  width: 22,
                                  child: Center(
                                    child: Icon(
                                      icon,
                                      size: 18,
                                      color: color ?? cs.onSurfaceVariant,
                                    ),
                                  ),
                                ),
                                const SizedBox(width: 10),
                                Expanded(
                                  child: Text(
                                    label,
                                    style: TextStyle(fontSize: 13.5, color: color),
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                  ),
                                ),
                              ],
                            ),
                          );

                      final isOwnPost = activeAcc != null && s.account.id == activeAcc.accountId;
                      final remoteDomain = _extractRemoteDomain(s.account, activeAcc?.instanceUrl);
                      final hasClient = ref.read(apiClientProvider) != null;

                      final postSection = <PopupMenuEntry<String>>[
                        if (widget.onShowReactions != null || hasClient)
                          entry(
                            value: 'reactions',
                            icon: Icons.people_outline_rounded,
                            label: isMastodon
                                ? context.tr(
                                    'Favoriten & Boosts',
                                    'Favourites & Boosts',
                                  )
                                : context.tr('Reaktionen & Teilen', 'Reactions & Shares'),
                          ),
                        if (widget.onToggleMute != null)
                          entry(
                            value: 'mute',
                            icon: s.muted
                                ? Icons.notifications_active_outlined
                                : Icons.notifications_off_outlined,
                            label: s.muted
                                ? context.tr('Thread wieder laut stellen', 'Unmute thread')
                                : context.tr('Thread stummschalten', 'Mute thread'),
                          ),
                        if (widget.onEdit != null)
                          entry(
                            value: 'edit',
                            icon: Icons.edit_outlined,
                            label: context.tr('Beitrag bearbeiten', 'Edit post'),
                          ),
                        if (widget.onTogglePin != null)
                          entry(
                            value: 'pin',
                            icon: s.pinned ? Icons.push_pin_rounded : Icons.push_pin_outlined,
                            label: s.pinned
                                ? context.tr('Nicht mehr anpinnen', 'Unpin from profile')
                                : context.tr('Am Profil anpinnen', 'Pin to profile'),
                          ),
                      ];

                      final shareSection = <PopupMenuEntry<String>>[
                        if (s.plainText.trim().isNotEmpty)
                          entry(
                            value: 'copy_text',
                            icon: Icons.content_copy_rounded,
                            label: context.tr('Text kopieren', 'Copy text'),
                          ),
                        if (s.url != null && s.url!.isNotEmpty)
                          entry(
                            value: 'copy_link',
                            icon: Icons.link_rounded,
                            label: context.tr('Link kopieren', 'Copy link'),
                          ),
                        if (s.url != null && s.url!.isNotEmpty)
                          entry(
                            value: 'open',
                            icon: Icons.open_in_new_rounded,
                            label: context.tr('Im Browser öffnen', 'Open in browser'),
                          ),
                      ];

                      final moderationSection = <PopupMenuEntry<String>>[
                        if (!isOwnPost && hasClient) ...[
                          entry(
                            value: 'mute_account',
                            icon: Icons.volume_off_outlined,
                            label: context.tr(
                              '${s.account.effectiveName} stummschalten',
                              'Mute ${s.account.effectiveName}',
                            ),
                          ),
                          entry(
                            value: 'block_account',
                            icon: Icons.block_rounded,
                            label: context.tr(
                              '${s.account.effectiveName} blockieren',
                              'Block ${s.account.effectiveName}',
                            ),
                          ),
                          if (remoteDomain != null)
                            entry(
                              value: 'block_domain',
                              icon: Icons.dns_outlined,
                              label: context.tr(
                                '$remoteDomain blockieren',
                                'Block $remoteDomain',
                              ),
                            ),
                          entry(
                            value: 'report',
                            icon: Icons.flag_outlined,
                            color: cs.error,
                            label: context.tr('Beitrag melden', 'Report post'),
                          ),
                        ],
                        if (widget.onDelete != null)
                          entry(
                            value: 'delete',
                            icon: Icons.delete_outline_rounded,
                            color: cs.error,
                            label: context.tr('Beitrag löschen', 'Delete post'),
                          ),
                      ];

                      return [
                        ...postSection,
                        if (postSection.isNotEmpty && shareSection.isNotEmpty)
                          const PopupMenuDivider(height: 8),
                        ...shareSection,
                        if ((postSection.isNotEmpty || shareSection.isNotEmpty) &&
                            moderationSection.isNotEmpty)
                          const PopupMenuDivider(height: 8),
                        ...moderationSection,
                      ];
                    },
                    onSelected: (value) {
                      if (value == 'reactions') {
                        if (widget.onShowReactions != null) {
                          widget.onShowReactions!.call();
                        } else {
                          final client = ref.read(apiClientProvider);
                          if (client != null) {
                            showStatusReactionsDialog(
                              context: context,
                              client: client,
                              status: s,
                              showDislikes: effectiveShowDislike,
                              onAccountTap: widget.onAccountTap,
                            );
                          }
                        }
                      } else if (value == 'edit') {
                        widget.onEdit?.call();
                      } else if (value == 'pin') {
                        widget.onTogglePin?.call();
                      } else if (value == 'mute') {
                        widget.onToggleMute?.call();
                      } else if (value == 'copy_text') {
                        Clipboard.setData(ClipboardData(text: s.plainText.trim()));
                        ScaffoldMessenger.of(context).showSnackBar(
                          SnackBar(
                            content: Text(
                              context.tr('Beitragstext kopiert.', 'Post text copied.'),
                            ),
                          ),
                        );
                      } else if (value == 'copy_link' && s.url != null) {
                        Clipboard.setData(ClipboardData(text: s.url!));
                        ScaffoldMessenger.of(context).showSnackBar(
                          SnackBar(
                            content: Text(
                              context.tr('Beitrags-Link kopiert.', 'Post link copied.'),
                            ),
                          ),
                        );
                      } else if (value == 'open' && s.url != null) {
                        launchUrl(Uri.parse(s.url!), mode: LaunchMode.externalApplication);
                      } else if (value == 'mute_account') {
                        _confirmMuteAccount(s.account);
                      } else if (value == 'block_account') {
                        _confirmBlockAccount(s.account);
                      } else if (value == 'block_domain') {
                        final dom = _extractRemoteDomain(s.account, activeAcc?.instanceUrl);
                        if (dom != null) _confirmBlockDomain(dom);
                      } else if (value == 'report') {
                        final dom = _extractRemoteDomain(s.account, activeAcc?.instanceUrl);
                        _showReportDialog(s, remoteDomain: dom);
                      } else if (value == 'delete') {
                        widget.onDelete?.call();
                      }
                    },
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    ),
    ),
    );
  }

  static final _photoIdRegex = RegExp(r'/photo/([a-fA-F0-9]{16,})');
  static final _photoPageIdRegex =
      RegExp(r'/photos/[^/]+/image/([a-fA-F0-9]{16,})', caseSensitive: false);
  static final _previewMediaIdRegex =
      RegExp(r'/photo/(?:preview|media)/(?:\d+/)?(\d+)(?:[/?#]|$)', caseSensitive: false);
  static final _imgSrcRegex =
      RegExp(r'<img\b[^>]*\bsrc=["' "'" r']([^"' "'" r']+)["' "'" r']', caseSensitive: false);
  static final _aHrefRegex =
      RegExp(r'<a\b[^>]*\bhref=["' "'" r']([^"' "'" r']+)["' "'" r']', caseSensitive: false);
  static final _imgAltRegex =
      RegExp(r'<img\b[^>]*\balt=["' "'" r']([^"' "'" r']+)["' "'" r']', caseSensitive: false);
  static final _videoSrcRegex = RegExp(
    r'<(?:video|source)\b[^>]*\bsrc=["' "'" r']([^"' "'" r']+)["' "'" r']',
    caseSensitive: false,
  );

  static String _normalizeImageUrl(String raw) {
    final trimmed = raw.trim().toLowerCase();
    if (trimmed.isEmpty) return '';
    final noFrag = trimmed.split('#').first;
    final noQuery = noFrag.split('?').first;
    return noQuery.replaceFirst(RegExp(r'^https?://'), '').replaceAll(RegExp(r'/+$'), '');
  }

  static void _collectUrlIdentifiers(
    String rawUrl, {
    required Set<String> urls,
    required Set<String> photoIds,
    required Set<String> mediaIds,
  }) {
    final norm = _normalizeImageUrl(rawUrl);
    if (norm.isEmpty) return;
    urls.add(norm);

    final pid = _photoIdRegex.firstMatch(rawUrl)?.group(1)?.toLowerCase() ??
        _photoPageIdRegex.firstMatch(rawUrl)?.group(1)?.toLowerCase();
    if (pid != null && pid.isNotEmpty) photoIds.add(pid);

    final mid = _previewMediaIdRegex.firstMatch(rawUrl)?.group(1);
    if (mid != null && mid.isNotEmpty) mediaIds.add(mid);
  }

  /// Filters out image/gif attachments that are already rendered inline as `<img>`
  /// inside `s.richHtml` — covering both local Friendica `/photo/<hash>` posts AND
  /// federated remote posts where `media_attachments` uses local `/photo/preview/<id>`
  /// proxy URLs while `remote_url` holds the remote image URL embedded in `richHtml`.
  List<MediaAttachment> _nonInlineAttachments(FriendicaStatus s) =>
      filterNonInlineAttachments(s);

  static List<MediaAttachment> filterNonInlineAttachments(FriendicaStatus s) {
    if (s.mediaAttachments.isEmpty) return const [];
    final html = s.richHtml;
    final htmlLower = html.toLowerCase();
    final hasInlineImg = htmlLower.contains('<img');
    final hasInlineVideo = htmlLower.contains('<video');
    if (!hasInlineImg && !hasInlineVideo) return s.mediaAttachments;

    final inlineUrls = <String>{};
    final inlinePhotoIds = <String>{};
    final inlineMediaIds = <String>{};
    final inlineAlts = <String>{};
    final inlineVideoUrls = <String>{};

    if (hasInlineImg) {
      for (final m in _imgSrcRegex.allMatches(html)) {
        _collectUrlIdentifiers(
          m.group(1) ?? '',
          urls: inlineUrls,
          photoIds: inlinePhotoIds,
          mediaIds: inlineMediaIds,
        );
      }
      for (final m in _aHrefRegex.allMatches(html)) {
        _collectUrlIdentifiers(
          m.group(1) ?? '',
          urls: inlineUrls,
          photoIds: inlinePhotoIds,
          mediaIds: inlineMediaIds,
        );
      }
      for (final m in _imgAltRegex.allMatches(html)) {
        final alt = (m.group(1) ?? '').trim().toLowerCase();
        if (alt.length >= 8) inlineAlts.add(alt);
      }
    }

    if (hasInlineVideo) {
      for (final m in _videoSrcRegex.allMatches(html)) {
        final norm = _normalizeImageUrl(m.group(1) ?? '');
        if (norm.isNotEmpty) inlineVideoUrls.add(norm);
      }
    }

    if (inlineUrls.isEmpty && inlineVideoUrls.isEmpty) return s.mediaAttachments;

    return s.mediaAttachments.where((att) {
      final isVideo = att.type == 'video' ||
          att.type == 'gifv' ||
          NativeVideoPlayerCard.isHlsUrl(att.url);

      if (isVideo && inlineVideoUrls.isNotEmpty) {
        for (final raw in [att.url, if (att.remoteUrl != null) att.remoteUrl!]) {
          final norm = _normalizeImageUrl(raw);
          if (norm.isNotEmpty && inlineVideoUrls.contains(norm)) return false;
        }
      }

      if (att.type != 'image' && att.type != 'gifv') return true;
      if (inlineUrls.isEmpty) return true;
      if (att.id.isNotEmpty && inlineMediaIds.contains(att.id)) return false;

      final candidates = <String>[
        att.url,
        if (att.previewUrl != null) att.previewUrl!,
        if (att.remoteUrl != null) att.remoteUrl!,
        if (att.previewRemoteUrl != null) att.previewRemoteUrl!,
      ];

      for (final raw in candidates) {
        final norm = _normalizeImageUrl(raw);
        if (norm.isEmpty) continue;
        if (inlineUrls.contains(norm)) return false;

        final pid = _photoIdRegex.firstMatch(raw)?.group(1)?.toLowerCase() ??
            _photoPageIdRegex.firstMatch(raw)?.group(1)?.toLowerCase();
        if (pid != null && inlinePhotoIds.contains(pid)) return false;

        final mid = _previewMediaIdRegex.firstMatch(raw)?.group(1);
        if (mid != null && inlineMediaIds.contains(mid)) return false;
      }

      final desc = (att.description ?? '').trim().toLowerCase();
      if (desc.length >= 8 && inlineAlts.contains(desc)) return false;

      return true;
    }).toList();
  }

  /// Returns only hashtags that are not already visibly present in the post text.
  List<String> _nonInlineTags(FriendicaStatus s) {
    if (s.tags.isEmpty) return const [];
    final plainLower = s.plainText.toLowerCase();
    return s.tags.where((tag) {
      final needle = '#${tag.toLowerCase()}';
      return !plainLower.contains(needle);
    }).toList();
  }

  Widget _buildMediaSection(
    BuildContext context,
    FriendicaStatus s,
    List<MediaAttachment> attachments, {
    Map<String, String>? Function(String url)? headersForUrl,
  }) {
    final cs = Theme.of(context).colorScheme;
    if (s.sensitive && !_sensitiveMediaRevealed) {
      return OutlinedButton.icon(
        onPressed: () => setState(() => _sensitiveMediaRevealed = true),
        icon: const Icon(Icons.visibility_off_outlined),
        label: Text(
          context.tr(
            'Sensible Medien (${attachments.length}) anzeigen',
            'Show sensitive media (${attachments.length})',
          ),
        ),
      );
    }

    bool isRasterGifAttachment(MediaAttachment m) =>
        NativeVideoPlayerCard.isRasterGifUrl(m.url, remoteUrl: m.remoteUrl);

    bool isImageAttachment(MediaAttachment m) =>
        m.type == 'image' || (m.type == 'gifv' && isRasterGifAttachment(m));

    bool isVideoAttachment(MediaAttachment m) =>
        !isImageAttachment(m) &&
        (m.type == 'video' ||
            m.type == 'gifv' ||
            NativeVideoPlayerCard.isHlsUrl(m.url) ||
            (m.remoteUrl != null && NativeVideoPlayerCard.isHlsUrl(m.remoteUrl!)));

    final images = attachments.where(isImageAttachment).toList();
    final videos = attachments.where(isVideoAttachment).toList();
    final others =
        attachments.where((m) => !isImageAttachment(m) && !isVideoAttachment(m)).toList();

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (images.isNotEmpty)
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: images.asMap().entries.map((entry) {
              final imgIdx = entry.key;
              final img = entry.value;
              final isGif = isRasterGifAttachment(img) || img.type == 'gifv';
              final url = isGif
                  ? (img.url.isNotEmpty ? img.url : (img.remoteUrl ?? ''))
                  : (img.previewUrl?.isNotEmpty == true ? img.previewUrl! : img.url);
              return GestureDetector(
                onTap: () => _showImagesLightbox(context, images, imgIdx),
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(10),
                  child: Stack(
                    children: [
                      ConstrainedBox(
                        constraints: BoxConstraints(
                          maxHeight: images.length == 1 ? 360 : 190,
                          maxWidth: images.length == 1 ? 640 : 280,
                        ),
                        child: CachedNetworkImage(
                          imageUrl: url,
                          httpHeaders: headersForUrl?.call(url),
                          fit: isGif ? BoxFit.contain : BoxFit.cover,
                          fadeInDuration: Duration.zero,
                          fadeOutDuration: Duration.zero,
                          useOldImageOnUrlChange: true,
                          placeholder: (_, _) => Container(
                            width: 180,
                            height: 140,
                            color: cs.surfaceContainerHighest,
                            child: const Center(child: CircularProgressIndicator(strokeWidth: 2)),
                          ),
                          errorWidget: (_, _, _) => Container(
                            width: 180,
                            height: 120,
                            color: cs.surfaceContainerHighest,
                            child: const Icon(Icons.broken_image_outlined),
                          ),
                        ),
                      ),
                      if (isGif)
                        Positioned(
                          top: 6,
                          left: 6,
                          child: Container(
                            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                            decoration: BoxDecoration(
                              color: Colors.black87,
                              borderRadius: BorderRadius.circular(5),
                            ),
                            child: const Text(
                              'GIF',
                              style: TextStyle(
                                color: Colors.white,
                                fontSize: 10,
                                fontWeight: FontWeight.w800,
                              ),
                            ),
                          ),
                        ),
                      if (img.description != null && img.description!.trim().isNotEmpty)
                        Positioned(
                          left: 6,
                          bottom: 6,
                          child: Container(
                            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                            decoration: BoxDecoration(
                              color: Colors.black87,
                              borderRadius: BorderRadius.circular(4),
                            ),
                            child: const Text(
                              'ALT',
                              style: TextStyle(
                                color: Colors.white,
                                fontSize: 10,
                                fontWeight: FontWeight.bold,
                              ),
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
              );
            }).toList(),
          ),
        for (final video in videos)
          Builder(
            builder: (_) {
              final playableUrl =
                  video.url.isNotEmpty ? video.url : (video.remoteUrl ?? '');
              if (playableUrl.isEmpty) return const SizedBox.shrink();
              final posterUrl = video.previewUrl?.isNotEmpty == true
                  ? video.previewUrl
                  : (video.previewRemoteUrl?.isNotEmpty == true
                      ? video.previewRemoteUrl
                      : null);
              final ratio = (video.width != null &&
                      video.height != null &&
                      video.width! > 0 &&
                      video.height! > 0)
                  ? video.width! / video.height!
                  : null;
              return Padding(
                padding: EdgeInsets.only(top: images.isNotEmpty || videos.first != video ? 8 : 0),
                child: NativeVideoPlayerCard(
                  key: ValueKey('video_${s.id}_${video.id}_$playableUrl'),
                  url: playableUrl,
                  posterUrl: posterUrl,
                  description: video.description,
                  isGifv: NativeVideoPlayerCard.looksLikeGifVideo(
                    playableUrl,
                    remoteUrl: video.remoteUrl,
                    type: video.type,
                  ),
                  aspectRatio: ratio,
                  httpHeaders: headersForUrl?.call(playableUrl),
                  posterHeaders: posterUrl != null ? headersForUrl?.call(posterUrl) : null,
                ),
              );
            },
          ),
        for (final other in others)
          Padding(
            padding: const EdgeInsets.only(top: 6),
            child: ListTile(
              dense: true,
              tileColor: cs.surfaceContainerHighest,
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
              leading: Icon(
                other.type == 'audio' ? Icons.audiotrack_outlined : Icons.play_circle_outline,
              ),
              title: Text(other.description?.isNotEmpty == true
                  ? other.description!
                  : context.tr(
                      'Medienanhang (${other.type})',
                      'Media attachment (${other.type})',
                    )),
              trailing: const Icon(Icons.open_in_new, size: 18),
              onTap: () => launchUrl(Uri.parse(other.url), mode: LaunchMode.externalApplication),
            ),
          ),
      ],
    );
  }

  void _showImagesLightbox(
    BuildContext context,
    List<MediaAttachment> images,
    int initialIndex,
  ) {
    final target = widget.status.displayStatus;
    final author = target.account.effectiveName;

    showPhotoLightbox(
      context,
      items: images
          .map(
            (img) => LightboxItem(
              url: img.url,
              thumbUrl: img.previewUrl?.isNotEmpty == true ? img.previewUrl : img.url,
              title: author,
              description: img.description?.trim().isNotEmpty == true
                  ? img.description!.trim()
                  : null,
              openExternalUrl: img.url,
            ),
          )
          .toList(),
      initialIndex: initialIndex,
    );
  }

  static IconData _visibilityIcon(String visibility) => switch (visibility) {
        'public' => Icons.public,
        'unlisted' => Icons.lock_open_outlined,
        'direct' => Icons.mail_outline,
        _ => Icons.lock_outline,
      };

  static String _relativeTime(BuildContext context, DateTime dt) {
    final diff = DateTime.now().toUtc().difference(dt.toUtc());
    if (context.isDe) {
      if (diff.inSeconds < 60) return 'gerade';
      if (diff.inMinutes < 60) return 'vor ${diff.inMinutes}m';
      if (diff.inHours < 24) return 'vor ${diff.inHours}h';
      if (diff.inDays < 7) return 'vor ${diff.inDays}T';
      return DateFormat('dd.MM.yy HH:mm').format(dt.toLocal());
    }
    if (diff.inSeconds < 60) return 'just now';
    if (diff.inMinutes < 60) return '${diff.inMinutes}m ago';
    if (diff.inHours < 24) return '${diff.inHours}h ago';
    if (diff.inDays < 7) return '${diff.inDays}d ago';
    return DateFormat('yyyy-MM-dd HH:mm').format(dt.toLocal());
  }
}

class _SmallBadge extends StatelessWidget {
  const _SmallBadge({
    required this.icon,
    required this.label,
    required this.color,
    required this.textColor,
  });

  final IconData icon;
  final String label;
  final Color color;
  final Color textColor;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
      decoration: BoxDecoration(color: color, borderRadius: BorderRadius.circular(5)),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 11, color: textColor),
          const SizedBox(width: 3),
          Text(label, style: TextStyle(fontSize: 10, fontWeight: FontWeight.w600, color: textColor)),
        ],
      ),
    );
  }
}

class _ActionButton extends StatelessWidget {
  const _ActionButton({
    required this.icon,
    required this.tooltip,
    this.count = 0,
    this.onPressed,
  });

  final IconData icon;
  final String tooltip;
  final int count;
  final VoidCallback? onPressed;

  @override
  Widget build(BuildContext context) {
    final color = Theme.of(context).colorScheme.onSurfaceVariant;
    return Tooltip(
      message: tooltip,
      child: InkWell(
        borderRadius: BorderRadius.circular(20),
        onTap: onPressed,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(icon, size: 18, color: color),
              if (count > 0) ...[
                const SizedBox(width: 4),
                Text(
                  '$count',
                  style: TextStyle(
                    fontSize: 12.5,
                    color: color,
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

class _QuotedStatusPreview extends StatelessWidget {
  const _QuotedStatusPreview({
    required this.quoted,
    this.onTap,
    this.imageHeadersBuilder,
  });
  final FriendicaStatus quoted;
  final VoidCallback? onTap;
  final Map<String, String>? Function(String url)? imageHeadersBuilder;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Container(
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: cs.surfaceContainerHighest.withValues(alpha: 0.5),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: cs.outlineVariant),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(Icons.format_quote, size: 14, color: cs.primary),
              const SizedBox(width: 4),
              Expanded(
                child: Text(
                  '${quoted.account.effectiveName} (@${quoted.account.acct})',
                  style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 12.5),
                  overflow: TextOverflow.ellipsis,
                ),
              ),
            ],
          ),
          if (quoted.effectiveTitle.isNotEmpty) ...[
            const SizedBox(height: 4),
            Text(
              quoted.effectiveTitle,
              style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 13.5),
            ),
          ],
          const SizedBox(height: 4),
          FriendicaHtmlBody(
            html: quoted.richHtml,
            onBodyTap: onTap,
            imageHeadersBuilder: imageHeadersBuilder,
          ),
        ],
      ),
    );
  }
}

class _LinkPreviewCard extends StatelessWidget {
  const _LinkPreviewCard({required this.card});
  final LinkCard card;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return InkWell(
      borderRadius: BorderRadius.circular(10),
      onTap: () => launchUrl(Uri.parse(card.url), mode: LaunchMode.externalApplication),
      child: Container(
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(10),
          border: Border.all(color: cs.outlineVariant),
        ),
        clipBehavior: Clip.antiAlias,
        child: Row(
          children: [
            if (card.image != null && card.image!.isNotEmpty)
              CachedNetworkImage(
                imageUrl: card.image!,
                width: 96,
                height: 84,
                fit: BoxFit.cover,
                errorWidget: (_, _, _) => const SizedBox.shrink(),
              ),
            Expanded(
              child: Padding(
                padding: const EdgeInsets.all(10),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    if (card.providerName.isNotEmpty)
                      Text(
                        card.providerName,
                        style: Theme.of(context)
                            .textTheme
                            .labelSmall
                            ?.copyWith(color: cs.onSurfaceVariant),
                      ),
                    Text(
                      card.title.isNotEmpty ? card.title : card.url,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 13),
                    ),
                    if (card.description.isNotEmpty)
                      Text(
                        card.description,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: Theme.of(context)
                            .textTheme
                            .bodySmall
                            ?.copyWith(color: cs.onSurfaceVariant),
                      ),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _PollDisplay extends ConsumerStatefulWidget {
  const _PollDisplay({
    super.key,
    required this.status,
    required this.poll,
  });

  final FriendicaStatus status;
  final PollData poll;

  @override
  ConsumerState<_PollDisplay> createState() => _PollDisplayState();
}

class _PollDisplayState extends ConsumerState<_PollDisplay> {
  final Set<int> _selected = {};
  PollData? _overridePoll;
  bool _submitting = false;
  bool _refreshing = false;
  bool _voteApiUnsupported = false;

  PollData get _poll => _overridePoll ?? widget.poll;

  @override
  void didUpdateWidget(covariant _PollDisplay oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.poll != widget.poll) {
      _overridePoll = null;
      if (widget.poll.voted || widget.poll.isEffectivelyExpired()) {
        _selected.clear();
      }
    }
  }

  String _formatExpiry(BuildContext context, PollData poll) {
    if (poll.isEffectivelyExpired()) {
      return context.tr('Beendet', 'Ended');
    }
    final exp = poll.expiresAt?.toLocal();
    if (exp == null) {
      return context.tr('Aktiv', 'Active');
    }
    final diff = exp.difference(DateTime.now());
    if (diff.inMinutes < 1) {
      return context.tr('Endet gleich', 'Ends soon');
    }
    if (diff.inHours < 1) {
      return context.tr(
        'Endet in ${diff.inMinutes} Min.',
        'Ends in ${diff.inMinutes} min',
      );
    }
    if (diff.inHours < 24) {
      return context.tr(
        'Endet in ${diff.inHours} Std.',
        'Ends in ${diff.inHours}h',
      );
    }
    return context.tr(
      'Endet in ${diff.inDays} Tg.',
      'Ends in ${diff.inDays}d',
    );
  }

  Future<void> _submitVote() async {
    final client = ref.read(apiClientProvider);
    if (client == null || _selected.isEmpty || _submitting) return;
    final choices = _selected.toList()..sort();
    setState(() => _submitting = true);
    try {
      final updated = await client.votePoll(_poll.id, choices);
      if (!mounted) return;
      setState(() {
        _overridePoll = updated;
        _selected.clear();
      });
      ref.read(statusSyncProvider.notifier).notifyUpdated(
            widget.status.copyWith(poll: updated),
          );
    } catch (e) {
      if (!mounted) return;
      final msg = e.toString();
      if (msg.contains('404') || msg.contains('405')) {
        setState(() => _voteApiUnsupported = true);
      }
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            context.tr(
              'Abstimmung fehlgeschlagen: $msg',
              'Vote failed: $msg',
            ),
          ),
        ),
      );
    } finally {
      if (mounted) setState(() => _submitting = false);
    }
  }

  Future<void> _refreshPoll() async {
    final client = ref.read(apiClientProvider);
    if (client == null || _refreshing) return;
    setState(() => _refreshing = true);
    try {
      final updated = await client.getPoll(_poll.id);
      if (!mounted) return;
      setState(() => _overridePoll = updated);
      ref.read(statusSyncProvider.notifier).notifyUpdated(
            widget.status.copyWith(poll: updated),
          );
    } catch (_) {
      // Silently ignore background refresh failures on older servers.
    } finally {
      if (mounted) setState(() => _refreshing = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final poll = _poll;
    final serverPollConfig = ref.watch(pollConfigProvider);
    final supportsVoting = serverPollConfig.isSupported && !_voteApiUnsupported;
    final expired = poll.isEffectivelyExpired();
    final canVoteNow = supportsVoting && !expired && !poll.voted;
    final hideTotals = poll.isTotalsHidden && !expired;
    final pctBase = poll.percentageBase;
    final statusUrl = widget.status.url;

    final votesLabel = poll.multiple && poll.votersCount != null && poll.votersCount! > 0
        ? context.tr(
            '${poll.votersCount} Teilnehmende (${poll.votesCount} Stimmen)',
            '${poll.votersCount} voters (${poll.votesCount} votes)',
          )
        : context.tr(
            '${poll.votesCount} ${poll.votesCount == 1 ? "Stimme" : "Stimmen"}',
            '${poll.votesCount} ${poll.votesCount == 1 ? "vote" : "votes"}',
          );

    return Container(
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: cs.outlineVariant),
        color: cs.surfaceContainerLowest.withValues(alpha: 0.45),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (var i = 0; i < poll.options.length; i++) ...[
            if (canVoteNow)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 3),
                child: InkWell(
                  borderRadius: BorderRadius.circular(9),
                  onTap: _submitting
                      ? null
                      : () => setState(() {
                            if (poll.multiple) {
                              if (!_selected.remove(i)) _selected.add(i);
                            } else {
                              _selected
                                ..clear()
                                ..add(i);
                            }
                          }),
                  child: Container(
                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                    decoration: BoxDecoration(
                      borderRadius: BorderRadius.circular(9),
                      color: _selected.contains(i)
                          ? cs.primary.withValues(alpha: 0.14)
                          : cs.surfaceContainerHighest.withValues(alpha: 0.28),
                      border: Border.all(
                        color: _selected.contains(i)
                            ? cs.primary
                            : cs.outlineVariant.withValues(alpha: 0.7),
                        width: _selected.contains(i) ? 1.5 : 1,
                      ),
                    ),
                    child: Row(
                      children: [
                        Icon(
                          poll.multiple
                              ? (_selected.contains(i)
                                  ? Icons.check_box_rounded
                                  : Icons.check_box_outline_blank_rounded)
                              : (_selected.contains(i)
                                  ? Icons.radio_button_checked_rounded
                                  : Icons.radio_button_unchecked_rounded),
                          size: 19,
                          color: _selected.contains(i) ? cs.primary : cs.onSurfaceVariant,
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            poll.options[i].title,
                            style: TextStyle(
                              fontSize: 13.5,
                              fontWeight:
                                  _selected.contains(i) ? FontWeight.w600 : FontWeight.w400,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              )
            else ...[
              Builder(
                builder: (_) {
                  final opt = poll.options[i];
                  final optVotes = opt.votesCount ?? 0;
                  final isMine = poll.ownVotes.contains(i);
                  final ratio = (!hideTotals && pctBase > 0) ? (optVotes / pctBase).clamp(0.0, 1.0) : 0.0;
                  return Padding(
                    padding: const EdgeInsets.symmetric(vertical: 3),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            if (isMine) ...[
                              Icon(Icons.check_circle_rounded, size: 15, color: cs.primary),
                              const SizedBox(width: 5),
                            ],
                            Expanded(
                              child: Text(
                                opt.title,
                                style: TextStyle(
                                  fontSize: 13,
                                  fontWeight: isMine ? FontWeight.w700 : FontWeight.w400,
                                ),
                              ),
                            ),
                            if (!hideTotals)
                              Text(
                                '${(ratio * 100).round()}% ($optVotes)',
                                style: TextStyle(
                                  fontSize: 12,
                                  fontWeight: FontWeight.w600,
                                  color: isMine ? cs.primary : cs.onSurfaceVariant,
                                ),
                              ),
                          ],
                        ),
                        if (!hideTotals) ...[
                          const SizedBox(height: 3),
                          LinearProgressIndicator(
                            value: ratio,
                            minHeight: 6,
                            borderRadius: BorderRadius.circular(4),
                            color: isMine ? cs.primary : cs.primary.withValues(alpha: 0.6),
                            backgroundColor: cs.surfaceContainerHighest.withValues(alpha: 0.5),
                          ),
                        ],
                      ],
                    ),
                  );
                },
              ),
            ],
          ],
          const SizedBox(height: 8),
          Wrap(
            alignment: WrapAlignment.spaceBetween,
            crossAxisAlignment: WrapCrossAlignment.center,
            spacing: 8,
            runSpacing: 4,
            children: [
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (canVoteNow)
                    FilledButton(
                      style: FilledButton.styleFrom(
                        visualDensity: VisualDensity.compact,
                        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
                      ),
                      onPressed: (_selected.isEmpty || _submitting) ? null : _submitVote,
                      child: _submitting
                          ? const SizedBox(
                              width: 14,
                              height: 14,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            )
                          : Text(context.tr('Abstimmen', 'Vote')),
                    ),
                  if (canVoteNow) const SizedBox(width: 8),
                  Flexible(
                    child: Text(
                      [
                        if (hideTotals)
                          context.tr('Ergebnisse nach Ende', 'Results after close')
                        else
                          votesLabel,
                        _formatExpiry(context, poll),
                      ].join(' • '),
                      style: Theme.of(context)
                          .textTheme
                          .labelSmall
                          ?.copyWith(color: cs.onSurfaceVariant),
                    ),
                  ),
                ],
              ),
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (serverPollConfig.isSupported && !expired)
                    IconButton(
                      tooltip: context.tr('Umfrage aktualisieren', 'Refresh poll'),
                      visualDensity: VisualDensity.compact,
                      constraints: const BoxConstraints(minWidth: 28, minHeight: 28),
                      padding: EdgeInsets.zero,
                      onPressed: _refreshing ? null : _refreshPoll,
                      icon: _refreshing
                          ? const SizedBox(
                              width: 14,
                              height: 14,
                              child: CircularProgressIndicator(strokeWidth: 1.8),
                            )
                          : Icon(Icons.refresh_rounded, size: 17, color: cs.onSurfaceVariant),
                    ),
                  if (!expired && !poll.voted && !supportsVoting && statusUrl != null)
                    TextButton(
                      style: TextButton.styleFrom(
                        visualDensity: VisualDensity.compact,
                        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                      ),
                      onPressed: () =>
                          launchUrl(Uri.parse(statusUrl), mode: LaunchMode.externalApplication),
                      child: Text(context.tr('Im Browser abstimmen', 'Vote in browser')),
                    ),
                ],
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _DeliveryTracker extends ConsumerStatefulWidget {
  const _DeliveryTracker({
    required this.statusId,
    required this.initialData,
  });

  final String statusId;
  final FriendicaDeliveryData initialData;

  @override
  ConsumerState<_DeliveryTracker> createState() => _DeliveryTrackerState();
}

class _DeliveryTrackerState extends ConsumerState<_DeliveryTracker> {
  static const _maxPolls = 20;
  static const _maxConsecutiveErrors = 3;

  late FriendicaDeliveryData _data;
  Timer? _pollTimer;
  Timer? _hideTimer;
  bool _inFlight = false;
  bool _hidden = false;
  int _pollCount = 0;
  int _errorCount = 0;

  @override
  void initState() {
    super.initState();
    _data = widget.initialData;
    _scheduleNextPoll(const Duration(seconds: 3));
  }

  @override
  void didUpdateWidget(covariant _DeliveryTracker oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.statusId != widget.statusId) {
      _pollTimer?.cancel();
      _hideTimer?.cancel();
      _data = widget.initialData;
      _hidden = false;
      _pollCount = 0;
      _errorCount = 0;
      _scheduleNextPoll(const Duration(seconds: 3));
    } else if (widget.initialData.queueDone >= _data.queueDone &&
        widget.initialData.queueCount == _data.queueCount) {
      _data = widget.initialData;
    }
  }

  @override
  void dispose() {
    _pollTimer?.cancel();
    _hideTimer?.cancel();
    super.dispose();
  }

  void _scheduleNextPoll(Duration delay) {
    if (_hidden || _data.isComplete || _pollCount >= _maxPolls) return;
    // Do not start background timers when no API client is available (e.g. offline/tests).
    if (ref.read(apiClientProvider) == null) return;
    _pollTimer?.cancel();
    _pollTimer = Timer(delay, _pollOnce);
  }

  Future<void> _pollOnce() async {
    if (!mounted || _hidden || _inFlight || _data.isComplete) return;
    final client = ref.read(apiClientProvider);
    if (client == null) return;
    _inFlight = true;
    _pollCount++;
    try {
      final fresh = await client.getStatus(widget.statusId);
      if (!mounted) return;
      _errorCount = 0;
      final nextData = fresh.friendica?.deliveryData;
      final stillVisible = StatusCard.shouldShowDeliveryTracker(fresh);

      final changed = nextData == null ||
          nextData.queueDone != _data.queueDone ||
          nextData.queueCount != _data.queueCount ||
          nextData.queueFailed != _data.queueFailed;

      if (changed) {
        ref.read(statusSyncProvider.notifier).notifyUpdated(fresh);
      }

      if (nextData == null || !stillVisible || nextData.isComplete) {
        setState(() {
          if (nextData != null) {
            _data = nextData;
          } else {
            _data = FriendicaDeliveryData(
              queueCount: _data.queueCount,
              queueDone: _data.queueCount,
              queueFailed: _data.queueFailed,
            );
          }
        });
        _hideTimer?.cancel();
        _hideTimer = Timer(const Duration(milliseconds: 1400), () {
          if (mounted) setState(() => _hidden = true);
        });
        return;
      }

      if (changed) {
        setState(() => _data = nextData);
      }
      _scheduleNextPoll(const Duration(seconds: 5));
    } catch (_) {
      _errorCount++;
      if (_errorCount < _maxConsecutiveErrors && mounted) {
        _scheduleNextPoll(const Duration(seconds: 8));
      }
    } finally {
      _inFlight = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_hidden) return const SizedBox.shrink();
    final cs = Theme.of(context).colorScheme;
    final complete = _data.isComplete;
    return Padding(
      padding: const EdgeInsets.only(top: 10),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        decoration: BoxDecoration(
          color: cs.surfaceContainerHighest.withValues(alpha: 0.6),
          borderRadius: BorderRadius.circular(8),
        ),
        child: Row(
          children: [
            Icon(
              complete ? Icons.cloud_done_outlined : Icons.cloud_sync_outlined,
              size: 15,
              color: complete ? const Color(0xFF22C55E) : cs.primary,
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    context.tr(
                      'Föderation: ${_data.queueDone}/${_data.queueCount} Server${_data.queueFailed > 0 ? " (${_data.queueFailed} fehlgeschlagen)" : ""}',
                      'Federation: ${_data.queueDone}/${_data.queueCount} servers${_data.queueFailed > 0 ? " (${_data.queueFailed} failed)" : ""}',
                    ),
                    style: Theme.of(context).textTheme.labelSmall,
                  ),
                  const SizedBox(height: 3),
                  LinearProgressIndicator(
                    value: _data.progress,
                    minHeight: 3,
                    color: complete ? const Color(0xFF22C55E) : null,
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}
