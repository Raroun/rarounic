// SPDX-License-Identifier: AGPL-3.0-or-later

import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../auth/secure_token_store.dart';
import '../state/app_providers.dart';
import 'xmpp_client.dart';
import 'xmpp_models.dart';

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
    this.diagnosticLogs = const [],
    this.loadingMamChats = const {},
    this.mamFirstIdByChat = const {},
    this.mamCompleteChats = const {},
    this.mamSyncedChats = const {},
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
  final List<String> diagnosticLogs;
  final Set<String> loadingMamChats;
  final Map<String, String?> mamFirstIdByChat;
  final Set<String> mamCompleteChats;
  final Set<String> mamSyncedChats;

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
    List<String>? diagnosticLogs,
    Set<String>? loadingMamChats,
    Map<String, String?>? mamFirstIdByChat,
    Set<String>? mamCompleteChats,
    Set<String>? mamSyncedChats,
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
        diagnosticLogs: diagnosticLogs ?? this.diagnosticLogs,
        loadingMamChats: loadingMamChats ?? this.loadingMamChats,
        mamFirstIdByChat: mamFirstIdByChat ?? this.mamFirstIdByChat,
        mamCompleteChats: mamCompleteChats ?? this.mamCompleteChats,
        mamSyncedChats: mamSyncedChats ?? this.mamSyncedChats,
      );
}

class XmppNotifier extends Notifier<XmppState> {
  static const _prefConfigKey = 'xmpp_config_v1';
  static const _prefPanelOpenKey = 'xmpp_panel_open_v1';
  static const _prefAutoConnectKey = 'xmpp_auto_connect_v1';
  static const _prefActiveChatKey = 'xmpp_active_chat_v1';
  static const _secretPasswordKey = 'rarounic_xmpp_password';
  static const _legacySecretPasswordKey = 'friendiverse_xmpp_password';

  final _tokenStore = SecureTokenStore();
  XmppClient? _client;
  bool _panelDirty = false;

  @override
  XmppState build() {
    ref.onDispose(() {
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

    final raw = await db.getPref(_prefConfigKey);
    if (raw == null || raw.isEmpty) return;
    try {
      final cfg = XmppConfig.fromJson(jsonDecode(raw) as Map<String, dynamic>);
      state = state.copyWith(config: cfg);
      final recentJids = await db.loadXmppRecentChats(cfg.bareJid);
      if (recentJids.isNotEmpty) {
        final updated = Map<String, XmppContact>.from(state.contacts);
        for (final jid in recentJids) {
          updated.putIfAbsent(jid, () => XmppContact(bareJid: jid));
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
    state = state.copyWith(isPanelOpen: open);
    await ref.read(localDatabaseProvider).setPref(_prefPanelOpenKey, open ? '1' : '0');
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
      onDiagnosticLog: _onDiagnosticLog,
    );

    await _client!.connect(config, password);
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
    // If the user taps a bookmarked MUC room that wasn't auto-joined yet, join it now!
    if (existing.isMuc && existing.presence == XmppPresenceState.offline) {
      final nick = existing.mucNick.isNotEmpty
          ? existing.mucNick
          : (state.config?.localPart ?? 'rarounic');
      _client?.joinMucRoom(clean, nick);
      updatedContacts[clean] = existing.copyWith(
        unreadCount: 0,
        presence: XmppPresenceState.online,
        mucNick: nick,
      );
    } else {
      updatedContacts[clean] = existing.copyWith(unreadCount: 0);
    }

    state = state.copyWith(activeChatJid: clean, contacts: updatedContacts);

    final accJid = state.config?.bareJid;
    if (accJid != null && !state.messagesByChat.containsKey(clean)) {
      final history = await ref.read(localDatabaseProvider).loadXmppMessages(accJid, clean);
      final map = Map<String, List<XmppChatMessage>>.from(state.messagesByChat);
      map[clean] = history;
      state = state.copyWith(messagesByChat: map);
    }

    // Auto-sync recent XEP-0313 MAM server history the first time a chat is opened
    if (_client?.isConnected == true && !state.mamSyncedChats.contains(clean)) {
      loadOlderHistory(clean);
    }
  }

  /// Fetches archived messages for [bareJid] via XEP-0313 MAM v2.
  /// The first call loads the latest 50 archived messages; subsequent calls page
  /// backwards using the RSM `<first>` cursor from the previous `<fin>` response.
  void loadOlderHistory(String bareJid, {int max = 50}) {
    final clean = bareJid.trim().toLowerCase();
    if (clean.isEmpty || _client == null || !_client!.isConnected) return;
    if (state.loadingMamChats.contains(clean) || state.mamCompleteChats.contains(clean)) return;

    final contact = state.contacts[clean];
    final isMuc = contact?.isMuc ?? clean.contains('@conference.');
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
    final loading = Set<String>.from(state.loadingMamChats)..remove(clean);
    final synced = {...state.mamSyncedChats, clean};
    final completeSet = Set<String>.from(state.mamCompleteChats);
    if (complete || failed || firstId == null || firstId.isEmpty) {
      completeSet.add(clean);
    }
    final cursors = Map<String, String?>.from(state.mamFirstIdByChat);
    if (firstId != null && firstId.isNotEmpty) {
      cursors[clean] = firstId;
    }
    state = state.copyWith(
      loadingMamChats: loading,
      mamSyncedChats: synced,
      mamCompleteChats: completeSet,
      mamFirstIdByChat: cursors,
    );
  }

  Future<void> sendMessage(String toBareJid, String body) async {
    final text = body.trim();
    if (text.isEmpty || _client == null || !_client!.isConnected) return;
    final clean = toBareJid.toLowerCase();
    final contact = state.contacts[clean];
    final isGroupchat = contact?.isMuc ?? false;

    final sent = _client!.sendMessage(
      toBareJid: clean,
      body: text,
      isGroupchat: isGroupchat,
    );

    // For 1:1 chats append immediately; for MUC rooms the server echoes back
    if (!isGroupchat) {
      await _appendMessage(sent);
    }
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
    _client?.joinMucRoom(clean, nick, password: password);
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
      presence: XmppPresenceState.online,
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

    state = state.copyWith(
      contacts: updatedContacts,
      messagesByChat: updatedMessages,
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
    state = state.copyWith(
      contacts: updatedContacts,
      messagesByChat: updatedMessages,
      clearActiveChat: state.activeChatJid == clean,
    );
  }

  // ---------------------------------------------------------------------------
  // Callbacks from XmppClient
  // ---------------------------------------------------------------------------

  void _onStatusChanged(XmppConnectionStatus status, {String? error}) {
    state = state.copyWith(
      status: status,
      error: error,
      clearError: error == null,
    );
    if (status == XmppConnectionStatus.connected &&
        state.activeChatJid != null &&
        !state.mamSyncedChats.contains(state.activeChatJid)) {
      loadOlderHistory(state.activeChatJid!);
    }
  }

  void _onRosterUpdated(List<XmppContact> incoming, {bool isPush = false}) {
    final updated = Map<String, XmppContact>.from(state.contacts);
    for (final c in incoming) {
      final prev = updated[c.bareJid];
      updated[c.bareJid] = prev != null
          ? prev.copyWith(name: c.name.isNotEmpty ? c.name : prev.name, subscription: c.subscription)
          : c;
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
      final alreadyJoined = prev?.isMuc == true && prev?.presence != XmppPresenceState.offline;

      if (b.autojoin) {
        if (!alreadyJoined) {
          _client?.joinMucRoom(clean, nick, password: b.password);
        }
        updated[clean] = (prev ?? XmppContact(bareJid: clean)).copyWith(
          name: b.name.trim().isNotEmpty ? b.name.trim() : prev?.name,
          isMuc: true,
          mucNick: nick,
          presence: XmppPresenceState.online,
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

  Future<void> _appendMessage(XmppChatMessage msg) async {
    final chatJid = msg.chatJid.toLowerCase();
    final accJid = state.config?.bareJid;
    final map = Map<String, List<XmppChatMessage>>.from(state.messagesByChat);
    final list = List<XmppChatMessage>.from(map[chatJid] ?? const []);

    // XEP-0308 Last Message Correction: replace original message in-place when sender matches
    if (msg.replacesId != null && msg.replacesId!.isNotEmpty) {
      final origIdx = list.indexWhere(
        (m) =>
            m.id == msg.replacesId &&
            (m.senderName.toLowerCase() == msg.senderName.toLowerCase() ||
                m.senderJid.toLowerCase() == msg.senderJid.toLowerCase()),
      );
      if (origIdx >= 0) {
        final corrected = list[origIdx].copyWith(body: msg.body, edited: true);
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

    // Deduplicate by exact stanza ID or near-identical MUC/MAM replay
    final isDuplicate = list.any((m) {
      if (m.id == msg.id) return true;
      if (m.senderName.toLowerCase() == msg.senderName.toLowerCase() &&
          m.body == msg.body &&
          m.timestamp.difference(msg.timestamp).inSeconds.abs() <= 5) {
        return true;
      }
      return false;
    });

    if (!isDuplicate) {
      if (accJid != null) {
        await ref.read(localDatabaseProvider).saveXmppMessage(accJid, msg);
      }
      list.add(msg);
      list.sort((a, b) => a.timestamp.compareTo(b.timestamp));
    }
    map[chatJid] = list;

    final updatedContacts = Map<String, XmppContact>.from(state.contacts);
    final prev = updatedContacts[chatJid] ??
        XmppContact(bareJid: chatJid, isMuc: msg.isGroupchat);
    final isViewing = state.isPanelOpen && state.activeChatJid == chatJid;
    final isNewerThanLast =
        prev.lastMessageAt == null || !msg.timestamp.isBefore(prev.lastMessageAt!);
    updatedContacts[chatJid] = prev.copyWith(
      lastMessage: isNewerThanLast ? msg.body : prev.lastMessage,
      lastMessageAt: isNewerThanLast ? msg.timestamp : prev.lastMessageAt,
      unreadCount: (!msg.isArchive && !msg.isOutgoing && !isViewing && !isDuplicate)
          ? prev.unreadCount + 1
          : prev.unreadCount,
      isMuc: prev.isMuc || msg.isGroupchat,
    );

    state = state.copyWith(messagesByChat: map, contacts: updatedContacts);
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
