// SPDX-License-Identifier: AGPL-3.0-or-later

import 'dart:async';

import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../core/l10n/app_l10n.dart';
import '../core/models/friendica_models.dart';
import '../core/state/app_providers.dart';

/// Represents an active `@`, `!`, or `#` autocomplete trigger at the cursor.
class MentionTrigger {
  const MentionTrigger({
    required this.sigil,
    required this.query,
    required this.start,
    required this.end,
  });

  /// `'@'` (contact/user), `'!'` (Friendica forum/group), or `'#'` (hashtag).
  final String sigil;

  /// Characters typed after [sigil] up to the cursor.
  final String query;

  /// Start index of [sigil] in the text.
  final int start;

  /// End index (cursor offset) in the text.
  final int end;

  /// Detects an active `@`, `!`, or `#` token immediately preceding [cursorOffset].
  /// Returns `null` if the cursor is not inside a mention/tag token.
  static MentionTrigger? detect(String text, int cursorOffset) {
    if (cursorOffset <= 0 || cursorOffset > text.length) return null;
    int i = cursorOffset - 1;
    while (i >= 0) {
      final ch = text[i];
      if (ch == ' ' || ch == '\n' || ch == '\r' || ch == '\t') {
        return null;
      }
      if (ch == '@' || ch == '!' || ch == '#') {
        // Must be at start of text or preceded by whitespace / opening bracket
        if (i > 0) {
          final prev = text[i - 1];
          final validBoundary = prev == ' ' ||
              prev == '\n' ||
              prev == '\r' ||
              prev == '\t' ||
              prev == '(' ||
              prev == '[';
          if (!validBoundary) {
            // e.g. user@domain — keep scanning left to find the leading @ or !
            if (ch == '@') {
              i--;
              continue;
            }
            return null;
          }
        }
        final query = text.substring(i + 1, cursorOffset);
        return MentionTrigger(
          sigil: ch,
          query: query,
          start: i,
          end: cursorOffset,
        );
      }
      i--;
    }
    return null;
  }

  /// Replaces the detected trigger range in [text] with `'$sigil$replacement '`
  /// and returns the new text and cursor offset.
  ({String text, int cursor}) apply(String text, String replacement) {
    final inserted = '$sigil$replacement ';
    final updated = text.replaceRange(start, end, inserted);
    return (text: updated, cursor: start + inserted.length);
  }
}

/// Inline autocomplete suggestion bar for Friendica `@` mentions, `!` forum/group
/// mentions, and `#` hashtags. Works identically on Desktop, Android, and iOS.
class MentionAutocompleteBar extends ConsumerStatefulWidget {
  const MentionAutocompleteBar({
    super.key,
    required this.controller,
    this.focusNode,
    this.enableBangGroups = true,
    this.priorityAccounts = const [],
  });

  final TextEditingController controller;
  final FocusNode? focusNode;
  final bool enableBangGroups;

  /// Optional accounts (e.g. reply target & current thread participants) that
  /// are always prioritized first in `@` autocomplete results.
  final List<FriendicaAccount> priorityAccounts;

  @override
  ConsumerState<MentionAutocompleteBar> createState() => _MentionAutocompleteBarState();
}

class _MentionAutocompleteBarState extends ConsumerState<MentionAutocompleteBar> {
  MentionTrigger? _trigger;
  Timer? _debounce;
  List<FriendicaAccount> _remoteResults = const [];
  String _lastRemoteQuery = '';
  bool _loadingRemote = false;

  final ScrollController _scrollCtrl = ScrollController();
  bool _canScrollLeft = false;
  bool _canScrollRight = false;

  @override
  void initState() {
    super.initState();
    widget.controller.addListener(_onTextChanged);
    _scrollCtrl.addListener(_syncScrollArrows);
  }

  @override
  void didUpdateWidget(covariant MentionAutocompleteBar oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller) {
      oldWidget.controller.removeListener(_onTextChanged);
      widget.controller.addListener(_onTextChanged);
      _onTextChanged();
    }
  }

  @override
  void dispose() {
    _debounce?.cancel();
    widget.controller.removeListener(_onTextChanged);
    _scrollCtrl.removeListener(_syncScrollArrows);
    _scrollCtrl.dispose();
    super.dispose();
  }

  void _syncScrollArrows() {
    if (!mounted || !_scrollCtrl.hasClients) return;
    final pos = _scrollCtrl.position;
    final left = pos.pixels > 2;
    final right = pos.maxScrollExtent - pos.pixels > 2;
    if (left != _canScrollLeft || right != _canScrollRight) {
      setState(() {
        _canScrollLeft = left;
        _canScrollRight = right;
      });
    }
  }

  void _scrollBy(double delta) {
    if (!_scrollCtrl.hasClients) return;
    final pos = _scrollCtrl.position;
    final target = (pos.pixels + delta).clamp(0.0, pos.maxScrollExtent);
    _scrollCtrl.animateTo(
      target,
      duration: const Duration(milliseconds: 180),
      curve: Curves.easeOut,
    );
  }

  void _handleWheelScroll(PointerSignalEvent event) {
    if (event is! PointerScrollEvent || !_scrollCtrl.hasClients) return;
    final delta = event.scrollDelta.dx.abs() > 0.1
        ? event.scrollDelta.dx
        : event.scrollDelta.dy;
    if (delta.abs() < 0.1) return;
    final pos = _scrollCtrl.position;
    if (pos.maxScrollExtent <= 0) return;
    final target = (pos.pixels + delta).clamp(0.0, pos.maxScrollExtent);
    if ((target - pos.pixels).abs() > 0.5) {
      _scrollCtrl.jumpTo(target);
    }
  }

  void _onTextChanged() {
    final sel = widget.controller.selection;
    final offset = sel.isValid ? sel.baseOffset : widget.controller.text.length;
    var next = MentionTrigger.detect(widget.controller.text, offset);
    if (next != null && next.sigil == '!' && !widget.enableBangGroups) {
      next = null;
    }

    final changed = next?.sigil != _trigger?.sigil ||
        next?.query != _trigger?.query ||
        next?.start != _trigger?.start;
    if (!changed) return;

    setState(() {
      _trigger = next;
      if (next == null || next.sigil == '#' || next.query.length < 2) {
        _remoteResults = const [];
        _lastRemoteQuery = '';
        _loadingRemote = false;
      }
    });
    if (_scrollCtrl.hasClients && _scrollCtrl.offset > 0) {
      _scrollCtrl.jumpTo(0);
    }

    _debounce?.cancel();
    if (next != null && (next.sigil == '@' || next.sigil == '!') && next.query.length >= 2) {
      final q = next.query;
      if (q != _lastRemoteQuery) {
        _debounce = Timer(const Duration(milliseconds: 260), () => _fetchRemote(q));
      }
    }
  }

  Future<void> _fetchRemote(String q) async {
    final client = ref.read(apiClientProvider);
    if (client == null || !mounted) return;
    setState(() => _loadingRemote = true);
    try {
      final res = await client.searchAccounts(q, limit: 12);
      if (!mounted || _trigger?.query != q) return;
      setState(() {
        _remoteResults = res;
        _lastRemoteQuery = q;
      });
    } catch (_) {
      // Fall back silently to local contacts
    } finally {
      if (mounted) setState(() => _loadingRemote = false);
    }
  }

  void _insert(String replacement) {
    final trig = _trigger;
    if (trig == null) return;
    final applied = trig.apply(widget.controller.text, replacement);
    widget.controller.value = TextEditingValue(
      text: applied.text,
      selection: TextSelection.collapsed(offset: applied.cursor),
    );
    widget.focusNode?.requestFocus();
  }

  @override
  Widget build(BuildContext context) {
    final trig = _trigger;
    if (trig == null) return const SizedBox.shrink();

    final cs = Theme.of(context).colorScheme;
    final accState = ref.watch(accountsProvider);

    if (trig.sigil == '#') {
      final tags = ref.watch(followedTagsProvider).asData?.value ?? const <String>[];
      final q = trig.query.toLowerCase();
      final matches = tags
          .where((t) => q.isEmpty || t.toLowerCase().contains(q))
          .take(10)
          .toList();
      if (matches.isEmpty) return const SizedBox.shrink();
      return _buildBar(
        cs,
        label: context.tr('Hashtags', 'Hashtags'),
        children: [
          for (final tag in matches)
            Padding(
              padding: const EdgeInsets.only(right: 6),
              child: ActionChip(
                avatar: Icon(Icons.tag_rounded, size: 15, color: cs.primary),
                label: Text('#$tag', style: const TextStyle(fontSize: 12)),
                visualDensity: VisualDensity.compact,
                onPressed: () => _insert(tag),
              ),
            ),
        ],
      );
    }

    // '@' (contacts) or '!' (Friendica forums/groups)
    final contacts = ref.watch(mentionContactsProvider).asData?.value ?? const <FriendicaAccount>[];
    final q = trig.query.toLowerCase();
    final isBang = trig.sigil == '!';

    // Merge priority accounts (reply target & thread participants), local
    // followed contacts, and remote search results (deduplicated by acct).
    final priorityRank = <String, int>{};
    final byAcct = <String, FriendicaAccount>{};
    for (final p in widget.priorityAccounts) {
      final key = p.acct.trim().toLowerCase();
      if (key.isEmpty) continue;
      priorityRank.putIfAbsent(key, () => priorityRank.length);
      byAcct.putIfAbsent(key, () => p);
    }
    for (final c in contacts) {
      final key = c.acct.trim().toLowerCase();
      if (key.isNotEmpty) byAcct.putIfAbsent(key, () => c);
    }
    for (final r in _remoteResults) {
      final key = r.acct.trim().toLowerCase();
      if (key.isNotEmpty) byAcct.putIfAbsent(key, () => r);
    }

    bool matchesQuery(FriendicaAccount a) {
      if (q.isEmpty) return true;
      return a.acct.toLowerCase().contains(q) ||
          a.username.toLowerCase().contains(q) ||
          a.effectiveName.toLowerCase().contains(q);
    }

    final filtered = byAcct.values.where(matchesQuery).toList();
    // Sort: priority thread participants first (for '@'); for '!' prioritize
    // groups/forums; then prefix matches on username/acct.
    filtered.sort((a, b) {
      if (!isBang) {
        final ra = priorityRank[a.acct.trim().toLowerCase()];
        final rb = priorityRank[b.acct.trim().toLowerCase()];
        if (ra != null && rb != null && ra != rb) return ra.compareTo(rb);
        if (ra != null && rb == null) return -1;
        if (ra == null && rb != null) return 1;
      }
      if (isBang && a.group != b.group) {
        return a.group ? -1 : 1;
      }
      if (q.isNotEmpty) {
        final aStarts = a.username.toLowerCase().startsWith(q) ||
            a.acct.toLowerCase().startsWith(q);
        final bStarts = b.username.toLowerCase().startsWith(q) ||
            b.acct.toLowerCase().startsWith(q);
        if (aStarts != bStarts) return aStarts ? -1 : 1;
      }
      return a.effectiveName.toLowerCase().compareTo(b.effectiveName.toLowerCase());
    });

    final shown = filtered.take(12).toList();
    if (shown.isEmpty && !_loadingRemote) return const SizedBox.shrink();

    return _buildBar(
      cs,
      label: isBang
          ? context.tr('Foren & Gruppen (!)', 'Forums & Groups (!)')
          : context.tr('Kontakte (@)', 'Contacts (@)'),
      loading: _loadingRemote,
      children: [
        for (final acc in shown)
          Padding(
            padding: const EdgeInsets.only(right: 6),
            child: ActionChip(
              avatar: acc.avatar.isNotEmpty
                  ? CircleAvatar(
                      radius: 10,
                      backgroundImage: CachedNetworkImageProvider(
                        acc.avatar,
                        headers: accState.activeAccount
                            ?.authHeadersForUrl(acc.avatar, accState.activeAuthHeader),
                      ),
                    )
                  : Icon(
                      acc.group ? Icons.forum_outlined : Icons.person_rounded,
                      size: 15,
                      color: cs.primary,
                    ),
              label: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (acc.group) ...[
                    Icon(Icons.forum_outlined, size: 13, color: cs.primary),
                    const SizedBox(width: 4),
                  ],
                  Text(
                    acc.effectiveName,
                    style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600),
                  ),
                  const SizedBox(width: 5),
                  Text(
                    '${trig.sigil}${acc.acct}',
                    style: TextStyle(fontSize: 11, color: cs.onSurfaceVariant),
                  ),
                ],
              ),
              visualDensity: VisualDensity.compact,
              onPressed: () => _insert(acc.acct),
            ),
          ),
      ],
    );
  }

  Widget _buildBar(
    ColorScheme cs, {
    required String label,
    bool loading = false,
    required List<Widget> children,
  }) {
    final isNarrow = MediaQuery.sizeOf(context).width < 600;
    return Container(
      margin: const EdgeInsets.only(bottom: 6),
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
      decoration: BoxDecoration(
        color: cs.surfaceContainerHigh,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: cs.primary.withValues(alpha: 0.35)),
      ),
      child: Row(
        children: [
          if (!isNarrow)
            Text(
              label,
              style: TextStyle(
                fontSize: 11,
                fontWeight: FontWeight.w700,
                color: cs.primary,
              ),
            )
          else
            Tooltip(
              message: label,
              child: Icon(
                _trigger?.sigil == '!'
                    ? Icons.forum_outlined
                    : _trigger?.sigil == '#'
                        ? Icons.tag_rounded
                        : Icons.alternate_email_rounded,
                size: 16,
                color: cs.primary,
              ),
            ),
          if (loading) ...[
            const SizedBox(width: 6),
            const SizedBox(
              width: 12,
              height: 12,
              child: CircularProgressIndicator(strokeWidth: 1.8),
            ),
          ],
          const SizedBox(width: 8),
          if (_canScrollLeft)
            IconButton(
              tooltip: context.tr('Nach links scrollen', 'Scroll left'),
              visualDensity: VisualDensity.compact,
              padding: EdgeInsets.zero,
              constraints: const BoxConstraints(minWidth: 26, minHeight: 28),
              onPressed: () => _scrollBy(-220),
              icon: const Icon(Icons.chevron_left_rounded, size: 19),
            ),
          Expanded(
            child: Listener(
              onPointerSignal: _handleWheelScroll,
              child: NotificationListener<ScrollMetricsNotification>(
                onNotification: (_) {
                  WidgetsBinding.instance.addPostFrameCallback((_) => _syncScrollArrows());
                  return false;
                },
                child: ScrollConfiguration(
                  behavior: ScrollConfiguration.of(context).copyWith(
                    dragDevices: const {
                      PointerDeviceKind.touch,
                      PointerDeviceKind.mouse,
                      PointerDeviceKind.trackpad,
                      PointerDeviceKind.stylus,
                    },
                  ),
                  child: SingleChildScrollView(
                    controller: _scrollCtrl,
                    scrollDirection: Axis.horizontal,
                    child: Row(children: children),
                  ),
                ),
              ),
            ),
          ),
          if (_canScrollRight)
            IconButton(
              tooltip: context.tr('Nach rechts scrollen', 'Scroll right'),
              visualDensity: VisualDensity.compact,
              padding: EdgeInsets.zero,
              constraints: const BoxConstraints(minWidth: 26, minHeight: 28),
              onPressed: () => _scrollBy(220),
              icon: const Icon(Icons.chevron_right_rounded, size: 19),
            ),
        ],
      ),
    );
  }
}
