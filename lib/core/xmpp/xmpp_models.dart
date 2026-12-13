// SPDX-License-Identifier: AGPL-3.0-or-later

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

  XmppChatMessage copyWith({
    String? body,
    bool? delivered,
    bool? isOutgoing,
    bool? isArchive,
    String? replacesId,
    bool? edited,
    bool? isEncrypted,
    bool? isOmemoUndecryptable,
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
