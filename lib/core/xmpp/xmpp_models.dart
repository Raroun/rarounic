// SPDX-License-Identifier: AGPL-3.0-or-later

import 'dart:convert';

import 'package:material_ui/material_ui.dart';

enum XmppConnectionStatus {
  disconnected('Getrennt'),
  connecting('Verbinde…'),
  authenticating('Anmeldung…'),
  connected('Verbunden'),
  error('Fehler');

  const XmppConnectionStatus(this.label);
  final String label;
}

enum XmppPresenceState {
  online('online', 'Verfügbar', Color(0xFF22C55E)),
  chat('chat', 'Gesprächsbereit', Color(0xFF10B981)),
  away('away', 'Abwesend', Color(0xFFF59E0B)),
  xa('xa', 'Länger abwesend', Color(0xFFEA580C)),
  dnd('dnd', 'Bitte nicht stören', Color(0xFFEF4444)),
  offline('offline', 'Offline', Color(0xFF64748B));

  const XmppPresenceState(this.xmppShow, this.label, this.color);
  final String xmppShow;
  final String label;
  final Color color;

  static XmppPresenceState fromXmpp({String? type, String? show}) {
    if (type == 'unavailable') return XmppPresenceState.offline;
    return switch (show) {
      'chat' => XmppPresenceState.chat,
      'away' => XmppPresenceState.away,
      'xa' => XmppPresenceState.xa,
      'dnd' => XmppPresenceState.dnd,
      _ => XmppPresenceState.online,
    };
  }
}

class XmppConfig {
  const XmppConfig({
    required this.jid,
    this.host = '',
    this.port = 5222,
    this.useDirectTls = false,
    this.allowSelfSigned = false,
    this.resource = 'rarounic',
  });

  final String jid; // user@domain
  final String host; // empty => use domain (or SRV)
  final int port;
  final bool useDirectTls;
  final bool allowSelfSigned;
  final String resource;

  String get localPart {
    final idx = jid.indexOf('@');
    return idx > 0 ? jid.substring(0, idx).trim() : jid.trim();
  }

  String get domain {
    final idx = jid.indexOf('@');
    if (idx <= 0 || idx >= jid.length - 1) return '';
    final rest = jid.substring(idx + 1).trim();
    final slash = rest.indexOf('/');
    return slash > 0 ? rest.substring(0, slash) : rest;
  }

  String get bareJid => '${localPart.toLowerCase()}@${domain.toLowerCase()}';
  String get effectiveHost => host.trim().isNotEmpty ? host.trim() : domain;

  Map<String, dynamic> toJson() => {
        'jid': jid,
        'host': host,
        'port': port,
        'use_direct_tls': useDirectTls,
        'allow_self_signed': allowSelfSigned,
        'resource': resource,
      };

  factory XmppConfig.fromJson(Map<String, dynamic> json) => XmppConfig(
        jid: json['jid']?.toString() ?? '',
        host: json['host']?.toString() ?? '',
        port: (json['port'] as num?)?.toInt() ?? 5222,
        useDirectTls: json['use_direct_tls'] == true,
        allowSelfSigned: json['allow_self_signed'] == true,
        resource: json['resource']?.toString() ?? 'rarounic',
      );
}

class XmppContact {
  const XmppContact({
    required this.bareJid,
    this.name = '',
    this.subscription = 'none',
    this.presence = XmppPresenceState.offline,
    this.statusText = '',
    this.isMuc = false,
    this.mucNick = '',
    this.isTyping = false,
    this.unreadCount = 0,
    this.lastMessage = '',
    this.lastMessageAt,
  });

  final String bareJid;
  final String name;
  final String subscription;
  final XmppPresenceState presence;
  final String statusText;
  final bool isMuc;
  final String mucNick;
  final bool isTyping;
  final int unreadCount;
  final String lastMessage;
  final DateTime? lastMessageAt;

  String get displayName {
    if (name.trim().isNotEmpty) return name.trim();
    final at = bareJid.indexOf('@');
    return at > 0 ? bareJid.substring(0, at) : bareJid;
  }

  XmppContact copyWith({
    String? name,
    String? subscription,
    XmppPresenceState? presence,
    String? statusText,
    bool? isMuc,
    String? mucNick,
    bool? isTyping,
    int? unreadCount,
    String? lastMessage,
    DateTime? lastMessageAt,
  }) =>
      XmppContact(
        bareJid: bareJid,
        name: name ?? this.name,
        subscription: subscription ?? this.subscription,
        presence: presence ?? this.presence,
        statusText: statusText ?? this.statusText,
        isMuc: isMuc ?? this.isMuc,
        mucNick: mucNick ?? this.mucNick,
        isTyping: isTyping ?? this.isTyping,
        unreadCount: unreadCount ?? this.unreadCount,
        lastMessage: lastMessage ?? this.lastMessage,
        lastMessageAt: lastMessageAt ?? this.lastMessageAt,
      );
}

class XmppChatMessage {
  const XmppChatMessage({
    required this.id,
    required this.chatJid,
    required this.senderJid,
    required this.senderName,
    required this.body,
    required this.timestamp,
    required this.isOutgoing,
    this.isGroupchat = false,
    this.delivered = false,
    this.isArchive = false,
    this.replacesId,
    this.edited = false,
    this.isEncrypted = false,
    this.isOmemoUndecryptable = false,
    this.stanzaId,
    this.replyToId,
    this.replyToJid,
    this.retracted = false,
  });

  final String id;
  final String chatJid;
  final String senderJid;
  final String senderName;
  final String body;
  final DateTime timestamp;
  final bool isOutgoing;
  final bool isGroupchat;
  final bool delivered;
  final bool isArchive;
  final String? replacesId;
  final bool edited;
  final bool isEncrypted;
  final bool isOmemoUndecryptable;

  /// XEP-0359 server/MUC-assigned unique stanza ID (used by Conversations for
  /// MUC XEP-0333 displayed markers, XEP-0444 reactions, XEP-0461 replies & XEP-0424 retractions).
  final String? stanzaId;

  /// XEP-0461 target message ID & sender JID when this message is a reply.
  final String? replyToId;
  final String? replyToJid;

  /// XEP-0424 flag when the sender retracted this message.
  final bool retracted;

  /// Matches either the client stanza/origin ID or the server-stamped XEP-0359 stanza ID.
  bool matchesId(String targetId) =>
      targetId.isNotEmpty && (id == targetId || (stanzaId != null && stanzaId == targetId));

  /// Canonical ID to reference in XEP-0333 / XEP-0444 / XEP-0461 / XEP-0424:
  /// in MUC rooms, XEP-0359 `stanza-id` is authoritative; in 1:1 chats, `id` is standard.
  String referenceId({bool? preferStanzaId}) {
    final useStanza = preferStanzaId ?? isGroupchat;
    if (useStanza && stanzaId != null && stanzaId!.isNotEmpty) return stanzaId!;
    return id;
  }

  XmppChatMessage copyWith({
    String? body,
    bool? delivered,
    bool? isOutgoing,
    bool? isArchive,
    String? replacesId,
    bool? edited,
    bool? isEncrypted,
    bool? isOmemoUndecryptable,
    String? stanzaId,
    String? replyToId,
    String? replyToJid,
    bool? retracted,
  }) =>
      XmppChatMessage(
        id: id,
        chatJid: chatJid,
        senderJid: senderJid,
        senderName: senderName,
        body: body ?? this.body,
        timestamp: timestamp,
        isOutgoing: isOutgoing ?? this.isOutgoing,
        isGroupchat: isGroupchat,
        delivered: delivered ?? this.delivered,
        isArchive: isArchive ?? this.isArchive,
        replacesId: replacesId ?? this.replacesId,
        edited: edited ?? this.edited,
        isEncrypted: isEncrypted ?? this.isEncrypted,
        isOmemoUndecryptable: isOmemoUndecryptable ?? this.isOmemoUndecryptable,
        stanzaId: stanzaId ?? this.stanzaId,
        replyToId: replyToId ?? this.replyToId,
        replyToJid: replyToJid ?? this.replyToJid,
        retracted: retracted ?? this.retracted,
      );

  Map<String, Object?> toDbMap(String accountJid) => {
        'id': id,
        'account_jid': accountJid,
        'chat_jid': chatJid,
        'sender_jid': senderJid,
        'sender_name': senderName,
        'body': body,
        'timestamp': timestamp.millisecondsSinceEpoch,
        'is_outgoing': isOutgoing ? 1 : 0,
        'is_groupchat': isGroupchat ? 1 : 0,
        'delivered': delivered ? 1 : 0,
        'is_encrypted': isEncrypted ? 1 : 0,
        'edited': edited ? 1 : 0,
        'stanza_id': stanzaId,
        'reply_to_id': replyToId,
        'reply_to_jid': replyToJid,
        'retracted': retracted ? 1 : 0,
      };

  factory XmppChatMessage.fromDbMap(Map<String, Object?> m) => XmppChatMessage(
        id: m['id'] as String,
        chatJid: m['chat_jid'] as String,
        senderJid: m['sender_jid'] as String,
        senderName: m['sender_name'] as String,
        body: m['body'] as String,
        timestamp: DateTime.fromMillisecondsSinceEpoch(m['timestamp'] as int),
        isOutgoing: (m['is_outgoing'] as int) == 1,
        isGroupchat: (m['is_groupchat'] as int) == 1,
        delivered: (m['delivered'] as int) == 1,
        isEncrypted: ((m['is_encrypted'] as int?) ?? 0) == 1,
        edited: ((m['edited'] as int?) ?? 0) == 1,
        stanzaId: m['stanza_id'] as String?,
        replyToId: m['reply_to_id'] as String?,
        replyToJid: m['reply_to_jid'] as String?,
        retracted: ((m['retracted'] as int?) ?? 0) == 1,
      );
}

/// XEP-0333 (`urn:xmpp:chat-markers:0`) displayed/read marker per participant.
class XmppReadMarker {
  const XmppReadMarker({
    required this.chatJid,
    required this.readerId,
    required this.readerName,
    required this.messageId,
    required this.timestamp,
    this.isOwnMarker = false,
  });

  final String chatJid;
  final String readerId;
  final String readerName;
  final String messageId;
  final DateTime timestamp;
  final bool isOwnMarker;

  Map<String, Object?> toDbMap(String accountJid) => {
        'account_jid': accountJid.toLowerCase(),
        'chat_jid': chatJid.toLowerCase(),
        'reader_id': readerId.toLowerCase(),
        'reader_name': readerName,
        'message_id': messageId,
        'timestamp': timestamp.millisecondsSinceEpoch,
      };

  factory XmppReadMarker.fromDbMap(Map<String, Object?> m) => XmppReadMarker(
        chatJid: m['chat_jid'] as String,
        readerId: m['reader_id'] as String,
        readerName: m['reader_name'] as String,
        messageId: m['message_id'] as String,
        timestamp: DateTime.fromMillisecondsSinceEpoch(m['timestamp'] as int),
      );
}

/// XEP-0444 (`urn:xmpp:reactions:0`) reaction set from one sender for one message.
class XmppReactionEntry {
  const XmppReactionEntry({
    required this.chatJid,
    required this.messageId,
    required this.senderId,
    required this.senderName,
    required this.emojis,
    required this.timestamp,
  });

  final String chatJid;
  final String messageId;
  final String senderId;
  final String senderName;
  final List<String> emojis;
  final DateTime timestamp;

  Map<String, Object?> toDbMap(String accountJid) => {
        'account_jid': accountJid.toLowerCase(),
        'chat_jid': chatJid.toLowerCase(),
        'message_id': messageId,
        'sender_id': senderId.toLowerCase(),
        'sender_name': senderName,
        'emojis_json': jsonEncode(emojis),
        'timestamp': timestamp.millisecondsSinceEpoch,
      };

  factory XmppReactionEntry.fromDbMap(Map<String, Object?> m) {
    final raw = m['emojis_json'] as String? ?? '[]';
    List<String> list = const [];
    try {
      final decoded = jsonDecode(raw);
      if (decoded is List) {
        list = decoded.map((e) => e.toString()).where((s) => s.isNotEmpty).toList();
      }
    } catch (_) {}
    return XmppReactionEntry(
      chatJid: m['chat_jid'] as String,
      messageId: m['message_id'] as String,
      senderId: m['sender_id'] as String,
      senderName: m['sender_name'] as String,
      emojis: list,
      timestamp: DateTime.fromMillisecondsSinceEpoch(m['timestamp'] as int),
    );
  }
}

/// XEP-0424 (`urn:xmpp:message-retract:1` / `:0`) incoming message retraction event.
class XmppRetractionEvent {
  const XmppRetractionEvent({
    required this.chatJid,
    required this.targetMessageId,
    required this.senderId,
    required this.senderName,
    required this.isGroupchat,
    required this.isOutgoing,
  });

  final String chatJid;
  final String targetMessageId;
  final String senderId;
  final String senderName;
  final bool isGroupchat;
  final bool isOutgoing;
}

/// XEP-0045 MUC room occupant or affiliated member (online via `<presence>` or
/// offline via `muc#admin` affiliation queries).
class XmppMucMember {
  const XmppMucMember({
    required this.roomJid,
    required this.key,
    this.nick = '',
    this.bareJid = '',
    this.affiliation = 'none',
    this.role = 'none',
    this.presence = XmppPresenceState.offline,
    this.statusText = '',
  });

  final String roomJid;

  /// Canonical lowercase key: `bareJid` when known, else `nick`.
  final String key;
  final String nick;
  final String bareJid;
  final String affiliation; // owner | admin | member | none
  final String role; // moderator | participant | visitor | none
  final XmppPresenceState presence;
  final String statusText;

  bool get isOnline => presence != XmppPresenceState.offline;

  String get displayName {
    if (nick.trim().isNotEmpty) return nick.trim();
    if (bareJid.isNotEmpty) {
      final at = bareJid.indexOf('@');
      return at > 0 ? bareJid.substring(0, at) : bareJid;
    }
    return key;
  }

  int get rankWeight {
    if (affiliation == 'owner') return 0;
    if (affiliation == 'admin') return 1;
    if (role == 'moderator') return 2;
    if (affiliation == 'member') return 3;
    return 4;
  }

  String badgeLabel(bool isDe) {
    if (affiliation == 'owner') return isDe ? 'Besitzer' : 'Owner';
    if (affiliation == 'admin') return 'Admin';
    if (role == 'moderator') return 'Mod';
    return '';
  }

  XmppMucMember copyWith({
    String? key,
    String? nick,
    String? bareJid,
    String? affiliation,
    String? role,
    XmppPresenceState? presence,
    String? statusText,
  }) =>
      XmppMucMember(
        roomJid: roomJid,
        key: key ?? this.key,
        nick: nick ?? this.nick,
        bareJid: bareJid ?? this.bareJid,
        affiliation: affiliation ?? this.affiliation,
        role: role ?? this.role,
        presence: presence ?? this.presence,
        statusText: statusText ?? this.statusText,
      );
}

/// XEP-0402 (`urn:xmpp:bookmarks:1`) / XEP-0048 (`storage:bookmarks`) MUC bookmark.
class XmppBookmark {
  const XmppBookmark({
    required this.roomJid,
    this.name = '',
    this.nick = '',
    this.autojoin = true,
    this.password = '',
  });

  final String roomJid;
  final String name;
  final String nick;
  final bool autojoin;
  final String password;
}
