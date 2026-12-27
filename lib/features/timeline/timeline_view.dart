// SPDX-License-Identifier: AGPL-3.0-or-later

import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../app/theme.dart';
import '../../core/api/friendica_api_client.dart';
import '../../core/l10n/app_l10n.dart';
import '../../core/models/friendica_models.dart';
import '../../core/state/app_providers.dart';
import '../../shared/responsive_dialog.dart';
import '../../shared/status_reactions_popup.dart';
import '../composer/composer_dialog.dart';
import '../profile/account_profile_dialog.dart';
import 'widgets/status_card.dart';

/// Result of merging freshly fetched timeline items while optionally keeping
/// the user's current scroll position completely stable (zero pixel shift).
class TimelineRefreshMergeResult {
  const TimelineRefreshMergeResult({
    required this.visibleStatuses,
    required this.pendingNewStatuses,
  });

  final List<FriendicaStatus> visibleStatuses;
  final List<FriendicaStatus> pendingNewStatuses;
}

class TimelineView extends ConsumerStatefulWidget {
  const TimelineView({
    super.key,
    required this.spec,
    required this.onSelectStatus,
    this.selectedStatusId,
    this.onOpenHashtag,
    this.onOpenAccount,
    this.onSwitchStream,
    this.isDeckColumn = false,
    this.deckColumnIndex,
    this.deckColumnCount = 1,
    this.onRemoveDeckColumn,
    this.onAddToDeck,
  });

  /// Merges freshly fetched top-of-stream [incoming] statuses into [current].
  ///
  /// When [preservePosition] is `true` and [current] is non-empty, existing
  /// statuses are updated in-place (preserving exact list indices and 0 px
  /// scroll shift) while truly new posts are buffered into [pendingNewStatuses]
  /// so the user can reveal them on demand via the floating "neue Beiträge" pill.
  static TimelineRefreshMergeResult mergeRefreshedStatuses({
    required List<FriendicaStatus> current,
    required List<FriendicaStatus> existingPending,
    required List<FriendicaStatus> incoming,
    required bool preservePosition,
    bool hardReset = false,
  }) {
    if (hardReset || current.isEmpty) {
      return TimelineRefreshMergeResult(
        visibleStatuses: List<FriendicaStatus>.from(incoming),
        pendingNewStatuses: const [],
      );
    }

    final incomingById = <String, FriendicaStatus>{
      for (final s in incoming) s.id: s,
    };
    final currentIds = <String>{for (final s in current) s.id};
    final updatedCurrent = current.map((s) => incomingById[s.id] ?? s).toList();
    final incomingNew = incoming.where((s) => !currentIds.contains(s.id)).toList();

    if (preservePosition) {
      final pendingById = <String, FriendicaStatus>{};
      for (final s in incomingNew) {
        pendingById[s.id] = s;
      }
      for (final s in existingPending) {
        if (!currentIds.contains(s.id)) {
          pendingById.putIfAbsent(s.id, () => s);
        }
      }
      return TimelineRefreshMergeResult(
        visibleStatuses: updatedCurrent,
        pendingNewStatuses: pendingById.values.toList(),
      );
    }

    // At top + manual refresh: prepend any new/pending items and keep already loaded older pages
    final topById = <String, FriendicaStatus>{};
    for (final s in incomingNew) {
      topById[s.id] = s;
    }
    for (final s in existingPending) {
      if (!currentIds.contains(s.id)) {
        topById.putIfAbsent(s.id, () => s);
      }
    }
    return TimelineRefreshMergeResult(
      visibleStatuses: [...topById.values, ...updatedCurrent],
      pendingNewStatuses: const [],
    );
  }

  final TimelineSpec spec;
  final ValueChanged<FriendicaStatus> onSelectStatus;
  final String? selectedStatusId;
  final ValueChanged<String>? onOpenHashtag;
  final ValueChanged<FriendicaAccount>? onOpenAccount;
  final ValueChanged<TimelineSpec>? onSwitchStream;
  final bool isDeckColumn;
  final int? deckColumnIndex;
  final int deckColumnCount;
  final VoidCallback? onRemoveDeckColumn;
  final VoidCallback? onAddToDeck;

  @override
  ConsumerState<TimelineView> createState() => _TimelineViewState();
}

class _TimelineViewState extends ConsumerState<TimelineView> {
  final _scrollController = ScrollController();
  final _centerKey = GlobalKey();
  final _viewportKey = GlobalKey();
  Timer? _autoRefreshTimer;

  List<FriendicaStatus> _statuses = [];
  List<FriendicaStatus> _pendingNewStatuses = [];
  final Set<String> _unseenNewIds = {};
  final Map<String, GlobalKey> _unseenItemKeys = {};
  bool _seenCheckScheduled = false;
  String? _nextCursor;
  bool _loading = false;
  bool _loadingMore = false;
  bool _showingCacheOnly = false;
  bool _timelineDisabledOnServer = false;
  String? _error;
  int _loadGeneration = 0;

  bool _onlyMedia = false;
  bool _excludeReplies = true;

  // Per-stream inline search
  bool _searchOpen = false;
  final _streamSearchCtrl = TextEditingController();
  final _streamSearchFocus = FocusNode();
  String _streamSearchQuery = '';
  bool _searchingServer = false;
  List<FriendicaStatus> _serverSearchResults = const [];
  List<FriendicaAccount> _serverSearchAccounts = const [];
  List<String> _serverSearchHashtags = const [];
  String _serverSearchedFor = '';

  // Remembered reading position & Desktop J/K keyboard focus
  String? _savedReadMarkerId;
  bool _readMarkerDismissed = false;
  Timer? _readPosSaveTimer;
  String? _focusedStatusId;

  // Auto-hide stream sub-bar while scrolling down on mobile / compact layouts
  bool _subBarHiddenByScroll = false;
  double _lastScrollPixels = 0.0;
  double _scrollDirAccum = 0.0;
  DateTime _subBarScrollCooldownUntil = DateTime.fromMillisecondsSinceEpoch(0);
  final Map<String, GlobalKey> _statusCardKeys = {};
  List<FriendicaStatus> _lastRenderedAll = const [];

  bool get _isScrolledDown =>
      _scrollController.hasClients &&
      _scrollController.position.pixels > _scrollController.position.minScrollExtent + 24;

  @override
  void initState() {
    super.initState();
    _scrollController.addListener(_onScroll);
    if (!widget.isDeckColumn && !isMobilePlatform) {
      HardwareKeyboard.instance.addHandler(_handleHardwareKey);
    }
    _loadInitial();
    _startAutoRefreshTimer();
  }

  void _startAutoRefreshTimer() {
    _autoRefreshTimer?.cancel();
    _autoRefreshTimer = Timer.periodic(const Duration(seconds: 60), (_) {
      if (!mounted || _loading || _loadingMore) return;
      _refreshFromServer(backgroundPoll: true);
    });
  }

  @override
  void didUpdateWidget(covariant TimelineView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.spec != widget.spec) {
      _loadGeneration++;
      _statuses = [];
      _pendingNewStatuses = [];
      _unseenNewIds.clear();
      _unseenItemKeys.clear();
      _nextCursor = null;
      _loading = false;
      _loadingMore = false;
      _showingCacheOnly = false;
      _timelineDisabledOnServer = false;
      _error = null;
      _searchOpen = false;
      _streamSearchCtrl.clear();
      _streamSearchQuery = '';
      _searchingServer = false;
      _serverSearchResults = const [];
      _serverSearchAccounts = const [];
      _serverSearchHashtags = const [];
      _serverSearchedFor = '';
      _savedReadMarkerId = null;
      _readMarkerDismissed = false;
      _focusedStatusId = null;
      _statusCardKeys.clear();
      _subBarHiddenByScroll = false;
      _lastScrollPixels = 0.0;
      _scrollDirAccum = 0.0;
      if (_scrollController.hasClients) {
        _scrollController.jumpTo(0);
      }
      _loadInitial();
    }
  }

  @override
  void dispose() {
    if (!widget.isDeckColumn && !isMobilePlatform) {
      HardwareKeyboard.instance.removeHandler(_handleHardwareKey);
    }
    _readPosSaveTimer?.cancel();
    _autoRefreshTimer?.cancel();
    _scrollController.dispose();
    _streamSearchCtrl.dispose();
    _streamSearchFocus.dispose();
    super.dispose();
  }

  String _readPosPrefKey(String accountId, String streamKey) =>
      'last_read_pos_v1_${accountId}_$streamKey';

  void _scheduleSaveReadingPosition(String statusId) {
    if (statusId.isEmpty) return;
    final acc = ref.read(accountsProvider).activeAccount;
    if (acc == null) return;
    final key = _readPosPrefKey(acc.id, widget.spec.cacheKey);
    _readPosSaveTimer?.cancel();
    _readPosSaveTimer = Timer(const Duration(milliseconds: 1200), () {
      if (!mounted) return;
      ref.read(localDatabaseProvider).setPref(key, statusId);
    });
  }

  void _captureTopVisibleReadingPosition() {
    if (!mounted || _lastRenderedAll.isEmpty) return;
    final viewportObj = _viewportKey.currentContext?.findRenderObject();
    if (viewportObj is! RenderBox || !viewportObj.hasSize) {
      _scheduleSaveReadingPosition(_lastRenderedAll.first.id);
      return;
    }
    final viewportTop = viewportObj.localToGlobal(Offset.zero).dy;
    for (final s in _lastRenderedAll) {
      final box = _statusCardKeys[s.id]?.currentContext?.findRenderObject();
      if (box is RenderBox && box.hasSize) {
        final bottom = box.localToGlobal(Offset.zero).dy + box.size.height;
        if (bottom >= viewportTop + 40) {
          _scheduleSaveReadingPosition(s.id);
          return;
        }
      }
    }
    _scheduleSaveReadingPosition(_lastRenderedAll.first.id);
  }

  Future<void> _jumpToSavedReadMarker(List<FriendicaStatus> visibleStatuses) async {
    final targetId = _savedReadMarkerId;
    if (targetId == null) return;
    final idx = visibleStatuses.indexWhere((s) => s.id == targetId);
    if (idx < 0) return;

    setState(() {
      _focusedStatusId = targetId;
      _readMarkerDismissed = true;
    });

    final ctx = _statusCardKeys[targetId]?.currentContext;
    if (ctx != null) {
      await Scrollable.ensureVisible(
        ctx,
        alignment: 0.12,
        duration: const Duration(milliseconds: 320),
        curve: Curves.easeOutCubic,
      );
      return;
    }
    if (_scrollController.hasClients) {
      final estOffset = (idx * 240.0).clamp(
        0.0,
        _scrollController.position.maxScrollExtent,
      );
      await _scrollController.animateTo(
        estOffset,
        duration: const Duration(milliseconds: 340),
        curve: Curves.easeOutCubic,
      );
      WidgetsBinding.instance.addPostFrameCallback((_) {
        final afterCtx = _statusCardKeys[targetId]?.currentContext;
        if (afterCtx != null && mounted) {
          Scrollable.ensureVisible(
            afterCtx,
            alignment: 0.12,
            duration: const Duration(milliseconds: 220),
            curve: Curves.easeOutCubic,
          );
        }
      });
    }
  }

  bool _isTextInputFocused() {
    final focus = FocusManager.instance.primaryFocus;
    final ctx = focus?.context;
    if (ctx == null) return false;
    if (ctx.widget is EditableText) return true;
    return ctx.findAncestorWidgetOfExactType<EditableText>() != null;
  }

  bool _handleHardwareKey(KeyEvent event) {
    if (event is! KeyDownEvent || !mounted) return false;
    if (_isTextInputFocused()) return false;
    final route = ModalRoute.of(context);
    if (route != null && !route.isCurrent) return false;
    if (HardwareKeyboard.instance.isControlPressed ||
        HardwareKeyboard.instance.isMetaPressed ||
        HardwareKeyboard.instance.isAltPressed) {
      return false;
    }
    if (_lastRenderedAll.isEmpty) return false;

    final key = event.logicalKey;
    if (key == LogicalKeyboardKey.keyJ || key == LogicalKeyboardKey.keyK) {
      final curIdx = _focusedStatusId == null
          ? -1
          : _lastRenderedAll.indexWhere((s) => s.id == _focusedStatusId);
      final nextIdx = key == LogicalKeyboardKey.keyJ
          ? (curIdx < 0 ? 0 : (curIdx + 1).clamp(0, _lastRenderedAll.length - 1))
          : (curIdx <= 0 ? 0 : curIdx - 1);
      final target = _lastRenderedAll[nextIdx];
      setState(() => _focusedStatusId = target.id);
      _scheduleSaveReadingPosition(target.id);
      WidgetsBinding.instance.addPostFrameCallback((_) {
        final ctx = _statusCardKeys[target.id]?.currentContext;
        if (ctx != null && mounted) {
          Scrollable.ensureVisible(
            ctx,
            alignment: 0.15,
            duration: const Duration(milliseconds: 180),
            curve: Curves.easeOutCubic,
          );
        }
      });
      return true;
    }

    if (_focusedStatusId == null) return false;
    final focused = _lastRenderedAll.where((s) => s.id == _focusedStatusId).firstOrNull;
    if (focused == null) return false;
    final display = focused.displayStatus;

    if (key == LogicalKeyboardKey.enter || key == LogicalKeyboardKey.keyO) {
      widget.onSelectStatus(display);
      return true;
    }
    if (key == LogicalKeyboardKey.keyL) {
      _toggleFavourite(focused);
      return true;
    }
    if (key == LogicalKeyboardKey.keyB) {
      _toggleBookmark(focused);
      return true;
    }
    if (key == LogicalKeyboardKey.keyR) {
      showComposerDialog(context, replyTo: display).then((posted) {
        if (posted != null && mounted) _refreshFromServer();
      });
      return true;
    }
    return false;
  }

  void _toggleStreamSearch() {
    setState(() {
      _searchOpen = !_searchOpen;
      if (_searchOpen) {
        _subBarHiddenByScroll = false;
        _scrollDirAccum = 0.0;
      } else {
        _streamSearchCtrl.clear();
        _streamSearchQuery = '';
        _serverSearchResults = const [];
        _serverSearchAccounts = const [];
        _serverSearchHashtags = const [];
        _serverSearchedFor = '';
      }
    });
    if (_searchOpen) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _streamSearchFocus.requestFocus();
      });
    }
  }

  void _clearStreamSearch({bool close = false}) {
    setState(() {
      _streamSearchCtrl.clear();
      _streamSearchQuery = '';
      _serverSearchResults = const [];
      _serverSearchAccounts = const [];
      _serverSearchHashtags = const [];
      _serverSearchedFor = '';
      if (close) _searchOpen = false;
    });
  }

  Future<void> _runServerSearch() async {
    final q = _streamSearchQuery.trim();
    if (q.isEmpty || _searchingServer) return;
    final client = ref.read(apiClientProvider);
    if (client == null) return;
    setState(() => _searchingServer = true);
    try {
      final res = await client.searchV2(q, limit: 30);
      if (!mounted || _streamSearchQuery.trim() != q) return;
      setState(() {
        _serverSearchResults = res.statuses;
        _serverSearchAccounts = res.accounts;
        _serverSearchHashtags = res.hashtags;
        _serverSearchedFor = q;
      });
    } catch (_) {
      // Keep local stream matches if server search fails
    } finally {
      if (mounted) setState(() => _searchingServer = false);
    }
  }

  bool _matchesStreamSearch(FriendicaStatus s, String rawQuery) {
    final q = rawQuery.trim().toLowerCase();
    if (q.isEmpty) return true;
    final d = s.displayStatus;
    final tagsLower = d.tags.map((t) => t.toLowerCase()).toList();
    final authorHaystack =
        '${d.account.effectiveName} ${d.account.username} ${d.account.acct} @${d.account.acct}'
            .toLowerCase();
    final fullHaystack = [
      d.plainText,
      d.effectiveTitle,
      d.spoilerText,
      authorHaystack,
      tagsLower.map((t) => '#$t $t').join(' '),
    ].join(' ').toLowerCase();

    for (final rawToken in q.split(RegExp(r'\s+'))) {
      if (rawToken.isEmpty) continue;
      final isNegated = rawToken.startsWith('-') && rawToken.length > 1;
      final token = isNegated ? rawToken.substring(1) : rawToken;

      bool matched;
      if (token.startsWith('#') && token.length > 1) {
        final needle = token.substring(1);
        matched = tagsLower.any((t) => t.contains(needle)) ||
            d.plainText.toLowerCase().contains('#$needle');
      } else if ((token.startsWith('@') || token.startsWith('!')) && token.length > 1) {
        final needle = token.substring(1);
        matched = authorHaystack.contains(needle) ||
            d.plainText.toLowerCase().contains(token) ||
            d.plainText.toLowerCase().contains('@$needle');
      } else {
        matched = fullHaystack.contains(token);
      }

      if (isNegated ? matched : !matched) return false;
    }
    return true;
  }

  void _clearAllUnseenAndSaveMarker() {
    if (_unseenNewIds.isEmpty) return;
    setState(() {
      _unseenNewIds.clear();
      _unseenItemKeys.clear();
    });
    final client = ref.read(apiClientProvider);
    final newest = _pendingNewStatuses.isNotEmpty
        ? _pendingNewStatuses.first
        : (_statuses.isNotEmpty ? _statuses.first : null);
    if (widget.spec.kind == 'home' && client != null && newest != null) {
      client.saveMarker(timeline: 'home', lastReadId: newest.id);
    }
  }

  void _updateSeenPrependedOnScroll() {
    if (!mounted || _unseenNewIds.isEmpty) return;
    final viewportObj = _viewportKey.currentContext?.findRenderObject();
    if (viewportObj is! RenderBox || !viewportObj.hasSize) return;
    final viewportTop = viewportObj.localToGlobal(Offset.zero).dy;

    // `_pendingNewStatuses` is ordered newest (index 0, very top) -> oldest (index length-1,
    // right above `_centerKey`). Find the topmost (smallest index) unseen item that has
    // entered the visible viewport — every older prepended item below it is also seen!
    int? topmostSeenIdx;
    for (int i = 0; i < _pendingNewStatuses.length; i++) {
      final id = _pendingNewStatuses[i].id;
      if (!_unseenNewIds.contains(id)) continue;
      final itemObj = _unseenItemKeys[id]?.currentContext?.findRenderObject();
      if (itemObj is RenderBox && itemObj.hasSize) {
        final itemTop = itemObj.localToGlobal(Offset.zero).dy;
        final itemBottom = itemTop + itemObj.size.height;
        // Consider the post seen once at least ~24 px of its bottom edge enters the viewport
        if (itemBottom >= viewportTop + 24) {
          topmostSeenIdx = i;
          break;
        }
      }
    }

    if (topmostSeenIdx != null) {
      final toRemove = <String>[];
      for (int i = topmostSeenIdx; i < _pendingNewStatuses.length; i++) {
        final id = _pendingNewStatuses[i].id;
        if (_unseenNewIds.contains(id)) toRemove.add(id);
      }
      if (toRemove.isNotEmpty) {
        setState(() {
          for (final id in toRemove) {
            _unseenNewIds.remove(id);
            _unseenItemKeys.remove(id);
          }
        });
        if (_unseenNewIds.isEmpty) {
          final client = ref.read(apiClientProvider);
          final newest = _pendingNewStatuses.isNotEmpty
              ? _pendingNewStatuses.first
              : (_statuses.isNotEmpty ? _statuses.first : null);
          if (widget.spec.kind == 'home' && client != null && newest != null) {
            client.saveMarker(timeline: 'home', lastReadId: newest.id);
          }
        }
      }
    }
  }

  void _onScroll() {
    if (!_scrollController.hasClients) return;
    final pos = _scrollController.position;
    _updateSubBarScrollVisibility(pos);
    if (_unseenNewIds.isNotEmpty) {
      if (pos.pixels <= pos.minScrollExtent + 24) {
        _clearAllUnseenAndSaveMarker();
      } else if (!_seenCheckScheduled) {
        _seenCheckScheduled = true;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          _seenCheckScheduled = false;
          _updateSeenPrependedOnScroll();
        });
      }
    }
    if (pos.pixels >= pos.maxScrollExtent - 400 &&
        !_loadingMore &&
        !_loading &&
        _nextCursor != null) {
      _loadMore();
    }
    _captureTopVisibleReadingPosition();
  }

  void _updateSubBarScrollVisibility(ScrollPosition pos) {
    if (widget.isDeckColumn) return;
    if (!isMobilePlatform && (!mounted || MediaQuery.sizeOf(context).width >= 960)) {
      return;
    }

    final pixels = pos.pixels;
    final delta = pixels - _lastScrollPixels;
    _lastScrollPixels = pixels;

    if (_searchOpen) {
      _scrollDirAccum = 0.0;
      if (_subBarHiddenByScroll) {
        setState(() => _subBarHiddenByScroll = false);
      }
      return;
    }

    // Always reveal near the very top (e.g. pull-to-refresh or jump-to-top)
    if (pixels <= pos.minScrollExtent + 16) {
      _scrollDirAccum = 0.0;
      if (_subBarHiddenByScroll) {
        _subBarScrollCooldownUntil =
            DateTime.now().add(const Duration(milliseconds: 220));
        setState(() => _subBarHiddenByScroll = false);
      }
      return;
    }

    // Avoid collapsing on very short lists where hiding the bar could oscillate
    if (pos.maxScrollExtent - pos.minScrollExtent < 180) {
      if (_subBarHiddenByScroll) {
        setState(() => _subBarHiddenByScroll = false);
      }
      return;
    }

    // Ignore overscroll bounce at the bottom
    if (pixels >= pos.maxScrollExtent - 16) return;

    // Ignore viewport-height adjustment right after a hide/show transition
    if (DateTime.now().isBefore(_subBarScrollCooldownUntil)) return;

    if (delta == 0) return;
    if ((delta > 0 && _scrollDirAccum < 0) ||
        (delta < 0 && _scrollDirAccum > 0)) {
      _scrollDirAccum = delta;
    } else {
      _scrollDirAccum += delta;
    }

    if (!_subBarHiddenByScroll &&
        _scrollDirAccum > 28 &&
        pixels > pos.minScrollExtent + 48) {
      _scrollDirAccum = 0.0;
      _subBarScrollCooldownUntil =
          DateTime.now().add(const Duration(milliseconds: 240));
      setState(() => _subBarHiddenByScroll = true);
    } else if (_subBarHiddenByScroll && _scrollDirAccum < -18) {
      _scrollDirAccum = 0.0;
      _subBarScrollCooldownUntil =
          DateTime.now().add(const Duration(milliseconds: 240));
      setState(() => _subBarHiddenByScroll = false);
    }
  }

  Future<void> _loadInitial() async {
    final gen = ++_loadGeneration;
    final requestedSpec = widget.spec;
    final account = ref.read(accountsProvider).activeAccount;
    final db = ref.read(localDatabaseProvider);
    if (account != null) {
      final savedPos = await db.getPref(_readPosPrefKey(account.id, requestedSpec.cacheKey));
      final cached = await db.loadCachedStatuses(
        accountId: account.id,
        streamKey: requestedSpec.cacheKey,
      );
      if (!mounted || gen != _loadGeneration || widget.spec != requestedSpec) return;
      if (savedPos != null && savedPos.isNotEmpty) {
        _savedReadMarkerId = savedPos;
      }
      if (cached.isNotEmpty) {
        setState(() {
          _statuses = cached;
          _showingCacheOnly = true;
        });
      }
    }
    await _refreshFromServer(expectedGeneration: gen);
    if (mounted && gen == _loadGeneration && _statuses.isNotEmpty && _savedReadMarkerId == null) {
      _scheduleSaveReadingPosition(_statuses.first.id);
    }
  }

  Future<void> _refreshFromServer({
    bool hardReset = false,
    bool backgroundPoll = false,
    int? expectedGeneration,
  }) async {
    final client = ref.read(apiClientProvider);
    final account = ref.read(accountsProvider).activeAccount;
    if (client == null || account == null) return;

    final gen = hardReset ? ++_loadGeneration : (expectedGeneration ?? _loadGeneration);
    final requestedSpec = widget.spec;
    final order = ref.read(timelineOrderProvider);
    if (!backgroundPoll) {
      setState(() {
        _loading = true;
        _timelineDisabledOnServer = false;
        _error = null;
      });
    }

    try {
      final page = await _fetchPage(client, spec: requestedSpec, order: order);
      if (!mounted || gen != _loadGeneration || widget.spec != requestedSpec) return;

      // Keep the reading position completely stable whenever:
      // 1) this is an automatic background poll, OR
      // 2) the user has scrolled down into the timeline, OR
      // 3) there are already buffered new posts waiting at the top.
      final preservePosition = !hardReset &&
          _statuses.isNotEmpty &&
          (backgroundPoll || _isScrolledDown || _pendingNewStatuses.isNotEmpty);

      final prevPendingIds = _pendingNewStatuses.map((s) => s.id).toSet();
      final merged = TimelineView.mergeRefreshedStatuses(
        current: _statuses,
        existingPending: _pendingNewStatuses,
        incoming: page.items,
        preservePosition: preservePosition,
        hardReset: hardReset || _showingCacheOnly && !_isScrolledDown,
      );

      final newlyAddedIds = merged.pendingNewStatuses
          .where((s) => !prevPendingIds.contains(s.id))
          .map((s) => s.id)
          .toList();

      final hadStatusesBefore = _statuses.isNotEmpty;
      setState(() {
        _statuses = merged.visibleStatuses;
        _pendingNewStatuses = merged.pendingNewStatuses;
        if (!preservePosition || hardReset) {
          _unseenNewIds.clear();
          _unseenItemKeys.clear();
        } else if (newlyAddedIds.isNotEmpty) {
          for (final id in newlyAddedIds) {
            _unseenNewIds.add(id);
            _unseenItemKeys.putIfAbsent(id, GlobalKey.new);
          }
        }
        if (hardReset || !hadStatusesBefore || _showingCacheOnly || _nextCursor == null) {
          _nextCursor = page.nextCursor;
        }
        _showingCacheOnly = false;
      });

      if (hardReset && _scrollController.hasClients) {
        _scrollController.jumpTo(0);
      }

      await ref.read(localDatabaseProvider).cacheStatuses(
            accountId: account.id,
            streamKey: requestedSpec.cacheKey,
            statuses: page.items,
            replaceStream: true,
          );
      if (requestedSpec.kind == 'home' && !preservePosition && page.items.isNotEmpty) {
        client.saveMarker(timeline: 'home', lastReadId: page.items.first.id);
      }
    } catch (e) {
      if (mounted && gen == _loadGeneration && !backgroundPoll) {
        final isPublicStream =
            requestedSpec.kind == 'local' || requestedSpec.kind == 'federated';
        final isBlockedByServer = e is FriendicaApiException &&
            (e.statusCode == 401 || e.statusCode == 403 || e.statusCode == 404);
        if (isPublicStream && isBlockedByServer) {
          setState(() {
            _timelineDisabledOnServer = true;
            _error = null;
          });
        } else {
          setState(() => _error = e.toString());
        }
      }
    } finally {
      if (mounted && gen == _loadGeneration && !backgroundPoll) {
        setState(() => _loading = false);
      }
    }
  }

  void _scrollToTopOfNewStatuses() {
    final newest = _pendingNewStatuses.isNotEmpty
        ? _pendingNewStatuses.first
        : (_statuses.isNotEmpty ? _statuses.first : null);
    setState(() {
      if (_pendingNewStatuses.isNotEmpty) {
        final seenIds = <String>{};
        final combined = <FriendicaStatus>[];
        for (final s in _pendingNewStatuses) {
          if (seenIds.add(s.id)) combined.add(s);
        }
        for (final s in _statuses) {
          if (seenIds.add(s.id)) combined.add(s);
        }
        _statuses = combined;
        _pendingNewStatuses = [];
      }
      _unseenNewIds.clear();
      _unseenItemKeys.clear();
    });

    final client = ref.read(apiClientProvider);
    if (widget.spec.kind == 'home' && client != null && newest != null) {
      client.saveMarker(timeline: 'home', lastReadId: newest.id);
    }

    // Folding `_pendingNewStatuses` into `_statuses` resets the center sliver's
    // top to exact scroll offset 0.0 (newest post at index 0), avoiding Flutter's
    // lazy negative `minScrollExtent` underestimate when jumping past dozens of posts.
    if (_scrollController.hasClients) {
      _scrollController.jumpTo(0.0);
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_scrollController.hasClients) return;
      if (_scrollController.offset != 0.0) {
        _scrollController.jumpTo(0.0);
      }
    });
  }

  Future<void> _loadMore() async {
    final client = ref.read(apiClientProvider);
    final account = ref.read(accountsProvider).activeAccount;
    if (client == null || account == null || _nextCursor == null) return;

    final gen = _loadGeneration;
    final requestedSpec = widget.spec;
    final order = ref.read(timelineOrderProvider);
    setState(() => _loadingMore = true);
    try {
      final page = await _fetchPage(
        client,
        spec: requestedSpec,
        order: order,
        maxId: _nextCursor,
      );
      if (!mounted || gen != _loadGeneration || widget.spec != requestedSpec) return;
      final existingIds = {
        ..._pendingNewStatuses.map((s) => s.id),
        ..._statuses.map((s) => s.id),
      };
      final merged = [
        ..._statuses,
        ...page.items.where((s) => !existingIds.contains(s.id)),
      ];
      setState(() {
        _statuses = merged;
        _nextCursor = page.items.isEmpty ? null : page.nextCursor;
      });
      await ref.read(localDatabaseProvider).cacheStatuses(
            accountId: account.id,
            streamKey: requestedSpec.cacheKey,
            statuses: page.items,
          );
    } catch (e) {
      if (mounted && gen == _loadGeneration) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              context.tr(
                'Weitere Beiträge konnten nicht geladen werden: $e',
                'Could not load more posts: $e',
              ),
            ),
          ),
        );
      }
    } finally {
      if (mounted && gen == _loadGeneration) setState(() => _loadingMore = false);
    }
  }

  Future<PageResult<FriendicaStatus>> _fetchPage(
    dynamic client, {
    required TimelineSpec spec,
    required TimelineOrder order,
    String? maxId,
  }) async {
    final isFriendica = ref.read(serverCapabilitiesProvider).isFriendica;
    switch (spec.kind) {
      case 'home':
        return client.getHomeTimeline(
          order: order,
          maxId: maxId,
          excludeReplies: _excludeReplies,
          onlyMedia: _onlyMedia,
          backfillSparse: isFriendica,
        );
      case 'personal':
        return client.getPersonalTimeline(maxId: maxId);
      case 'local':
        return client.getPublicTimeline(
          order: order,
          local: true,
          maxId: maxId,
          excludeReplies: _excludeReplies,
          onlyMedia: _onlyMedia,
          backfillSparse: isFriendica,
        );
      case 'federated':
        return client.getPublicTimeline(
          order: order,
          local: false,
          maxId: maxId,
          excludeReplies: _excludeReplies,
          onlyMedia: _onlyMedia,
          backfillSparse: isFriendica,
        );
      case 'list':
        return client.getListTimeline(
          spec.param ?? '',
          order: order,
          maxId: maxId,
          excludeReplies: _excludeReplies,
          onlyMedia: _onlyMedia,
          backfillSparse: isFriendica,
        );
      case 'tag':
        return client.getTagTimeline(spec.param ?? '', maxId: maxId);
      case 'bookmarks':
        return client.getBookmarks(maxId: maxId);
      default:
        return client.getHomeTimeline(
          order: order,
          maxId: maxId,
          backfillSparse: isFriendica,
        );
    }
  }

  bool _applyStatusUpdateLocally(FriendicaStatus updated) {
    bool changed = false;
    List<FriendicaStatus> patchList(List<FriendicaStatus> list) {
      return list.map((s) {
        if (s.id == updated.id) {
          changed = true;
          return updated;
        }
        if (s.reblog?.id == updated.id) {
          changed = true;
          return s.copyWith(reblog: updated);
        }
        return s;
      }).toList();
    }

    final nextStatuses = patchList(_statuses);
    final nextPending = patchList(_pendingNewStatuses);
    if (!changed) return false;
    setState(() {
      _statuses = nextStatuses;
      _pendingNewStatuses = nextPending;
    });
    return true;
  }

  void _applyStatusDeleteLocally(String statusId) {
    final hadMatch = _statuses.any((s) => s.id == statusId || s.reblog?.id == statusId) ||
        _pendingNewStatuses.any((s) => s.id == statusId || s.reblog?.id == statusId);
    if (!hadMatch) return;
    setState(() {
      _statuses = _statuses.where((s) => s.id != statusId && s.reblog?.id != statusId).toList();
      _pendingNewStatuses = _pendingNewStatuses
          .where((s) => s.id != statusId && s.reblog?.id != statusId)
          .toList();
    });
  }

  bool _statusMatchesAccount(FriendicaStatus s, String accountId) =>
      s.account.id == accountId || s.reblog?.account.id == accountId;

  bool _statusMatchesDomain(FriendicaStatus s, String domainLower) {
    bool accMatches(FriendicaAccount a) {
      final acct = a.acct.toLowerCase();
      if (acct.contains('@') && acct.split('@').last == domainLower) return true;
      final host = Uri.tryParse(a.url)?.host.toLowerCase();
      return host == domainLower;
    }

    return accMatches(s.account) || (s.reblog != null && accMatches(s.reblog!.account));
  }

  void _applyAccountHiddenLocally(String accountId) {
    final hadMatch = _statuses.any((s) => _statusMatchesAccount(s, accountId)) ||
        _pendingNewStatuses.any((s) => _statusMatchesAccount(s, accountId));
    if (!hadMatch) return;
    setState(() {
      _statuses = _statuses.where((s) => !_statusMatchesAccount(s, accountId)).toList();
      _pendingNewStatuses =
          _pendingNewStatuses.where((s) => !_statusMatchesAccount(s, accountId)).toList();
    });
  }

  void _applyDomainBlockedLocally(String domainLower) {
    final hadMatch = _statuses.any((s) => _statusMatchesDomain(s, domainLower)) ||
        _pendingNewStatuses.any((s) => _statusMatchesDomain(s, domainLower));
    if (!hadMatch) return;
    setState(() {
      _statuses = _statuses.where((s) => !_statusMatchesDomain(s, domainLower)).toList();
      _pendingNewStatuses =
          _pendingNewStatuses.where((s) => !_statusMatchesDomain(s, domainLower)).toList();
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
      _showErr(e);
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
      _showErr(e);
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
      _showErr(e);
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
      _showErr(e);
    }
  }

  Future<void> _togglePin(FriendicaStatus outer) async {
    final client = ref.read(apiClientProvider);
    if (client == null) return;
    final target = outer.displayStatus;
    try {
      final updated = await client.togglePin(target.id, pin: !target.pinned);
      _replaceStatusInList(updated);
    } catch (e) {
      _showErr(e);
    }
  }

  Future<void> _toggleMute(FriendicaStatus outer) async {
    final client = ref.read(apiClientProvider);
    if (client == null) return;
    final target = outer.displayStatus;
    try {
      final updated = await client.toggleMuteConversation(target.id, mute: !target.muted);
      _replaceStatusInList(updated);
    } catch (e) {
      _showErr(e);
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
      onAccountTap: _handleAccountTap,
    );
  }

  Future<void> _deleteStatus(FriendicaStatus outer) async {
    final client = ref.read(apiClientProvider);
    if (client == null) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(ctx.tr('Beitrag löschen?', 'Delete post?')),
        content: Text(
          ctx.tr(
            'Dieser Beitrag wird dauerhaft auf dem Server gelöscht.',
            'This post will be permanently deleted on the server.',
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
    if (confirmed != true) return;
    try {
      await client.deleteStatus(outer.displayStatus.id);
      _applyStatusDeleteLocally(outer.displayStatus.id);
      ref.read(statusSyncProvider.notifier).notifyDeleted(outer.displayStatus.id);
    } catch (e) {
      _showErr(e);
    }
  }

  void _handleAccountTap(FriendicaAccount account) {
    if (widget.onOpenAccount != null) {
      widget.onOpenAccount!(account);
    } else {
      showAccountProfile(
        context,
        account,
        onSelectStatus: widget.onSelectStatus,
        onOpenHashtag: widget.onOpenHashtag,
      );
    }
  }

  bool _matchesProtocolAndType(FriendicaStatus outer, String proto, String accType) {
    final s = outer.displayStatus;
    if (proto != 'all') {
      final net = '${s.friendica?.network ?? ''} ${s.friendica?.platform ?? ''}'.toLowerCase();
      final match = switch (proto) {
        'activitypub' => net.contains('activitypub') || net.contains('mastodon') || net.contains('ap'),
        'dfrn' => net.contains('dfrn') || net.contains('friendica'),
        'at' => net.contains('bluesky') || net.contains('bsky') || net.contains('at'),
        'diaspora' => net.contains('diaspora'),
        'mail' => net.contains('mail'),
        'feed' => net.contains('feed') || net.contains('rss') || net.contains('atom'),
        _ => true,
      };
      if (!match) return false;
    }
    if (accType != 'all') {
      final match = switch (accType) {
        'group' => s.account.group,
        'bot' => s.account.bot,
        'person' => !s.account.group && !s.account.bot,
        _ => true,
      };
      if (!match) return false;
    }
    return true;
  }

  void _showErr(Object e) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text('${context.tr('Fehler', 'Error')}: $e')),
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
      } else if (event.hiddenAccountId != null) {
        _applyAccountHiddenLocally(event.hiddenAccountId!);
      } else if (event.blockedDomain != null) {
        _applyDomainBlockedLocally(event.blockedDomain!);
      }
    });

    ref.listen<StreamSubBarConfig>(streamSubBarConfigProvider, (prev, next) {
      if (prev?.visible != next.visible && _subBarHiddenByScroll) {
        setState(() {
          _subBarHiddenByScroll = false;
          _scrollDirAccum = 0.0;
        });
      }
    });

    final cs = Theme.of(context).colorScheme;
    final order = ref.watch(timelineOrderProvider);
    final filters = ref.watch(localFiltersProvider);
    final protoFilter = ref.watch(protocolFilterProvider);
    final accTypeFilter = ref.watch(accountTypeFilterProvider);
    final subBarConfig = ref.watch(streamSubBarConfigProvider);
    final activeAcc = ref.watch(accountsProvider).activeAccount;
    final caps = ref.watch(serverCapabilitiesProvider);
    final followedTags = ref.watch(followedTagsProvider).asData?.value ?? const <String>[];

    bool matchesAllFilters(FriendicaStatus s) {
      if (!_matchesProtocolAndType(s, protoFilter, accTypeFilter)) return false;
      for (final rule in filters) {
        if (rule.matches(s)) return false;
      }
      if (!_matchesStreamSearch(s, _streamSearchQuery)) return false;
      return true;
    }

    final visiblePrepended = _pendingNewStatuses.where(matchesAllFilters).toList();
    final localVisible = _statuses.where(matchesAllFilters).toList();
    final List<FriendicaStatus> visibleStatuses;
    if (_streamSearchQuery.trim().isNotEmpty &&
        _serverSearchedFor == _streamSearchQuery.trim() &&
        _serverSearchResults.isNotEmpty) {
      final existingIds = {
        for (final s in visiblePrepended) s.id,
        for (final s in localVisible) s.id,
      };
      final extra = _serverSearchResults
          .where((s) => !existingIds.contains(s.id))
          .where((s) {
        if (!_matchesProtocolAndType(s, protoFilter, accTypeFilter)) return false;
        for (final rule in filters) {
          if (rule.matches(s)) return false;
        }
        return true;
      }).toList();
      visibleStatuses = [...localVisible, ...extra];
    } else {
      visibleStatuses = localVisible;
    }
    final totalCount = _pendingNewStatuses.length + _statuses.length;
    final hiddenCount = (totalCount - (visiblePrepended.length + localVisible.length))
        .clamp(0, totalCount);
    final badgeCount =
        visiblePrepended.where((s) => _unseenNewIds.contains(s.id)).length;
    _lastRenderedAll = [...visiblePrepended, ...visibleStatuses];
    final savedReadIdx = (_savedReadMarkerId != null && _streamSearchQuery.trim().isEmpty)
        ? visibleStatuses.indexWhere((s) => s.id == _savedReadMarkerId)
        : -1;
    final showJumpToLastRead = !_readMarkerDismissed && savedReadIdx >= 2;

    Widget buildStatusCard(FriendicaStatus status) {
      final display = status.displayStatus;
      final isOwn = activeAcc != null &&
          display.isAuthoredBy(accountId: activeAcc.accountId, acct: activeAcc.acct);
      final cardKey = _statusCardKeys.putIfAbsent(status.id, GlobalKey.new);

      return KeyedSubtree(
        key: cardKey,
        child: StatusCard(
          key: ValueKey('status_${status.id}'),
          status: status,
          isCompact: widget.isDeckColumn,
          showDislike: caps.supportsDislikes,
          isSelected: widget.selectedStatusId == display.id || _focusedStatusId == status.id,
          onTap: () {
            _focusedStatusId = status.id;
            _scheduleSaveReadingPosition(status.id);
            widget.onSelectStatus(display);
          },
        onReply: () async {
          final posted = await showComposerDialog(context, replyTo: display);
          if (posted != null) _refreshFromServer();
        },
        onQuote: () async {
          final posted = await showComposerDialog(context, quoteStatus: display);
          if (posted != null) _refreshFromServer();
        },
        onToggleFavourite: () => _toggleFavourite(status),
        onToggleDislike: () => _toggleDislike(status),
        onToggleReblog: () => _toggleReblog(status),
        onToggleBookmark: () => _toggleBookmark(status),
        onTogglePin: isOwn ? () => _togglePin(status) : null,
        onToggleMute: () => _toggleMute(status),
        onShowReactions: () => _showReactionsDialog(display),
        onEdit: isOwn
            ? () async {
                final edited = await showComposerDialog(
                  context,
                  editStatus: display,
                );
                if (edited != null) _replaceStatusInList(edited);
              }
            : null,
        onHashtagTap: widget.onOpenHashtag,
        onAccountTap: _handleAccountTap,
        onDelete: isOwn ? () => _deleteStatus(status) : null,
      ),
      );
    }

    final isGroupList =
        widget.spec.kind == 'list' && (widget.spec.param?.startsWith('group:') ?? false);
    final isChannelList =
        widget.spec.kind == 'list' && (widget.spec.param?.startsWith('channel:') ?? false);
    final supportsSort = caps.supportsNativeTimelineOrder &&
        (widget.spec.kind == 'home' ||
            widget.spec.kind == 'local' ||
            widget.spec.kind == 'federated' ||
            (widget.spec.kind == 'list' && !isChannelList && !isGroupList));

    final isHomeFamily = widget.spec.kind == 'home' ||
        widget.spec.kind == 'personal' ||
        widget.spec.kind == 'bookmarks';
    final isTagView = widget.spec.kind == 'tag' && (widget.spec.param?.isNotEmpty ?? false);
    final isFollowingTag = isTagView &&
        followedTags.any((t) => t.toLowerCase() == widget.spec.param!.toLowerCase());
    final isCompactMobile = !widget.isDeckColumn && MediaQuery.sizeOf(context).width < 960;
    final showTitleBar = !isCompactMobile || isTagView;
    final subBarApplicable =
        !widget.isDeckColumn && (isHomeFamily || supportsSort || isCompactMobile);
    final hasActiveExtraFilter =
        protoFilter != 'all' || accTypeFilter != 'all' || hiddenCount > 0;
    final hasAnySubBarContent =
        (isHomeFamily &&
            widget.onSwitchStream != null &&
            (subBarConfig.showSortTabs ||
                subBarConfig.showPersonalTab ||
                subBarConfig.showBookmarksTab)) ||
        (supportsSort &&
            (subBarConfig.showSortTabs ||
                subBarConfig.showMediaFilter ||
                subBarConfig.showThreadsFilter)) ||
        hasActiveExtraFilter;
    final showTabsSubBar = subBarApplicable && subBarConfig.visible && hasAnySubBarContent;
    final autoHideSubBarOnScroll = isMobilePlatform || isCompactMobile;
    final subBarExpanded =
        showTabsSubBar && !(autoHideSubBarOnScroll && _subBarHiddenByScroll);

    return Column(
      children: [
        // Unified 56 px Top Header Bar (forms one continuous line across Sidebar, Stream, Thread & XMPP)
        if (showTitleBar)
          Container(
            height: widget.isDeckColumn ? 46 : RarounicTheme.topBarHeight,
            padding: EdgeInsets.symmetric(
              horizontal: widget.isDeckColumn
                  ? 12
                  : isCompactMobile
                      ? 12
                      : 18,
            ),
            decoration: BoxDecoration(
              color: Theme.of(context).cardTheme.color,
              border: Border(bottom: BorderSide(color: cs.outlineVariant.withValues(alpha: 0.6))),
            ),
            child: Row(
              children: [
                if (!isCompactMobile) ...[
                  Expanded(
                    child: Builder(
                      builder: (context) {
                        final canDragDeck = widget.isDeckColumn &&
                            widget.deckColumnIndex != null &&
                            widget.deckColumnCount > 1;
                        final idx = widget.deckColumnIndex;
                        final titleIdentity = Row(
                          children: [
                            Container(
                              padding: const EdgeInsets.all(7),
                              decoration: BoxDecoration(
                                color: cs.primary.withValues(alpha: 0.14),
                                borderRadius: BorderRadius.circular(9),
                              ),
                              child: Icon(
                                isTagView
                                    ? Icons.tag_rounded
                                    : isGroupList
                                        ? Icons.forum_outlined
                                        : Icons.dynamic_feed_rounded,
                                color: cs.primary,
                                size: 18,
                              ),
                            ),
                            const SizedBox(width: 10),
                            Expanded(
                              child: Text(
                                widget.spec.localizedTitle(context.isDe),
                                style: Theme.of(context)
                                    .textTheme
                                    .titleMedium
                                    ?.copyWith(fontWeight: FontWeight.w800),
                                overflow: TextOverflow.ellipsis,
                              ),
                            ),
                          ],
                        );
                        if (!canDragDeck || idx == null) return titleIdentity;
                        final dragHandle = ReorderableDragStartListener(
                          index: idx,
                          child: MouseRegion(
                            cursor: SystemMouseCursors.grab,
                            child: Tooltip(
                              message: context.tr(
                                'Ziehen zum Verschieben der Spalte',
                                'Drag to reorder column',
                              ),
                              child: Padding(
                                padding: const EdgeInsets.only(
                                  right: 6,
                                  top: 6,
                                  bottom: 6,
                                ),
                                child: Icon(
                                  Icons.drag_indicator_rounded,
                                  size: 18,
                                  color: cs.onSurfaceVariant.withValues(alpha: 0.75),
                                ),
                              ),
                            ),
                          ),
                        );
                        final draggableTitle = isMobilePlatform
                            ? ReorderableDelayedDragStartListener(
                                index: idx,
                                child: titleIdentity,
                              )
                            : ReorderableDragStartListener(
                                index: idx,
                                child: MouseRegion(
                                  cursor: SystemMouseCursors.grab,
                                  child: titleIdentity,
                                ),
                              );
                        return Row(
                          children: [
                            dragHandle,
                            Expanded(child: draggableTitle),
                          ],
                        );
                      },
                    ),
                  ),
                ] else
                  Expanded(
                    child: Text(
                      '#${widget.spec.param}',
                      style: Theme.of(context)
                          .textTheme
                          .titleSmall
                          ?.copyWith(fontWeight: FontWeight.w800),
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                if (isTagView)
                  Padding(
                    padding: const EdgeInsets.only(right: 6),
                    child: FilledButton.tonalIcon(
                      onPressed: () async {
                        final client = ref.read(apiClientProvider);
                        if (client == null) return;
                        final tag = widget.spec.param!;
                        try {
                          if (isFollowingTag) {
                            await client.unfollowTag(tag);
                          } else {
                            await client.followTag(tag);
                          }
                          ref.invalidate(followedTagsProvider);
                          if (context.mounted) {
                            ScaffoldMessenger.of(context).showSnackBar(
                              SnackBar(
                                content: Text(
                                  isFollowingTag
                                      ? context.tr('#$tag entfolgt.', 'Unfollowed #$tag.')
                                      : context.tr('#$tag wird jetzt gefolgt.', 'Now following #$tag.'),
                                ),
                              ),
                            );
                          }
                        } catch (e) {
                          if (context.mounted) {
                            ScaffoldMessenger.of(context).showSnackBar(
                              SnackBar(content: Text('${context.tr('Fehler', 'Error')}: $e')),
                            );
                          }
                        }
                      },
                      icon: Icon(
                        isFollowingTag ? Icons.check_rounded : Icons.add_rounded,
                        size: 16,
                      ),
                      label: Text(
                        isFollowingTag
                            ? context.tr('Gefolgt', 'Following')
                            : context.tr('Folgen', 'Follow'),
                      ),
                    ),
                  ),
                if (_showingCacheOnly)
                  Padding(
                    padding: const EdgeInsets.only(right: 6),
                    child: Tooltip(
                      message: context.tr('Offline-Cache wird angezeigt', 'Showing offline cache'),
                      child: const Icon(Icons.offline_bolt_outlined, size: 18),
                    ),
                  ),
                if (!widget.isDeckColumn && widget.onAddToDeck != null) ...[
                  Builder(
                    builder: (context) {
                      final inDeck = ref
                          .watch(deckColumnsProvider)
                          .any((c) => c.cacheKey == widget.spec.cacheKey);
                      return Padding(
                        padding: const EdgeInsets.only(right: 6),
                        child: OutlinedButton.icon(
                          style: OutlinedButton.styleFrom(
                            visualDensity: VisualDensity.compact,
                            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                          ),
                          onPressed: widget.onAddToDeck,
                          icon: Icon(
                            inDeck ? Icons.check_rounded : Icons.view_column_outlined,
                            size: 16,
                          ),
                          label: Text(
                            inDeck ? context.tr('Im Deck', 'In deck') : '+ Multi-Deck',
                            style: const TextStyle(fontSize: 12),
                          ),
                        ),
                      );
                    },
                  ),
                ],
                if (subBarApplicable)
                  IconButton(
                    tooltip: subBarConfig.visible
                        ? context.tr('Submenüleiste ausblenden', 'Hide stream sub-bar')
                        : context.tr('Submenüleiste einblenden', 'Show stream sub-bar'),
                    visualDensity: VisualDensity.compact,
                    onPressed: () =>
                        ref.read(streamSubBarConfigProvider.notifier).toggleVisible(),
                    icon: Icon(
                      Icons.tune_rounded,
                      size: 19,
                      color: (!subBarConfig.visible &&
                              (_onlyMedia || _excludeReplies || hasActiveExtraFilter))
                          ? cs.primary
                          : (subBarConfig.visible ? null : cs.onSurfaceVariant.withValues(alpha: 0.7)),
                    ),
                  ),
                IconButton(
                  tooltip: _searchOpen
                      ? context.tr('Suche schließen', 'Close search')
                      : context.tr('In diesem Stream suchen', 'Search in this stream'),
                  visualDensity: VisualDensity.compact,
                  onPressed: _toggleStreamSearch,
                  icon: Icon(
                    _searchOpen ? Icons.search_off_rounded : Icons.search_rounded,
                    size: 20,
                    color: _searchOpen || _streamSearchQuery.isNotEmpty ? cs.primary : null,
                  ),
                ),
                IconButton(
                  tooltip: context.tr('Aktualisieren', 'Refresh'),
                  visualDensity: VisualDensity.compact,
                  onPressed: _loading ? null : _refreshFromServer,
                  icon: _loading
                      ? const SizedBox(
                          width: 17,
                          height: 17,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Icon(Icons.refresh_rounded, size: 20),
                ),
                if (widget.isDeckColumn && widget.onRemoveDeckColumn != null)
                  IconButton(
                    tooltip: context.tr('Spalte entfernen', 'Remove column'),
                    visualDensity: VisualDensity.compact,
                    padding: EdgeInsets.zero,
                    constraints: const BoxConstraints.tightFor(width: 28, height: 28),
                    onPressed: widget.onRemoveDeckColumn,
                    icon: const Icon(Icons.close_rounded, size: 18),
                  ),
              ],
            ),
          ),

        // Secondary Stream & Filter Pill Bar directly below the unified top header line
        if (showTabsSubBar)
          ClipRect(
            child: AnimatedAlign(
              duration: const Duration(milliseconds: 180),
              curve: Curves.easeOutCubic,
              alignment: Alignment.topCenter,
              heightFactor: subBarExpanded ? 1.0 : 0.0,
              child: IgnorePointer(
                ignoring: !subBarExpanded,
                child: AnimatedOpacity(
                  duration: const Duration(milliseconds: 140),
                  opacity: subBarExpanded ? 1.0 : 0.0,
                  child: Container(
                    width: double.infinity,
                    padding: EdgeInsets.symmetric(
                      horizontal: isCompactMobile ? 10 : 18,
                      vertical: 7,
                    ),
                    decoration: BoxDecoration(
                      color: Theme.of(context).cardTheme.color?.withValues(alpha: 0.65),
                      border: Border(
                        bottom: BorderSide(color: cs.outlineVariant.withValues(alpha: 0.45)),
                      ),
                    ),
                    child: Row(
              children: [
                Expanded(
                  child: SingleChildScrollView(
                    scrollDirection: Axis.horizontal,
                    child: Row(
                      children: [
                  for (final item in subBarConfig.itemOrder) ...[
                    if (item == StreamSubBarItem.sort && subBarConfig.showSortTabs) ...[
                      if (isHomeFamily && widget.onSwitchStream != null) ...[
                        if (caps.supportsNativeTimelineOrder) ...[
                          _StreamTabPill(
                            label: context.tr('Aktivität', 'Activity'),
                            icon: Icons.forum_outlined,
                            selected:
                                widget.spec.kind == 'home' && order == TimelineOrder.commented,
                            onTap: () async {
                              await ref
                                  .read(timelineOrderProvider.notifier)
                                  .setOrder(TimelineOrder.commented);
                              if (widget.spec.kind != 'home') {
                                widget.onSwitchStream!(
                                  const TimelineSpec(kind: 'home', title: 'Netzwerk'),
                                );
                              } else {
                                _refreshFromServer(hardReset: true);
                              }
                            },
                          ),
                          _StreamTabPill(
                            label: context.tr('Empfangen', 'Received'),
                            icon: Icons.move_to_inbox_outlined,
                            selected:
                                widget.spec.kind == 'home' && order == TimelineOrder.received,
                            onTap: () async {
                              await ref
                                  .read(timelineOrderProvider.notifier)
                                  .setOrder(TimelineOrder.received);
                              if (widget.spec.kind != 'home') {
                                widget.onSwitchStream!(
                                  const TimelineSpec(kind: 'home', title: 'Netzwerk'),
                                );
                              } else {
                                _refreshFromServer(hardReset: true);
                              }
                            },
                          ),
                          _StreamTabPill(
                            label: context.tr('Erstellt', 'Created'),
                            icon: Icons.schedule_rounded,
                            selected:
                                widget.spec.kind == 'home' && order == TimelineOrder.created,
                            onTap: () async {
                              await ref
                                  .read(timelineOrderProvider.notifier)
                                  .setOrder(TimelineOrder.created);
                              if (widget.spec.kind != 'home') {
                                widget.onSwitchStream!(
                                  const TimelineSpec(kind: 'home', title: 'Netzwerk'),
                                );
                              } else {
                                _refreshFromServer(hardReset: true);
                              }
                            },
                          ),
                        ] else
                          _StreamTabPill(
                            label: context.tr('Netzwerk', 'Home'),
                            icon: Icons.dynamic_feed_rounded,
                            selected: widget.spec.kind == 'home',
                            onTap: () => widget.onSwitchStream!(
                              const TimelineSpec(kind: 'home', title: 'Netzwerk'),
                            ),
                          ),
                      ] else if (supportsSort) ...[
                        for (final o in const [
                          TimelineOrder.commented,
                          TimelineOrder.received,
                          TimelineOrder.created,
                        ])
                          _StreamTabPill(
                            label: switch (o) {
                              TimelineOrder.commented => context.tr('Aktivität', 'Activity'),
                              TimelineOrder.received => context.tr('Empfangen', 'Received'),
                              TimelineOrder.created => context.tr('Erstellt', 'Created'),
                              TimelineOrder.changed => context.tr('Geändert', 'Changed'),
                              TimelineOrder.edited => context.tr('Bearbeitet', 'Edited'),
                              TimelineOrder.id => 'ID',
                            },
                            selected: order == o,
                            onTap: () async {
                              await ref.read(timelineOrderProvider.notifier).setOrder(o);
                              _refreshFromServer(hardReset: true);
                            },
                          ),
                      ],
                    ] else if (item == StreamSubBarItem.personal &&
                        isHomeFamily &&
                        widget.onSwitchStream != null &&
                        subBarConfig.showPersonalTab) ...[
                      _StreamTabPill(
                        label: context.tr('Persönlich', 'Personal'),
                        icon: Icons.alternate_email_rounded,
                        selected: widget.spec.kind == 'personal',
                        onTap: () => widget.onSwitchStream!(
                          const TimelineSpec(kind: 'personal', title: 'Persönlich'),
                        ),
                      ),
                    ] else if (item == StreamSubBarItem.bookmarks &&
                        isHomeFamily &&
                        widget.onSwitchStream != null &&
                        subBarConfig.showBookmarksTab) ...[
                      _StreamTabPill(
                        label: context.tr('Lesezeichen', 'Bookmarks'),
                        icon: Icons.bookmark_border_rounded,
                        selected: widget.spec.kind == 'bookmarks',
                        onTap: () => widget.onSwitchStream!(
                          const TimelineSpec(kind: 'bookmarks', title: 'Lesezeichen'),
                        ),
                      ),
                    ] else if (item == StreamSubBarItem.media &&
                        supportsSort &&
                        subBarConfig.showMediaFilter) ...[
                      Padding(
                        padding: const EdgeInsets.only(right: 6),
                        child: FilterChip(
                          label: Text(
                            context.tr('Medien', 'Media'),
                            style: const TextStyle(fontSize: 11.5),
                          ),
                          selected: _onlyMedia,
                          visualDensity: VisualDensity.compact,
                          onSelected: (v) {
                            setState(() => _onlyMedia = v);
                            _refreshFromServer(hardReset: true);
                          },
                        ),
                      ),
                    ] else if (item == StreamSubBarItem.threads &&
                        supportsSort &&
                        subBarConfig.showThreadsFilter) ...[
                      Padding(
                        padding: const EdgeInsets.only(right: 6),
                        child: FilterChip(
                          label: const Text('Threads', style: TextStyle(fontSize: 11.5)),
                          selected: _excludeReplies,
                          visualDensity: VisualDensity.compact,
                          onSelected: (v) {
                            setState(() => _excludeReplies = v);
                            _refreshFromServer(hardReset: true);
                          },
                        ),
                      ),
                    ],
                  ],
                  if (protoFilter != 'all' || accTypeFilter != 'all' || hiddenCount > 0) ...[
                    const SizedBox(width: 6),
                    InputChip(
                      avatar: const Icon(Icons.filter_alt_rounded, size: 14),
                      label: Text(
                        [
                          if (protoFilter != 'all')
                            context.tr('Protokoll: $protoFilter', 'Protocol: $protoFilter'),
                          if (accTypeFilter != 'all')
                            context.tr('Typ: $accTypeFilter', 'Type: $accTypeFilter'),
                          if (hiddenCount > 0)
                            context.tr('$hiddenCount ausgeblendet', '$hiddenCount hidden'),
                        ].join(' • '),
                        style: const TextStyle(fontSize: 11),
                      ),
                      visualDensity: VisualDensity.compact,
                      onDeleted: (protoFilter != 'all' || accTypeFilter != 'all')
                          ? () {
                              ref.read(protocolFilterProvider.notifier).set('all');
                              ref.read(accountTypeFilterProvider.notifier).set('all');
                            }
                          : null,
                    ),
                  ],
                      ],
                    ),
                  ),
                ),
                if (!showTitleBar) ...[
                  const SizedBox(width: 4),
                  IconButton(
                    tooltip: _searchOpen
                        ? context.tr('Suche schließen', 'Close search')
                        : context.tr('In diesem Stream suchen', 'Search in this stream'),
                    visualDensity: VisualDensity.compact,
                    onPressed: _toggleStreamSearch,
                    icon: Icon(
                      _searchOpen ? Icons.search_off_rounded : Icons.search_rounded,
                      size: 20,
                      color: _searchOpen || _streamSearchQuery.isNotEmpty ? cs.primary : null,
                    ),
                  ),
                ],
              ],
            ),
                  ),
                ),
              ),
            ),
          ),
        if (_searchOpen)
          Container(
            padding: EdgeInsets.symmetric(
              horizontal: widget.isDeckColumn ? 10 : (isCompactMobile ? 10 : 18),
              vertical: 8,
            ),
            decoration: BoxDecoration(
              color: Theme.of(context).cardTheme.color,
              border: Border(
                bottom: BorderSide(color: cs.outlineVariant.withValues(alpha: 0.5)),
              ),
            ),
            child: Row(
              children: [
                Expanded(
                  child: SizedBox(
                    height: 36,
                    child: TextField(
                      controller: _streamSearchCtrl,
                      focusNode: _streamSearchFocus,
                      style: const TextStyle(fontSize: 13),
                      textInputAction: TextInputAction.search,
                      onChanged: (v) => setState(() {
                        _streamSearchQuery = v;
                        if (v.trim() != _serverSearchedFor) {
                          _serverSearchResults = const [];
                          _serverSearchAccounts = const [];
                          _serverSearchHashtags = const [];
                          _serverSearchedFor = '';
                        }
                      }),
                      onSubmitted: (_) => _runServerSearch(),
                      decoration: InputDecoration(
                        isDense: true,
                        contentPadding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                        prefixIcon: const Icon(Icons.search_rounded, size: 17),
                        prefixIconConstraints: const BoxConstraints(minWidth: 34),
                        hintText: context.tr(
                          'Suche: Text, #Hashtag, @User, -Ausschluss…',
                          'Search: text, #hashtag, @user, -exclude…',
                        ),
                        suffixIcon: _streamSearchQuery.isNotEmpty
                            ? IconButton(
                                tooltip: context.tr('Eingabe leeren', 'Clear'),
                                icon: const Icon(Icons.clear_rounded, size: 16),
                                onPressed: () => _clearStreamSearch(close: false),
                              )
                            : null,
                      ),
                    ),
                  ),
                ),
                if (_streamSearchQuery.trim().isNotEmpty) ...[
                  const SizedBox(width: 8),
                  Text(
                    '${visiblePrepended.length + visibleStatuses.length}',
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w700,
                      color: cs.primary,
                    ),
                  ),
                  const SizedBox(width: 6),
                  Tooltip(
                    message: context.tr(
                      'Auch ältere Beiträge auf dem Server durchsuchen',
                      'Also search older posts on the server',
                    ),
                    child: (isCompactMobile || widget.isDeckColumn)
                        ? IconButton(
                            visualDensity: VisualDensity.compact,
                            onPressed: _searchingServer ? null : _runServerSearch,
                            icon: _searchingServer
                                ? const SizedBox(
                                    width: 15,
                                    height: 15,
                                    child: CircularProgressIndicator(strokeWidth: 2),
                                  )
                                : Icon(Icons.cloud_outlined, size: 19, color: cs.primary),
                          )
                        : OutlinedButton.icon(
                            style: OutlinedButton.styleFrom(
                              visualDensity: VisualDensity.compact,
                              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                            ),
                            onPressed: _searchingServer ? null : _runServerSearch,
                            icon: _searchingServer
                                ? const SizedBox(
                                    width: 13,
                                    height: 13,
                                    child: CircularProgressIndicator(strokeWidth: 2),
                                  )
                                : const Icon(Icons.cloud_outlined, size: 15),
                            label: Text(
                              context.tr('Server', 'Server'),
                              style: const TextStyle(fontSize: 11.5),
                            ),
                          ),
                  ),
                ],
                const SizedBox(width: 4),
                IconButton(
                  tooltip: context.tr('Suche schließen', 'Close search'),
                  visualDensity: VisualDensity.compact,
                  onPressed: () => _clearStreamSearch(close: true),
                  icon: const Icon(Icons.close_rounded, size: 18),
                ),
              ],
            ),
          ),
        if (_searchOpen &&
            (_serverSearchAccounts.isNotEmpty ||
                _serverSearchHashtags.isNotEmpty ||
                (_streamSearchQuery.trim().startsWith('#') &&
                    _streamSearchQuery.trim().length > 1 &&
                    !_streamSearchQuery.trim().contains(' ') &&
                    widget.onOpenHashtag != null)))
          Container(
            width: double.infinity,
            padding: EdgeInsets.symmetric(
              horizontal: widget.isDeckColumn ? 10 : (isCompactMobile ? 10 : 18),
              vertical: 6,
            ),
            decoration: BoxDecoration(
              color: Theme.of(context).cardTheme.color?.withValues(alpha: 0.7),
              border: Border(
                bottom: BorderSide(color: cs.outlineVariant.withValues(alpha: 0.45)),
              ),
            ),
            child: SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: Row(
                children: [
                  if (_streamSearchQuery.trim().startsWith('#') &&
                      _streamSearchQuery.trim().length > 1 &&
                      !_streamSearchQuery.trim().contains(' ') &&
                      widget.onOpenHashtag != null)
                    Padding(
                      padding: const EdgeInsets.only(right: 6),
                      child: ActionChip(
                        avatar: Icon(Icons.tag_rounded, size: 15, color: cs.primary),
                        label: Text(
                          context.tr(
                            '${_streamSearchQuery.trim()} Stream öffnen',
                            'Open ${_streamSearchQuery.trim()} stream',
                          ),
                          style: const TextStyle(fontSize: 11.5),
                        ),
                        visualDensity: VisualDensity.compact,
                        onPressed: () => widget.onOpenHashtag!(
                          _streamSearchQuery.trim().substring(1),
                        ),
                      ),
                    ),
                  for (final tag in _serverSearchHashtags.take(6))
                    if (widget.onOpenHashtag != null)
                      Padding(
                        padding: const EdgeInsets.only(right: 6),
                        child: ActionChip(
                          avatar: const Icon(Icons.tag_rounded, size: 14),
                          label: Text('#$tag', style: const TextStyle(fontSize: 11.5)),
                          visualDensity: VisualDensity.compact,
                          onPressed: () => widget.onOpenHashtag!(tag),
                        ),
                      ),
                  for (final acc in _serverSearchAccounts.take(6))
                    if (widget.onOpenAccount != null)
                      Padding(
                        padding: const EdgeInsets.only(right: 6),
                        child: ActionChip(
                          avatar: CircleAvatar(
                            radius: 10,
                            backgroundImage: acc.avatar.isNotEmpty
                                ? NetworkImage(acc.avatar)
                                : null,
                            child: acc.avatar.isEmpty
                                ? const Icon(Icons.person_rounded, size: 12)
                                : null,
                          ),
                          label: Text(
                            '${acc.effectiveName} (@${acc.acct})',
                            style: const TextStyle(fontSize: 11.5),
                            overflow: TextOverflow.ellipsis,
                          ),
                          visualDensity: VisualDensity.compact,
                          onPressed: () => widget.onOpenAccount!(acc),
                        ),
                      ),
                ],
              ),
            ),
          ),
        if (_error != null)
          MaterialBanner(
            backgroundColor: cs.errorContainer,
            content: Text(_error!, style: TextStyle(color: cs.onErrorContainer)),
            actions: [
              TextButton(
                onPressed: _refreshFromServer,
                child: Text(context.tr('Erneut versuchen', 'Retry')),
              ),
            ],
          ),
        Expanded(
          child: Stack(
            children: [
              RefreshIndicator(
                onRefresh: _refreshFromServer,
                child: Center(
                  child: ConstrainedBox(
                    constraints:
                        BoxConstraints(maxWidth: widget.isDeckColumn ? double.infinity : 840),
                    child: _timelineDisabledOnServer && visibleStatuses.isEmpty && !_loading
                        ? Center(
                            child: Padding(
                              padding: const EdgeInsets.all(28),
                              child: Column(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Icon(
                                    Icons.public_off_rounded,
                                    size: 48,
                                    color: cs.onSurfaceVariant,
                                  ),
                                  const SizedBox(height: 12),
                                  Text(
                                    widget.spec.kind == 'local'
                                        ? context.tr(
                                            'Lokale Community auf diesem Server deaktiviert',
                                            'Local timeline disabled on this server',
                                          )
                                        : context.tr(
                                            'Globales Fediverse auf diesem Server deaktiviert',
                                            'Federated timeline disabled on this server',
                                          ),
                                    style: Theme.of(context)
                                        .textTheme
                                        .titleSmall
                                        ?.copyWith(fontWeight: FontWeight.w700),
                                    textAlign: TextAlign.center,
                                  ),
                                  const SizedBox(height: 6),
                                  Text(
                                    context.tr(
                                      'Die Betreiber deiner Instanz haben diese öffentliche Timeline abgeschaltet.',
                                      'Your instance administrators have disabled this public timeline.',
                                    ),
                                    style: TextStyle(color: cs.onSurfaceVariant),
                                    textAlign: TextAlign.center,
                                  ),
                                  if (widget.onSwitchStream != null) ...[
                                    const SizedBox(height: 16),
                                    FilledButton.tonalIcon(
                                      onPressed: () => widget.onSwitchStream!(
                                        const TimelineSpec(kind: 'home', title: 'Netzwerk'),
                                      ),
                                      icon: const Icon(Icons.dynamic_feed_rounded, size: 17),
                                      label: Text(
                                        context.tr('Zurück zum Netzwerk', 'Back to Network'),
                                      ),
                                    ),
                                  ],
                                ],
                              ),
                            ),
                          )
                        : visibleStatuses.isEmpty && visiblePrepended.isEmpty && !_loading
                        ? ListView(
                            children: [
                              const SizedBox(height: 80),
                              Icon(Icons.inbox_outlined, size: 48, color: cs.onSurfaceVariant),
                              const SizedBox(height: 12),
                              Center(
                                child: Text(
                                  _streamSearchQuery.trim().isNotEmpty
                                      ? context.tr(
                                          'Keine Treffer für „${_streamSearchQuery.trim()}“ in den geladenen Beiträgen.',
                                          'No matches for "${_streamSearchQuery.trim()}" in loaded posts.',
                                        )
                                      : hiddenCount > 0
                                          ? context.tr(
                                              'Alle $hiddenCount Beiträge durch aktive Filter ausgeblendet.',
                                              'All $hiddenCount posts hidden by active filters.',
                                            )
                                          : context.tr(
                                              'Keine Beiträge in diesem Stream.',
                                              'No posts in this stream.',
                                            ),
                                  style: TextStyle(color: cs.onSurfaceVariant),
                                  textAlign: TextAlign.center,
                                ),
                              ),
                              if (_streamSearchQuery.trim().isNotEmpty &&
                                  _serverSearchedFor != _streamSearchQuery.trim()) ...[
                                const SizedBox(height: 12),
                                Center(
                                  child: FilledButton.tonalIcon(
                                    onPressed: _searchingServer ? null : _runServerSearch,
                                    icon: _searchingServer
                                        ? const SizedBox(
                                            width: 15,
                                            height: 15,
                                            child: CircularProgressIndicator(strokeWidth: 2),
                                          )
                                        : const Icon(Icons.cloud_outlined, size: 17),
                                    label: Text(
                                      context.tr(
                                        'Auf dem Server suchen',
                                        'Search on server',
                                      ),
                                    ),
                                  ),
                                ),
                              ],
                            ],
                          )
                        : CustomScrollView(
                            key: _viewportKey,
                            controller: _scrollController,
                            center: _centerKey,
                            slivers: [
                              if (visiblePrepended.isNotEmpty)
                                SliverPadding(
                                  padding: const EdgeInsets.only(top: 10),
                                  sliver: SliverList.builder(
                                    itemCount: visiblePrepended.length,
                                    itemBuilder: (context, index) {
                                      // Grows upwards from _centerKey (0 px scroll shift!):
                                      // index 0 sits right above _centerKey, last index is newest at the very top.
                                      final status =
                                          visiblePrepended[visiblePrepended.length - 1 - index];
                                      final card = buildStatusCard(status);
                                      final itemKey = _unseenItemKeys[status.id];
                                      if (itemKey != null) {
                                        return KeyedSubtree(key: itemKey, child: card);
                                      }
                                      return card;
                                    },
                                  ),
                                ),
                              SliverPadding(
                                key: _centerKey,
                                padding: EdgeInsets.only(
                                  top: visiblePrepended.isEmpty ? 10 : 0,
                                  bottom: 90,
                                ),
                                sliver: SliverList.builder(
                                  itemCount: visibleStatuses.length + (_loadingMore ? 1 : 0),
                                  itemBuilder: (context, index) {
                                    if (index >= visibleStatuses.length) {
                                      return const Padding(
                                        padding: EdgeInsets.all(20),
                                        child: Center(child: CircularProgressIndicator()),
                                      );
                                    }
                                    final card = buildStatusCard(visibleStatuses[index]);
                                    if (savedReadIdx > 0 && index == savedReadIdx) {
                                      return Column(
                                        mainAxisSize: MainAxisSize.min,
                                        children: [
                                          Padding(
                                            padding: const EdgeInsets.symmetric(
                                              horizontal: 20,
                                              vertical: 6,
                                            ),
                                            child: Row(
                                              children: [
                                                Expanded(
                                                  child: Divider(
                                                    color: cs.primary.withValues(alpha: 0.45),
                                                  ),
                                                ),
                                                Padding(
                                                  padding:
                                                      const EdgeInsets.symmetric(horizontal: 10),
                                                  child: Text(
                                                    context.tr(
                                                      'Zuletzt bis hier gelesen',
                                                      'Last read position',
                                                    ),
                                                    style: TextStyle(
                                                      fontSize: 11,
                                                      fontWeight: FontWeight.w700,
                                                      color: cs.primary,
                                                    ),
                                                  ),
                                                ),
                                                Expanded(
                                                  child: Divider(
                                                    color: cs.primary.withValues(alpha: 0.45),
                                                  ),
                                                ),
                                              ],
                                            ),
                                          ),
                                          card,
                                        ],
                                      );
                                    }
                                    return card;
                                  },
                                ),
                              ),
                            ],
                          ),
                  ),
                ),
              ),
              if (badgeCount > 0)
                Positioned(
                  top: 12,
                  left: 0,
                  right: 0,
                  child: Center(
                    child: Material(
                      elevation: 5,
                      shadowColor: Colors.black.withValues(alpha: 0.35),
                      color: cs.primary,
                      borderRadius: BorderRadius.circular(20),
                      child: InkWell(
                        borderRadius: BorderRadius.circular(20),
                        onTap: _scrollToTopOfNewStatuses,
                        child: Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 7),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(
                                Icons.arrow_upward_rounded,
                                size: 15,
                                color: cs.onPrimary,
                              ),
                              const SizedBox(width: 6),
                              Text(
                                badgeCount == 1
                                    ? context.tr('1 neuer Beitrag', '1 new post')
                                    : context.tr(
                                        '$badgeCount neue Beiträge',
                                        '$badgeCount new posts',
                                      ),
                                style: TextStyle(
                                  color: cs.onPrimary,
                                  fontSize: 12.5,
                                  fontWeight: FontWeight.w700,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              if (showJumpToLastRead && badgeCount == 0)
                Positioned(
                  bottom: 18,
                  right: 18,
                  child: Material(
                    elevation: 4,
                    shadowColor: Colors.black.withValues(alpha: 0.35),
                    color: Theme.of(context).cardTheme.color,
                    borderRadius: BorderRadius.circular(20),
                    child: Container(
                      decoration: BoxDecoration(
                        borderRadius: BorderRadius.circular(20),
                        border: Border.all(color: cs.primary.withValues(alpha: 0.55)),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          InkWell(
                            borderRadius: const BorderRadius.horizontal(left: Radius.circular(20)),
                            onTap: () => _jumpToSavedReadMarker(visibleStatuses),
                            child: Padding(
                              padding: const EdgeInsets.fromLTRB(12, 7, 6, 7),
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Icon(
                                    Icons.arrow_downward_rounded,
                                    size: 15,
                                    color: cs.primary,
                                  ),
                                  const SizedBox(width: 5),
                                  Text(
                                    context.tr('Zuletzt gelesen', 'Last read'),
                                    style: TextStyle(
                                      color: cs.primary,
                                      fontSize: 12,
                                      fontWeight: FontWeight.w700,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                          InkWell(
                            borderRadius: const BorderRadius.horizontal(right: Radius.circular(20)),
                            onTap: () => setState(() => _readMarkerDismissed = true),
                            child: Padding(
                              padding: const EdgeInsets.fromLTRB(4, 7, 10, 7),
                              child: Icon(
                                Icons.close_rounded,
                                size: 15,
                                color: cs.onSurfaceVariant,
                              ),
                            ),
                          ),
                        ],
                      ),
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

class _StreamTabPill extends StatelessWidget {
  const _StreamTabPill({
    required this.label,
    required this.selected,
    required this.onTap,
    this.icon,
  });

  final String label;
  final IconData? icon;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.only(right: 6),
      child: InkWell(
        borderRadius: BorderRadius.circular(10),
        onTap: onTap,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 140),
          padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 6),
          decoration: BoxDecoration(
            color: selected ? cs.primary.withValues(alpha: 0.16) : Colors.transparent,
            borderRadius: BorderRadius.circular(10),
            border: Border.all(
              color: selected ? cs.primary : cs.outlineVariant.withValues(alpha: 0.55),
            ),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (icon != null) ...[
                Icon(icon, size: 14, color: selected ? cs.primary : cs.onSurfaceVariant),
                const SizedBox(width: 5),
              ],
              Text(
                label,
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
                  color: selected ? cs.primary : cs.onSurfaceVariant,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
