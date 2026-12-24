// SPDX-License-Identifier: AGPL-3.0-or-later

import 'dart:async';
import 'dart:convert';

import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/theme.dart';
import '../api/friendica_api_client.dart';
import '../auth/auth_service.dart';
import '../db/local_database.dart';
import '../media/exif_utils.dart';
import '../models/friendica_models.dart';
import '../push/unified_push_service.dart';

final localDatabaseProvider = Provider<LocalDatabase>((ref) => LocalDatabase());
final authServiceProvider = Provider<AuthService>((ref) => AuthService());

/// Active & saved accounts state.
class AccountsState {
  const AccountsState({
    this.accounts = const [],
    this.activeAccount,
    this.activeAuthHeader,
    this.initialized = false,
  });

  final List<AccountSession> accounts;
  final AccountSession? activeAccount;
  final String? activeAuthHeader;
  final bool initialized;

  bool get isLoggedIn => activeAccount != null && activeAuthHeader != null;
}

class AccountsNotifier extends Notifier<AccountsState> {
  @override
  AccountsState build() {
    Future.microtask(_loadInitial);
    return const AccountsState();
  }

  Future<void> _loadInitial() async {
    final db = ref.read(localDatabaseProvider);
    final auth = ref.read(authServiceProvider);
    final accounts = await db.getAccounts();
    final active = await db.getActiveAccount();
    String? header;
    if (active != null) {
      header = await auth.loadAuthHeader(active.id);
    }
    state = AccountsState(
      accounts: accounts,
      activeAccount: header != null ? active : null,
      activeAuthHeader: header,
      initialized: true,
    );
    if (active != null && header != null) {
      Future.microtask(() => _refreshActiveInstanceMetadata(active, header!));
    }
  }

  /// Silently refreshes Friendica server version, codename, title & character limit
  /// on app startup / account switch so server upgrades appear immediately.
  Future<void> _refreshActiveInstanceMetadata(AccountSession session, String authHeader) async {
    try {
      final client = FriendicaApiClient(
        instanceUrl: session.instanceUrl,
        authorizationHeader: authHeader,
      );
      final inst = await client.getInstanceV2();
      final current = state.activeAccount;
      if (current == null || current.id != session.id) return;

      final detectedVersion = inst.effectiveServerVersion;
      final nextVersion =
          detectedVersion.isNotEmpty ? detectedVersion : current.friendicaVersion;
      final nextCodename = inst.isFriendica
          ? (inst.friendicaCodename.isNotEmpty ? inst.friendicaCodename : current.friendicaCodename)
          : '';
      final nextTitle = inst.title.isNotEmpty ? inst.title : current.instanceTitle;
      final nextMaxChars = inst.maxCharacters > 0 ? inst.maxCharacters : current.maxCharacters;

      if (nextVersion == current.friendicaVersion &&
          nextCodename == current.friendicaCodename &&
          nextTitle == current.instanceTitle &&
          nextMaxChars == current.maxCharacters) {
        return;
      }

      final updated = AccountSession(
        id: current.id,
        instanceUrl: current.instanceUrl,
        authType: current.authType,
        username: current.username,
        displayName: current.displayName,
        acct: current.acct,
        accountId: current.accountId,
        avatarUrl: current.avatarUrl,
        instanceTitle: nextTitle,
        friendicaVersion: nextVersion,
        friendicaCodename: nextCodename,
        maxCharacters: nextMaxChars,
      );
      final db = ref.read(localDatabaseProvider);
      await db.upsertAccount(updated, setActive: true);
      final accounts = await db.getAccounts();
      if (state.activeAccount?.id == current.id) {
        state = AccountsState(
          accounts: accounts,
          activeAccount: updated,
          activeAuthHeader: state.activeAuthHeader,
          initialized: true,
        );
      }
    } catch (_) {
      // Offline / unreachable instance: keep cached server version silently
    }
  }

  Future<void> addSession(AuthResult result) async {
    final db = ref.read(localDatabaseProvider);
    await db.upsertAccount(result.session, setActive: true);
    final accounts = await db.getAccounts();
    state = AccountsState(
      accounts: accounts,
      activeAccount: result.session,
      activeAuthHeader: result.authorizationHeader,
      initialized: true,
    );
  }

  Future<void> switchAccount(String accountId) async {
    final db = ref.read(localDatabaseProvider);
    final auth = ref.read(authServiceProvider);
    await db.setActiveAccount(accountId);
    final accounts = await db.getAccounts();
    final active = accounts.firstWhere((a) => a.id == accountId);
    final header = await auth.loadAuthHeader(active.id);
    state = AccountsState(
      accounts: accounts,
      activeAccount: header != null ? active : null,
      activeAuthHeader: header,
      initialized: true,
    );
    if (header != null) {
      Future.microtask(() => _refreshActiveInstanceMetadata(active, header));
    }
  }

  Future<void> refreshActiveAccount(FriendicaAccount fresh) async {
    final current = state.activeAccount;
    if (current == null) return;
    final updated = AccountSession(
      id: current.id,
      instanceUrl: current.instanceUrl,
      authType: current.authType,
      username: fresh.username.isNotEmpty ? fresh.username : current.username,
      displayName: fresh.effectiveName,
      acct: fresh.acct.isNotEmpty ? fresh.acct : current.acct,
      accountId: fresh.id.isNotEmpty ? fresh.id : current.accountId,
      avatarUrl: fresh.avatar,
      instanceTitle: current.instanceTitle,
      friendicaVersion: current.friendicaVersion,
      friendicaCodename: current.friendicaCodename,
      maxCharacters: current.maxCharacters,
    );
    final db = ref.read(localDatabaseProvider);
    await db.upsertAccount(updated, setActive: true);
    final accounts = await db.getAccounts();
    state = AccountsState(
      accounts: accounts,
      activeAccount: updated,
      activeAuthHeader: state.activeAuthHeader,
      initialized: true,
    );
  }

  Future<void> logoutActive() async {
    final active = state.activeAccount;
    if (active == null) return;
    final db = ref.read(localDatabaseProvider);
    final auth = ref.read(authServiceProvider);
    // Cleanly remove any active UnifiedPush subscription owned by this account.
    if (UnifiedPushService.isSupportedPlatform) {
      try {
        await ref.read(unifiedPushProvider.notifier).handleAccountLogout(active.id);
      } catch (_) {}
    }
    await db.removeAccount(active.id);
    await auth.deleteAuthHeader(active.id);
    await _loadInitial();
  }
}

final accountsProvider = NotifierProvider<AccountsNotifier, AccountsState>(AccountsNotifier.new);

/// Detected capabilities of the currently active account's server (Friendica vs. Mastodon).
final serverCapabilitiesProvider = Provider<ServerCapabilities>((ref) {
  final active = ref.watch(accountsProvider.select((a) => a.activeAccount));
  return ServerCapabilities.forSession(active);
});

final apiClientProvider = Provider<FriendicaApiClient?>((ref) {
  final acc = ref.watch(accountsProvider);
  if (!acc.isLoggedIn) return null;
  return FriendicaApiClient(
    instanceUrl: acc.activeAccount!.instanceUrl,
    authorizationHeader: acc.activeAuthHeader,
  );
});

/// Cached `/api/v2/instance` metadata for the currently active account.
final instanceInfoProvider = FutureProvider<FriendicaInstance?>((ref) async {
  final client = ref.watch(apiClientProvider);
  if (client == null) return null;
  try {
    return await client.getInstanceV2();
  } catch (_) {
    return null;
  }
});

/// Server poll support and limits detected dynamically from `/api/v2/instance`
/// (`configuration.polls`). On older Friendica releases (e.g. `2026.08-rc`),
/// `max_options` is `0`, keeping poll UI read-only with a browser fallback.
final pollConfigProvider = Provider<PollServerConfig>((ref) {
  return ref.watch(instanceInfoProvider).asData?.value?.pollConfig ??
      PollServerConfig.unsupported;
});

/// Theme mode persisted in SQLite.
class ThemeModeNotifier extends Notifier<ThemeMode> {
  @override
  ThemeMode build() {
    Future.microtask(_load);
    return ThemeMode.dark;
  }

  Future<void> _load() async {
    final raw = await ref.read(localDatabaseProvider).getPref('theme_mode');
    if (raw == null || raw.isEmpty) return;
    state = switch (raw) {
      'light' => ThemeMode.light,
      'system' => ThemeMode.system,
      _ => ThemeMode.dark,
    };
  }

  Future<void> setTheme(ThemeMode mode) async {
    state = mode;
    await ref.read(localDatabaseProvider).setPref('theme_mode', mode.name);
  }
}

final themeModeProvider = NotifierProvider<ThemeModeNotifier, ThemeMode>(ThemeModeNotifier.new);

/// Accent palette persisted in SQLite.
class AppAccentNotifier extends Notifier<AppAccent> {
  @override
  AppAccent build() {
    Future.microtask(_load);
    return AppAccent.frio;
  }

  Future<void> _load() async {
    final raw = await ref.read(localDatabaseProvider).getPref('app_accent');
    if (raw != null) state = AppAccent.fromId(raw);
  }

  /// Live preview without persisting to SQLite (used for desktop hover preview).
  void preview(AppAccent accent) {
    if (state != accent) state = accent;
  }

  Future<void> setAccent(AppAccent accent) async {
    state = accent;
    await ref.read(localDatabaseProvider).setPref('app_accent', accent.id);
  }
}

final appAccentProvider = NotifierProvider<AppAccentNotifier, AppAccent>(AppAccentNotifier.new);

/// Persisted UI language override (`null` = automatic OS language detection,
/// `Locale('de')` = German, `Locale('en')` = English).
class AppLocaleNotifier extends Notifier<Locale?> {
  static const _prefKey = 'app_locale_v1';
  bool _dirty = false;

  @override
  Locale? build() {
    Future.microtask(_load);
    return null;
  }

  Future<void> _load() async {
    final raw = await ref.read(localDatabaseProvider).getPref(_prefKey);
    if (_dirty || raw == null || raw.isEmpty || raw == 'system') return;
    if (raw == 'de') {
      state = const Locale('de');
    } else if (raw == 'en') {
      state = const Locale('en');
    }
  }

  Future<void> setLocale(Locale? locale) async {
    _dirty = true;
    state = locale;
    final stored = locale == null ? 'system' : locale.languageCode;
    await ref.read(localDatabaseProvider).setPref(_prefKey, stored);
  }
}

final appLocaleProvider = NotifierProvider<AppLocaleNotifier, Locale?>(AppLocaleNotifier.new);

/// Friendica Protocol Filter (`all`, `dfrn`, `activitypub`, `at`, `diaspora`, `mail`, `feed`).
class ProtocolFilterNotifier extends Notifier<String> {
  static const _prefKey = 'protocol_filter_v1';
  bool _dirty = false;

  @override
  String build() {
    Future.microtask(_load);
    return 'all';
  }

  Future<void> _load() async {
    final raw = await ref.read(localDatabaseProvider).getPref(_prefKey);
    if (!_dirty && raw != null && raw.isNotEmpty) {
      state = raw;
    }
  }

  Future<void> set(String value) async {
    _dirty = true;
    state = value;
    await ref.read(localDatabaseProvider).setPref(_prefKey, value);
  }
}

final protocolFilterProvider =
    NotifierProvider<ProtocolFilterNotifier, String>(ProtocolFilterNotifier.new);

/// Friendica Account Type Filter (`all`, `person`, `group`, `bot`).
class AccountTypeFilterNotifier extends Notifier<String> {
  static const _prefKey = 'account_type_filter_v1';
  bool _dirty = false;

  @override
  String build() {
    Future.microtask(_load);
    return 'all';
  }

  Future<void> _load() async {
    final raw = await ref.read(localDatabaseProvider).getPref(_prefKey);
    if (!_dirty && raw != null && raw.isNotEmpty) {
      state = raw;
    }
  }

  Future<void> set(String value) async {
    _dirty = true;
    state = value;
    await ref.read(localDatabaseProvider).setPref(_prefKey, value);
  }
}

final accountTypeFilterProvider =
    NotifierProvider<AccountTypeFilterNotifier, String>(AccountTypeFilterNotifier.new);

/// Desktop Multi-Column Deck Mode toggle + persisted column list.
class DeckModeNotifier extends Notifier<bool> {
  static const _prefKey = 'deck_mode_v1';
  bool _dirty = false;

  @override
  bool build() {
    Future.microtask(_load);
    return false;
  }

  Future<void> _load() async {
    final raw = await ref.read(localDatabaseProvider).getPref(_prefKey);
    if (!_dirty && raw != null) {
      state = raw == '1' || raw == 'true';
    }
  }

  Future<void> toggle() => set(!state);

  Future<void> set(bool v) async {
    _dirty = true;
    state = v;
    await ref.read(localDatabaseProvider).setPref(_prefKey, v ? '1' : '0');
  }
}

final deckModeProvider = NotifierProvider<DeckModeNotifier, bool>(DeckModeNotifier.new);

/// Persisted toggle for 100% local OS spell checking (Windows ISpellChecker,
/// macOS NSSpellChecker, Linux Hunspell, Android/iOS OS text service).
class SpellCheckEnabledNotifier extends Notifier<bool> {
  static const _prefKey = 'spell_check_enabled_v1';
  bool _dirty = false;

  @override
  bool build() {
    Future.microtask(_load);
    return true;
  }

  Future<void> _load() async {
    final raw = await ref.read(localDatabaseProvider).getPref(_prefKey);
    if (!_dirty && raw != null) {
      state = raw == '1' || raw == 'true';
    }
  }

  Future<void> set(bool v) async {
    _dirty = true;
    state = v;
    await ref.read(localDatabaseProvider).setPref(_prefKey, v ? '1' : '0');
  }
}

final spellCheckEnabledProvider =
    NotifierProvider<SpellCheckEnabledNotifier, bool>(SpellCheckEnabledNotifier.new);

class DeckColumnsNotifier extends Notifier<List<TimelineSpec>> {
  static const _prefKey = 'deck_columns_v1';
  static const _defaults = [
    TimelineSpec(kind: 'home', title: 'Netzwerk'),
    TimelineSpec(kind: 'local', title: 'Lokale Community'),
    TimelineSpec(kind: 'personal', title: 'Persönlich'),
  ];
  bool _dirty = false;

  @override
  List<TimelineSpec> build() {
    Future.microtask(_load);
    return _defaults;
  }

  Future<void> _load() async {
    final raw = await ref.read(localDatabaseProvider).getPref(_prefKey);
    if (_dirty || raw == null || raw.isEmpty) return;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is List) {
        final cols = decoded
            .whereType<Map<String, dynamic>>()
            .map(TimelineSpec.fromJson)
            .where((c) => c.kind.isNotEmpty)
            .toList();
        if (cols.isNotEmpty) {
          state = cols;
        }
      }
    } catch (_) {}
  }

  Future<void> _persist(List<TimelineSpec> cols) async {
    await ref
        .read(localDatabaseProvider)
        .setPref(_prefKey, jsonEncode(cols.map((c) => c.toJson()).toList()));
  }

  Future<void> addColumn(TimelineSpec spec) async {
    if (state.contains(spec)) return;
    _dirty = true;
    final next = [...state, spec];
    state = next;
    await _persist(next);
  }

  Future<void> removeAt(int index) async {
    if (state.length <= 1 || index < 0 || index >= state.length) return;
    _dirty = true;
    final next = List<TimelineSpec>.from(state)..removeAt(index);
    state = next;
    await _persist(next);
  }

  /// Pure reordering helper moving the column at [oldIndex] directly to
  /// target index [newIndex] (`0 .. columns.length - 1`, matching Flutter's
  /// `ReorderableListView.onReorderItem` semantics).
  static List<TimelineSpec> moveList(
    List<TimelineSpec> columns,
    int oldIndex,
    int newIndex,
  ) {
    if (columns.length <= 1 ||
        oldIndex < 0 ||
        oldIndex >= columns.length ||
        newIndex < 0 ||
        newIndex >= columns.length ||
        oldIndex == newIndex) {
      return columns;
    }
    final next = List<TimelineSpec>.from(columns);
    final moved = next.removeAt(oldIndex);
    next.insert(newIndex, moved);
    return next;
  }

  Future<void> moveColumn(int index, int delta) => moveTo(index, index + delta);

  Future<void> moveTo(int oldIndex, int newIndex) async {
    final next = moveList(state, oldIndex, newIndex);
    if (identical(next, state)) return;
    _dirty = true;
    state = next;
    await _persist(next);
  }
}

final deckColumnsProvider =
    NotifierProvider<DeckColumnsNotifier, List<TimelineSpec>>(DeckColumnsNotifier.new);

/// Persistent user-customizable sidebar group & item ordering.
class SidebarLayoutConfig {
  const SidebarLayoutConfig({
    required this.groupOrder,
    required this.itemOrders,
  });

  static const defaultGroupOrder = <String>[
    'streams',
    'communication',
    'collections',
    'tools',
    'filters',
  ];

  static const defaultItemOrders = <String, List<String>>{
    'streams': ['home', 'local', 'federated', 'deck'],
    'communication': ['notifications', 'messages', 'xmpp'],
    'collections': ['circles', 'groups', 'channels', 'hashtags'],
    'tools': ['photos', 'events', 'contacts', 'search', 'settings'],
    'filters': ['protocols', 'account_types'],
  };

  static const defaults = SidebarLayoutConfig(
    groupOrder: defaultGroupOrder,
    itemOrders: defaultItemOrders,
  );

  final List<String> groupOrder;
  final Map<String, List<String>> itemOrders;

  List<String> itemsFor(String groupId) {
    final fallback = defaultItemOrders[groupId] ?? const <String>[];
    return _normalizeOrder(itemOrders[groupId] ?? fallback, fallback);
  }

  /// Reorders top-level groups using already-adjusted target index (matching
  /// Flutter's `ReorderableListView.onReorderItem`).
  SidebarLayoutConfig reorderGroup(int oldIndex, int newIndex) {
    final next = List<String>.from(groupOrder);
    if (oldIndex < 0 || oldIndex >= next.length) return this;
    final target = newIndex.clamp(0, next.length - 1);
    if (target == oldIndex) return this;
    final moved = next.removeAt(oldIndex);
    next.insert(target, moved);
    return SidebarLayoutConfig(groupOrder: next, itemOrders: itemOrders);
  }

  SidebarLayoutConfig moveGroup(String groupId, int delta) {
    final idx = groupOrder.indexOf(groupId);
    if (idx < 0) return this;
    final target = (idx + delta).clamp(0, groupOrder.length - 1);
    if (target == idx) return this;
    final next = List<String>.from(groupOrder);
    final moved = next.removeAt(idx);
    next.insert(target, moved);
    return SidebarLayoutConfig(groupOrder: next, itemOrders: itemOrders);
  }

  /// Reorders an item inside [groupId] using already-adjusted visible index
  /// (matching Flutter's `ReorderableListView.onReorderItem`).
  SidebarLayoutConfig reorderItem(
    String groupId,
    List<String> visibleIds,
    int oldVisibleIndex,
    int newVisibleIndex,
  ) {
    if (oldVisibleIndex < 0 || oldVisibleIndex >= visibleIds.length) return this;
    final targetVisible = newVisibleIndex.clamp(0, visibleIds.length - 1);
    if (targetVisible == oldVisibleIndex) return this;

    final movedId = visibleIds[oldVisibleIndex];
    final anchorId = visibleIds[targetVisible];
    final full = List<String>.from(itemsFor(groupId));
    final fromIdx = full.indexOf(movedId);
    final toIdx = full.indexOf(anchorId);
    if (fromIdx < 0 || toIdx < 0) return this;
    full.removeAt(fromIdx);
    full.insert(toIdx, movedId);

    return SidebarLayoutConfig(
      groupOrder: groupOrder,
      itemOrders: {...itemOrders, groupId: full},
    );
  }

  SidebarLayoutConfig moveItem(
    String groupId,
    List<String> visibleIds,
    String itemId,
    int delta,
  ) {
    final idx = visibleIds.indexOf(itemId);
    if (idx < 0) return this;
    final target = (idx + delta).clamp(0, visibleIds.length - 1);
    if (target == idx) return this;
    final anchorId = visibleIds[target];
    final full = List<String>.from(itemsFor(groupId));
    final fromIdx = full.indexOf(itemId);
    final toIdx = full.indexOf(anchorId);
    if (fromIdx < 0 || toIdx < 0) return this;
    full.removeAt(fromIdx);
    full.insert(toIdx, itemId);
    return SidebarLayoutConfig(
      groupOrder: groupOrder,
      itemOrders: {...itemOrders, groupId: full},
    );
  }

  Map<String, dynamic> toJson() => {
        'groupOrder': groupOrder,
        'itemOrders': itemOrders,
      };

  factory SidebarLayoutConfig.fromJson(Map<String, dynamic> json) {
    final rawGroups = (json['groupOrder'] as List<dynamic>? ?? const [])
        .map((e) => e.toString())
        .toList();
    final normalizedGroups = _normalizeOrder(rawGroups, defaultGroupOrder);

    final rawItems = json['itemOrders'] as Map<String, dynamic>? ?? const {};
    final normalizedItems = <String, List<String>>{};
    for (final entry in defaultItemOrders.entries) {
      final saved = (rawItems[entry.key] as List<dynamic>? ?? const [])
          .map((e) => e.toString())
          .toList();
      normalizedItems[entry.key] = _normalizeOrder(saved, entry.value);
    }

    return SidebarLayoutConfig(
      groupOrder: normalizedGroups,
      itemOrders: normalizedItems,
    );
  }

  static List<String> _normalizeOrder(List<String> saved, List<String> canonical) {
    final allowed = canonical.toSet();
    final out = <String>[];
    for (final id in saved) {
      if (allowed.contains(id) && !out.contains(id)) {
        out.add(id);
      }
    }
    for (final id in canonical) {
      if (!out.contains(id)) {
        out.add(id);
      }
    }
    return out;
  }
}

class SidebarLayoutNotifier extends Notifier<SidebarLayoutConfig> {
  static const _prefKey = 'sidebar_layout_v1';
  bool _dirty = false;

  @override
  SidebarLayoutConfig build() {
    Future.microtask(_load);
    return SidebarLayoutConfig.defaults;
  }

  Future<void> _load() async {
    final raw = await ref.read(localDatabaseProvider).getPref(_prefKey);
    if (_dirty || raw == null || raw.isEmpty) return;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is Map<String, dynamic>) {
        state = SidebarLayoutConfig.fromJson(decoded);
      }
    } catch (_) {}
  }

  Future<void> _save(SidebarLayoutConfig next) async {
    _dirty = true;
    state = next;
    await ref.read(localDatabaseProvider).setPref(_prefKey, jsonEncode(next.toJson()));
  }

  Future<void> reorderGroup(int oldIndex, int newIndex) =>
      _save(state.reorderGroup(oldIndex, newIndex));

  Future<void> moveGroup(String groupId, int delta) => _save(state.moveGroup(groupId, delta));

  Future<void> reorderItem(
    String groupId,
    List<String> visibleIds,
    int oldIndex,
    int newIndex,
  ) =>
      _save(state.reorderItem(groupId, visibleIds, oldIndex, newIndex));

  Future<void> moveItem(
    String groupId,
    List<String> visibleIds,
    String itemId,
    int delta,
  ) =>
      _save(state.moveItem(groupId, visibleIds, itemId, delta));

  Future<void> reset() => _save(SidebarLayoutConfig.defaults);
}

final sidebarLayoutProvider =
    NotifierProvider<SidebarLayoutNotifier, SidebarLayoutConfig>(SidebarLayoutNotifier.new);

final followedTagsProvider = FutureProvider<List<String>>((ref) async {
  final client = ref.watch(apiClientProvider);
  if (client == null) return const [];
  try {
    return await client.getFollowedTags();
  } catch (_) {
    return const [];
  }
});

/// Global default Friendica timeline sort order (defaults to native `commented`!).
class TimelineOrderNotifier extends Notifier<TimelineOrder> {
  @override
  TimelineOrder build() {
    Future.microtask(_load);
    return TimelineOrder.commented;
  }

  Future<void> _load() async {
    final raw = await ref.read(localDatabaseProvider).getPref('timeline_order');
    if (raw != null) {
      state = TimelineOrder.fromApiValue(raw);
    }
  }

  Future<void> setOrder(TimelineOrder order) async {
    state = order;
    await ref.read(localDatabaseProvider).setPref('timeline_order', order.apiValue);
  }
}

final timelineOrderProvider =
    NotifierProvider<TimelineOrderNotifier, TimelineOrder>(TimelineOrderNotifier.new);

/// Persisted photo upload metadata privacy mode (default: strip GPS while keeping
/// photographic camera EXIF intact; works on Friendica & Mastodon uploads).
class ExifStripModeNotifier extends Notifier<ExifStripMode> {
  static const _prefKey = 'exif_strip_mode_v1';
  bool _dirty = false;

  @override
  ExifStripMode build() {
    Future.microtask(_load);
    return ExifStripMode.gpsOnly;
  }

  Future<void> _load() async {
    final raw = await ref.read(localDatabaseProvider).getPref(_prefKey);
    if (_dirty || raw == null || raw.isEmpty) return;
    state = switch (raw) {
      'none' => ExifStripMode.none,
      'all' => ExifStripMode.all,
      _ => ExifStripMode.gpsOnly,
    };
  }

  Future<void> setMode(ExifStripMode mode) async {
    _dirty = true;
    state = mode;
    await ref.read(localDatabaseProvider).setPref(_prefKey, mode.name);
  }
}

final exifStripModeProvider =
    NotifierProvider<ExifStripModeNotifier, ExifStripMode>(ExifStripModeNotifier.new);

/// Persisted preference: automatically append GPS-free camera EXIF summary
/// (camera, lens, focal length, aperture, shutter, ISO) to photo descriptions on upload.
class AppendCameraExifNotifier extends Notifier<bool> {
  static const _prefKey = 'append_camera_exif_v1';
  bool _dirty = false;

  @override
  bool build() {
    Future.microtask(_load);
    return false;
  }

  Future<void> _load() async {
    final raw = await ref.read(localDatabaseProvider).getPref(_prefKey);
    if (_dirty || raw == null || raw.isEmpty) return;
    state = raw == '1' || raw == 'true';
  }

  Future<void> setEnabled(bool enabled) async {
    _dirty = true;
    state = enabled;
    await ref.read(localDatabaseProvider).setPref(_prefKey, enabled ? '1' : '0');
  }
}

final appendCameraExifProvider =
    NotifierProvider<AppendCameraExifNotifier, bool>(AppendCameraExifNotifier.new);

/// Persisted global UI text scale multiplier (0.85 .. 1.30, default 1.0).
class TextScaleNotifier extends Notifier<double> {
  static const _prefKey = 'text_scale_v1';
  static const double minScale = 0.85;
  static const double maxScale = 1.50;
  static const double step = 0.05;
  bool _dirty = false;

  @override
  double build() {
    Future.microtask(_load);
    return 1.0;
  }

  Future<void> _load() async {
    final raw = await ref.read(localDatabaseProvider).getPref(_prefKey);
    if (_dirty || raw == null || raw.isEmpty) return;
    final parsed = double.tryParse(raw);
    if (parsed != null) {
      state = parsed.clamp(minScale, maxScale);
    }
  }

  Future<double> setScale(double scale) async {
    _dirty = true;
    final clamped = (scale.clamp(minScale, maxScale) * 20).round() / 20.0;
    state = clamped;
    await ref.read(localDatabaseProvider).setPref(_prefKey, clamped.toStringAsFixed(2));
    return clamped;
  }

  Future<double> stepBy(double delta) => setScale(state + delta);

  Future<double> reset() => setScale(1.0);
}

final textScaleProvider =
    NotifierProvider<TextScaleNotifier, double>(TextScaleNotifier.new);

/// Individual reorderable items in the secondary stream sub-bar.
enum StreamSubBarItem {
  sort,
  personal,
  bookmarks,
  media,
  threads,
}

/// Persisted visibility, item toggles & display order for the secondary stream
/// sub-bar directly beneath the timeline header (`Aktivität / Empfangen /
/// Erstellt / Persönlich / Lesezeichen / Medien / Threads`).
class StreamSubBarConfig {
  static const List<StreamSubBarItem> defaultOrder = [
    StreamSubBarItem.sort,
    StreamSubBarItem.personal,
    StreamSubBarItem.bookmarks,
    StreamSubBarItem.media,
    StreamSubBarItem.threads,
  ];

  const StreamSubBarConfig({
    this.visible = true,
    this.showSortTabs = true,
    this.showPersonalTab = true,
    this.showBookmarksTab = true,
    this.showMediaFilter = true,
    this.showThreadsFilter = true,
    this.itemOrder = defaultOrder,
  });

  final bool visible;
  final bool showSortTabs;
  final bool showPersonalTab;
  final bool showBookmarksTab;
  final bool showMediaFilter;
  final bool showThreadsFilter;
  final List<StreamSubBarItem> itemOrder;

  bool get hasAnyItems =>
      showSortTabs ||
      showPersonalTab ||
      showBookmarksTab ||
      showMediaFilter ||
      showThreadsFilter;

  bool get isDefaultOrder {
    if (itemOrder.length != defaultOrder.length) return false;
    for (int i = 0; i < defaultOrder.length; i++) {
      if (itemOrder[i] != defaultOrder[i]) return false;
    }
    return true;
  }

  bool isItemVisible(StreamSubBarItem item) => switch (item) {
        StreamSubBarItem.sort => showSortTabs,
        StreamSubBarItem.personal => showPersonalTab,
        StreamSubBarItem.bookmarks => showBookmarksTab,
        StreamSubBarItem.media => showMediaFilter,
        StreamSubBarItem.threads => showThreadsFilter,
      };

  StreamSubBarConfig withItemVisible(StreamSubBarItem item, bool value) =>
      switch (item) {
        StreamSubBarItem.sort => copyWith(showSortTabs: value),
        StreamSubBarItem.personal => copyWith(showPersonalTab: value),
        StreamSubBarItem.bookmarks => copyWith(showBookmarksTab: value),
        StreamSubBarItem.media => copyWith(showMediaFilter: value),
        StreamSubBarItem.threads => copyWith(showThreadsFilter: value),
      };

  /// Reorders an item from [oldIndex] to [newIndex] (0..length-1 semantics,
  /// matching Flutter's `ReorderableListView.onReorderItem`).
  StreamSubBarConfig reorderItem(int oldIndex, int newIndex) {
    final normalized = normalizeOrder(itemOrder);
    if (oldIndex < 0 ||
        oldIndex >= normalized.length ||
        newIndex < 0 ||
        newIndex >= normalized.length ||
        oldIndex == newIndex) {
      return this;
    }
    final next = List<StreamSubBarItem>.from(normalized);
    final moved = next.removeAt(oldIndex);
    next.insert(newIndex, moved);
    return copyWith(itemOrder: next);
  }

  static List<StreamSubBarItem> normalizeOrder(Iterable<StreamSubBarItem> raw) {
    final out = <StreamSubBarItem>[];
    for (final item in raw) {
      if (!out.contains(item)) out.add(item);
    }
    for (final item in defaultOrder) {
      if (!out.contains(item)) out.add(item);
    }
    return List.unmodifiable(out);
  }

  StreamSubBarConfig copyWith({
    bool? visible,
    bool? showSortTabs,
    bool? showPersonalTab,
    bool? showBookmarksTab,
    bool? showMediaFilter,
    bool? showThreadsFilter,
    List<StreamSubBarItem>? itemOrder,
  }) =>
      StreamSubBarConfig(
        visible: visible ?? this.visible,
        showSortTabs: showSortTabs ?? this.showSortTabs,
        showPersonalTab: showPersonalTab ?? this.showPersonalTab,
        showBookmarksTab: showBookmarksTab ?? this.showBookmarksTab,
        showMediaFilter: showMediaFilter ?? this.showMediaFilter,
        showThreadsFilter: showThreadsFilter ?? this.showThreadsFilter,
        itemOrder:
            itemOrder != null ? normalizeOrder(itemOrder) : this.itemOrder,
      );

  Map<String, dynamic> toJson() => {
        'visible': visible,
        'showSortTabs': showSortTabs,
        'showPersonalTab': showPersonalTab,
        'showBookmarksTab': showBookmarksTab,
        'showMediaFilter': showMediaFilter,
        'showThreadsFilter': showThreadsFilter,
        'itemOrder': itemOrder.map((e) => e.name).toList(),
      };

  factory StreamSubBarConfig.fromJson(Map<String, dynamic> json) {
    final rawOrder = json['itemOrder'];
    final parsedOrder = <StreamSubBarItem>[];
    if (rawOrder is List) {
      for (final entry in rawOrder) {
        final name = entry?.toString();
        for (final candidate in StreamSubBarItem.values) {
          if (candidate.name == name) {
            parsedOrder.add(candidate);
            break;
          }
        }
      }
    }
    return StreamSubBarConfig(
      visible: json['visible'] as bool? ?? true,
      showSortTabs: json['showSortTabs'] as bool? ?? true,
      showPersonalTab: json['showPersonalTab'] as bool? ?? true,
      showBookmarksTab: json['showBookmarksTab'] as bool? ?? true,
      showMediaFilter: json['showMediaFilter'] as bool? ?? true,
      showThreadsFilter: json['showThreadsFilter'] as bool? ?? true,
      itemOrder: normalizeOrder(parsedOrder),
    );
  }
}

class StreamSubBarConfigNotifier extends Notifier<StreamSubBarConfig> {
  static const _prefKey = 'stream_sub_bar_config_v1';
  bool _dirty = false;

  @override
  StreamSubBarConfig build() {
    Future.microtask(_load);
    return const StreamSubBarConfig();
  }

  Future<void> _load() async {
    final raw = await ref.read(localDatabaseProvider).getPref(_prefKey);
    if (_dirty || raw == null || raw.isEmpty) return;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is Map<String, dynamic>) {
        state = StreamSubBarConfig.fromJson(decoded);
      }
    } catch (_) {}
  }

  Future<void> update(StreamSubBarConfig next) async {
    _dirty = true;
    state = next;
    await ref.read(localDatabaseProvider).setPref(_prefKey, jsonEncode(next.toJson()));
  }

  Future<void> toggleVisible() => update(state.copyWith(visible: !state.visible));
}

final streamSubBarConfigProvider =
    NotifierProvider<StreamSubBarConfigNotifier, StreamSubBarConfig>(
  StreamSubBarConfigNotifier.new,
);

/// Custom server emojis for the active Friendica/Mastodon instance.
final customEmojisProvider =
    FutureProvider<List<({String shortcode, String url, String category})>>((ref) async {
  final client = ref.watch(apiClientProvider);
  if (client == null) return const [];
  return client.getCustomEmojis();
});

/// Recently used emojis persisted in SQLite.
class RecentEmojisNotifier extends Notifier<List<String>> {
  static const _prefKey = 'recent_emojis_v1';
  static const _maxItems = 24;

  @override
  List<String> build() {
    Future.microtask(_load);
    return const ['👍', '❤️', '😂', '🎉', '🙏', '🔥', '😍', '😊', '🤔', '👏', '😎', '🚀'];
  }

  Future<void> _load() async {
    final raw = await ref.read(localDatabaseProvider).getPref(_prefKey);
    if (raw == null || raw.isEmpty) return;
    try {
      final decoded = (jsonDecode(raw) as List<dynamic>).map((e) => e.toString()).toList();
      if (decoded.isNotEmpty) state = decoded;
    } catch (_) {}
  }

  Future<void> record(String emoji) async {
    final clean = emoji.trim();
    if (clean.isEmpty) return;
    final next = [clean, ...state.where((e) => e != clean)].take(_maxItems).toList();
    state = next;
    await ref.read(localDatabaseProvider).setPref(_prefKey, jsonEncode(next));
  }
}

final recentEmojisProvider =
    NotifierProvider<RecentEmojisNotifier, List<String>>(RecentEmojisNotifier.new);

/// Local client-side filter rules (closing Friendica's missing /api/v2/filters API).
class LocalFiltersNotifier extends Notifier<List<LocalFilterRule>> {
  @override
  List<LocalFilterRule> build() {
    Future.microtask(_load);
    return const [];
  }

  Future<void> _load() async {
    state = await ref.read(localDatabaseProvider).getLocalFilters();
  }

  Future<void> addOrUpdate(LocalFilterRule rule) async {
    await ref.read(localDatabaseProvider).saveLocalFilter(rule);
    await _load();
  }

  Future<void> remove(String id) async {
    await ref.read(localDatabaseProvider).deleteLocalFilter(id);
    await _load();
  }
}

final localFiltersProvider =
    NotifierProvider<LocalFiltersNotifier, List<LocalFilterRule>>(LocalFiltersNotifier.new);

/// Friendica 4-Way ACL Privacy Presets.
class PrivacyPresetsNotifier extends Notifier<List<PrivacyPreset>> {
  @override
  List<PrivacyPreset> build() {
    Future.microtask(_load);
    return const [];
  }

  Future<void> _load() async {
    state = await ref.read(localDatabaseProvider).getPrivacyPresets();
  }

  Future<void> save(PrivacyPreset preset) async {
    await ref.read(localDatabaseProvider).savePrivacyPreset(preset);
    await _load();
  }

  Future<void> remove(String id) async {
    await ref.read(localDatabaseProvider).deletePrivacyPreset(id);
    await _load();
  }
}

final privacyPresetsProvider =
    NotifierProvider<PrivacyPresetsNotifier, List<PrivacyPreset>>(PrivacyPresetsNotifier.new);

/// Offline Drafts for the active account.
class DraftsNotifier extends Notifier<List<PostDraft>> {
  @override
  List<PostDraft> build() {
    final acc = ref.watch(accountsProvider).activeAccount;
    if (acc != null) {
      Future.microtask(() => _load(acc.id));
    }
    return const [];
  }

  Future<void> _load(String accountId) async {
    state = await ref.read(localDatabaseProvider).getDrafts(accountId);
  }

  Future<void> save(PostDraft draft) async {
    await ref.read(localDatabaseProvider).saveDraft(draft);
    await _load(draft.accountId);
  }

  Future<void> remove(String id) async {
    final acc = ref.read(accountsProvider).activeAccount;
    await ref.read(localDatabaseProvider).deleteDraft(id);
    if (acc != null) await _load(acc.id);
  }
}

final draftsProvider = NotifierProvider<DraftsNotifier, List<PostDraft>>(DraftsNotifier.new);

/// Lists from `/api/v1/lists` grouped cleanly into Circles, Channels, and Forums.
final listsProvider = FutureProvider<List<FriendicaList>>((ref) async {
  final client = ref.watch(apiClientProvider);
  if (client == null) return const [];
  return client.getLists();
});

/// Full Circles with contacts from `/api/friendica/circle_show` (Friendica-only).
final circlesWithMembersProvider = FutureProvider<List<FriendicaCircle>>((ref) async {
  final caps = ref.watch(serverCapabilitiesProvider);
  if (!caps.supportsCirclesAndAcl) return const [];
  final client = ref.watch(apiClientProvider);
  if (client == null) return const [];
  return client.getCirclesWithMembers();
});

/// Cached followed contacts (people + forums/groups) for instant `@` and `!` mention autocomplete.
final mentionContactsProvider = FutureProvider<List<FriendicaAccount>>((ref) async {
  final client = ref.watch(apiClientProvider);
  final active = ref.watch(accountsProvider).activeAccount;
  if (client == null || active == null) return const [];
  String accountId = active.accountId;
  if (accountId.isEmpty) {
    try {
      accountId = (await client.verifyCredentials()).id;
    } catch (_) {
      return const [];
    }
  }
  try {
    return await client.getAllFollowing(accountId, maxPages: 10);
  } catch (_) {
    return const [];
  }
});

/// Unread notification badge count from `/api/friendica/notification` (`seen == 0`),
/// falling back to Mastodon's `/api/v1/notifications/unread_count` or summary.
final unreadNotificationCountProvider = FutureProvider<int>((ref) async {
  final client = ref.watch(apiClientProvider);
  if (client == null) return 0;
  final caps = ref.watch(serverCapabilitiesProvider);
  try {
    return await client.getUnreadNotificationCount(isFriendica: caps.isFriendica);
  } catch (_) {
    return 0;
  }
});

/// Unread incoming Direct Messages badge count (Friendica-only) coupled directly
/// with `cachedDirectMessagesProvider`:
///
/// - When the background badge poll runs, it performs a lightweight `since_id`
///   delta fetch and merges any new messages straight into RAM + SQLite.
/// - As a result, whenever the badge lights up, the new DM is already cached
///   (and appears live if `MessagesView` is currently open — no manual sync needed).
class UnreadDmCountNotifier extends AsyncNotifier<int> {
  @override
  Future<int> build() async {
    final caps = ref.watch(serverCapabilitiesProvider);
    if (!caps.supportsDirectMessages) return 0;
    final client = ref.watch(apiClientProvider);
    if (client == null) return 0;

    final myUser = ref.read(accountsProvider).activeAccount?.username ?? '';
    final cacheNotifier = ref.read(cachedDirectMessagesProvider.notifier);

    try {
      await cacheNotifier.ensureHydrated();
      final before = ref.read(cachedDirectMessagesProvider);

      if (before.highestId > 0) {
        // Fast delta sync: returns [] in ~20 ms when no new DMs exist,
        // or returns the full new messages to cache immediately.
        final delta = await client.getDirectMessages(
          count: 40,
          sinceId: before.highestId,
        );
        if (delta.isNotEmpty) {
          cacheNotifier.mergeMessages(delta, isInboxBatch: true);
        }

        final after = ref.read(cachedDirectMessagesProvider);
        final localUnseen = after.countUnreadFor(myUser);

        // If we still show unread locally and no new delta arrived, reconcile
        // once with the server in case the user read the DM on another device.
        if (localUnseen > 0 && delta.isEmpty) {
          final serverUnseen = await client.getUnreadDirectMessageCount();
          if (serverUnseen == 0) {
            final staleUnreadIds = after.messages
                .where((m) => !m.seen && m.senderScreenName.toLowerCase() != myUser.toLowerCase())
                .map((m) => m.id)
                .toList();
            if (staleUnreadIds.isNotEmpty) {
              cacheNotifier.markSeenLocally(staleUnreadIds);
            }
          }
          return serverUnseen;
        }
        return localUnseen;
      } else {
        // Cold start (no DMs in SQLite yet): pre-warm cache with compact top page
        // so opening Private Messages later is instantaneous.
        final initial = await client.getDirectMessages(count: 35, page: 1);
        if (initial.isNotEmpty) {
          cacheNotifier.mergeMessages(initial, isInboxBatch: true);
        }
        return ref.read(cachedDirectMessagesProvider).countUnreadFor(myUser);
      }
    } catch (_) {
      return ref.read(cachedDirectMessagesProvider).countUnreadFor(myUser);
    }
  }

  /// Updates the unread DM badge immediately from already-loaded DM state
  /// without firing an extra HTTP request.
  void setLocalCount(int count) {
    state = AsyncData(count < 0 ? 0 : count);
  }
}

final unreadDmCountProvider =
    AsyncNotifierProvider<UnreadDmCountNotifier, int>(UnreadDmCountNotifier.new);

/// Persistent + in-memory cache of Direct Messages per active account so
/// opening or returning to Private Messages renders instantaneously while
/// delta-syncing (`since_id`) quietly in the background.
class CachedDirectMessagesState {
  const CachedDirectMessagesState({
    this.messages = const [],
    this.fetchedThreadUris = const {},
    this.threadHasMore = const {},
    this.oldestInboxId = 0,
    this.hydratedFromDisk = false,
  });

  final List<FriendicaDirectMessage> messages;

  /// Conversation `parentUri`s whose initial server history page has already
  /// been fetched in this session (prevents redundant fetches on tab/chat switch).
  final Set<String> fetchedThreadUris;

  /// Conversation `parentUri` -> whether older messages may still exist on the server.
  final Map<String, bool> threadHasMore;

  /// Lowest message ID seen via the inbox list (`/api/direct_messages/all`),
  /// tracked separately from deep single-conversation fetches for accurate sidebar pagination.
  final int oldestInboxId;

  final bool hydratedFromDisk;

  int get highestId {
    int maxId = 0;
    for (final m in messages) {
      if (m.id > maxId) maxId = m.id;
    }
    return maxId;
  }

  /// Counts incoming unread messages relative to [myUsername].
  int countUnreadFor(String myUsername) {
    final me = myUsername.trim().toLowerCase();
    int unseen = 0;
    for (final m in messages) {
      if (!m.seen && m.senderScreenName.toLowerCase() != me) {
        unseen++;
      }
    }
    return unseen;
  }

  CachedDirectMessagesState copyWith({
    List<FriendicaDirectMessage>? messages,
    Set<String>? fetchedThreadUris,
    Map<String, bool>? threadHasMore,
    int? oldestInboxId,
    bool? hydratedFromDisk,
  }) =>
      CachedDirectMessagesState(
        messages: messages ?? this.messages,
        fetchedThreadUris: fetchedThreadUris ?? this.fetchedThreadUris,
        threadHasMore: threadHasMore ?? this.threadHasMore,
        oldestInboxId: oldestInboxId ?? this.oldestInboxId,
        hydratedFromDisk: hydratedFromDisk ?? this.hydratedFromDisk,
      );
}

class CachedDirectMessagesNotifier extends Notifier<CachedDirectMessagesState> {
  String _accountId = '';
  Future<void>? _hydrateFuture;

  @override
  CachedDirectMessagesState build() {
    _accountId = ref.watch(accountsProvider.select((a) => a.activeAccount?.id)) ?? '';
    _hydrateFuture = null;
    return const CachedDirectMessagesState();
  }

  /// Hydrates cached DMs from SQLite once per active account (typically <5 ms).
  Future<void> ensureHydrated() {
    if (state.hydratedFromDisk || _accountId.isEmpty) {
      return Future.value();
    }
    return _hydrateFuture ??= _hydrateFromDisk(_accountId);
  }

  Future<void> _hydrateFromDisk(String accountId) async {
    try {
      final disk = await ref
          .read(localDatabaseProvider)
          .loadCachedDirectMessages(accountId, limit: 500);
      if (accountId != _accountId) return;
      if (disk.isEmpty) {
        state = state.copyWith(hydratedFromDisk: true);
        return;
      }
      // Keep any newer in-memory messages taking precedence over disk copies.
      final byId = <int, FriendicaDirectMessage>{
        for (final m in disk) m.id: m,
        for (final m in state.messages) m.id: m,
      };
      final merged = byId.values.toList()..sort((a, b) => b.id.compareTo(a.id));
      final computedOldest = state.oldestInboxId > 0
          ? state.oldestInboxId
          : merged.last.id;
      state = state.copyWith(
        messages: merged,
        oldestInboxId: computedOldest,
        hydratedFromDisk: true,
      );
    } catch (_) {
      if (accountId == _accountId) {
        state = state.copyWith(hydratedFromDisk: true);
      }
    }
  }

  /// Merges incoming messages (delta sync, pagination, conversation fetch, or
  /// newly sent DM) into memory and persists them to SQLite.
  void mergeMessages(
    List<FriendicaDirectMessage> incoming, {
    bool isInboxBatch = false,
    String? fetchedThreadUri,
    bool? threadHasMore,
  }) {
    final accountId = _accountId;
    final byId = <int, FriendicaDirectMessage>{
      for (final m in state.messages) m.id: m,
      for (final m in incoming) m.id: m,
    };
    final merged = byId.values.toList()..sort((a, b) => b.id.compareTo(a.id));

    int nextOldestInbox = state.oldestInboxId;
    if (isInboxBatch && incoming.isNotEmpty) {
      final batchMin = incoming.fold<int>(
        incoming.first.id,
        (prev, m) => m.id < prev ? m.id : prev,
      );
      if (nextOldestInbox == 0 || batchMin < nextOldestInbox) {
        nextOldestInbox = batchMin;
      }
    }

    final nextFetched = fetchedThreadUri != null && fetchedThreadUri.isNotEmpty
        ? {...state.fetchedThreadUris, fetchedThreadUri}
        : state.fetchedThreadUris;
    final nextHasMore = (fetchedThreadUri != null &&
            fetchedThreadUri.isNotEmpty &&
            threadHasMore != null)
        ? {...state.threadHasMore, fetchedThreadUri: threadHasMore}
        : state.threadHasMore;

    state = state.copyWith(
      messages: merged,
      fetchedThreadUris: nextFetched,
      threadHasMore: nextHasMore,
      oldestInboxId: nextOldestInbox,
    );

    if (accountId.isNotEmpty && incoming.isNotEmpty) {
      unawaited(
        ref.read(localDatabaseProvider).upsertDirectMessages(accountId, incoming),
      );
    }
  }

  /// Reconciles a manual full top-page refresh: updates all returned messages
  /// and prunes messages inside the returned ID window that were deleted on
  /// another device.
  void reconcileTopWindow(List<FriendicaDirectMessage> latestPage) {
    final accountId = _accountId;
    if (latestPage.isEmpty) {
      state = state.copyWith(messages: const [], oldestInboxId: 0);
      return;
    }
    int minId = latestPage.first.id;
    int maxId = latestPage.first.id;
    final keepIds = <int>{};
    for (final m in latestPage) {
      if (m.id < minId) minId = m.id;
      if (m.id > maxId) maxId = m.id;
      keepIds.add(m.id);
    }

    final byId = <int, FriendicaDirectMessage>{};
    for (final m in state.messages) {
      // Keep older cached messages outside the refreshed top window,
      // and keep messages inside the window only if still present on server.
      if (m.id < minId || keepIds.contains(m.id)) {
        byId[m.id] = m;
      }
    }
    for (final m in latestPage) {
      byId[m.id] = m;
    }
    final merged = byId.values.toList()..sort((a, b) => b.id.compareTo(a.id));
    final nextOldestInbox =
        state.oldestInboxId == 0 ? minId : (minId < state.oldestInboxId ? minId : state.oldestInboxId);

    state = state.copyWith(
      messages: merged,
      oldestInboxId: nextOldestInbox,
    );

    if (accountId.isNotEmpty) {
      final db = ref.read(localDatabaseProvider);
      unawaited(db.upsertDirectMessages(accountId, latestPage));
      unawaited(
        db.pruneMissingDirectMessagesInRange(
          accountId,
          minId: minId,
          maxId: maxId,
          keepIds: keepIds,
        ),
      );
    }
  }

  void markSeenLocally(Iterable<int> ids) {
    final idSet = ids.toSet();
    if (idSet.isEmpty) return;
    final accountId = _accountId;
    final updated = <FriendicaDirectMessage>[];
    final nextList = state.messages.map((m) {
      if (idSet.contains(m.id) && !m.seen) {
        final seenMsg = m.copyWith(seen: true);
        updated.add(seenMsg);
        return seenMsg;
      }
      return m;
    }).toList();
    if (updated.isEmpty) return;
    state = state.copyWith(messages: nextList);
    if (accountId.isNotEmpty) {
      unawaited(
        ref.read(localDatabaseProvider).upsertDirectMessages(accountId, updated),
      );
    }
  }

  void removeMessages(Iterable<int> ids) {
    final idSet = ids.toSet();
    if (idSet.isEmpty) return;
    final accountId = _accountId;
    final nextList = state.messages.where((m) => !idSet.contains(m.id)).toList();
    state = state.copyWith(messages: nextList);
    if (accountId.isNotEmpty) {
      unawaited(
        ref.read(localDatabaseProvider).deleteCachedDirectMessages(accountId, idSet),
      );
    }
  }
}

final cachedDirectMessagesProvider =
    NotifierProvider<CachedDirectMessagesNotifier, CachedDirectMessagesState>(
  CachedDirectMessagesNotifier.new,
);

/// Persistent per-conversation message drafts (Private Messages, XMPP chats,
/// and Thread quick replies), backed by SQLite `app_prefs` so half-written
/// messages survive switching conversations and restarting the app.
class ConversationDraftsNotifier extends Notifier<Map<String, String>> {
  static const _prefKey = 'conversation_drafts_v1';
  static const _maxEntries = 200;

  final Set<String> _dirtyKeys = {};
  Future<void>? _loadFuture;
  bool _loaded = false;
  Timer? _saveTimer;
  bool _pendingPersist = false;

  static String dmKey(String accountId, String groupKey) => 'dm:$accountId:$groupKey';

  static String xmppKey(String ownBareJid, String chatBareJid) =>
      'xmpp:${ownBareJid.trim().toLowerCase()}:${chatBareJid.trim().toLowerCase()}';

  static String threadKey(String accountId, String statusId) => 'thread:$accountId:$statusId';

  static Map<String, String> decodeDraftsJson(String? raw) {
    if (raw == null || raw.isEmpty) return const {};
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return const {};
      final result = <String, String>{};
      for (final entry in decoded.entries) {
        final k = entry.key.toString();
        final v = entry.value?.toString() ?? '';
        if (k.isNotEmpty && v.trim().isNotEmpty) {
          result[k] = v;
        }
      }
      return result;
    } catch (_) {
      return const {};
    }
  }

  static String encodeDraftsJson(Map<String, String> drafts) {
    final cleaned = <String, String>{};
    for (final entry in drafts.entries) {
      if (entry.key.isNotEmpty && entry.value.trim().isNotEmpty) {
        cleaned[entry.key] = entry.value;
      }
    }
    return jsonEncode(cleaned);
  }

  /// Compact single-line preview for conversation lists (collapses BBCode image
  /// tags and excess whitespace so drafts read cleanly next to the badge).
  static String previewText(String raw, {bool isDe = true}) {
    final photoTag = isDe ? '[Foto]' : '[Photo]';
    var text = raw.replaceAll(
      RegExp(
        r'\[url=[^\]]*\]\[img[^\]]*\][^\[]*\[/img\]\[/url\]|\[img[^\]]*\][^\[]*\[/img\]',
        caseSensitive: false,
      ),
      photoTag,
    );
    text = text.replaceAll(RegExp(r'\s+'), ' ').trim();
    return text;
  }

  @override
  Map<String, String> build() {
    ref.onDispose(() {
      _saveTimer?.cancel();
      _saveTimer = null;
      if (_pendingPersist) {
        _pendingPersist = false;
        _persistNow();
      }
    });
    _loadFuture = _load();
    return const {};
  }

  Future<void> _load() async {
    try {
      final raw = await ref.read(localDatabaseProvider).getPref(_prefKey);
      final fromDisk = decodeDraftsJson(raw);
      _loaded = true;
      if (fromDisk.isEmpty) return;

      final merged = <String, String>{...fromDisk};
      for (final k in _dirtyKeys) {
        final cur = state[k];
        if (cur == null || cur.trim().isEmpty) {
          merged.remove(k);
        } else {
          merged.remove(k);
          merged[k] = cur;
        }
      }
      _trimOldest(merged);
      state = Map.unmodifiable(merged);
    } catch (_) {
      _loaded = true;
    }
  }

  void _trimOldest(Map<String, String> map) {
    while (map.length > _maxEntries) {
      map.remove(map.keys.first);
    }
  }

  String draftFor(String key) => state[key] ?? '';

  void setDraft(String key, String text, {bool immediate = false}) {
    if (key.isEmpty) return;
    final hasContent = text.trim().isNotEmpty;
    final current = state[key];
    if (!hasContent && current == null) return;
    if (hasContent && current == text) {
      if (immediate && _pendingPersist) flush();
      return;
    }

    _dirtyKeys.add(key);
    final next = <String, String>{...state};
    next.remove(key);
    if (hasContent) {
      next[key] = text;
      _trimOldest(next);
    }
    state = Map.unmodifiable(next);

    if (immediate) {
      _saveTimer?.cancel();
      _saveTimer = null;
      _pendingPersist = false;
      _persistNow();
    } else {
      _pendingPersist = true;
      _saveTimer?.cancel();
      _saveTimer = Timer(const Duration(milliseconds: 350), () {
        _saveTimer = null;
        _pendingPersist = false;
        _persistNow();
      });
    }
  }

  void clearDraft(String key) => setDraft(key, '', immediate: true);

  void flush() {
    if (_saveTimer != null || _pendingPersist) {
      _saveTimer?.cancel();
      _saveTimer = null;
      _pendingPersist = false;
      _persistNow();
    }
  }

  Future<void> _persistNow() async {
    if (!_loaded && _loadFuture != null) {
      await _loadFuture;
    }
    try {
      await ref.read(localDatabaseProvider).setPref(
            _prefKey,
            encodeDraftsJson(state),
          );
    } catch (_) {}
  }
}

final conversationDraftsProvider =
    NotifierProvider<ConversationDraftsNotifier, Map<String, String>>(
  ConversationDraftsNotifier.new,
);

/// Selected status for desktop split-pane thread inspector.
class SelectedThreadNotifier extends Notifier<FriendicaStatus?> {
  @override
  FriendicaStatus? build() => null;

  void select(FriendicaStatus? status) => state = status;
}

final selectedThreadProvider =
    NotifierProvider<SelectedThreadNotifier, FriendicaStatus?>(SelectedThreadNotifier.new);

/// Server-confirmed live status synchronization event across all mounted views
/// (Timeline, Multi-Deck columns, Thread pane, Profile).
class StatusSyncEvent {
  const StatusSyncEvent._({
    required this.seq,
    this.updatedStatus,
    this.deletedStatusId,
    this.hiddenAccountId,
    this.blockedDomain,
  });

  factory StatusSyncEvent.updated(int seq, FriendicaStatus status) =>
      StatusSyncEvent._(seq: seq, updatedStatus: status);

  factory StatusSyncEvent.deleted(int seq, String statusId) =>
      StatusSyncEvent._(seq: seq, deletedStatusId: statusId);

  factory StatusSyncEvent.accountHidden(int seq, String accountId) =>
      StatusSyncEvent._(seq: seq, hiddenAccountId: accountId);

  factory StatusSyncEvent.domainBlocked(int seq, String domain) =>
      StatusSyncEvent._(seq: seq, blockedDomain: domain.trim().toLowerCase());

  final int seq;
  final FriendicaStatus? updatedStatus;
  final String? deletedStatusId;
  final String? hiddenAccountId;
  final String? blockedDomain;
}

class StatusSyncNotifier extends Notifier<StatusSyncEvent?> {
  int _seq = 0;

  @override
  StatusSyncEvent? build() => null;

  int notifyUpdated(FriendicaStatus status) {
    final nextSeq = ++_seq;
    state = StatusSyncEvent.updated(nextSeq, status);
    return nextSeq;
  }

  int notifyDeleted(String statusId) {
    final nextSeq = ++_seq;
    state = StatusSyncEvent.deleted(nextSeq, statusId);
    return nextSeq;
  }

  int notifyAccountHidden(String accountId) {
    final nextSeq = ++_seq;
    state = StatusSyncEvent.accountHidden(nextSeq, accountId);
    return nextSeq;
  }

  int notifyDomainBlocked(String domain) {
    final nextSeq = ++_seq;
    state = StatusSyncEvent.domainBlocked(nextSeq, domain);
    return nextSeq;
  }
}

final statusSyncProvider =
    NotifierProvider<StatusSyncNotifier, StatusSyncEvent?>(StatusSyncNotifier.new);

/// Describes which timeline stream is currently displayed.
class TimelineSpec {
  const TimelineSpec({
    required this.kind,
    required this.title,
    this.param,
  });

  /// `home` | `local` | `federated` | `list` | `tag` | `bookmarks`
  final String kind;
  final String title;
  final String? param;

  String get cacheKey => '$kind:${param ?? ""}';

  /// Returns a localized display title for built-in stream kinds (`home`,
  /// `local`, `federated`, `personal`, `bookmarks`) while keeping user-defined
  /// list/circle/hashtag titles intact.
  String localizedTitle(bool isDe) => switch (kind) {
        'home' => isDe ? 'Netzwerk' : 'Network',
        'personal' => isDe ? 'Persönlich' : 'Personal',
        'local' => isDe ? 'Lokale Community' : 'Local Community',
        'federated' => isDe ? 'Globales Fediverse' : 'Global Fediverse',
        'bookmarks' => isDe ? 'Lesezeichen' : 'Bookmarks',
        'list' => title
            .replaceFirst(RegExp(r'^Kreis:\s*'), isDe ? 'Kreis: ' : 'Circle: ')
            .replaceFirst(RegExp(r'^Forum:\s*'), isDe ? 'Forum: ' : 'Forum: ')
            .replaceFirst(RegExp(r'^Kanal:\s*'), isDe ? 'Kanal: ' : 'Channel: '),
        _ => title,
      };

  Map<String, dynamic> toJson() => {
        'kind': kind,
        'title': title,
        'param': ?param,
      };

  factory TimelineSpec.fromJson(Map<String, dynamic> json) => TimelineSpec(
        kind: json['kind']?.toString() ?? 'home',
        title: json['title']?.toString() ?? 'Netzwerk',
        param: json['param']?.toString(),
      );

  @override
  bool operator ==(Object other) =>
      other is TimelineSpec && other.kind == kind && other.param == param;

  @override
  int get hashCode => Object.hash(kind, param);
}

// -----------------------------------------------------------------------------
// UnifiedPush Notifications State (Strict Opt-In, Default OFF)
// -----------------------------------------------------------------------------

class UnifiedPushState {
  const UnifiedPushState({
    this.config = const UnifiedPushConfig(),
    this.status = UnifiedPushStatus.disabled,
    this.availableDistributors = const [],
    this.errorMessage,
    this.busy = false,
    this.permissionGranted = true,
    this.initialized = false,
  });

  final UnifiedPushConfig config;
  final UnifiedPushStatus status;
  final List<String> availableDistributors;
  final String? errorMessage;
  final bool busy;
  final bool permissionGranted;
  final bool initialized;

  UnifiedPushState copyWith({
    UnifiedPushConfig? config,
    UnifiedPushStatus? status,
    List<String>? availableDistributors,
    String? errorMessage,
    bool clearError = false,
    bool? busy,
    bool? permissionGranted,
    bool? initialized,
  }) =>
      UnifiedPushState(
        config: config ?? this.config,
        status: status ?? this.status,
        availableDistributors:
            availableDistributors ?? this.availableDistributors,
        errorMessage: clearError ? null : (errorMessage ?? this.errorMessage),
        busy: busy ?? this.busy,
        permissionGranted: permissionGranted ?? this.permissionGranted,
        initialized: initialized ?? this.initialized,
      );
}

class UnifiedPushNotifier extends Notifier<UnifiedPushState> {
  StreamSubscription<UnifiedPushEvent>? _eventSub;
  Timer? _registerTimeoutTimer;

  @override
  UnifiedPushState build() {
    _eventSub?.cancel();
    _registerTimeoutTimer?.cancel();
    if (UnifiedPushService.isSupportedPlatform) {
      _eventSub = UnifiedPushService.instance.events.listen(_onPushEvent);
      ref.onDispose(() {
        _eventSub?.cancel();
        _eventSub = null;
        _registerTimeoutTimer?.cancel();
        _registerTimeoutTimer = null;
      });
      Future.microtask(_loadInitial);
    }
    return const UnifiedPushState();
  }

  void _startRegistrationTimeout() {
    _registerTimeoutTimer?.cancel();
    _registerTimeoutTimer = Timer(const Duration(seconds: 15), () {
      if (state.status == UnifiedPushStatus.registering && state.busy) {
        state = state.copyWith(
          busy: false,
          status: UnifiedPushStatus.error,
          errorMessage:
              'Keine Antwort vom Distributor erhalten. Bitte öffne kurz deine Distributor-App (z. B. ntfy/Sunup) und prüfe die Verbindung.',
        );
      }
    });
  }

  void _onPushEvent(UnifiedPushEvent event) {
    _registerTimeoutTimer?.cancel();
    final nextConfig = state.config.copyWith(
      registeredEndpoint: event.endpoint,
      clearRegisteredEndpoint:
          event.status == UnifiedPushStatus.disabled ||
          event.status == UnifiedPushStatus.noDistributor,
      registeredAccountId: event.accountId,
    );
    state = state.copyWith(
      config: nextConfig,
      status: event.status,
      errorMessage: event.errorMessage,
      clearError: event.errorMessage == null,
      busy: false,
    );
  }

  Future<void> _loadInitial() async {
    final db = ref.read(localDatabaseProvider);
    final auth = ref.read(authServiceProvider);
    final service = UnifiedPushService.instance;
    final config = await service.loadConfig(db);

    // Strictly respect opt-in: do NOT initialize UnifiedPush or contact any
    // distributor on startup while push notifications are turned off.
    if (!config.enabled) {
      state = state.copyWith(
        config: config,
        status: UnifiedPushStatus.disabled,
        initialized: true,
      );
      return;
    }

    final distributors = await service.listDistributors(db: db, auth: auth);
    final permitted = await service.areNotificationsEnabled();

    final targetDistributor =
        (config.distributorId != null && distributors.contains(config.distributorId))
            ? config.distributorId
            : (distributors.isNotEmpty ? distributors.first : null);

    if (targetDistributor == null) {
      state = state.copyWith(
        config: config,
        availableDistributors: distributors,
        status: UnifiedPushStatus.noDistributor,
        permissionGranted: permitted,
        initialized: true,
      );
      return;
    }

    state = state.copyWith(
      config: config,
      availableDistributors: distributors,
      status: config.registeredEndpoint != null
          ? UnifiedPushStatus.active
          : UnifiedPushStatus.registering,
      permissionGranted: permitted,
      initialized: true,
    );

    // Re-register with the saved distributor on startup per UnifiedPush spec
    // for the account that owns the subscription (falling back to active).
    final accounts = await db.getAccounts();
    AccountSession? owner;
    if (config.registeredAccountId != null) {
      for (final a in accounts) {
        if (a.id == config.registeredAccountId) {
          owner = a;
          break;
        }
      }
    }
    owner ??= ref.read(accountsProvider).activeAccount ??
        await db.getActiveAccount();
    if (owner != null && owner.authType == AuthType.oauth) {
      try {
        await service.registerForAccount(
          db: db,
          auth: auth,
          account: owner,
          distributorId: targetDistributor,
        );
      } catch (e) {
        state = state.copyWith(
          status: UnifiedPushStatus.error,
          errorMessage: e.toString(),
        );
      }
    }
  }

  /// Refreshes the list of installed UnifiedPush distributors on the device.
  Future<List<String>> refreshDistributors() async {
    if (!UnifiedPushService.isSupportedPlatform) return const [];
    final db = ref.read(localDatabaseProvider);
    final auth = ref.read(authServiceProvider);
    final service = UnifiedPushService.instance;
    final distributors = await service.listDistributors(db: db, auth: auth);
    final permitted = await service.areNotificationsEnabled();
    state = state.copyWith(
      availableDistributors: distributors,
      permissionGranted: permitted,
      initialized: true,
    );
    return distributors;
  }

  /// Enables or disables UnifiedPush notifications (strict opt-in).
  Future<void> setEnabled(bool enabled) async {
    if (!UnifiedPushService.isSupportedPlatform) return;
    final db = ref.read(localDatabaseProvider);
    final auth = ref.read(authServiceProvider);
    final service = UnifiedPushService.instance;
    final accState = ref.read(accountsProvider);
    final active = accState.activeAccount;

    if (!enabled) {
      state = state.copyWith(busy: true, clearError: true);
      final targetAccountId =
          state.config.registeredAccountId ?? active?.id;
      final nextConfig = state.config.copyWith(
        enabled: false,
        clearRegisteredEndpoint: true,
        clearRegisteredAccountId: true,
      );
      await service.saveConfig(db, nextConfig);
      if (targetAccountId != null && targetAccountId.isNotEmpty) {
        await service.unregisterForAccount(
          db: db,
          auth: auth,
          accountId: targetAccountId,
          client: ref.read(apiClientProvider),
        );
      }
      state = state.copyWith(
        config: nextConfig,
        status: UnifiedPushStatus.disabled,
        busy: false,
        clearError: true,
      );
      return;
    }

    if (active == null || !accState.isLoggedIn) {
      state = state.copyWith(
        status: UnifiedPushStatus.error,
        errorMessage: 'Bitte zuerst mit einem Konto anmelden.',
      );
      return;
    }

    if (active.authType != AuthType.oauth) {
      state = state.copyWith(
        status: UnifiedPushStatus.error,
        errorMessage:
            'Push-Benachrichtigungen benötigen OAuth (App-Passwort / Basic Auth unterstützt kein WebPush).',
      );
      return;
    }

    state = state.copyWith(busy: true, clearError: true);
    final distributors = await service.listDistributors(db: db, auth: auth);
    if (distributors.isEmpty) {
      state = state.copyWith(
        availableDistributors: const [],
        status: UnifiedPushStatus.noDistributor,
        busy: false,
        errorMessage:
            'Kein UnifiedPush-Distributor gefunden. Bitte installiere zuerst z. B. ntfy oder Sunup.',
      );
      return;
    }

    final chosen = (state.config.distributorId != null &&
            distributors.contains(state.config.distributorId))
        ? state.config.distributorId!
        : distributors.first;

    final granted = await service.requestNotificationPermission();
    final nextConfig = state.config.copyWith(
      enabled: true,
      distributorId: chosen,
      registeredAccountId: active.id,
      clearRegisteredEndpoint: true,
    );
    await service.saveConfig(db, nextConfig);

    state = state.copyWith(
      config: nextConfig,
      availableDistributors: distributors,
      status: UnifiedPushStatus.registering,
      permissionGranted: granted,
      busy: true,
      clearError: true,
    );

    try {
      _startRegistrationTimeout();
      await service.registerForAccount(
        db: db,
        auth: auth,
        account: active,
        distributorId: chosen,
      );
    } catch (e) {
      _registerTimeoutTimer?.cancel();
      state = state.copyWith(
        status: UnifiedPushStatus.error,
        errorMessage: e.toString(),
        busy: false,
      );
    }
  }

  /// Selects a specific UnifiedPush distributor. If Push is already enabled,
  /// cleanly migrates the subscription to the newly chosen distributor.
  Future<void> selectDistributor(String distributorId) async {
    if (!UnifiedPushService.isSupportedPlatform) return;
    final db = ref.read(localDatabaseProvider);
    final auth = ref.read(authServiceProvider);
    final service = UnifiedPushService.instance;
    final prevDistributor = state.config.distributorId;

    final updated = state.config.copyWith(
      distributorId: distributorId,
      clearRegisteredEndpoint: prevDistributor != distributorId,
    );
    await service.saveConfig(db, updated);
    state = state.copyWith(config: updated, clearError: true);

    if (!updated.enabled) return;

    final active = ref.read(accountsProvider).activeAccount;
    if (active == null || active.authType != AuthType.oauth) return;

    state = state.copyWith(
      busy: true,
      status: UnifiedPushStatus.registering,
      clearError: true,
    );
    try {
      if (prevDistributor != null && prevDistributor != distributorId) {
        await service.unregisterForAccount(
          db: db,
          auth: auth,
          accountId: updated.registeredAccountId ?? active.id,
          client: ref.read(apiClientProvider),
        );
      }
      _startRegistrationTimeout();
      await service.registerForAccount(
        db: db,
        auth: auth,
        account: active,
        distributorId: distributorId,
      );
    } catch (e) {
      _registerTimeoutTimer?.cancel();
      state = state.copyWith(
        status: UnifiedPushStatus.error,
        errorMessage: e.toString(),
        busy: false,
      );
    }
  }

  /// Moves an active UnifiedPush subscription to the currently active OAuth account.
  Future<void> switchToActiveAccount() async {
    if (!UnifiedPushService.isSupportedPlatform || !state.config.enabled) return;
    final active = ref.read(accountsProvider).activeAccount;
    if (active == null || active.authType != AuthType.oauth) return;
    final distributorId = state.config.distributorId ??
        (state.availableDistributors.isNotEmpty
            ? state.availableDistributors.first
            : null);
    if (distributorId == null) return;

    final db = ref.read(localDatabaseProvider);
    final auth = ref.read(authServiceProvider);
    final service = UnifiedPushService.instance;
    final oldAccountId = state.config.registeredAccountId;

    state = state.copyWith(
      busy: true,
      status: UnifiedPushStatus.registering,
      clearError: true,
    );
    try {
      if (oldAccountId != null && oldAccountId != active.id) {
        await service.unregisterForAccount(
          db: db,
          auth: auth,
          accountId: oldAccountId,
        );
      }
      final nextConfig = state.config.copyWith(
        registeredAccountId: active.id,
        clearRegisteredEndpoint: true,
      );
      await service.saveConfig(db, nextConfig);
      state = state.copyWith(config: nextConfig);
      _startRegistrationTimeout();
      await service.registerForAccount(
        db: db,
        auth: auth,
        account: active,
        distributorId: distributorId,
      );
    } catch (e) {
      _registerTimeoutTimer?.cancel();
      state = state.copyWith(
        status: UnifiedPushStatus.error,
        errorMessage: e.toString(),
        busy: false,
      );
    }
  }

  /// Updates alert categories locally and pushes them to `/api/v1/push/subscription`
  /// for the account that owns the active subscription.
  Future<void> updateAlerts(PushAlertsConfig alerts) async {
    final db = ref.read(localDatabaseProvider);
    final auth = ref.read(authServiceProvider);
    final service = UnifiedPushService.instance;
    final updated = state.config.copyWith(alerts: alerts);
    await service.saveConfig(db, updated);
    state = state.copyWith(config: updated);

    if (!updated.enabled || updated.registeredEndpoint == null) return;
    final active = ref.read(accountsProvider).activeAccount;
    final targetAccountId = updated.registeredAccountId ?? active?.id;
    if (targetAccountId == null || targetAccountId.isEmpty) return;
    try {
      await service.updateAlertsForAccount(
        db: db,
        auth: auth,
        accountId: targetAccountId,
        alerts: alerts,
        activeClient: ref.read(apiClientProvider),
        activeAccountId: active?.id,
      );
    } catch (e) {
      state = state.copyWith(errorMessage: e.toString());
    }
  }

  /// Triggers an immediate local test notification to verify OS permissions & display.
  Future<bool> sendTestNotification({required bool isGerman}) async {
    if (!UnifiedPushService.isSupportedPlatform) return false;
    final service = UnifiedPushService.instance;
    final granted = await service.requestNotificationPermission();
    state = state.copyWith(permissionGranted: granted);
    if (!granted) return false;
    await service.showLocalNotification(
      id: 9001,
      title: isGerman ? 'Rarounic Test-Benachrichtigung' : 'Rarounic Test Notification',
      body: isGerman
          ? 'Lokale Benachrichtigungen funktionieren einwandfrei.'
          : 'Local notifications are working properly.',
    );
    return true;
  }

  Future<void> handleAccountLogout(String accountId) async {
    if (!UnifiedPushService.isSupportedPlatform) return;
    if (state.config.registeredAccountId != accountId && !state.config.enabled) {
      return;
    }
    final db = ref.read(localDatabaseProvider);
    final auth = ref.read(authServiceProvider);
    final service = UnifiedPushService.instance;
    await service.unregisterForAccount(
      db: db,
      auth: auth,
      accountId: accountId,
      client: ref.read(apiClientProvider),
    );
    final cleared = state.config.copyWith(
      enabled: false,
      clearRegisteredEndpoint: true,
      clearRegisteredAccountId: true,
    );
    await service.saveConfig(db, cleared);
    state = state.copyWith(
      config: cleared,
      status: UnifiedPushStatus.disabled,
      busy: false,
      clearError: true,
    );
  }
}

final unifiedPushProvider =
    NotifierProvider<UnifiedPushNotifier, UnifiedPushState>(UnifiedPushNotifier.new);
