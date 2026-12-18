// SPDX-License-Identifier: AGPL-3.0-or-later

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;

import '../auth/secure_token_store.dart';
import '../media/exif_utils.dart';
import '../state/app_providers.dart';
import '../storage/app_data_dir.dart';
import 'xmpp_aesgcm_media.dart';
import 'xmpp_client.dart';
import 'xmpp_models.dart';
import 'xmpp_omemo.dart';

class XmppState {
  const XmppState({
    this.status = XmppConnectionStatus.disconnected,
    this.error,
    this.config,
    this.ownPresence = XmppPresenceState.online,
    this.contacts = const {},
    this.messagesByChat = const {},
    this.pendingSubscriptions = const [],
    this.activeChatJid,
    this.isPanelOpen = false,
    this.isSurfaceVisible = false,
    this.diagnosticLogs = const [],
    this.loadingMamChats = const {},
    this.mamFirstIdByChat = const {},
    this.mamCompleteChats = const {},
    this.mamSyncedChats = const {},
    this.omemoReady = false,
    this.omemoDeviceId,
    this.omemoOwnFingerprint,
    this.omemoEnabledChats = const {},
    this.readMarkersByChat = const {},
    this.reactionsByChat = const {},
    this.avatarPathsByJid = const {},
    this.mucMembersByRoom = const {},
    this.sendReadReceipts = true,
  });

  final XmppConnectionStatus status;
  final String? error;
  final XmppConfig? config;
  final XmppPresenceState ownPresence;
  final Map<String, XmppContact> contacts;
  final Map<String, List<XmppChatMessage>> messagesByChat;
  final List<String> pendingSubscriptions;
  final String? activeChatJid;
  final bool isPanelOpen;
  final bool isSurfaceVisible;
  final List<String> diagnosticLogs;
  final Set<String> loadingMamChats;
  final Map<String, String?> mamFirstIdByChat;
  final Set<String> mamCompleteChats;
  final Set<String> mamSyncedChats;
  final bool omemoReady;
  final int? omemoDeviceId;
  final String? omemoOwnFingerprint;
  final Set<String> omemoEnabledChats;
  final Map<String, Map<String, XmppReadMarker>> readMarkersByChat;
  final Map<String, Map<String, Map<String, XmppReactionEntry>>> reactionsByChat;
  final Map<String, String> avatarPathsByJid;
  final Map<String, Map<String, XmppMucMember>> mucMembersByRoom;
  final bool sendReadReceipts;

  int get totalUnread =>
      contacts.values.fold<int>(0, (sum, c) => sum + c.unreadCount) + pendingSubscriptions.length;

  List<XmppContact> get sortedContacts {
    final list = contacts.values.toList();
    list.sort((a, b) {
      // Unread first, then recent messages, then online presence, then alphabetical
      if (a.unreadCount != b.unreadCount) return b.unreadCount.compareTo(a.unreadCount);
      if (a.lastMessageAt != null && b.lastMessageAt != null) {
        return b.lastMessageAt!.compareTo(a.lastMessageAt!);
      }
      if (a.lastMessageAt != null) return -1;
      if (b.lastMessageAt != null) return 1;
      final aOnline = a.presence != XmppPresenceState.offline ? 0 : 1;
      final bOnline = b.presence != XmppPresenceState.offline ? 0 : 1;
      if (aOnline != bOnline) return aOnline.compareTo(bOnline);
      return a.displayName.toLowerCase().compareTo(b.displayName.toLowerCase());
    });
    return list;
  }

  XmppState copyWith({
    XmppConnectionStatus? status,
    String? error,
    bool clearError = false,
    XmppConfig? config,
    XmppPresenceState? ownPresence,
    Map<String, XmppContact>? contacts,
    Map<String, List<XmppChatMessage>>? messagesByChat,
    List<String>? pendingSubscriptions,
    String? activeChatJid,
    bool clearActiveChat = false,
    bool? isPanelOpen,
    bool? isSurfaceVisible,
    List<String>? diagnosticLogs,
    Set<String>? loadingMamChats,
    Map<String, String?>? mamFirstIdByChat,
    Set<String>? mamCompleteChats,
    Set<String>? mamSyncedChats,
    bool? omemoReady,
    int? omemoDeviceId,
    String? omemoOwnFingerprint,
    Set<String>? omemoEnabledChats,
    Map<String, Map<String, XmppReadMarker>>? readMarkersByChat,
    Map<String, Map<String, Map<String, XmppReactionEntry>>>? reactionsByChat,
    Map<String, String>? avatarPathsByJid,
    Map<String, Map<String, XmppMucMember>>? mucMembersByRoom,
    bool? sendReadReceipts,
  }) =>
      XmppState(
        status: status ?? this.status,
        error: clearError ? null : (error ?? this.error),
        config: config ?? this.config,
        ownPresence: ownPresence ?? this.ownPresence,
        contacts: contacts ?? this.contacts,
        messagesByChat: messagesByChat ?? this.messagesByChat,
        pendingSubscriptions: pendingSubscriptions ?? this.pendingSubscriptions,
        activeChatJid: clearActiveChat ? null : (activeChatJid ?? this.activeChatJid),
        isPanelOpen: isPanelOpen ?? this.isPanelOpen,
        isSurfaceVisible: isSurfaceVisible ?? this.isSurfaceVisible,
        diagnosticLogs: diagnosticLogs ?? this.diagnosticLogs,
        loadingMamChats: loadingMamChats ?? this.loadingMamChats,
        mamFirstIdByChat: mamFirstIdByChat ?? this.mamFirstIdByChat,
        mamCompleteChats: mamCompleteChats ?? this.mamCompleteChats,
        mamSyncedChats: mamSyncedChats ?? this.mamSyncedChats,
        omemoReady: omemoReady ?? this.omemoReady,
        omemoDeviceId: omemoDeviceId ?? this.omemoDeviceId,
        omemoOwnFingerprint: omemoOwnFingerprint ?? this.omemoOwnFingerprint,
        omemoEnabledChats: omemoEnabledChats ?? this.omemoEnabledChats,
        readMarkersByChat: readMarkersByChat ?? this.readMarkersByChat,
        reactionsByChat: reactionsByChat ?? this.reactionsByChat,
        avatarPathsByJid: avatarPathsByJid ?? this.avatarPathsByJid,
        mucMembersByRoom: mucMembersByRoom ?? this.mucMembersByRoom,
        sendReadReceipts: sendReadReceipts ?? this.sendReadReceipts,
      );
}

class XmppNotifier extends Notifier<XmppState> {
  static const _prefConfigKey = 'xmpp_config_v1';
  static const _prefPanelOpenKey = 'xmpp_panel_open_v1';
  static const _prefAutoConnectKey = 'xmpp_auto_connect_v1';
  static const _prefActiveChatKey = 'xmpp_active_chat_v1';
  static const _prefSendReadReceiptsKey = 'xmpp_send_read_receipts_v1';
  static const _secretPasswordKey = 'rarounic_xmpp_password';
  static const _legacySecretPasswordKey = 'friendiverse_xmpp_password';

  final _tokenStore = SecureTokenStore();
  XmppClient? _client;
  OmemoManager? _omemo;
  bool _panelDirty = false;
  bool _disposed = false;
  final Set<String> _fetchedDeviceListJids = {};
  final Set<String> _inFlightBundles = {};
  final Map<String, List<Completer<void>>> _deviceListWaiters = {};
  final Map<String, List<Completer<void>>> _bundleWaiters = {};
  final Set<String> _latestSyncInFlight = {};
  final Map<String, String> _lastSentDisplayedByChat = {};
  final Set<String> _requestedAvatarMetaJids = {};
  final Set<String> _requestedAvatarDataKeys = {};
  Future<void> _decryptQueue = Future<void>.value();

  @override
  XmppState build() {
    ref.onDispose(() {
      _disposed = true;
      _client?.disconnect(silent: true);
    });
    Future.microtask(_loadSavedConfig);
    return const XmppState();
  }

  Future<void> _loadSavedConfig() async {
    final db = ref.read(localDatabaseProvider);
    final savedPanel = await db.getPref(_prefPanelOpenKey);
    if (!_panelDirty && savedPanel != null) {
      state = state.copyWith(isPanelOpen: savedPanel == '1' || savedPanel == 'true');
    }
    final savedReadReceipts = await db.getPref(_prefSendReadReceiptsKey);
    if (savedReadReceipts != null) {
      state = state.copyWith(
        sendReadReceipts: savedReadReceipts == '1' || savedReadReceipts == 'true',
      );
    }

    final raw = await db.getPref(_prefConfigKey);
    if (raw == null || raw.isEmpty) return;
    try {
      final cfg = XmppConfig.fromJson(jsonDecode(raw) as Map<String, dynamic>);
      state = state.copyWith(config: cfg);
      final recentJids = await db.loadXmppRecentChats(cfg.bareJid);
      if (recentJids.isNotEmpty) {
        final updated = Map<String, XmppContact>.from(state.contacts);
        for (final jid in recentJids) {
          updated.putIfAbsent(
            jid,
            () => XmppContact(bareJid: jid, isMuc: _isLikelyMucJid(jid)),
          );
        }
        state = state.copyWith(contacts: updated);
      }

      // Auto-reconnect if the user was connected when closing Rarounic
      final autoConnect = await db.getPref(_prefAutoConnectKey);
      if (autoConnect == '1' && state.status == XmppConnectionStatus.disconnected) {
        final savedPass = await loadSavedPassword();
        if (savedPass != null && savedPass.isNotEmpty) {
          await connect(cfg, savedPass, saveCredentials: false);
          final savedChat = await db.getPref(_prefActiveChatKey);
          if (savedChat != null && savedChat.isNotEmpty) {
            await selectChat(savedChat);
          }
        }
      }
    } catch (_) {}
  }

  Future<String?> loadSavedPassword() async {
    final value = await _tokenStore.read(key: _secretPasswordKey);
    if (value != null) return value;
    final legacy = await _tokenStore.read(key: _legacySecretPasswordKey);
    if (legacy != null) {
      await _tokenStore.write(key: _secretPasswordKey, value: legacy);
    }
    return legacy;
  }

  Future<void> togglePanel() => setPanelOpen(!state.isPanelOpen);

  Future<void> setPanelOpen(bool open) async {
    _panelDirty = true;
    final updatedContacts = _contactsWithClearedUnread(open ? state.activeChatJid : null);
    state = state.copyWith(
      isPanelOpen: open,
      contacts: updatedContacts,
    );
    await ref.read(localDatabaseProvider).setPref(_prefPanelOpenKey, open ? '1' : '0');
    if (open && state.activeChatJid != null) {
      _sendDisplayedMarkerForChat(state.activeChatJid!);
    }
  }

  Future<void> setSendReadReceipts(bool enabled) async {
    state = state.copyWith(sendReadReceipts: enabled);
    await ref.read(localDatabaseProvider).setPref(_prefSendReadReceiptsKey, enabled ? '1' : '0');
    if (enabled && (state.isPanelOpen || state.isSurfaceVisible) && state.activeChatJid != null) {
      _sendDisplayedMarkerForChat(state.activeChatJid!);
    }
  }

  /// Called by [XmppChatPanel] on mount/unmount so both the desktop docked panel
  /// and the mobile modal bottom sheet accurately clear unread badges and suppress
  /// unread increments for the currently visible chat.
  void setSurfaceVisible(bool visible) {
    if (_disposed) return;
    final updatedContacts = _contactsWithClearedUnread(visible ? state.activeChatJid : null);
    if (state.isSurfaceVisible == visible && updatedContacts == null) return;
    state = state.copyWith(
      isSurfaceVisible: visible,
      contacts: updatedContacts,
    );
    if (visible && state.activeChatJid != null) {
      _sendDisplayedMarkerForChat(state.activeChatJid!);
    }
  }

  Map<String, XmppContact>? _contactsWithClearedUnread(String? jid) {
    if (jid == null || jid.isEmpty) return null;
    final clean = jid.toLowerCase();
    final existing = state.contacts[clean];
    if (existing == null || existing.unreadCount == 0) return null;
    final updated = Map<String, XmppContact>.from(state.contacts);
    updated[clean] = existing.copyWith(unreadCount: 0);
    return updated;
  }

  Future<void> connect(XmppConfig config, String password, {bool saveCredentials = true}) async {
    final db = ref.read(localDatabaseProvider);
    if (saveCredentials) {
      await db.setPref(_prefConfigKey, jsonEncode(config.toJson()));
      await _tokenStore.write(key: _secretPasswordKey, value: password);
    }
    await db.setPref(_prefAutoConnectKey, '1');

    state = state.copyWith(config: config, clearError: true);

    _client ??= XmppClient(
      onStatusChanged: _onStatusChanged,
      onRosterUpdated: _onRosterUpdated,
      onPresenceReceived: _onPresenceReceived,
      onMessageReceived: _onMessageReceived,
      onChatStateReceived: _onChatStateReceived,
      onReceiptReceived: _onReceiptReceived,
      onSubscriptionRequest: _onSubscriptionRequest,
      onBookmarksReceived: _onBookmarksReceived,
      onBookmarkRetracted: _onBookmarkRetracted,
      onMamFinished: _onMamFinished,
      onEncryptedMessageReceived: _onEncryptedMessageReceived,
      onOmemoDeviceListReceived: _onOmemoDeviceListReceived,
      onOmemoBundleReceived: _onOmemoBundleReceived,
      onMucMemberDiscovered: _onMucMemberDiscovered,
      onMucOccupantUpdated: _onMucOccupantUpdated,
      onReadMarkerReceived: _onReadMarkerReceived,
      onReactionReceived: _onReactionReceived,
      onRetractionReceived: _onRetractionReceived,
      onAvatarHashReceived: _onAvatarHashReceived,
      onAvatarDataReceived: _onAvatarDataReceived,
      onStreamResumed: _onStreamResumed,
      onDiagnosticLog: _onDiagnosticLog,
    );

    _fetchedDeviceListJids.clear();
    _inFlightBundles.clear();
    _requestedAvatarMetaJids.clear();
    _requestedAvatarDataKeys.clear();
    await _initOmemo(config.bareJid);
    await _client!.connect(config, password);
  }

  Future<void> _initOmemo(String bareJid) async {
    final clean = bareJid.toLowerCase();
    if (_omemo != null && _omemo!.ownBareJid == clean && _omemo!.isInitialized) {
      return;
    }
    final db = ref.read(localDatabaseProvider);
    final manager = OmemoManager(
      ownBareJid: clean,
      storage: SqliteOmemoStorageBackend(db, clean),
    );
    await manager.initialize();
    _omemo = manager;
    final fp = await manager.getOwnFingerprint();
    state = state.copyWith(
      omemoReady: true,
      omemoDeviceId: manager.ownDeviceId,
      omemoOwnFingerprint: fp,
      omemoEnabledChats: manager.enabledChats,
    );
  }

  Future<void> _publishOwnOmemoIdentity() async {
    final omemo = _omemo;
    final client = _client;
    if (omemo == null || !omemo.isInitialized || client == null || !client.isConnected) return;
    final bundleXml = await omemo.buildLocalBundleXml();
    client.publishOmemoBundle(omemo.ownDeviceId, bundleXml);
    // Fetch existing own devicelist first so we merge without wiping Conversations' device ID!
    client.requestOmemoDeviceList(omemo.ownBareJid);
    _onDiagnosticLog(
      'OMEMO bereit (Geräte-ID ${omemo.ownDeviceId}) – Bundle veröffentlicht & Geräteliste angefragt',
    );
  }

  Future<void> disconnect() async {
    await ref.read(localDatabaseProvider).setPref(_prefAutoConnectKey, '0');
    await _client?.disconnect();
  }

  Future<void> clearSavedCredentials() async {
    await disconnect();
    final db = ref.read(localDatabaseProvider);
    await db.setPref(_prefConfigKey, '');
    await db.setPref(_prefActiveChatKey, '');
    await _tokenStore.delete(key: _secretPasswordKey);
    await _tokenStore.delete(key: _legacySecretPasswordKey);
    state = XmppState(isPanelOpen: state.isPanelOpen);
  }

  void syncBookmarks() {
    _client?.requestBookmarks();
  }

  void refreshMucMembers(String roomBareJid) {
    final clean = roomBareJid.trim().toLowerCase();
    if (clean.isEmpty || _client == null || !_client!.isConnected) return;
    final roomMap = state.mucMembersByRoom[clean];
    final hasOnlineOccupant = roomMap != null && roomMap.values.any((m) => m.isOnline);
    if (!_client!.hasJoinedMuc(clean) || !hasOnlineOccupant) {
      final existing = state.contacts[clean];
      final nick = (existing?.mucNick.isNotEmpty == true)
          ? existing!.mucNick
          : (state.config?.localPart ?? 'rarounic');
      _client!.joinMucRoom(clean, nick, maxHistoryStanzas: 0);
      return;
    }
    _client!.requestMucMembers(clean);
  }

  Future<void> selectChat(String? bareJid) async {
    final db = ref.read(localDatabaseProvider);
    if (bareJid == null) {
      state = state.copyWith(clearActiveChat: true);
      await db.setPref(_prefActiveChatKey, '');
      return;
    }
    final clean = bareJid.toLowerCase();
    await db.setPref(_prefActiveChatKey, clean);
    final updatedContacts = Map<String, XmppContact>.from(state.contacts);
    final existing = updatedContacts[clean] ?? XmppContact(bareJid: clean);
    // If the user opens a MUC room that hasn't actually been joined on this connection yet, join it now!
    if (existing.isMuc && !(_client?.hasJoinedMuc(clean) ?? false)) {
      final nick = existing.mucNick.isNotEmpty
          ? existing.mucNick
          : (state.config?.localPart ?? 'rarounic');
      final joined = _client?.joinMucRoom(clean, nick) ?? false;
      updatedContacts[clean] = existing.copyWith(
        unreadCount: 0,
        presence: joined ? XmppPresenceState.online : existing.presence,
        mucNick: nick,
      );
    } else {
      updatedContacts[clean] = existing.copyWith(unreadCount: 0);
    }

    state = state.copyWith(activeChatJid: clean, contacts: updatedContacts);

    final accJid = state.config?.bareJid;
    if (accJid != null) {
      if (!state.messagesByChat.containsKey(clean)) {
        final history = await db.loadXmppMessages(accJid, clean);
        final map = Map<String, List<XmppChatMessage>>.from(state.messagesByChat);
        map[clean] = history;
        state = state.copyWith(messagesByChat: map);
      }
      if (!state.readMarkersByChat.containsKey(clean)) {
        final markers = await db.loadXmppReadMarkers(accJid, clean);
        final rmMap = Map<String, Map<String, XmppReadMarker>>.from(state.readMarkersByChat);
        rmMap[clean] = {for (final m in markers) m.readerId.toLowerCase(): m};
        state = state.copyWith(readMarkersByChat: rmMap);
      }
      if (!state.reactionsByChat.containsKey(clean)) {
        final reacts = await db.loadXmppReactions(accJid, clean);
        final rMap = Map<String, Map<String, Map<String, XmppReactionEntry>>>.from(
          state.reactionsByChat,
        );
        final chatReacts = <String, Map<String, XmppReactionEntry>>{};
        for (final r in reacts) {
          (chatReacts[r.messageId] ??= {})[r.senderId.toLowerCase()] = r;
        }
        rMap[clean] = chatReacts;
        state = state.copyWith(reactionsByChat: rMap);
      }
    }

    // Auto-sync recent XEP-0313 MAM server history the first time a chat is opened
    if (_client?.isConnected == true && !state.mamSyncedChats.contains(clean)) {
      syncLatestHistory(clean);
    }

    // Send XEP-0333 displayed marker for the latest received message when visible
    _sendDisplayedMarkerForChat(clean);

    // Proactively prefetch OMEMO device lists for this chat (1:1 or MUC members)
    if (_client?.isConnected == true) {
      _prefetchOmemoForChat(clean);
    }
  }

  void _prefetchOmemoForChat(String chatJid) {
    final client = _client;
    if (client == null || !client.isConnected) return;
    final contact = state.contacts[chatJid];
    final isMuc = contact?.isMuc ?? chatJid.contains('@conference.');
    if (isMuc) {
      client.requestMucMembers(chatJid);
      for (final member in client.getMucMemberJids(chatJid)) {
        _requestDeviceListOnce(member);
      }
    } else {
      _requestDeviceListOnce(chatJid);
    }
  }

  void _requestDeviceListOnce(String bareJid, {bool force = false}) {
    final clean = bareJid.toLowerCase();
    if (clean.isEmpty || !clean.contains('@')) return;
    if (!force && !_fetchedDeviceListJids.add(clean)) return;
    _fetchedDeviceListJids.add(clean);
    _client?.requestOmemoDeviceList(clean);
  }

  void _requestBundleIfNeeded(String bareJid, int deviceId) {
    final omemo = _omemo;
    final client = _client;
    if (omemo == null || client == null || !client.isConnected) return;
    final clean = bareJid.toLowerCase();
    if (clean == omemo.ownBareJid && deviceId == omemo.ownDeviceId) return;
    final key = '$clean:$deviceId';
    if (!_inFlightBundles.add(key)) return;
    client.requestOmemoBundle(clean, deviceId);
  }

  Future<void> toggleOmemoForChat(String chatJid) async {
    final omemo = _omemo;
    if (omemo == null || !omemo.isInitialized) return;
    final clean = chatJid.toLowerCase();
    final next = !omemo.isChatEnabled(clean);
    await omemo.setChatEnabled(clean, next);
    state = state.copyWith(omemoEnabledChats: Set<String>.from(omemo.enabledChats));
    if (next && _client?.isConnected == true) {
      _prefetchOmemoForChat(clean);
    }
  }

  Future<List<OmemoDeviceFingerprint>> getFingerprintsForChat(String? chatJid) async {
    final omemo = _omemo;
    if (omemo == null || !omemo.isInitialized) return const [];
    final jids = <String>{};
    if (chatJid != null && chatJid.isNotEmpty) {
      final clean = chatJid.toLowerCase();
      final isMuc = state.contacts[clean]?.isMuc ?? clean.contains('@conference.');
      if (isMuc) {
        jids.addAll(_client?.getMucMemberJids(clean) ?? const <String>{});
      } else {
        jids.add(clean);
      }
    }
    return omemo.getFingerprintsForJids(jids);
  }

  Future<void> refreshOmemoKeysForChat(String? chatJid) async {
    if (_client == null || !_client!.isConnected) return;
    if (_omemo != null) {
      await _publishOwnOmemoIdentity();
    }
    if (chatJid != null && chatJid.isNotEmpty) {
      final clean = chatJid.toLowerCase();
      final isMuc = state.contacts[clean]?.isMuc ?? clean.contains('@conference.');
      if (isMuc) {
        _client!.requestMucMembers(clean);
        for (final m in _client!.getMucMemberJids(clean)) {
          _requestDeviceListOnce(m, force: true);
        }
      } else {
        _requestDeviceListOnce(clean, force: true);
      }
    }
  }

  static bool _isLikelyMucJid(String bareJid) {
    final lower = bareJid.toLowerCase();
    return lower.contains('@conference.') ||
        lower.contains('@muc.') ||
        lower.contains('@rooms.') ||
        lower.contains('@chat.') ||
        lower.contains('@group.');
  }

  bool _resolveIsMuc(String clean, {bool? forceIsMuc}) {
    if (forceIsMuc != null) return forceIsMuc;
    if (state.contacts[clean]?.isMuc == true) return true;
    if (_isLikelyMucJid(clean)) return true;
    final msgs = state.messagesByChat[clean];
    if (msgs != null && msgs.any((m) => m.isGroupchat)) return true;
    return false;
  }

  /// Syncs the **latest** [max] messages from the XEP-0313 MAM v2 server archive
  /// for [bareJid] (always `beforeId: null`), catching messages sent from other
  /// clients (e.g. mobile Conversations / Rarounic Android) while offline or reconnecting.
  void syncLatestHistory(String bareJid, {int max = 50, bool? forceIsMuc}) {
    final clean = bareJid.trim().toLowerCase();
    if (clean.isEmpty || _client == null || !_client!.isConnected) return;
    if (state.loadingMamChats.contains(clean)) return;

    final isMuc = _resolveIsMuc(clean, forceIsMuc: forceIsMuc);
    _latestSyncInFlight.add(clean);
    state = state.copyWith(
      loadingMamChats: {...state.loadingMamChats, clean},
    );
    _client!.requestMamHistory(
      chatJid: clean,
      isMuc: isMuc,
      beforeId: null,
      max: max,
    );
  }

  /// Fetches older archived messages for [bareJid] via XEP-0313 MAM v2.
  /// Pages backwards using the RSM `<first>` cursor from the previous `<fin>` response.
  void loadOlderHistory(String bareJid, {int max = 50}) {
    final clean = bareJid.trim().toLowerCase();
    if (clean.isEmpty || _client == null || !_client!.isConnected) return;
    if (state.loadingMamChats.contains(clean) || state.mamCompleteChats.contains(clean)) return;

    final isMuc = _resolveIsMuc(clean);
    final beforeId = state.mamFirstIdByChat[clean];

    state = state.copyWith(
      loadingMamChats: {...state.loadingMamChats, clean},
    );
    _client!.requestMamHistory(
      chatJid: clean,
      isMuc: isMuc,
      beforeId: beforeId,
      max: max,
    );
  }

  void _onMamFinished(
    String chatJid, {
    String? firstId,
    required bool complete,
    bool failed = false,
  }) {
    final clean = chatJid.toLowerCase();
    final wasLatestSync = _latestSyncInFlight.remove(clean);
    final loading = Set<String>.from(state.loadingMamChats)..remove(clean);
    final synced = {...state.mamSyncedChats, clean};
    final completeSet = Set<String>.from(state.mamCompleteChats);
    final cursors = Map<String, String?>.from(state.mamFirstIdByChat);
    if (wasLatestSync) {
      if (firstId != null && firstId.isNotEmpty && !cursors.containsKey(clean)) {
        cursors[clean] = firstId;
      }
      if ((complete || firstId == null || firstId.isEmpty) && !cursors.containsKey(clean)) {
        completeSet.add(clean);
      }
    } else {
      if (complete || failed || firstId == null || firstId.isEmpty) {
        completeSet.add(clean);
      }
      if (firstId != null && firstId.isNotEmpty) {
        cursors[clean] = firstId;
      }
    }
    state = state.copyWith(
      loadingMamChats: loading,
      mamSyncedChats: synced,
      mamCompleteChats: completeSet,
      mamFirstIdByChat: cursors,
    );
    if ((state.isPanelOpen || state.isSurfaceVisible) && state.activeChatJid == clean) {
      _sendDisplayedMarkerForChat(clean);
    }
  }

  /// Sends a XEP-0333 `<displayed>` marker for the newest incoming message in
  /// [chatJid] when read receipts are enabled and the user is actively viewing it.
  void _sendDisplayedMarkerForChat(String chatJid) {
    if (!state.sendReadReceipts || _client == null || !_client!.isConnected) return;
    final clean = chatJid.toLowerCase();
    final isViewing =
        (state.isPanelOpen || state.isSurfaceVisible) && state.activeChatJid == clean;
    if (!isViewing) return;
    final msgs = state.messagesByChat[clean];
    if (msgs == null || msgs.isEmpty) return;

    final isMuc = _resolveIsMuc(clean);
    XmppChatMessage? latestIncoming;
    for (int i = msgs.length - 1; i >= 0; i--) {
      final m = msgs[i];
      if (!m.isOutgoing && !m.retracted) {
        if (isMuc && (m.stanzaId == null || m.stanzaId!.isEmpty)) {
          continue; // XEP-0333 MUC requires server-assigned XEP-0359 stanza-id
        }
        latestIncoming = m;
        break;
      }
    }
    if (latestIncoming == null) return;
    final markerId = latestIncoming.referenceId(preferStanzaId: isMuc);
    if (markerId.isEmpty || _lastSentDisplayedByChat[clean] == markerId) return;
    _lastSentDisplayedByChat[clean] = markerId;
    _client!.sendDisplayedMarker(
      chatJid: clean,
      messageId: markerId,
      isGroupchat: isMuc,
    );
  }

  static String _buildReplyFallbackPrefix(XmppChatMessage target) {
    final cleaned = target.body
        .replaceAll('\r\n', '\n')
        .split('\n')
        .map((l) => l.trim())
        .where((l) => l.isNotEmpty)
        .take(2)
        .join('\n');
    final snippet = cleaned.length > 120 ? '${cleaned.substring(0, 117)}…' : cleaned;
    if (snippet.isEmpty) return '> \n';
    return '${snippet.split('\n').map((l) => '> $l').join('\n')}\n';
  }

  /// Sends a chat message (plain or OMEMO-encrypted if OMEMO is active for [toBareJid]).
  /// Supports XEP-0308 Last Message Correction ([editMessageId]) and XEP-0461 Replies ([replyTo]).
  /// Returns an error message string on failure, or `null` on success.
  Future<String?> sendMessage(
    String toBareJid,
    String body, {
    String? oobUrl,
    XmppChatMessage? replyTo,
    String? editMessageId,
  }) async {
    final text = body.trim();
    if (text.isEmpty) return null;
    if (_client == null || !_client!.isConnected) {
      return 'XMPP ist gerade nicht verbunden – Nachricht konnte nicht gesendet werden.';
    }
    final clean = toBareJid.toLowerCase();
    final contact = state.contacts[clean];
    final isGroupchat = contact?.isMuc ?? false;

    final replyToId = replyTo?.referenceId(preferStanzaId: isGroupchat);
    final replyToJid = replyTo == null
        ? null
        : (isGroupchat
            ? replyTo.senderJid
            : (replyTo.isOutgoing ? state.config?.bareJid : clean));
    final fallbackPrefix = replyTo != null ? _buildReplyFallbackPrefix(replyTo) : null;

    final useOmemo = state.omemoEnabledChats.contains(clean) && _omemo?.isInitialized == true;
    if (useOmemo) {
      final omemo = _omemo!;
      final recipients = <String>{};
      if (isGroupchat) {
        recipients.addAll(_client!.getMucMemberJids(clean));
        if (recipients.isEmpty) {
          _client!.requestMucMembers(clean);
          await Future<void>.delayed(const Duration(milliseconds: 700));
          recipients.addAll(_client!.getMucMemberJids(clean));
        }
      } else {
        recipients.add(clean);
      }

      // Fetch any missing device lists first (with short timeout)
      final dlWaiters = <Future<void>>[];
      for (final jid in {...recipients, omemo.ownBareJid}) {
        if (omemo.getDeviceIds(jid).isEmpty) {
          dlWaiters.add(_waitForDeviceList(jid));
        }
      }
      if (dlWaiters.isNotEmpty) {
        await Future.wait(dlWaiters).timeout(
          const Duration(seconds: 3),
          onTimeout: () => const [],
        );
      }

      // Fetch any missing Signal PreKey bundles and establish X3DH sessions
      final missingSessions = await omemo.findMissingSessions(recipients);
      if (missingSessions.isNotEmpty) {
        final bndWaiters = <Future<void>>[
          for (final m in missingSessions) _waitForBundle(m.bareJid, m.deviceId),
        ];
        await Future.wait(bndWaiters).timeout(
          const Duration(seconds: 4),
          onTimeout: () => const [],
        );
      }

      final enc = await omemo.encryptMessage(
        recipientBareJids: recipients,
        plaintext: text,
      );
      if (!enc.isSuccess || enc.encryptedXml == null) {
        return enc.error ??
            'OMEMO-Verschlüsselung fehlgeschlagen: Keine Empfänger-Schlüssel gefunden.';
      }

      final sent = _client!.sendEncryptedMessage(
        toBareJid: clean,
        encryptedXml: enc.encryptedXml!,
        plaintext: text,
        isGroupchat: isGroupchat,
        replacesId: editMessageId,
        replyToId: replyToId,
        replyToJid: replyToJid,
      );
      // Store immediately for BOTH 1:1 and MUC (we don't encrypt a key for our own device!)
      await _appendMessage(sent);
      return null;
    }

    final sent = _client!.sendMessage(
      toBareJid: clean,
      body: text,
      isGroupchat: isGroupchat,
      oobUrl: oobUrl,
      replacesId: editMessageId,
      replyToId: replyToId,
      replyToJid: replyToJid,
      replyFallbackPrefix: fallbackPrefix,
    );

    // Append immediately for BOTH 1:1 chats and MUC rooms so the sent message is
    // visible right away even if a MUC echo is delayed or missed; server echoes
    // are deduplicated in _appendMessage.
    await _appendMessage(sent);
    return null;
  }

  /// Toggles an emoji reaction (XEP-0444) on [message] in [chatJid].
  Future<void> toggleReaction(String chatJid, XmppChatMessage message, String emoji) async {
    if (_client == null || !_client!.isConnected || emoji.trim().isEmpty) return;
    final clean = chatJid.toLowerCase();
    final isGroupchat = _resolveIsMuc(clean);
    final targetId = message.referenceId(preferStanzaId: isGroupchat);
    final ownSenderId = _ownActorIdForChat(clean, isGroupchat: isGroupchat);
    final ownName = isGroupchat
        ? (state.contacts[clean]?.mucNick.isNotEmpty == true
            ? state.contacts[clean]!.mucNick
            : (state.config?.localPart ?? 'Ich'))
        : (state.config?.localPart ?? 'Ich');

    // Merge any existing reaction entries we stored under either id or stanzaId
    final chatReacts = state.reactionsByChat[clean] ?? const {};
    final existingSet = <String>{};
    for (final key in {message.id, ?message.stanzaId}) {
      final entry = chatReacts[key]?[ownSenderId];
      if (entry != null) existingSet.addAll(entry.emojis);
    }

    if (existingSet.contains(emoji)) {
      existingSet.remove(emoji);
    } else {
      existingSet.add(emoji);
    }
    final nextList = existingSet.toList();

    _client!.sendReactions(
      chatJid: clean,
      targetMessageId: targetId,
      emojis: nextList,
      isGroupchat: isGroupchat,
    );

    await _applyReactionEntry(
      XmppReactionEntry(
        chatJid: clean,
        messageId: targetId,
        senderId: ownSenderId,
        senderName: ownName,
        emojis: nextList,
        timestamp: DateTime.now(),
      ),
    );
  }

  /// Retracts our own message (XEP-0424) in [chatJid].
  Future<void> retractMessage(String chatJid, XmppChatMessage message) async {
    if (_client == null || !_client!.isConnected || !message.isOutgoing || message.retracted) {
      return;
    }
    final clean = chatJid.toLowerCase();
    final isGroupchat = _resolveIsMuc(clean);
    final targetId = message.referenceId(preferStanzaId: isGroupchat);
    _client!.sendRetraction(
      chatJid: clean,
      targetMessageId: targetId,
      isGroupchat: isGroupchat,
    );
    await _applyRetraction(
      XmppRetractionEvent(
        chatJid: clean,
        targetMessageId: targetId,
        senderId: _ownActorIdForChat(clean, isGroupchat: isGroupchat),
        senderName: message.senderName,
        isGroupchat: isGroupchat,
        isOutgoing: true,
      ),
    );
  }

  String _ownActorIdForChat(String chatJid, {required bool isGroupchat}) {
    final ownBare = state.config?.bareJid.toLowerCase() ?? '';
    if (ownBare.isNotEmpty) return ownBare;
    if (isGroupchat) {
      final nick = state.contacts[chatJid]?.mucNick ?? state.config?.localPart ?? '';
      return nick.toLowerCase();
    }
    return 'me';
  }

  /// Uploads [file] via XEP-0363 HTTP File Upload (stripping EXIF/GPS per user
  /// preference). When OMEMO is active on [toBareJid], encrypts the file using
  /// **XEP-0454 (`aesgcm://`)** AES-256-GCM before uploading so the HTTP server
  /// only ever sees ciphertext!
  Future<String?> uploadAndSendFile(String toBareJid, File file) async {
    if (_client == null || !_client!.isConnected) {
      return 'XMPP ist gerade nicht verbunden.';
    }
    final clean = toBareJid.toLowerCase();
    final useOmemo = state.omemoEnabledChats.contains(clean) && _omemo?.isInitialized == true;
    final stripMode = ref.read(exifStripModeProvider);
    final prepared = await ExifUtils.prepareFileForUpload(file, mode: stripMode);
    try {
      final plainBytes = await prepared.file.readAsBytes();
      final filename = prepared.file.uri.pathSegments.isNotEmpty
          ? prepared.file.uri.pathSegments.last
          : 'upload.bin';

      Uint8List uploadBytes = plainBytes;
      String contentType = _guessMimeType(filename);
      EncryptedMediaPayload? encryptedPayload;
      if (useOmemo) {
        encryptedPayload = await XmppAesGcmMedia.encryptBytes(plainBytes);
        uploadBytes = encryptedPayload.ciphertextWithTag;
        contentType = 'application/octet-stream';
      }

      final slot = await _client!.requestHttpUploadSlot(
        filename: filename,
        sizeBytes: uploadBytes.length,
        contentType: contentType,
      );
      if (slot == null) {
        return 'Dein XMPP-Server unterstützt keinen HTTP-Datei-Upload (XEP-0363) oder hat keinen Upload-Slot vergeben.';
      }
      if (slot.putUrl.isEmpty && slot.maxFileSize != null) {
        final maxMb = (slot.maxFileSize! / (1024 * 1024)).toStringAsFixed(1);
        return 'Datei ist größer als das Server-Limit ($maxMb MB).';
      }

      final dio = Dio(
        BaseOptions(
          connectTimeout: const Duration(seconds: 20),
          sendTimeout: const Duration(seconds: 60),
          receiveTimeout: const Duration(seconds: 30),
        ),
      );
      try {
        final headers = <String, dynamic>{
          'Content-Type': contentType,
          ...slot.putHeaders,
        };
        await dio.put<dynamic>(
          slot.putUrl,
          data: Stream.fromIterable([uploadBytes]),
          options: Options(
            headers: {
              ...headers,
              'Content-Length': uploadBytes.length,
            },
            validateStatus: (s) => s != null && s >= 200 && s < 300,
          ),
        );
      } finally {
        dio.close();
      }

      if (encryptedPayload != null) {
        final aesgcmUrl = encryptedPayload.buildAesGcmUrl(slot.getUrl);
        return await sendMessage(toBareJid, aesgcmUrl);
      }
      return await sendMessage(toBareJid, slot.getUrl, oobUrl: slot.getUrl);
    } catch (e) {
      return 'Datei-Upload fehlgeschlagen: $e';
    } finally {
      if (prepared.isTemp) {
        await ExifUtils.cleanupTempFile(prepared.file);
      }
    }
  }

  static String _guessMimeType(String filename) {
    final lower = filename.toLowerCase();
    if (lower.endsWith('.jpg') || lower.endsWith('.jpeg')) return 'image/jpeg';
    if (lower.endsWith('.png')) return 'image/png';
    if (lower.endsWith('.gif')) return 'image/gif';
    if (lower.endsWith('.webp')) return 'image/webp';
    if (lower.endsWith('.mp4')) return 'video/mp4';
    if (lower.endsWith('.pdf')) return 'application/pdf';
    if (lower.endsWith('.mp3')) return 'audio/mpeg';
    if (lower.endsWith('.ogg') || lower.endsWith('.opus')) return 'audio/ogg';
    return 'application/octet-stream';
  }

  Future<void> _waitForDeviceList(String bareJid) {
    final clean = bareJid.toLowerCase();
    final c = Completer<void>();
    (_deviceListWaiters[clean] ??= []).add(c);
    _requestDeviceListOnce(clean, force: true);
    return c.future;
  }

  Future<void> _waitForBundle(String bareJid, int deviceId) {
    final key = '${bareJid.toLowerCase()}:$deviceId';
    final c = Completer<void>();
    (_bundleWaiters[key] ??= []).add(c);
    _inFlightBundles.remove(key);
    _requestBundleIfNeeded(bareJid, deviceId);
    return c.future;
  }

  void sendTypingState(String toBareJid, bool composing) {
    final contact = state.contacts[toBareJid.toLowerCase()];
    if (contact?.isMuc == true) return;
    _client?.sendChatState(toBareJid, composing ? 'composing' : 'paused');
  }

  void setOwnPresence(XmppPresenceState presence) {
    state = state.copyWith(ownPresence: presence);
    _client?.setOwnPresence(presence);
  }

  void addContact(String bareJid, {String name = ''}) {
    final clean = bareJid.trim().toLowerCase();
    if (clean.isEmpty || !clean.contains('@')) return;
    _client?.addContact(clean, name: name);
    final updated = Map<String, XmppContact>.from(state.contacts);
    updated.putIfAbsent(clean, () => XmppContact(bareJid: clean, name: name));
    state = state.copyWith(contacts: updated);
  }

  void acceptSubscription(String bareJid) {
    _client?.acceptSubscription(bareJid);
    final subs = state.pendingSubscriptions.where((s) => s != bareJid).toList();
    final updated = Map<String, XmppContact>.from(state.contacts);
    updated.putIfAbsent(bareJid, () => XmppContact(bareJid: bareJid));
    state = state.copyWith(pendingSubscriptions: subs, contacts: updated);
  }

  void dismissSubscription(String bareJid) {
    final subs = state.pendingSubscriptions.where((s) => s != bareJid).toList();
    state = state.copyWith(pendingSubscriptions: subs);
  }

  void joinMucRoom(
    String roomBareJid, {
    String? nickname,
    String? name,
    String? password,
    bool saveBookmark = true,
    bool openChat = true,
  }) {
    final clean = roomBareJid.trim().toLowerCase();
    if (clean.isEmpty || !clean.contains('@')) return;
    final nick = (nickname?.trim().isNotEmpty == true)
        ? nickname!.trim()
        : (state.config?.localPart ?? 'rarounic');
    final joined = _client?.joinMucRoom(clean, nick, password: password) ?? false;
    if (saveBookmark) {
      _client?.publishMucBookmark(
        roomBareJid: clean,
        nickname: nick,
        name: name ?? '',
        autojoin: true,
        password: password ?? '',
      );
    }
    final updated = Map<String, XmppContact>.from(state.contacts);
    final prev = updated[clean];
    updated[clean] = (prev ?? XmppContact(bareJid: clean)).copyWith(
      name: (name?.trim().isNotEmpty == true) ? name!.trim() : prev?.name,
      isMuc: true,
      mucNick: nick,
      presence: joined ? XmppPresenceState.online : (prev?.presence ?? XmppPresenceState.offline),
    );
    state = state.copyWith(contacts: updated);
    if (openChat) {
      selectChat(clean);
    }
  }

  Future<void> leaveMucRoom(String roomBareJid, {bool deleteHistory = true}) async {
    final clean = roomBareJid.trim().toLowerCase();
    final existing = state.contacts[clean];
    final nick = (existing?.mucNick.isNotEmpty == true)
        ? existing!.mucNick
        : (state.config?.localPart ?? 'rarounic');

    _client?.leaveMucRoom(clean, nick);
    _client?.retractMucBookmark(clean);

    final updatedContacts = Map<String, XmppContact>.from(state.contacts)..remove(clean);
    final updatedMessages = Map<String, List<XmppChatMessage>>.from(state.messagesByChat);
    if (deleteHistory) {
      updatedMessages.remove(clean);
      final accJid = state.config?.bareJid;
      if (accJid != null) {
        await ref.read(localDatabaseProvider).deleteXmppChat(accJid, clean);
      }
    }

    final updatedMucMembers = Map<String, Map<String, XmppMucMember>>.from(state.mucMembersByRoom)
      ..remove(clean);
    state = state.copyWith(
      contacts: updatedContacts,
      messagesByChat: updatedMessages,
      mucMembersByRoom: updatedMucMembers,
      clearActiveChat: state.activeChatJid == clean,
    );
  }

  Future<void> clearChatHistory(String chatJid) async {
    final clean = chatJid.trim().toLowerCase();
    final updatedMessages = Map<String, List<XmppChatMessage>>.from(state.messagesByChat)
      ..remove(clean);
    final updatedContacts = Map<String, XmppContact>.from(state.contacts);
    if (updatedContacts.containsKey(clean)) {
      updatedContacts[clean] = updatedContacts[clean]!.copyWith(lastMessage: '');
    }
    final accJid = state.config?.bareJid;
    if (accJid != null) {
      await ref.read(localDatabaseProvider).deleteXmppChat(accJid, clean);
    }
    state = state.copyWith(
      contacts: updatedContacts,
      messagesByChat: updatedMessages,
    );
  }

  Future<void> removeContact(String bareJid, {bool deleteHistory = false}) async {
    final clean = bareJid.trim().toLowerCase();
    _client?.removeRosterContact(clean);
    final updatedContacts = Map<String, XmppContact>.from(state.contacts)..remove(clean);
    final updatedMessages = Map<String, List<XmppChatMessage>>.from(state.messagesByChat);
    if (deleteHistory) {
      updatedMessages.remove(clean);
      final accJid = state.config?.bareJid;
      if (accJid != null) {
        await ref.read(localDatabaseProvider).deleteXmppChat(accJid, clean);
      }
    }
    final updatedMucMembers = Map<String, Map<String, XmppMucMember>>.from(state.mucMembersByRoom)
      ..remove(clean);
    state = state.copyWith(
      contacts: updatedContacts,
      messagesByChat: updatedMessages,
      mucMembersByRoom: updatedMucMembers,
      clearActiveChat: state.activeChatJid == clean,
    );
  }

  // ---------------------------------------------------------------------------
  // Callbacks from XmppClient
  // ---------------------------------------------------------------------------

  void _onStatusChanged(XmppConnectionStatus status, {String? error}) {
    if (status == XmppConnectionStatus.disconnected || status == XmppConnectionStatus.error) {
      // Reset presence to offline and clear MAM sync markers so reconnects always
      // re-join MUC rooms and sync any messages sent from other clients while offline.
      final offlineContacts = state.contacts.map(
        (jid, c) => MapEntry(jid, c.copyWith(presence: XmppPresenceState.offline, isTyping: false)),
      );
      final offlineMucMembers = state.mucMembersByRoom.map(
        (room, members) => MapEntry(
          room,
          members.map(
            (k, m) => MapEntry(k, m.copyWith(presence: XmppPresenceState.offline)),
          ),
        ),
      );
      state = state.copyWith(
        status: status,
        error: error,
        clearError: error == null,
        contacts: offlineContacts,
        mucMembersByRoom: offlineMucMembers,
        mamSyncedChats: const {},
        loadingMamChats: const {},
      );
      return;
    }
    state = state.copyWith(
      status: status,
      error: error,
      clearError: error == null,
    );
    if (status == XmppConnectionStatus.connected) {
      Future.microtask(_publishOwnOmemoIdentity);
      final active = state.activeChatJid;
      if (active != null) {
        if (_resolveIsMuc(active) && !(_client?.hasJoinedMuc(active) ?? false)) {
          final existing = state.contacts[active];
          final nick = (existing?.mucNick.isNotEmpty == true)
              ? existing!.mucNick
              : (state.config?.localPart ?? 'rarounic');
          final joined = _client?.joinMucRoom(active, nick) ?? false;
          if (joined && existing != null) {
            final updated = Map<String, XmppContact>.from(state.contacts);
            updated[active] = existing.copyWith(
              isMuc: true,
              mucNick: nick,
              presence: XmppPresenceState.online,
            );
            state = state.copyWith(contacts: updated);
          }
        }
        syncLatestHistory(active);
        _prefetchOmemoForChat(active);
      }
    }
  }

  void _onMucMemberDiscovered(String roomJid, String memberBareJid, {String? nick}) {
    final clean = memberBareJid.toLowerCase();
    _requestAvatarMetaOnce(clean);
    final omemo = _omemo;
    if (omemo == null || clean == omemo.ownBareJid) return;
    _requestDeviceListOnce(clean);
  }

  void _onMucOccupantUpdated(XmppMucMember incoming, {bool isAffiliationOnly = false}) {
    final room = incoming.roomJid.toLowerCase();
    final key = incoming.key.toLowerCase();
    if (room.isEmpty || key.isEmpty) return;

    final nextRooms = Map<String, Map<String, XmppMucMember>>.from(state.mucMembersByRoom);
    final roomMap = Map<String, XmppMucMember>.from(nextRooms[room] ?? const {});

    // Deduplicate if the same person was earlier tracked by nick only and we now know bareJid
    XmppMucMember? prev = roomMap[key];
    if (prev == null && incoming.bareJid.isNotEmpty && incoming.nick.isNotEmpty) {
      final byNickKey = incoming.nick.toLowerCase();
      final nickEntry = roomMap.remove(byNickKey);
      if (nickEntry != null) {
        prev = nickEntry.copyWith(key: key, bareJid: incoming.bareJid);
      }
    }

    final merged = prev == null
        ? incoming
        : prev.copyWith(
            nick: incoming.nick.isNotEmpty ? incoming.nick : prev.nick,
            bareJid: incoming.bareJid.isNotEmpty ? incoming.bareJid : prev.bareJid,
            affiliation: (incoming.affiliation.isNotEmpty && incoming.affiliation != 'none')
                ? incoming.affiliation
                : prev.affiliation,
            role: (incoming.role.isNotEmpty && incoming.role != 'none') ? incoming.role : prev.role,
            presence: isAffiliationOnly ? prev.presence : incoming.presence,
            statusText: isAffiliationOnly ? prev.statusText : incoming.statusText,
          );
    roomMap[key] = merged;
    nextRooms[room] = roomMap;
    state = state.copyWith(mucMembersByRoom: nextRooms);
  }

  void _onStreamResumed() {
    _onDiagnosticLog('XEP-0198 Stream Management erfolgreich fortgesetzt');
  }

  void _requestAvatarMetaOnce(String bareJid) {
    final clean = bareJid.toLowerCase();
    if (clean.isEmpty || !clean.contains('@') || _isLikelyMucJid(clean)) return;
    if (!_requestedAvatarMetaJids.add(clean)) return;
    _client?.requestAvatarMetadata(clean);
  }

  Future<void> _onAvatarHashReceived(String bareJid, String hash) async {
    final clean = bareJid.toLowerCase();
    final safeHash = hash.replaceAll(RegExp(r'[^a-fA-F0-9_-]'), '');
    if (clean.isEmpty || safeHash.isEmpty) return;

    final dir = await resolveAppDataDirectory();
    final avatarDir = Directory(p.join(dir.path, 'xmpp_avatars'));
    await avatarDir.create(recursive: true);
    final cached = File(p.join(avatarDir.path, '$safeHash.img'));
    if (await cached.exists() && await cached.length() > 0) {
      if (!_disposed && state.avatarPathsByJid[clean] != cached.path) {
        state = state.copyWith(
          avatarPathsByJid: {...state.avatarPathsByJid, clean: cached.path},
        );
      }
      return;
    }

    final reqKey = '$clean:$safeHash';
    if (_requestedAvatarDataKeys.add(reqKey)) {
      _client?.requestAvatarData(clean, hash);
    }
  }

  Future<void> _onAvatarDataReceived(String bareJid, String hash, Uint8List bytes) async {
    final clean = bareJid.toLowerCase();
    final safeHash = hash.replaceAll(RegExp(r'[^a-fA-F0-9_-]'), '');
    if (clean.isEmpty || safeHash.isEmpty || bytes.isEmpty) return;
    try {
      final dir = await resolveAppDataDirectory();
      final avatarDir = Directory(p.join(dir.path, 'xmpp_avatars'));
      await avatarDir.create(recursive: true);
      final file = File(p.join(avatarDir.path, '$safeHash.img'));
      await file.writeAsBytes(bytes, flush: true);
      if (!_disposed) {
        state = state.copyWith(
          avatarPathsByJid: {...state.avatarPathsByJid, clean: file.path},
        );
      }
    } catch (_) {}
  }

  Future<void> _onReadMarkerReceived(XmppReadMarker marker) async {
    final chatJid = marker.chatJid.toLowerCase();
    final accJid = state.config?.bareJid;
    final contact = state.contacts[chatJid];
    final ownBare = accJid?.toLowerCase() ?? '';
    final ownNick = (contact?.mucNick.isNotEmpty == true)
        ? contact!.mucNick.toLowerCase()
        : (state.config?.localPart.toLowerCase() ?? '');
    final isOwn = marker.isOwnMarker ||
        (ownBare.isNotEmpty && marker.readerId.toLowerCase() == ownBare) ||
        (contact?.isMuc == true && ownNick.isNotEmpty && marker.readerName.toLowerCase() == ownNick);

    if (isOwn) {
      // Multi-client sync: another device (e.g. Conversations) read this chat!
      final cleared = _contactsWithClearedUnread(chatJid);
      if (cleared != null) {
        state = state.copyWith(contacts: cleared);
      }
      return;
    }

    final existingByReader = state.readMarkersByChat[chatJid] ?? const {};
    final readerKey = marker.readerId.toLowerCase();
    final prev = existingByReader[readerKey];
    if (prev != null) {
      if (prev.messageId == marker.messageId) return;
      // Never let an older MAM read marker move the reader backwards!
      final msgs = state.messagesByChat[chatJid] ?? const [];
      final prevIdx = msgs.indexWhere((m) => m.matchesId(prev.messageId));
      final nextIdx = msgs.indexWhere((m) => m.matchesId(marker.messageId));
      if (prevIdx >= 0 && nextIdx >= 0 && nextIdx < prevIdx) {
        return;
      }
      if ((prevIdx < 0 || nextIdx < 0) && marker.timestamp.isBefore(prev.timestamp)) {
        return;
      }
    }

    final nextMap = Map<String, Map<String, XmppReadMarker>>.from(state.readMarkersByChat);
    final nextChat = Map<String, XmppReadMarker>.from(existingByReader);
    nextChat[readerKey] = marker;
    nextMap[chatJid] = nextChat;
    state = state.copyWith(readMarkersByChat: nextMap);

    if (accJid != null) {
      await ref.read(localDatabaseProvider).saveXmppReadMarker(accJid, marker);
    }
  }

  void _onReactionReceived(XmppReactionEntry entry) {
    _applyReactionEntry(entry);
  }

  Future<void> _applyReactionEntry(XmppReactionEntry entry) async {
    final chatJid = entry.chatJid.toLowerCase();
    final senderKey = entry.senderId.toLowerCase();
    final existingChat = state.reactionsByChat[chatJid] ?? const {};
    final existingMsg = existingChat[entry.messageId] ?? const {};
    final prev = existingMsg[senderKey];
    if (prev != null && entry.timestamp.isBefore(prev.timestamp)) {
      return; // Ignore older MAM snapshot
    }

    final nextOuter = Map<String, Map<String, Map<String, XmppReactionEntry>>>.from(
      state.reactionsByChat,
    );
    final nextChat = Map<String, Map<String, XmppReactionEntry>>.from(existingChat);
    final nextMsg = Map<String, XmppReactionEntry>.from(existingMsg);
    if (entry.emojis.isEmpty) {
      nextMsg.remove(senderKey);
    } else {
      nextMsg[senderKey] = entry;
    }
    if (nextMsg.isEmpty) {
      nextChat.remove(entry.messageId);
    } else {
      nextChat[entry.messageId] = nextMsg;
    }
    nextOuter[chatJid] = nextChat;
    state = state.copyWith(reactionsByChat: nextOuter);

    final accJid = state.config?.bareJid;
    if (accJid != null) {
      await ref.read(localDatabaseProvider).saveXmppReaction(accJid, entry);
    }
  }

  void _onRetractionReceived(XmppRetractionEvent ev) {
    _applyRetraction(ev);
  }

  Future<void> _applyRetraction(XmppRetractionEvent ev) async {
    final chatJid = ev.chatJid.toLowerCase();
    final accJid = state.config?.bareJid;
    List<XmppChatMessage>? list = state.messagesByChat[chatJid];
    if (list == null && accJid != null) {
      list = await ref.read(localDatabaseProvider).loadXmppMessages(accJid, chatJid);
    }
    if (list == null || list.isEmpty) return;

    final idx = list.indexWhere((m) => m.matchesId(ev.targetMessageId));
    if (idx < 0) return;
    final target = list[idx];
    if (target.retracted) return;

    // Authorization check: only allow retracting when sender matches (or own message)
    final authorized = (ev.isOutgoing && target.isOutgoing) ||
        target.senderName.toLowerCase() == ev.senderName.toLowerCase() ||
        target.senderJid.toLowerCase().startsWith(ev.senderId.toLowerCase());
    if (!authorized) return;

    final updatedMsg = target.copyWith(body: '', retracted: true);
    final nextList = List<XmppChatMessage>.from(list);
    nextList[idx] = updatedMsg;

    final nextMap = Map<String, List<XmppChatMessage>>.from(state.messagesByChat);
    nextMap[chatJid] = nextList;

    final updatedContacts = Map<String, XmppContact>.from(state.contacts);
    if (idx == nextList.length - 1 && updatedContacts.containsKey(chatJid)) {
      updatedContacts[chatJid] = updatedContacts[chatJid]!.copyWith(
        lastMessage: 'Nachricht zurückgezogen',
      );
    }

    state = state.copyWith(messagesByChat: nextMap, contacts: updatedContacts);
    if (accJid != null) {
      await ref.read(localDatabaseProvider).saveXmppMessage(accJid, updatedMsg);
    }
  }

  Future<void> _onOmemoDeviceListReceived(
    String bareJid,
    List<int> deviceIds, {
    bool failed = false,
  }) async {
    final omemo = _omemo;
    final client = _client;
    if (omemo == null || !omemo.isInitialized) return;
    final clean = bareJid.toLowerCase();

    if (clean == omemo.ownBareJid) {
      final merged = omemo.buildMergedOwnDeviceList(deviceIds);
      await omemo.updateDeviceList(clean, merged);
      if (failed || !deviceIds.contains(omemo.ownDeviceId)) {
        client?.publishOmemoDeviceList(merged);
      }
      for (final devId in merged) {
        if (devId != omemo.ownDeviceId && !await omemo.hasSession(clean, devId)) {
          _requestBundleIfNeeded(clean, devId);
        }
      }
    } else if (!failed) {
      await omemo.updateDeviceList(clean, deviceIds);
      for (final devId in deviceIds) {
        if (!await omemo.hasSession(clean, devId)) {
          _requestBundleIfNeeded(clean, devId);
        }
      }
    }

    final waiters = _deviceListWaiters.remove(clean);
    if (waiters != null) {
      for (final w in waiters) {
        if (!w.isCompleted) w.complete();
      }
    }
  }

  Future<void> _onOmemoBundleReceived(
    String bareJid,
    int deviceId,
    OmemoBundle? bundle,
  ) async {
    final clean = bareJid.toLowerCase();
    final key = '$clean:$deviceId';
    _inFlightBundles.remove(key);
    final omemo = _omemo;
    if (omemo != null && omemo.isInitialized && bundle != null) {
      await omemo.processRemoteBundle(clean, deviceId, bundle);
    }
    final waiters = _bundleWaiters.remove(key);
    if (waiters != null) {
      for (final w in waiters) {
        if (!w.isCompleted) w.complete();
      }
    }
  }

  void _onEncryptedMessageReceived(XmppIncomingEncryptedMessage encMsg) {
    // Serialize decryptions sequentially so Signal ratchet updates never race!
    _decryptQueue = _decryptQueue.then((_) => _handleEncryptedMessageSerial(encMsg));
  }

  Future<void> _handleEncryptedMessageSerial(XmppIncomingEncryptedMessage encMsg) async {
    final omemo = _omemo;
    if (omemo == null || !omemo.isInitialized) return;

    final chatJid = encMsg.chatJid.toLowerCase();
    final accJid = state.config?.bareJid;

    // 1. If we already decrypted/sent this stanza ID and stored it locally, skip re-decryption!
    // (Signal forward secrecy deletes message keys after first decryption.)
    final existingInMemory = state.messagesByChat[chatJid]
        ?.where((m) => m.id == encMsg.id)
        .firstOrNull;
    if (existingInMemory != null && !existingInMemory.isOmemoUndecryptable) {
      // Still backfill server-stamped XEP-0359 stanzaId on echo/MAM if missing!
      if (encMsg.stanzaId != null &&
          encMsg.stanzaId!.isNotEmpty &&
          (existingInMemory.stanzaId == null || existingInMemory.stanzaId!.isEmpty)) {
        await _backfillStanzaId(chatJid, existingInMemory.id, encMsg.stanzaId!);
      }
      return;
    }
    if (accJid != null) {
      final existingInDb =
          await ref.read(localDatabaseProvider).getXmppMessageById(accJid, encMsg.id);
      if (existingInDb != null) {
        final hydrated = (encMsg.stanzaId != null &&
                encMsg.stanzaId!.isNotEmpty &&
                (existingInDb.stanzaId == null || existingInDb.stanzaId!.isEmpty))
            ? existingInDb.copyWith(stanzaId: encMsg.stanzaId)
            : existingInDb;
        await _appendMessage(hydrated);
        return;
      }
    }

    var isOutgoing = encMsg.isOutgoing;
    var senderBare = encMsg.senderBareJid.toLowerCase();
    if (encMsg.isGroupchat) {
      final contact = state.contacts[chatJid];
      final myNick = (contact?.mucNick.isNotEmpty == true)
          ? contact!.mucNick
          : (state.config?.localPart ?? '');
      if ((myNick.isNotEmpty && encMsg.senderName.toLowerCase() == myNick.toLowerCase()) ||
          senderBare == omemo.ownBareJid) {
        isOutgoing = true;
        senderBare = omemo.ownBareJid;
      }
    }

    // 2. Decrypt via Signal + AES-128-GCM
    final res = await omemo.decryptEncryptedElement(
      encryptedEl: encMsg.encryptedElement,
      senderBareJid: senderBare,
    );

    if (res.needsBundleRepublish && _client?.isConnected == true) {
      final bundleXml = await omemo.buildLocalBundleXml();
      _client!.publishOmemoBundle(omemo.ownDeviceId, bundleXml);
    }

    switch (res.status) {
      case OmemoDecryptStatus.success:
        // Auto-enable OMEMO in this chat once we receive a valid encrypted message?
        // Leave user toggle explicit, just display the decrypted bubble with 🔒 badge!
        await _appendMessage(
          XmppChatMessage(
            id: encMsg.id,
            chatJid: chatJid,
            senderJid: encMsg.senderJid,
            senderName: encMsg.senderName,
            body: res.plaintext ?? '',
            timestamp: encMsg.timestamp,
            isOutgoing: isOutgoing,
            isGroupchat: encMsg.isGroupchat,
            isArchive: encMsg.isArchive,
            replacesId: encMsg.replacesId,
            isEncrypted: true,
            stanzaId: encMsg.stanzaId,
            replyToId: encMsg.replyToId,
            replyToJid: encMsg.replyToJid,
          ),
        );
        break;
      case OmemoDecryptStatus.keyTransportOnly:
      case OmemoDecryptStatus.duplicateOrAlreadyDecrypted:
        break;
      case OmemoDecryptStatus.notForThisDevice:
        // Do not persist undecryptable placeholders into SQLite so future retries aren't blocked
        _appendInMemoryOnly(
          XmppChatMessage(
            id: encMsg.id,
            chatJid: chatJid,
            senderJid: encMsg.senderJid,
            senderName: encMsg.senderName,
            body: '🔒 Ältere OMEMO-Nachricht (nicht für dieses Rarounic-Gerät verschlüsselt)',
            timestamp: encMsg.timestamp,
            isOutgoing: isOutgoing,
            isGroupchat: encMsg.isGroupchat,
            isArchive: encMsg.isArchive,
            isEncrypted: true,
            isOmemoUndecryptable: true,
          ),
        );
        break;
      case OmemoDecryptStatus.error:
        _onDiagnosticLog(
          'OMEMO Entschlüsselung fehlgeschlagen ($senderBare#${res.senderDeviceId}): ${res.error}',
        );
        _appendInMemoryOnly(
          XmppChatMessage(
            id: encMsg.id,
            chatJid: chatJid,
            senderJid: encMsg.senderJid,
            senderName: encMsg.senderName,
            body: '🔒 OMEMO-Nachricht konnte nicht entschlüsselt werden',
            timestamp: encMsg.timestamp,
            isOutgoing: isOutgoing,
            isGroupchat: encMsg.isGroupchat,
            isArchive: encMsg.isArchive,
            isEncrypted: true,
            isOmemoUndecryptable: true,
          ),
        );
        break;
    }
  }

  void _appendInMemoryOnly(XmppChatMessage msg) {
    final chatJid = msg.chatJid.toLowerCase();
    final map = Map<String, List<XmppChatMessage>>.from(state.messagesByChat);
    final list = List<XmppChatMessage>.from(map[chatJid] ?? const []);
    if (list.any((m) => m.id == msg.id)) return;
    list.add(msg);
    list.sort((a, b) => a.timestamp.compareTo(b.timestamp));
    map[chatJid] = list;
    state = state.copyWith(messagesByChat: map);
  }

  void _onRosterUpdated(List<XmppContact> incoming, {bool isPush = false}) {
    final updated = Map<String, XmppContact>.from(state.contacts);
    for (final c in incoming) {
      final prev = updated[c.bareJid];
      updated[c.bareJid] = prev != null
          ? prev.copyWith(name: c.name.isNotEmpty ? c.name : prev.name, subscription: c.subscription)
          : c;
      if (!c.isMuc) {
        _requestAvatarMetaOnce(c.bareJid);
      }
    }
    state = state.copyWith(contacts: updated);
  }

  void _onPresenceReceived(String bareJid, XmppPresenceState presence, String statusText) {
    final updated = Map<String, XmppContact>.from(state.contacts);
    final prev = updated[bareJid];
    if (prev != null) {
      updated[bareJid] = prev.copyWith(presence: presence, statusText: statusText);
      state = state.copyWith(contacts: updated);
    }
  }

  void _onDiagnosticLog(String line) {
    final now = DateTime.now();
    final ts =
        '${now.hour.toString().padLeft(2, '0')}:${now.minute.toString().padLeft(2, '0')}:${now.second.toString().padLeft(2, '0')}';
    final next = ['[$ts] $line', ...state.diagnosticLogs];
    state = state.copyWith(diagnosticLogs: next.take(40).toList());
  }

  void _onBookmarksReceived(List<XmppBookmark> bookmarks) {
    final updated = Map<String, XmppContact>.from(state.contacts);
    final defaultNick = state.config?.localPart ?? 'rarounic';

    for (final b in bookmarks) {
      final clean = b.roomJid.toLowerCase();
      final nick = b.nick.trim().isNotEmpty ? b.nick.trim() : defaultNick;
      final prev = updated[clean];
      final alreadyJoined = _client?.hasJoinedMuc(clean) ?? false;

      if (b.autojoin) {
        var joined = alreadyJoined;
        if (!alreadyJoined) {
          joined = _client?.joinMucRoom(clean, nick, password: b.password) ?? false;
          // Sync latest MUC MAM archive after joining so messages sent from mobile
          // or while offline are pulled reliably (also clears any stale pre-bookmark state).
          Future<void>.delayed(const Duration(milliseconds: 350), () {
            if (!_disposed && _client?.isConnected == true) {
              syncLatestHistory(clean, forceIsMuc: true);
            }
          });
        }
        updated[clean] = (prev ?? XmppContact(bareJid: clean)).copyWith(
          name: b.name.trim().isNotEmpty ? b.name.trim() : prev?.name,
          isMuc: true,
          mucNick: nick,
          presence: joined ? XmppPresenceState.online : (prev?.presence ?? XmppPresenceState.offline),
        );
      } else {
        // Still list non-autojoin bookmarked rooms so 1 tap joins them!
        updated[clean] = (prev ?? XmppContact(bareJid: clean)).copyWith(
          name: b.name.trim().isNotEmpty ? b.name.trim() : prev?.name,
          isMuc: true,
          mucNick: nick,
        );
      }
    }
    state = state.copyWith(contacts: updated);
  }

  void _onBookmarkRetracted(String roomBareJid) {
    final clean = roomBareJid.toLowerCase();
    if (!state.contacts.containsKey(clean)) return;
    final existing = state.contacts[clean];
    if (existing?.isMuc == true) {
      final nick = existing!.mucNick.isNotEmpty
          ? existing.mucNick
          : (state.config?.localPart ?? 'rarounic');
      _client?.leaveMucRoom(clean, nick);
      final updated = Map<String, XmppContact>.from(state.contacts)..remove(clean);
      state = state.copyWith(
        contacts: updated,
        clearActiveChat: state.activeChatJid == clean,
      );
    }
  }

  void _onMessageReceived(XmppChatMessage msg) {
    var normalized = msg;
    if (msg.isGroupchat) {
      final contact = state.contacts[msg.chatJid.toLowerCase()];
      final myNick = (contact?.mucNick.isNotEmpty == true)
          ? contact!.mucNick
          : (state.config?.localPart ?? '');
      if (myNick.isNotEmpty && msg.senderName.toLowerCase() == myNick.toLowerCase()) {
        normalized = msg.copyWith(isOutgoing: true);
      }
    }
    _appendMessage(normalized);
  }

  Future<void> _backfillStanzaId(String chatJid, String messageId, String stanzaId) async {
    final list = state.messagesByChat[chatJid];
    if (list == null) return;
    final idx = list.indexWhere((m) => m.id == messageId);
    if (idx < 0 || list[idx].stanzaId == stanzaId) return;
    final updated = list[idx].copyWith(stanzaId: stanzaId);
    final nextList = List<XmppChatMessage>.from(list)..[idx] = updated;
    final nextMap = Map<String, List<XmppChatMessage>>.from(state.messagesByChat)
      ..[chatJid] = nextList;
    state = state.copyWith(messagesByChat: nextMap);
    final accJid = state.config?.bareJid;
    if (accJid != null) {
      await ref.read(localDatabaseProvider).saveXmppMessage(accJid, updated);
    }
  }

  Future<void> _appendMessage(XmppChatMessage msg) async {
    final chatJid = msg.chatJid.toLowerCase();
    final accJid = state.config?.bareJid;

    // If this chat's history hasn't been loaded into memory yet, hydrate from SQLite
    // first so already-stored messages (e.g. MUC join history replays) are recognized
    // as duplicates and don't spuriously increment unreadCount.
    List<XmppChatMessage>? hydratedFromDb;
    if (accJid != null && !state.messagesByChat.containsKey(chatJid)) {
      hydratedFromDb = await ref.read(localDatabaseProvider).loadXmppMessages(accJid, chatJid);
    }

    final map = Map<String, List<XmppChatMessage>>.from(state.messagesByChat);
    final list = List<XmppChatMessage>.from(
      map[chatJid] ?? hydratedFromDb ?? const [],
    );

    // XEP-0308 Last Message Correction: replace original message in-place when sender matches
    if (msg.replacesId != null && msg.replacesId!.isNotEmpty) {
      final origIdx = list.indexWhere(
        (m) =>
            m.matchesId(msg.replacesId!) &&
            ((m.isOutgoing && msg.isOutgoing) ||
                m.senderName.toLowerCase() == msg.senderName.toLowerCase() ||
                m.senderJid.toLowerCase() == msg.senderJid.toLowerCase()),
      );
      if (origIdx >= 0) {
        final corrected = list[origIdx].copyWith(
          body: msg.body,
          edited: true,
          stanzaId: (msg.stanzaId != null && msg.stanzaId!.isNotEmpty)
              ? msg.stanzaId
              : list[origIdx].stanzaId,
        );
        list[origIdx] = corrected;
        map[chatJid] = list;
        if (accJid != null) {
          await ref.read(localDatabaseProvider).saveXmppMessage(accJid, corrected);
        }
        final updatedContacts = Map<String, XmppContact>.from(state.contacts);
        final prev = updatedContacts[chatJid];
        if (prev != null && origIdx == list.length - 1) {
          updatedContacts[chatJid] = prev.copyWith(lastMessage: corrected.body);
        }
        state = state.copyWith(messagesByChat: map, contacts: updatedContacts);
        return;
      }
    }

    // Deduplicate by exact stanza/origin ID or near-identical MUC/MAM echo/replay
    final dupIdx = list.indexWhere((m) {
      if (m.id == msg.id) return true;
      if (msg.stanzaId != null &&
          msg.stanzaId!.isNotEmpty &&
          m.stanzaId == msg.stanzaId) {
        return true;
      }
      final sameSender = m.senderName.toLowerCase() == msg.senderName.toLowerCase() ||
          (m.isOutgoing && msg.isOutgoing);
      if (sameSender &&
          m.body == msg.body &&
          m.timestamp.difference(msg.timestamp).inSeconds.abs() <= 15) {
        return true;
      }
      return false;
    });
    final isDuplicate = dupIdx >= 0;

    if (!isDuplicate) {
      if (accJid != null) {
        await ref.read(localDatabaseProvider).saveXmppMessage(accJid, msg);
      }
      // Re-read latest map after async DB write so concurrent appends aren't lost
      final latestMap = Map<String, List<XmppChatMessage>>.from(state.messagesByChat);
      final latestList = List<XmppChatMessage>.from(
        latestMap[chatJid] ?? hydratedFromDb ?? const [],
      );
      latestList.add(msg);
      latestList.sort((a, b) => a.timestamp.compareTo(b.timestamp));
      latestMap[chatJid] = latestList;
      map
        ..clear()
        ..addAll(latestMap);
    } else {
      // Backfill server-assigned XEP-0359 stanzaId (e.g. MUC echo / MAM) onto stored message!
      final existing = list[dupIdx];
      if (msg.stanzaId != null &&
          msg.stanzaId!.isNotEmpty &&
          (existing.stanzaId == null || existing.stanzaId!.isEmpty)) {
        final patched = existing.copyWith(stanzaId: msg.stanzaId);
        list[dupIdx] = patched;
        if (accJid != null) {
          await ref.read(localDatabaseProvider).saveXmppMessage(accJid, patched);
        }
      }
      map[chatJid] = list;
    }

    final updatedContacts = Map<String, XmppContact>.from(state.contacts);
    final prev = updatedContacts[chatJid] ??
        XmppContact(bareJid: chatJid, isMuc: msg.isGroupchat);
    final isViewing =
        (state.isPanelOpen || state.isSurfaceVisible) && state.activeChatJid == chatJid;
    final isNewerThanLast =
        prev.lastMessageAt == null || !msg.timestamp.isBefore(prev.lastMessageAt!);
    final int nextUnread;
    if (isViewing || msg.isOutgoing) {
      nextUnread = 0;
    } else if (!msg.isArchive && !isDuplicate) {
      nextUnread = prev.unreadCount + 1;
    } else {
      nextUnread = prev.unreadCount;
    }
    updatedContacts[chatJid] = prev.copyWith(
      lastMessage: isNewerThanLast ? msg.body : prev.lastMessage,
      lastMessageAt: isNewerThanLast ? msg.timestamp : prev.lastMessageAt,
      unreadCount: nextUnread,
      isMuc: prev.isMuc || msg.isGroupchat,
    );

    state = state.copyWith(messagesByChat: map, contacts: updatedContacts);
    if (isViewing && !msg.isOutgoing && !msg.isArchive) {
      _sendDisplayedMarkerForChat(chatJid);
    }
  }

  void _onChatStateReceived(String bareJid, bool isTyping) {
    final updated = Map<String, XmppContact>.from(state.contacts);
    final prev = updated[bareJid];
    if (prev != null && prev.isTyping != isTyping) {
      updated[bareJid] = prev.copyWith(isTyping: isTyping);
      state = state.copyWith(contacts: updated);
    }
  }

  void _onReceiptReceived(String messageId) {
    ref.read(localDatabaseProvider).markXmppMessageDelivered(messageId);
    final map = <String, List<XmppChatMessage>>{};
    var changed = false;
    state.messagesByChat.forEach((jid, msgs) {
      map[jid] = msgs.map((m) {
        if (m.id == messageId && !m.delivered) {
          changed = true;
          return m.copyWith(delivered: true);
        }
        return m;
      }).toList();
    });
    if (changed) {
      state = state.copyWith(messagesByChat: map);
    }
  }

  void _onSubscriptionRequest(String fromBareJid) {
    if (state.pendingSubscriptions.contains(fromBareJid)) return;
    state = state.copyWith(
      pendingSubscriptions: [...state.pendingSubscriptions, fromBareJid],
    );
  }
}

final xmppProvider = NotifierProvider<XmppNotifier, XmppState>(XmppNotifier.new);
