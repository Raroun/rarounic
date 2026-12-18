// SPDX-License-Identifier: AGPL-3.0-or-later

import 'dart:async';

import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../core/api/friendica_api_client.dart';
import '../core/l10n/app_l10n.dart';
import '../core/models/friendica_models.dart';
import '../core/state/app_providers.dart';
import 'responsive_dialog.dart';

enum StatusReactionKind { like, dislike, reblog }

class _ReactionCacheEntry {
  const _ReactionCacheEntry(this.accounts, this.fetchedAt);
  final List<FriendicaAccount> accounts;
  final DateTime fetchedAt;
}

/// Lightweight in-memory TTL cache for hover reaction previews so hovering the
/// same post repeatedly is instant and never spams the Friendica server.
class StatusReactionsCache {
  StatusReactionsCache._();

  static const _ttl = Duration(seconds: 90);
  static const _maxEntries = 150;

  static final Map<String, _ReactionCacheEntry> _cache = {};
  static final Map<String, Future<List<FriendicaAccount>>> _inFlight = {};

  static String _key(String statusId, StatusReactionKind kind, int count) =>
      '$statusId:${kind.name}:$count';

  static List<FriendicaAccount>? peek(String statusId, StatusReactionKind kind, int count) {
    final entry = _cache[_key(statusId, kind, count)];
    if (entry == null) return null;
    if (DateTime.now().difference(entry.fetchedAt) > _ttl) {
      _cache.remove(_key(statusId, kind, count));
      return null;
    }
    return entry.accounts;
  }

  static Future<List<FriendicaAccount>> fetch(
    FriendicaApiClient client,
    String statusId,
    StatusReactionKind kind,
    int count,
  ) {
    final k = _key(statusId, kind, count);
    final cached = peek(statusId, kind, count);
    if (cached != null) return Future.value(cached);

    final running = _inFlight[k];
    if (running != null) return running;

    final future = switch (kind) {
      StatusReactionKind.like =>
        client.getFavouritedBy(statusId).catchError((_) => const <FriendicaAccount>[]),
      StatusReactionKind.dislike =>
        client.getDislikedBy(statusId).catchError((_) => const <FriendicaAccount>[]),
      StatusReactionKind.reblog =>
        client.getRebloggedBy(statusId).catchError((_) => const <FriendicaAccount>[]),
    }
        .then((accounts) {
      if (_cache.length >= _maxEntries) {
        _cache.remove(_cache.keys.first);
      }
      _cache[k] = _ReactionCacheEntry(accounts, DateTime.now());
      return accounts;
    }).whenComplete(() {
      _inFlight.remove(k);
    });

    _inFlight[k] = future;
    return future;
  }

  static void invalidate(String statusId) {
    _cache.removeWhere((k, _) => k.startsWith('$statusId:'));
  }
}

/// Opens the full Reactions dialog (Likes, Dislikes on Friendica, Shares)
/// pre-selected to [initialKind]. Works from Timeline, Thread, Profile & Search.
Future<void> showStatusReactionsDialog({
  required BuildContext context,
  required FriendicaApiClient client,
  required FriendicaStatus status,
  required bool showDislikes,
  StatusReactionKind initialKind = StatusReactionKind.like,
  ValueChanged<FriendicaAccount>? onAccountTap,
}) async {
  final target = status.displayStatus;
  final initialIndex = switch (initialKind) {
    StatusReactionKind.like => 0,
    StatusReactionKind.dislike => showDislikes ? 1 : 0,
    StatusReactionKind.reblog => showDislikes ? 2 : 1,
  };

  final future = Future.wait<List<FriendicaAccount>>([
    client.getFavouritedBy(target.id).catchError((_) => const <FriendicaAccount>[]),
    if (showDislikes)
      client.getDislikedBy(target.id).catchError((_) => const <FriendicaAccount>[]),
    client.getRebloggedBy(target.id).catchError((_) => const <FriendicaAccount>[]),
  ]);

  await showDialog<void>(
    context: context,
    builder: (ctx) => FutureBuilder<List<List<FriendicaAccount>>>(
      future: future,
      builder: (ctx, snap) {
        final tabCount = showDislikes ? 3 : 2;
        return AlertDialog(
          insetPadding: responsiveDialogInsetPadding(ctx),
          title: Text(ctx.tr('Reaktionen auf diesen Beitrag', 'Reactions to this post')),
          content: ResponsiveDialogContent(
            size: DialogSize.medium,
            desktopHeight: 440,
            mobileHeight: 340,
            child: !snap.hasData
                ? const Center(child: CircularProgressIndicator())
                : DefaultTabController(
                    length: tabCount,
                    initialIndex: initialIndex.clamp(0, tabCount - 1),
                    child: Column(
                      children: [
                        TabBar(
                          tabs: [
                            Tab(
                              text: showDislikes
                                  ? 'Likes (${snap.data![0].length})'
                                  : ctx.tr(
                                      'Favoriten (${snap.data![0].length})',
                                      'Favourites (${snap.data![0].length})',
                                    ),
                            ),
                            if (showDislikes) Tab(text: 'Dislikes (${snap.data![1].length})'),
                            Tab(
                              text: showDislikes
                                  ? ctx.tr(
                                      'Geteilt (${snap.data![2].length})',
                                      'Shared (${snap.data![2].length})',
                                    )
                                  : 'Boosts (${snap.data![1].length})',
                            ),
                          ],
                        ),
                        Expanded(
                          child: TabBarView(
                            children: [
                              for (final list in snap.data!)
                                list.isEmpty
                                    ? Center(child: Text(ctx.tr('Keine Einträge', 'No entries')))
                                    : ListView.builder(
                                        itemCount: list.length,
                                        itemBuilder: (_, i) {
                                          final a = list[i];
                                          return ListTile(
                                            dense: true,
                                            leading: CircleAvatar(
                                              radius: 16,
                                              backgroundImage: a.avatar.isNotEmpty
                                                  ? CachedNetworkImageProvider(a.avatar)
                                                  : null,
                                              child: a.avatar.isEmpty
                                                  ? Text(
                                                      a.effectiveName.isNotEmpty
                                                          ? a.effectiveName.characters.first
                                                              .toUpperCase()
                                                          : '?',
                                                    )
                                                  : null,
                                            ),
                                            title: Text(
                                              a.effectiveName,
                                              maxLines: 1,
                                              overflow: TextOverflow.ellipsis,
                                            ),
                                            subtitle: Text(
                                              '@${a.acct}',
                                              maxLines: 1,
                                              overflow: TextOverflow.ellipsis,
                                            ),
                                            onTap: onAccountTap == null
                                                ? null
                                                : () {
                                                    Navigator.pop(ctx);
                                                    onAccountTap(a);
                                                  },
                                          );
                                        },
                                      ),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: Text(ctx.tr('Schließen', 'Close')),
            ),
          ],
        );
      },
    ),
  );
}

/// Interactive Like / Dislike / Reshare action button with a Friendica-style
/// hover pop-up listing who reacted (up to 8 accounts + "+X more") and direct
/// click-on-count / long-press access to the full reactions dialog.
class ReactionActionButton extends ConsumerStatefulWidget {
  const ReactionActionButton({
    super.key,
    required this.status,
    required this.kind,
    required this.icon,
    required this.tooltip,
    required this.count,
    required this.showDislikes,
    this.active = false,
    this.activeColor,
    this.onToggle,
    this.onAccountTap,
    this.onOpenFullDialog,
  });

  final FriendicaStatus status;
  final StatusReactionKind kind;
  final IconData icon;
  final String tooltip;
  final int count;
  final bool showDislikes;
  final bool active;
  final Color? activeColor;
  final VoidCallback? onToggle;
  final ValueChanged<FriendicaAccount>? onAccountTap;
  final VoidCallback? onOpenFullDialog;

  @override
  ConsumerState<ReactionActionButton> createState() => _ReactionActionButtonState();
}

class _ReactionActionButtonState extends ConsumerState<ReactionActionButton> {
  static const int _maxPreviewAccounts = 8;

  Timer? _openTimer;
  Timer? _closeTimer;
  OverlayEntry? _overlayEntry;
  ScrollPosition? _scrollPosition;
  bool _pointerOnAnchor = false;
  bool _pointerOnPopup = false;
  bool _loading = false;
  List<FriendicaAccount>? _accounts;

  @override
  void didUpdateWidget(covariant ReactionActionButton oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.status.displayStatus.id != widget.status.displayStatus.id ||
        oldWidget.count != widget.count) {
      if (widget.count <= 0) {
        _removeOverlay();
      } else if (_overlayEntry != null) {
        _loadPreview();
      }
    }
  }

  @override
  void dispose() {
    _openTimer?.cancel();
    _closeTimer?.cancel();
    _removeOverlay();
    super.dispose();
  }

  void _onAnchorEnter() {
    if (widget.count <= 0) return;
    _pointerOnAnchor = true;
    _closeTimer?.cancel();
    if (_overlayEntry != null) return;
    _openTimer?.cancel();
    _openTimer = Timer(const Duration(milliseconds: 240), () {
      if (!mounted || !_pointerOnAnchor || widget.count <= 0) return;
      _showOverlay();
    });
  }

  void _onAnchorExit() {
    _pointerOnAnchor = false;
    _openTimer?.cancel();
    _scheduleClose();
  }

  void _onPopupEnter() {
    _pointerOnPopup = true;
    _closeTimer?.cancel();
  }

  void _onPopupExit() {
    _pointerOnPopup = false;
    _scheduleClose();
  }

  void _scheduleClose() {
    _closeTimer?.cancel();
    _closeTimer = Timer(const Duration(milliseconds: 170), () {
      if (!_pointerOnAnchor && !_pointerOnPopup) {
        _removeOverlay();
      }
    });
  }

  void _onParentScroll() {
    _openTimer?.cancel();
    _removeOverlay();
  }

  void _removeOverlay() {
    _scrollPosition?.removeListener(_onParentScroll);
    _scrollPosition = null;
    _overlayEntry?.remove();
    _overlayEntry = null;
  }

  Future<void> _loadPreview() async {
    final client = ref.read(apiClientProvider);
    if (client == null) return;
    final statusId = widget.status.displayStatus.id;
    final cached = StatusReactionsCache.peek(statusId, widget.kind, widget.count);
    if (cached != null) {
      _accounts = cached;
      _loading = false;
      _overlayEntry?.markNeedsBuild();
      return;
    }

    _loading = true;
    _accounts = null;
    _overlayEntry?.markNeedsBuild();

    final fetched = await StatusReactionsCache.fetch(
      client,
      statusId,
      widget.kind,
      widget.count,
    );
    if (!mounted) return;
    _accounts = fetched;
    _loading = false;
    _overlayEntry?.markNeedsBuild();
  }

  void _showOverlay() {
    if (_overlayEntry != null) return;
    final overlay = Overlay.maybeOf(context);
    final renderBox = context.findRenderObject() as RenderBox?;
    if (overlay == null || renderBox == null || !renderBox.hasSize) return;

    final anchorPos = renderBox.localToGlobal(Offset.zero);
    final anchorSize = renderBox.size;
    final screen = MediaQuery.sizeOf(context);

    const popupWidth = 236.0;
    final estimatedHeight = (widget.count.clamp(1, _maxPreviewAccounts) * 28.0 + 72.0)
        .clamp(84.0, 320.0);

    var left = anchorPos.dx + (anchorSize.width / 2) - (popupWidth / 2);
    left = left.clamp(10.0, (screen.width - popupWidth - 10.0).clamp(10.0, double.infinity));

    final showAbove = anchorPos.dy > estimatedHeight + 16 ||
        (screen.height - (anchorPos.dy + anchorSize.height)) < estimatedHeight + 16;

    final top = showAbove ? null : (anchorPos.dy + anchorSize.height + 6);
    final bottom = showAbove ? (screen.height - anchorPos.dy + 6) : null;

    _overlayEntry = OverlayEntry(
      builder: (ctx) => Positioned(
        left: left,
        top: top,
        bottom: bottom,
        width: popupWidth,
        child: MouseRegion(
          onEnter: (_) => _onPopupEnter(),
          onExit: (_) => _onPopupExit(),
          child: Material(
            elevation: 8,
            shadowColor: Colors.black.withValues(alpha: 0.35),
            borderRadius: BorderRadius.circular(12),
            color: Theme.of(ctx).colorScheme.surfaceContainerHigh,
            surfaceTintColor: Colors.transparent,
            child: Container(
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(12),
                border: Border.all(
                  color: Theme.of(ctx).colorScheme.outlineVariant.withValues(alpha: 0.7),
                ),
              ),
              padding: const EdgeInsets.fromLTRB(10, 8, 10, 8),
              child: _buildPopupContent(ctx),
            ),
          ),
        ),
      ),
    );

    overlay.insert(_overlayEntry!);
    _scrollPosition = Scrollable.maybeOf(context)?.position;
    _scrollPosition?.addListener(_onParentScroll);
    _loadPreview();
  }

  void _openFullDialog() {
    _removeOverlay();
    if (widget.onOpenFullDialog != null) {
      widget.onOpenFullDialog!.call();
      return;
    }
    final client = ref.read(apiClientProvider);
    if (client == null) return;
    showStatusReactionsDialog(
      context: context,
      client: client,
      status: widget.status,
      showDislikes: widget.showDislikes,
      initialKind: widget.kind,
      onAccountTap: widget.onAccountTap,
    );
  }

  Widget _buildPopupContent(BuildContext ctx) {
    final cs = Theme.of(ctx).colorScheme;
    final isMastodon = !widget.showDislikes;
    final headerLabel = switch (widget.kind) {
      StatusReactionKind.like => isMastodon
          ? ctx.tr('Favorisiert von', 'Favourited by')
          : ctx.tr('Gefällt mir', 'Liked by'),
      StatusReactionKind.dislike => ctx.tr('Gefällt mir nicht', 'Disliked by'),
      StatusReactionKind.reblog => isMastodon
          ? ctx.tr('Geboostet von', 'Boosted by')
          : ctx.tr('Geteilt von', 'Shared by'),
    };
    final headerIconColor = switch (widget.kind) {
      StatusReactionKind.like => isMastodon ? const Color(0xFFF59E0B) : cs.primary,
      StatusReactionKind.dislike => cs.error,
      StatusReactionKind.reblog => Colors.green,
    };

    final list = _accounts ?? const <FriendicaAccount>[];
    final shown = list.take(_maxPreviewAccounts).toList();
    final total = widget.count > list.length ? widget.count : list.length;
    final remaining = total - shown.length;

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Icon(widget.icon, size: 14, color: headerIconColor),
            const SizedBox(width: 6),
            Expanded(
              child: Text(
                '$headerLabel ($total)',
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w700,
                  color: cs.onSurface,
                ),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ),
          ],
        ),
        const SizedBox(height: 6),
        if (_loading)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 6),
            child: Row(
              children: [
                const SizedBox(
                  width: 13,
                  height: 13,
                  child: CircularProgressIndicator(strokeWidth: 2),
                ),
                const SizedBox(width: 8),
                Text(
                  ctx.tr('Lade…', 'Loading…'),
                  style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
                ),
              ],
            ),
          )
        else if (shown.isEmpty)
          Text(
            ctx.tr('Keine Details verfügbar', 'No details available'),
            style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
          )
        else ...[
          for (final a in shown)
            InkWell(
              borderRadius: BorderRadius.circular(6),
              onTap: widget.onAccountTap == null
                  ? null
                  : () {
                      _removeOverlay();
                      widget.onAccountTap!(a);
                    },
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 3, horizontal: 2),
                child: Row(
                  children: [
                    CircleAvatar(
                      radius: 10,
                      backgroundColor: cs.surfaceContainerHighest,
                      backgroundImage:
                          a.avatar.isNotEmpty ? CachedNetworkImageProvider(a.avatar) : null,
                      child: a.avatar.isEmpty
                          ? Text(
                              a.effectiveName.isNotEmpty
                                  ? a.effectiveName.characters.first.toUpperCase()
                                  : '?',
                              style: const TextStyle(fontSize: 9, fontWeight: FontWeight.w700),
                            )
                          : null,
                    ),
                    const SizedBox(width: 7),
                    Expanded(
                      child: Text(
                        a.effectiveName,
                        style: TextStyle(
                          fontSize: 12.5,
                          color: cs.onSurface,
                          fontWeight: FontWeight.w500,
                        ),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          if (remaining > 0) ...[
            const SizedBox(height: 4),
            InkWell(
              borderRadius: BorderRadius.circular(6),
              onTap: _openFullDialog,
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 3, horizontal: 2),
                child: Row(
                  children: [
                    Expanded(
                      child: Text(
                        ctx.tr(
                          'und $remaining weitere anzeigen…',
                          'and $remaining more…',
                        ),
                        style: TextStyle(
                          fontSize: 11.5,
                          color: cs.primary,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                    Icon(Icons.chevron_right_rounded, size: 14, color: cs.primary),
                  ],
                ),
              ),
            ),
          ],
        ],
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final color = widget.active ? (widget.activeColor ?? cs.primary) : cs.onSurfaceVariant;

    final iconButton = InkWell(
      borderRadius: BorderRadius.circular(20),
      onTap: () {
        _removeOverlay();
        StatusReactionsCache.invalidate(widget.status.displayStatus.id);
        widget.onToggle?.call();
      },
      onLongPress: widget.count > 0 ? _openFullDialog : null,
      child: Padding(
        padding: EdgeInsets.fromLTRB(8, 5, widget.count > 0 ? 3 : 8, 5),
        child: Icon(widget.icon, size: 18, color: color),
      ),
    );

    if (widget.count <= 0) {
      return Tooltip(
        message: widget.tooltip,
        child: iconButton,
      );
    }

    return MouseRegion(
      onEnter: (_) => _onAnchorEnter(),
      onExit: (_) => _onAnchorExit(),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          iconButton,
          InkWell(
            borderRadius: BorderRadius.circular(14),
            onTap: _openFullDialog,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(2, 5, 8, 5),
              child: Text(
                '${widget.count}',
                style: TextStyle(
                  fontSize: 12.5,
                  color: color,
                  fontWeight: widget.active ? FontWeight.bold : FontWeight.normal,
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}
