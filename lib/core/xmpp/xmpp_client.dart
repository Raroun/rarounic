// SPDX-License-Identifier: AGPL-3.0-or-later

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:xml/xml.dart';

import 'xmpp_models.dart';
import 'xmpp_omemo.dart';
import 'xmpp_scram.dart';

/// Raw incoming OMEMO `<message>` stanza before decryption in [XmppNotifier].
class XmppIncomingEncryptedMessage {
  const XmppIncomingEncryptedMessage({
    required this.id,
    required this.chatJid,
    required this.senderJid,
    required this.senderBareJid,
    required this.senderName,
    required this.timestamp,
    required this.isOutgoing,
    required this.isGroupchat,
    required this.isArchive,
    required this.encryptedElement,
    this.replacesId,
    this.fallbackBody = '',
    this.stanzaId,
    this.replyToId,
    this.replyToJid,
  });

  final String id;
  final String chatJid;
  final String senderJid;
  final String senderBareJid;
  final String senderName;
  final DateTime timestamp;
  final bool isOutgoing;
  final bool isGroupchat;
  final bool isArchive;
  final XmlElement encryptedElement;
  final String? replacesId;
  final String fallbackBody;
  final String? stanzaId;
  final String? replyToId;
  final String? replyToJid;
}

/// Pure-Dart RFC 6120 / RFC 6121 XMPP Client with:
/// - TCP + STARTTLS (5222) and Direct TLS (5223)
/// - SASL SCRAM-SHA-256, SCRAM-SHA-1, and PLAIN
/// - Resource Binding, Roster fetch/push, Presence, 1:1 Chat
/// - XEP-0045 MUC (Groupchat), XEP-0085 Chat States, XEP-0184 Delivery Receipts
/// - XEP-0199 Ping keepalive, XEP-0280 Message Carbons
/// - XEP-0308 Last Message Correction, XEP-0313 Message Archive Management (MAM v2)
/// - XEP-0384 OMEMO End-to-End Encryption (PEP devicelists, bundles & encrypted stanzas)
class XmppClient {
  XmppClient({
    required this.onStatusChanged,
    required this.onRosterUpdated,
    required this.onPresenceReceived,
    required this.onMessageReceived,
    required this.onChatStateReceived,
    required this.onReceiptReceived,
    required this.onSubscriptionRequest,
    this.onBookmarksReceived,
    this.onBookmarkRetracted,
    this.onMamFinished,
    this.onEncryptedMessageReceived,
    this.onOmemoDeviceListReceived,
    this.onOmemoBundleReceived,
    this.onMucMemberDiscovered,
    this.onMucOccupantUpdated,
    this.onReadMarkerReceived,
    this.onReactionReceived,
    this.onRetractionReceived,
    this.onAvatarHashReceived,
    this.onAvatarDataReceived,
    this.onStreamResumed,
    this.onDiagnosticLog,
  });

  final void Function(XmppConnectionStatus status, {String? error}) onStatusChanged;
  final void Function(List<XmppContact> contacts, {bool isPush}) onRosterUpdated;
  final void Function(String bareJid, XmppPresenceState state, String statusText) onPresenceReceived;
  final void Function(XmppChatMessage message) onMessageReceived;
  final void Function(String bareJid, bool isTyping) onChatStateReceived;
  final void Function(String messageId) onReceiptReceived;
  final void Function(String fromBareJid) onSubscriptionRequest;
  final void Function(List<XmppBookmark> bookmarks)? onBookmarksReceived;
  final void Function(String roomBareJid)? onBookmarkRetracted;
  final void Function(
    String chatJid, {
    String? firstId,
    required bool complete,
    bool failed,
  })? onMamFinished;
  final void Function(XmppIncomingEncryptedMessage message)? onEncryptedMessageReceived;
  final void Function(String bareJid, List<int> deviceIds, {bool failed})?
      onOmemoDeviceListReceived;
  final void Function(String bareJid, int deviceId, OmemoBundle? bundle)? onOmemoBundleReceived;
  final void Function(String roomBareJid, String memberBareJid, {String? nick})?
      onMucMemberDiscovered;
  final void Function(XmppMucMember member, {bool isAffiliationOnly})? onMucOccupantUpdated;
  final void Function(XmppReadMarker marker)? onReadMarkerReceived;
  final void Function(XmppReactionEntry reaction)? onReactionReceived;
  final void Function(XmppRetractionEvent retraction)? onRetractionReceived;
  final void Function(String bareJid, String hash)? onAvatarHashReceived;
  final void Function(String bareJid, String hash, Uint8List bytes)? onAvatarDataReceived;
  final void Function()? onStreamResumed;
  final void Function(String line)? onDiagnosticLog;

  Socket? _socket;
  StreamSubscription<Uint8List>? _sub;
  Timer? _pingTimer;
  XmppConfig? _config;
  String _password = '';
  bool _tlsActive = false;
  bool _authenticated = false;
  bool _bound = false;
  int _iqSeq = 1;
  XmppScramAuthenticator? _scram;
  final _framer = XmlStanzaFramer();
  final Map<String, ({String chatJid, bool isMuc})> _pendingMamQueries = {};
  final Map<String, String> _pendingOmemoDeviceLists = {};
  final Map<String, ({String bareJid, int deviceId})> _pendingOmemoBundles = {};
  final Map<String, String> _pendingOmemoPublishFallbacks = {};
  final Map<String, String> _pendingMucMemberQueries = {};
  final Map<String, Completer<List<String>>> _pendingDiscoItems = {};
  final Map<String, Completer<({bool hasUpload, int? maxSize})>> _pendingDiscoInfo = {};
  final Map<
      String,
      Completer<({String putUrl, String getUrl, Map<String, String> putHeaders})?>>
      _pendingUploadSlots = {};
  String? _httpUploadServiceJid;
  int? _httpUploadMaxFileSize;

  // XEP-0198 Stream Management state (`urn:xmpp:sm:3`)
  bool _smSupported = false;
  bool _smEnabled = false;
  String? _smId;
  String? _smAccountJid;
  int _smInboundCount = 0;
  int _smOutboundCount = 0;
  final List<({int seq, String xml})> _smUnacked = [];

  // XEP-0084 User Avatar pending IQ queries
  final Map<String, String> _pendingAvatarMetadata = {};
  final Map<String, ({String bareJid, String hash})> _pendingAvatarData = {};

  /// Non-anonymous MUC member tracking: roomBareJid -> {nickLower -> realBareJid}
  final Map<String, Map<String, String>> _mucNickToBareJid = {};
  final Map<String, Set<String>> _mucMembers = {};

  /// MUC rooms for which a join `<presence>` was actually sent on the active stream.
  final Set<String> _joinedMucRooms = {};

  String? get boundJid => _config?.bareJid;
  bool get isConnected => _bound && _socket != null;
  bool get isStreamManagementEnabled => _smEnabled;
  bool get hasResumableSession => _smId != null && _smId!.isNotEmpty;
  bool hasJoinedMuc(String roomBareJid) => _joinedMucRooms.contains(_bareJid(roomBareJid));

  Set<String> getMucMemberJids(String roomBareJid) =>
      Set.unmodifiable(_mucMembers[roomBareJid.toLowerCase()] ?? const {});

  String? resolveMucSenderBareJid(String roomBareJid, String nick) =>
      _mucNickToBareJid[roomBareJid.toLowerCase()]?[nick.toLowerCase()];

  Future<void> connect(XmppConfig config, String password) async {
    final sameAccountResume =
        _smId != null && _smAccountJid != null && _smAccountJid == config.bareJid;
    await disconnect(silent: true, keepSmResume: sameAccountResume);
    _config = config;
    _password = password;
    _tlsActive = config.useDirectTls;
    _authenticated = false;
    _bound = false;
    _smSupported = false;
    _smEnabled = false;
    if (!sameAccountResume) {
      _smId = null;
      _smAccountJid = null;
      _smInboundCount = 0;
      _smOutboundCount = 0;
      _smUnacked.clear();
      _joinedMucRooms.clear();
    }
    _scram = null;
    _httpUploadServiceJid = null;
    _httpUploadMaxFileSize = null;
    _framer.reset();

    if (config.domain.isEmpty || config.localPart.isEmpty) {
      onStatusChanged(XmppConnectionStatus.error, error: 'Ungültige JID (Format: benutzer@server.tld)');
      return;
    }

    onStatusChanged(XmppConnectionStatus.connecting);

    try {
      final manualHost = config.host.trim();
      final useAutoDiscovery =
          manualHost.isEmpty || manualHost.toLowerCase() == config.domain.toLowerCase();

      final candidates = <({String host, int port, bool directTls})>[];

      if (useAutoDiscovery && !config.useDirectTls) {
        final discovered = await _discoverXmppEndpoints(config.domain);
        candidates.addAll(discovered);
      }

      // Always include direct fallback (or explicit manual override first)
      if (!useAutoDiscovery || config.useDirectTls || candidates.isEmpty) {
        candidates.add((
          host: config.effectiveHost,
          port: config.port,
          directTls: config.useDirectTls,
        ));
      } else {
        candidates.add((host: config.domain, port: 5222, directTls: false));
      }

      Object? lastError;
      Socket? connectedSocket;
      bool usedDirectTls = false;

      for (final c in candidates) {
        try {
          if (c.directTls) {
            final raw = await Socket.connect(
              c.host,
              c.port,
              timeout: const Duration(seconds: 12),
            );
            connectedSocket = await SecureSocket.secure(
              raw,
              host: config.domain,
              supportedProtocols: const ['xmpp-client'],
              onBadCertificate: config.allowSelfSigned ? (_) => true : null,
            );
            usedDirectTls = true;
          } else {
            connectedSocket = await Socket.connect(
              c.host,
              c.port,
              timeout: const Duration(seconds: 12),
            );
            usedDirectTls = false;
          }
          break;
        } catch (e) {
          lastError = e;
        }
      }

      if (connectedSocket == null) {
        throw lastError ?? const SocketException('Kein XMPP-Server erreichbar');
      }

      _socket = connectedSocket;
      _tlsActive = usedDirectTls;
      _listenSocket(_socket!);
      _openStream();
    } catch (e) {
      onStatusChanged(XmppConnectionStatus.error, error: 'Verbindung fehlgeschlagen: $e');
      await disconnect(silent: true);
    }
  }

  Future<void> disconnect({bool silent = false, bool keepSmResume = false}) async {
    _pingTimer?.cancel();
    _pingTimer = null;
    if (_socket != null) {
      try {
        if (!keepSmResume) {
          if (_bound) _sendRaw('<presence type="unavailable"/>', trackSm: false);
          _sendRaw('</stream:stream>', trackSm: false);
        }
      } catch (_) {}
    }
    await _sub?.cancel();
    _sub = null;
    try {
      await _socket?.close();
    } catch (_) {}
    _socket = null;
    _bound = false;
    _authenticated = false;
    _tlsActive = false;
    _smEnabled = false;
    if (!keepSmResume) {
      _smId = null;
      _smAccountJid = null;
      _smInboundCount = 0;
      _smOutboundCount = 0;
      _smUnacked.clear();
      _joinedMucRooms.clear();
    }
    _framer.reset();
    if (!silent) {
      onStatusChanged(XmppConnectionStatus.disconnected);
    }
  }

  void _listenSocket(Socket sock) {
    _sub?.cancel();
    _sub = sock.listen(
      (bytes) {
        final chunk = utf8.decode(bytes, allowMalformed: true);
        final stanzas = _framer.feed(chunk);
        for (final raw in stanzas) {
          _handleRawStanza(raw);
        }
      },
      onError: (Object err) {
        final keepSm = _smId != null && _smId!.isNotEmpty;
        onStatusChanged(XmppConnectionStatus.error, error: 'Stream-Fehler: $err');
        disconnect(silent: true, keepSmResume: keepSm);
      },
      onDone: () {
        if (_socket == sock) {
          onStatusChanged(XmppConnectionStatus.disconnected);
          _socket = null;
          _bound = false;
          _smEnabled = false;
        }
      },
      cancelOnError: false,
    );
  }

  void _openStream() {
    final domain = _xmlEscape(_config!.domain);
    _framer.reset();
    _sendRaw(
      '<?xml version="1.0"?>'
      '<stream:stream to="$domain" xmlns="jabber:client" '
      'xmlns:stream="http://etherx.jabber.org/streams" version="1.0">',
      trackSm: false,
    );
  }

  void _sendRaw(String xml, {bool trackSm = true}) {
    final sock = _socket;
    if (sock == null) return;
    if (trackSm &&
        _smEnabled &&
        (xml.startsWith('<message') || xml.startsWith('<presence') || xml.startsWith('<iq'))) {
      _smOutboundCount = (_smOutboundCount + 1) & 0xFFFFFFFF;
      _smUnacked.add((seq: _smOutboundCount, xml: xml));
      if (_smUnacked.length > 120) {
        _smUnacked.removeAt(0);
      }
    }
    sock.add(utf8.encode(xml));
  }

  void _pruneSmAcked(int ackH) {
    _smUnacked.removeWhere((item) {
      final diff = (ackH - item.seq) & 0xFFFFFFFF;
      return diff == 0 || diff < 0x80000000;
    });
  }

  void _sendResourceBind() {
    final resource = '${_config!.resource}_${Random().nextInt(8999) + 1000}';
    _sendRaw(
      '<iq type="set" id="bind_${_iqSeq++}">'
      '<bind xmlns="urn:ietf:params:xml:ns:xmpp-bind">'
      '<resource>${_xmlEscape(resource)}</resource>'
      '</bind></iq>',
      trackSm: false,
    );
  }

  Future<void> _handleRawStanza(String raw) async {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return;

    // Closing stream tag
    if (trimmed.startsWith('</stream:stream')) {
      await disconnect();
      return;
    }

    XmlDocument doc;
    try {
      doc = XmlDocument.parse(trimmed);
    } catch (_) {
      return;
    }
    final root = doc.rootElement;
    final tag = root.name.local;
    final xmlns = root.getAttribute('xmlns') ?? '';

    // XEP-0198 Stream Management nonzas (`urn:xmpp:sm:3`)
    if (xmlns == 'urn:xmpp:sm:3') {
      switch (tag) {
        case 'enabled':
          _smEnabled = true;
          _smInboundCount = 0;
          _smOutboundCount = 0;
          _smUnacked.clear();
          final resumeAttr = (root.getAttribute('resume') ?? '').toLowerCase();
          if (resumeAttr == 'true' || resumeAttr == '1') {
            _smId = root.getAttribute('id');
            _smAccountJid = _config?.bareJid;
          } else {
            _smId = null;
            _smAccountJid = null;
          }
          onDiagnosticLog?.call(
            'XEP-0198 Stream Management aktiv (resume=${_smId != null ? "ja" : "nein"})',
          );
          break;
        case 'r':
          _sendRaw('<a xmlns="urn:xmpp:sm:3" h="$_smInboundCount"/>', trackSm: false);
          break;
        case 'a':
          final h = int.tryParse(root.getAttribute('h') ?? '');
          if (h != null) _pruneSmAcked(h);
          break;
        case 'resumed':
          final h = int.tryParse(root.getAttribute('h') ?? '') ?? _smOutboundCount;
          _bound = true;
          _smEnabled = true;
          _pruneSmAcked(h);
          for (final item in List.of(_smUnacked)) {
            _sendRaw(item.xml, trackSm: false);
          }
          _startPingTimer();
          onDiagnosticLog?.call(
            'XEP-0198 Stream nahtlos fortgesetzt (h=$h, erneut gesendet=${_smUnacked.length})',
          );
          onStatusChanged(XmppConnectionStatus.connected);
          onStreamResumed?.call();
          break;
        case 'failed':
          _smEnabled = false;
          _smId = null;
          _smAccountJid = null;
          _smInboundCount = 0;
          _smOutboundCount = 0;
          _smUnacked.clear();
          _joinedMucRooms.clear();
          onDiagnosticLog?.call('XEP-0198 Resume abgelehnt – normale Anmeldung');
          if (!_bound && _authenticated) {
            _sendResourceBind();
          }
          break;
      }
      return;
    }

    if (_smEnabled && (tag == 'iq' || tag == 'presence' || tag == 'message')) {
      _smInboundCount = (_smInboundCount + 1) & 0xFFFFFFFF;
    }

    switch (tag) {
      case 'features':
        await _handleFeatures(root);
        break;
      case 'proceed':
        await _upgradeToTls();
        break;
      case 'challenge':
        _handleSaslChallenge(root.innerText);
        break;
      case 'success':
        if (_scram != null && root.innerText.trim().isNotEmpty) {
          _scram!.verifyServerFinalBase64(root.innerText);
        }
        _authenticated = true;
        _openStream();
        break;
      case 'failure':
        final reason = root.childElements.map((e) => e.name.local).join(', ');
        onStatusChanged(
          XmppConnectionStatus.error,
          error: 'Anmeldung fehlgeschlagen (${reason.isEmpty ? "Ungültige Zugangsdaten" : reason})',
        );
        await disconnect(silent: true);
        break;
      case 'iq':
        _handleIq(root);
        break;
      case 'presence':
        _handlePresence(root);
        break;
      case 'message':
        _handleMessage(root);
        break;
      case 'error':
        onStatusChanged(XmppConnectionStatus.error, error: 'XMPP Stream-Fehler: ${root.innerText}');
        break;
    }
  }

  Future<void> _handleFeatures(XmlElement features) async {
    final hasStartTls = features.childElements.any((e) => e.name.local == 'starttls');
    if (hasStartTls && !_tlsActive) {
      _sendRaw('<starttls xmlns="urn:ietf:params:xml:ns:xmpp-tls"/>');
      return;
    }

    if (!_authenticated) {
      final mechParent = features.childElements.where((e) => e.name.local == 'mechanisms');
      final mechanisms = mechParent
          .expand((m) => m.childElements)
          .where((e) => e.name.local == 'mechanism')
          .map((e) => e.innerText.trim().toUpperCase())
          .toList();

      onStatusChanged(XmppConnectionStatus.authenticating);
      if (mechanisms.contains('SCRAM-SHA-256')) {
        _scram = XmppScramAuthenticator(
          username: _config!.localPart,
          password: _password,
          mechanism: 'SCRAM-SHA-256',
        );
        _sendRaw(
          '<auth xmlns="urn:ietf:params:xml:ns:xmpp-sasl" mechanism="SCRAM-SHA-256">'
          '${_scram!.buildClientFirstBase64()}</auth>',
        );
      } else if (mechanisms.contains('SCRAM-SHA-1')) {
        _scram = XmppScramAuthenticator(
          username: _config!.localPart,
          password: _password,
          mechanism: 'SCRAM-SHA-1',
        );
        _sendRaw(
          '<auth xmlns="urn:ietf:params:xml:ns:xmpp-sasl" mechanism="SCRAM-SHA-1">'
          '${_scram!.buildClientFirstBase64()}</auth>',
        );
      } else if (mechanisms.contains('PLAIN')) {
        final payload = base64Encode(utf8.encode('\u0000${_config!.localPart}\u0000$_password'));
        _sendRaw(
          '<auth xmlns="urn:ietf:params:xml:ns:xmpp-sasl" mechanism="PLAIN">$payload</auth>',
        );
      } else {
        onStatusChanged(
          XmppConnectionStatus.error,
          error: 'Kein unterstütztes SASL-Verfahren gefunden (${mechanisms.join(", ")})',
        );
      }
      return;
    }

    _smSupported = features.childElements.any(
      (e) => e.name.local == 'sm' && e.getAttribute('xmlns') == 'urn:xmpp:sm:3',
    );

    if (!_bound) {
      if (_smSupported && _smId != null && _smId!.isNotEmpty) {
        _sendRaw(
          '<resume xmlns="urn:xmpp:sm:3" h="$_smInboundCount" previd="${_xmlEscape(_smId!)}"/>',
          trackSm: false,
        );
      } else {
        _sendResourceBind();
      }
    }
  }

  Future<void> _upgradeToTls() async {
    final rawSock = _socket;
    if (rawSock == null) return;
    // IMPORTANT: Never call `_sub.cancel()` before `SecureSocket.secure()`!
    // Cancelling a dart:io Socket subscription closes the TCP socket, whereas
    // `SecureSocket.secure(rawSock)` internally calls `_detachRaw()` cleanly.
    _sub = null;
    try {
      final secure = await SecureSocket.secure(
        rawSock,
        host: _config!.domain,
        onBadCertificate: _config!.allowSelfSigned ? (_) => true : null,
      );
      _socket = secure;
      _tlsActive = true;
      _listenSocket(secure);
      _openStream();
    } catch (e) {
      onStatusChanged(XmppConnectionStatus.error, error: 'TLS-Upgrade fehlgeschlagen: $e');
      await disconnect(silent: true);
    }
  }

  void _handleSaslChallenge(String challengeB64) {
    if (_scram == null) return;
    try {
      final responseB64 = _scram!.handleServerFirstBase64(challengeB64);
      _sendRaw(
        '<response xmlns="urn:ietf:params:xml:ns:xmpp-sasl">$responseB64</response>',
      );
    } catch (e) {
      onStatusChanged(XmppConnectionStatus.error, error: 'SCRAM-Fehler: $e');
      disconnect(silent: true);
    }
  }

  void _handleIq(XmlElement iq) {
    final id = iq.getAttribute('id') ?? '';
    final type = iq.getAttribute('type') ?? '';
    final from = iq.getAttribute('from');

    // Respond to XEP-0199 Ping from server
    if (type == 'get' && iq.childElements.any((e) => e.name.local == 'ping')) {
      final toAttr = from != null ? ' to="${_xmlEscape(from)}"' : '';
      _sendRaw('<iq type="result" id="${_xmlEscape(id)}"$toAttr/>');
      return;
    }

    // Respond to XEP-0030 Service Discovery (disco#info) advertising OMEMO & Bookmarks PEP notify
    final discoQuery = iq.childElements
        .where(
          (e) =>
              e.name.local == 'query' &&
              e.getAttribute('xmlns') == 'http://jabber.org/protocol/disco#info',
        )
        .firstOrNull;
    if (type == 'get' && discoQuery != null) {
      final toAttr = from != null ? ' to="${_xmlEscape(from)}"' : '';
      final nodeAttr = discoQuery.getAttribute('node');
      final nodePart = nodeAttr != null ? ' node="${_xmlEscape(nodeAttr)}"' : '';
      _sendRaw(
        '<iq type="result" id="${_xmlEscape(id)}"$toAttr>'
        '<query xmlns="http://jabber.org/protocol/disco#info"$nodePart>'
        '<identity category="client" type="pc" name="Rarounic"/>'
        '<feature var="http://jabber.org/protocol/disco#info"/>'
        '<feature var="http://jabber.org/protocol/chatstates"/>'
        '<feature var="urn:xmpp:receipts"/>'
        '<feature var="urn:xmpp:chat-markers:0"/>'
        '<feature var="urn:xmpp:reactions:0"/>'
        '<feature var="urn:xmpp:reply:0"/>'
        '<feature var="urn:xmpp:message-retract:1"/>'
        '<feature var="urn:xmpp:message-correct:0"/>'
        '<feature var="urn:xmpp:bookmarks:1+notify"/>'
        '<feature var="urn:xmpp:avatar:metadata+notify"/>'
        '<feature var="$omemoDeviceListNode+notify"/>'
        '</query>'
        '</iq>',
      );
      return;
    }

    // Bind response -> finalize connection, request roster, enable carbons, send presence!
    if (id.startsWith('bind_') && type == 'result') {
      _bound = true;
      if (_smSupported && !_smEnabled) {
        _sendRaw('<enable xmlns="urn:xmpp:sm:3" resume="true"/>', trackSm: false);
      }
      _sendRaw(
        '<iq type="set" id="sess_${_iqSeq++}">'
        '<session xmlns="urn:ietf:params:xml:ns:xmpp-session"/>'
        '</iq>',
      );
      _sendRaw(
        '<iq type="get" id="roster_${_iqSeq++}">'
        '<query xmlns="jabber:iq:roster"/>'
        '</iq>',
      );
      // Enable XEP-0280 Message Carbons (best-effort)
      _sendRaw(
        '<iq type="set" id="carbons_${_iqSeq++}">'
        '<enable xmlns="urn:xmpp:carbons:2"/>'
        '</iq>',
      );
      // Fetch synced MUC bookmarks across all XMPP standards:
      // XEP-0402 (`urn:xmpp:bookmarks:1` & `:0`) + XEP-0048 (`storage:bookmarks` PEP & private)
      requestBookmarks();
      setOwnPresence(XmppPresenceState.online);
      _startPingTimer();
      onStatusChanged(XmppConnectionStatus.connected);
      return;
    }

    // XEP-0084 User Avatar metadata / data IQ responses
    if (_pendingAvatarMetadata.containsKey(id)) {
      final bareJid = _pendingAvatarMetadata.remove(id)!;
      if (type == 'result') {
        final hash = parseAvatarHashFromElement(iq);
        if (hash != null && hash.isNotEmpty) {
          onAvatarHashReceived?.call(bareJid, hash);
        }
      }
      return;
    }

    if (_pendingAvatarData.containsKey(id)) {
      final meta = _pendingAvatarData.remove(id)!;
      if (type == 'result') {
        final dataEl = iq.descendants
            .whereType<XmlElement>()
            .where(
              (e) =>
                  e.name.local == 'data' &&
                  e.getAttribute('xmlns') == 'urn:xmpp:avatar:data',
            )
            .firstOrNull;
        final b64 = dataEl?.innerText.replaceAll(RegExp(r'\s+'), '') ?? '';
        if (b64.isNotEmpty) {
          try {
            final bytes = base64Decode(b64);
            if (bytes.isNotEmpty && bytes.length <= 512 * 1024) {
              onAvatarDataReceived?.call(meta.bareJid, meta.hash, Uint8List.fromList(bytes));
            }
          } catch (_) {}
        }
      }
      return;
    }

    // XEP-0402 / XEP-0048 Bookmarks & PEP disco#items IQ responses
    if (id.startsWith('bm2_') ||
        id.startsWith('bm0_') ||
        id.startsWith('bm1_pep_') ||
        id.startsWith('bm1_priv_') ||
        id.startsWith('pep_disco_')) {
      if (type == 'result') {
        if (id.startsWith('pep_disco_')) {
          final nodes = iq.descendants
              .whereType<XmlElement>()
              .where((e) => e.name.local == 'item')
              .map((e) => e.getAttribute('node') ?? e.getAttribute('jid') ?? '')
              .where((s) => s.isNotEmpty)
              .toList();
          onDiagnosticLog?.call('PEP Nodes ($id): ${nodes.isEmpty ? "(keine)" : nodes.join(", ")}');
        } else {
          final parsed = parseBookmarksFromElement(iq);
          onDiagnosticLog?.call(
            'Bookmarks ($id): ${parsed.length} gefunden'
            '${parsed.isNotEmpty ? " -> ${parsed.map((b) => "${b.roomJid} [autojoin=${b.autojoin}]").join(", ")}" : ""}',
          );
          if (parsed.isNotEmpty) {
            onBookmarksReceived?.call(parsed);
          }
        }
      } else {
        final err = iq.descendants
            .whereType<XmlElement>()
            .where((e) => e.name.local == 'error')
            .map((e) => e.childElements.map((c) => c.name.local).join('/'))
            .join(', ');
        onDiagnosticLog?.call('IQ $type ($id): ${err.isEmpty ? iq.toXmlString() : err}');
      }
      return;
    }

    // XEP-0363 HTTP File Upload: disco#items / disco#info / slot responses
    if (_pendingDiscoItems.containsKey(id)) {
      final completer = _pendingDiscoItems.remove(id)!;
      if (type == 'result') {
        final jids = iq.descendants
            .whereType<XmlElement>()
            .where((e) => e.name.local == 'item')
            .map((e) => (e.getAttribute('jid') ?? '').trim())
            .where((j) => j.isNotEmpty)
            .toList();
        if (!completer.isCompleted) completer.complete(jids);
      } else if (!completer.isCompleted) {
        completer.complete(const []);
      }
      return;
    }

    if (_pendingDiscoInfo.containsKey(id)) {
      final completer = _pendingDiscoInfo.remove(id)!;
      if (type == 'result') {
        final hasUpload = iq.descendants.whereType<XmlElement>().any(
              (e) =>
                  e.name.local == 'feature' &&
                  e.getAttribute('var') == 'urn:xmpp:http:upload:0',
            );
        int? maxSize;
        if (hasUpload) {
          final maxField = iq.descendants
              .whereType<XmlElement>()
              .where((e) => e.name.local == 'field' && e.getAttribute('var') == 'max-file-size')
              .firstOrNull;
          final rawMax = maxField?.childElements
              .where((e) => e.name.local == 'value')
              .map((e) => e.innerText.trim())
              .firstOrNull;
          if (rawMax != null) maxSize = int.tryParse(rawMax);
        }
        if (!completer.isCompleted) {
          completer.complete((hasUpload: hasUpload, maxSize: maxSize));
        }
      } else if (!completer.isCompleted) {
        completer.complete((hasUpload: false, maxSize: null));
      }
      return;
    }

    if (_pendingUploadSlots.containsKey(id)) {
      final completer = _pendingUploadSlots.remove(id)!;
      if (type == 'result') {
        final slot = iq.childElements
            .where(
              (e) =>
                  e.name.local == 'slot' &&
                  (e.getAttribute('xmlns') == 'urn:xmpp:http:upload:0' ||
                      (e.getAttribute('xmlns')?.contains('http:upload') ?? false)),
            )
            .firstOrNull;
        final putEl = slot?.childElements.where((e) => e.name.local == 'put').firstOrNull;
        final getEl = slot?.childElements.where((e) => e.name.local == 'get').firstOrNull;
        final putUrl = (putEl?.getAttribute('url') ?? putEl?.innerText ?? '').trim();
        final getUrl = (getEl?.getAttribute('url') ?? getEl?.innerText ?? '').trim();
        final putHeaders = <String, String>{};
        if (putEl != null) {
          for (final h in putEl.childElements.where((e) => e.name.local == 'header')) {
            final name = (h.getAttribute('name') ?? '').trim();
            final val = h.innerText.trim();
            if (name.isNotEmpty && val.isNotEmpty) {
              putHeaders[name] = val;
            }
          }
        }
        if (!completer.isCompleted) {
          completer.complete(
            (putUrl.isNotEmpty && getUrl.isNotEmpty)
                ? (putUrl: putUrl, getUrl: getUrl, putHeaders: putHeaders)
                : null,
          );
        }
      } else {
        onDiagnosticLog?.call('XEP-0363 Slot Fehler ($id): ${iq.toXmlString()}');
        if (!completer.isCompleted) completer.complete(null);
      }
      return;
    }

    // XEP-0313 MAM query completion (<fin xmlns="urn:xmpp:mam:2" complete="true|false">)
    if (_pendingMamQueries.containsKey(id)) {
      final meta = _pendingMamQueries.remove(id)!;
      if (type == 'result') {
        final fin = iq.childElements
            .where((e) => e.name.local == 'fin' && (e.getAttribute('xmlns')?.startsWith('urn:xmpp:mam:') ?? false))
            .firstOrNull;
        final complete = fin?.getAttribute('complete') == 'true' || fin?.getAttribute('complete') == '1';
        final rsmSet = fin?.childElements
            .where((e) => e.name.local == 'set' && e.getAttribute('xmlns') == 'http://jabber.org/protocol/rsm')
            .firstOrNull;
        final firstId = rsmSet?.childElements
            .where((e) => e.name.local == 'first')
            .map((e) => e.innerText.trim())
            .firstOrNull;
        onDiagnosticLog?.call(
          'MAM (${meta.chatJid}): fertig (complete=$complete, first=${firstId ?? "-"})',
        );
        onMamFinished?.call(
          meta.chatJid,
          firstId: (firstId != null && firstId.isNotEmpty) ? firstId : null,
          complete: complete,
        );
      } else {
        onDiagnosticLog?.call('MAM Fehler (${meta.chatJid}): ${iq.toXmlString()}');
        onMamFinished?.call(meta.chatJid, complete: true, failed: true);
      }
      return;
    }

    // OMEMO PEP device list response
    if (_pendingOmemoDeviceLists.containsKey(id)) {
      final targetJid = _pendingOmemoDeviceLists.remove(id)!;
      if (type == 'result') {
        final ids = OmemoManager.parseDeviceListFromElement(iq);
        onDiagnosticLog?.call('OMEMO Geräteliste ($targetJid): ${ids.join(", ")}');
        onOmemoDeviceListReceived?.call(targetJid, ids);
      } else {
        onDiagnosticLog?.call('OMEMO Geräteliste ($targetJid): keine/Fehler ($type)');
        onOmemoDeviceListReceived?.call(targetJid, const [], failed: true);
      }
      return;
    }

    // OMEMO PEP bundle response
    if (_pendingOmemoBundles.containsKey(id)) {
      final meta = _pendingOmemoBundles.remove(id)!;
      if (type == 'result') {
        final bundle = OmemoBundle.parseFromElement(iq, meta.deviceId);
        onDiagnosticLog?.call(
          'OMEMO Bundle (${meta.bareJid}#${meta.deviceId}): '
          '${bundle != null ? "${bundle.preKeys.length} PreKeys" : "ungültig"}',
        );
        onOmemoBundleReceived?.call(meta.bareJid, meta.deviceId, bundle);
      } else {
        onDiagnosticLog?.call('OMEMO Bundle Fehler (${meta.bareJid}#${meta.deviceId})');
        onOmemoBundleReceived?.call(meta.bareJid, meta.deviceId, null);
      }
      return;
    }

    // OMEMO PEP publish fallback (retry without <publish-options> if server rejects precondition)
    if (_pendingOmemoPublishFallbacks.containsKey(id)) {
      final fallbackXml = _pendingOmemoPublishFallbacks.remove(id)!;
      if (type == 'error') {
        onDiagnosticLog?.call('OMEMO Publish ($id) Fallback ohne publish-options');
        _sendRaw(fallbackXml);
      } else {
        onDiagnosticLog?.call('OMEMO Publish ($id) erfolgreich');
      }
      return;
    }

    // XEP-0045 MUC affiliation member list response (for discovering offline MUC members for OMEMO & member list)
    if (_pendingMucMemberQueries.containsKey(id)) {
      final roomJid = _pendingMucMemberQueries.remove(id)!;
      if (type == 'result') {
        for (final item in iq.descendants
            .whereType<XmlElement>()
            .where((e) => e.name.local == 'item')) {
          final memberJid = _bareJid(item.getAttribute('jid') ?? '');
          final nick = item.getAttribute('nick')?.trim() ?? '';
          final aff = (item.getAttribute('affiliation') ?? 'member').trim().toLowerCase();
          if (memberJid.isNotEmpty && memberJid.contains('@')) {
            (_mucMembers[roomJid] ??= <String>{}).add(memberJid);
            if (nick.isNotEmpty) {
              (_mucNickToBareJid[roomJid] ??= <String, String>{})[nick.toLowerCase()] = memberJid;
            }
            onMucMemberDiscovered?.call(
              roomJid,
              memberJid,
              nick: nick.isNotEmpty ? nick : null,
            );
            onMucOccupantUpdated?.call(
              XmppMucMember(
                roomJid: roomJid,
                key: memberJid.toLowerCase(),
                nick: nick,
                bareJid: memberJid.toLowerCase(),
                affiliation: aff,
                presence: XmppPresenceState.offline,
              ),
              isAffiliationOnly: true,
            );
          }
        }
      }
      return;
    }

    // Roster result or push
    final query = iq.childElements.where(
      (e) => e.name.local == 'query' && e.getAttribute('xmlns') == 'jabber:iq:roster',
    );
    if (query.isNotEmpty) {
      final contacts = <XmppContact>[];
      for (final item in query.first.childElements.where((e) => e.name.local == 'item')) {
        final jid = _bareJid(item.getAttribute('jid') ?? '');
        if (jid.isEmpty) continue;
        final sub = item.getAttribute('subscription') ?? 'none';
        if (sub == 'remove') continue;
        contacts.add(
          XmppContact(
            bareJid: jid,
            name: item.getAttribute('name') ?? '',
            subscription: sub,
          ),
        );
      }
      onRosterUpdated(contacts, isPush: type == 'set');
      if (type == 'set' && id.isNotEmpty) {
        _sendRaw('<iq type="result" id="${_xmlEscape(id)}"/>');
      }
    }
  }

  void _handlePresence(XmlElement p) {
    final from = p.getAttribute('from') ?? '';
    final type = p.getAttribute('type');
    final bare = _bareJid(from);
    if (bare.isEmpty) return;

    if (type == 'subscribe') {
      onSubscriptionRequest(bare);
      return;
    }

    if (type == 'error') {
      _joinedMucRooms.remove(bare);
      final errEl = p.childElements.where((e) => e.name.local == 'error').firstOrNull;
      final errReason = errEl?.childElements.map((e) => e.name.local).join(', ') ?? 'error';
      onDiagnosticLog?.call('Presence-Fehler von $from: $errReason');
      return;
    }

    // For MUC rooms (presences containing MUC user namespace), never mark the whole room
    // offline when another participant leaves — and record real member JIDs for OMEMO!
    final mucX = p.childElements
        .where(
          (e) =>
              e.name.local == 'x' &&
              (e.getAttribute('xmlns')?.startsWith('http://jabber.org/protocol/muc') ?? false),
        )
        .firstOrNull;
    if (mucX != null) {
      final slash = from.indexOf('/');
      final nick = slash > 0 ? from.substring(slash + 1) : '';
      final mucShow = p.childElements
          .where((e) => e.name.local == 'show')
          .map((e) => e.innerText.trim())
          .firstOrNull;
      final mucStatus = p.childElements
              .where((e) => e.name.local == 'status')
              .map((e) => e.innerText.trim())
              .firstOrNull ??
          '';
      final occPresence = XmppPresenceState.fromXmpp(type: type, show: mucShow);

      final items = mucX.childElements.where((e) => e.name.local == 'item').toList();
      if (items.isNotEmpty) {
        for (final item in items) {
          final realBare = _bareJid(item.getAttribute('jid') ?? '');
          final aff = (item.getAttribute('affiliation') ?? 'none').trim().toLowerCase();
          final role = (item.getAttribute('role') ?? 'none').trim().toLowerCase();
          if (realBare.isNotEmpty && realBare.contains('@')) {
            (_mucMembers[bare] ??= <String>{}).add(realBare);
            if (nick.isNotEmpty) {
              (_mucNickToBareJid[bare] ??= <String, String>{})[nick.toLowerCase()] = realBare;
            }
            onMucMemberDiscovered?.call(bare, realBare, nick: nick.isNotEmpty ? nick : null);
          }
          final key = (realBare.isNotEmpty && realBare.contains('@'))
              ? realBare.toLowerCase()
              : nick.toLowerCase();
          if (key.isNotEmpty) {
            onMucOccupantUpdated?.call(
              XmppMucMember(
                roomJid: bare,
                key: key,
                nick: nick,
                bareJid: (realBare.isNotEmpty && realBare.contains('@'))
                    ? realBare.toLowerCase()
                    : '',
                affiliation: aff,
                role: role,
                presence: occPresence,
                statusText: mucStatus,
              ),
            );
          }
        }
      } else if (nick.isNotEmpty) {
        onMucOccupantUpdated?.call(
          XmppMucMember(
            roomJid: bare,
            key: nick.toLowerCase(),
            nick: nick,
            presence: occPresence,
            statusText: mucStatus,
          ),
        );
      }
      if (type == 'unavailable') {
        final isSelfStatus = mucX.childElements.any(
          (e) => e.name.local == 'status' && e.getAttribute('code') == '110',
        );
        if (isSelfStatus) {
          _joinedMucRooms.remove(bare);
        }
      }
      if (type == null || type == 'available') {
        _joinedMucRooms.add(bare);
        onPresenceReceived(bare, XmppPresenceState.online, '');
      }
      return;
    }

    final show = p.childElements
        .where((e) => e.name.local == 'show')
        .map((e) => e.innerText.trim())
        .firstOrNull;
    final status = p.childElements
        .where((e) => e.name.local == 'status')
        .map((e) => e.innerText.trim())
        .firstOrNull ??
        '';
    final state = XmppPresenceState.fromXmpp(type: type, show: show);
    onPresenceReceived(bare, state, status);
  }

  void _handleMessage(XmlElement msg) {
    // Handle live XEP-0402 / XEP-0048 PEP Bookmark updates & retractions
    final pepEvent = msg.childElements
        .where((e) =>
            e.name.local == 'event' &&
            e.getAttribute('xmlns') == 'http://jabber.org/protocol/pubsub#event')
        .firstOrNull;
    if (pepEvent != null) {
      final itemsEl = pepEvent.childElements.where((e) => e.name.local == 'items').firstOrNull;
      final node = itemsEl?.getAttribute('node') ?? '';
      if (node == 'urn:xmpp:bookmarks:1' ||
          node == 'urn:xmpp:bookmarks:0' ||
          node == 'storage:bookmarks') {
        final parsed = parseBookmarksFromElement(itemsEl!);
        if (parsed.isNotEmpty) {
          onBookmarksReceived?.call(parsed);
        }
        for (final retract in itemsEl.childElements.where((e) => e.name.local == 'retract')) {
          final roomId = _bareJid(retract.getAttribute('id') ?? '');
          if (roomId.isNotEmpty) {
            onBookmarkRetracted?.call(roomId);
          }
        }
      } else if (node == omemoDeviceListNode && itemsEl != null) {
        final owner = _bareJid(msg.getAttribute('from') ?? _config?.bareJid ?? '');
        if (owner.isNotEmpty) {
          final ids = OmemoManager.parseDeviceListFromElement(itemsEl);
          onDiagnosticLog?.call('OMEMO PEP Event ($owner): ${ids.join(", ")}');
          onOmemoDeviceListReceived?.call(owner, ids);
        }
      } else if (node == 'urn:xmpp:avatar:metadata' && itemsEl != null) {
        final owner = _bareJid(msg.getAttribute('from') ?? _config?.bareJid ?? '');
        final hash = parseAvatarHashFromElement(itemsEl);
        if (owner.isNotEmpty && hash != null && hash.isNotEmpty) {
          onAvatarHashReceived?.call(owner, hash);
        }
      }
      return;
    }

    // Handle XEP-0313 Message Archive Management (<result xmlns="urn:xmpp:mam:2"><forwarded><delay/><message/></forwarded></result>)
    final mamResult = msg.childElements
        .where(
          (e) =>
              e.name.local == 'result' &&
              (e.getAttribute('xmlns')?.startsWith('urn:xmpp:mam:') ?? false),
        )
        .firstOrNull;
    if (mamResult != null) {
      final queryId = mamResult.getAttribute('queryid') ?? '';
      final mamId = mamResult.getAttribute('id') ?? '';
      final queryMeta = _pendingMamQueries[queryId];
      final forwarded = mamResult.childElements
          .where((e) => e.name.local == 'forwarded')
          .firstOrNull;
      if (forwarded != null) {
        DateTime? archiveTs;
        final delayEl = forwarded.childElements.where((e) => e.name.local == 'delay').firstOrNull;
        final stamp = delayEl?.getAttribute('stamp');
        if (stamp != null) {
          archiveTs = DateTime.tryParse(stamp)?.toLocal();
        }
        final innerMsg =
            forwarded.childElements.where((e) => e.name.local == 'message').firstOrNull;
        if (innerMsg != null) {
          _processMessageElement(
            innerMsg,
            isArchive: true,
            overrideTimestamp: archiveTs,
            fallbackId: mamId.isNotEmpty ? 'mam_$mamId' : null,
            archiveChatJid: queryMeta?.chatJid,
            archiveIsMuc: queryMeta?.isMuc,
          );
        }
      }
      return;
    }

    // Handle XEP-0280 Message Carbons (<sent>/<received><forwarded><message>)
    final carbonWrapper = msg.childElements.where(
      (e) =>
          (e.name.local == 'received' || e.name.local == 'sent') &&
          e.getAttribute('xmlns') == 'urn:xmpp:carbons:2',
    );
    if (carbonWrapper.isNotEmpty) {
      final isSentCarbon = carbonWrapper.first.name.local == 'sent';
      final forwarded = carbonWrapper.first.childElements
          .where((e) => e.name.local == 'forwarded')
          .expand((f) => f.childElements)
          .where((e) => e.name.local == 'message')
          .firstOrNull;
      if (forwarded != null) {
        _processMessageElement(forwarded, forceOutgoing: isSentCarbon);
      }
      return;
    }
    _processMessageElement(msg);
  }

  /// Extracts the XEP-0359 `<stanza-id xmlns="urn:xmpp:sid:0">` ID, preferring
  /// the ID stamped `by` [preferredBy] (essential for MUC groupchats per XEP-0333).
  static String? extractStanzaId(
    XmlElement msg, {
    String? preferredBy,
    String? fallbackMamId,
  }) {
    final stanzaIds = msg.childElements
        .where((e) => e.name.local == 'stanza-id' && e.getAttribute('xmlns') == 'urn:xmpp:sid:0')
        .toList();
    if (stanzaIds.isNotEmpty) {
      if (preferredBy != null && preferredBy.isNotEmpty) {
        final cleanPref = _bareJid(preferredBy);
        final matched = stanzaIds
            .where((e) => _bareJid(e.getAttribute('by') ?? '') == cleanPref)
            .map((e) => (e.getAttribute('id') ?? '').trim())
            .where((id) => id.isNotEmpty)
            .firstOrNull;
        if (matched != null) return matched;
      }
      final any = stanzaIds
          .map((e) => (e.getAttribute('id') ?? '').trim())
          .where((id) => id.isNotEmpty)
          .firstOrNull;
      if (any != null) return any;
    }
    if (fallbackMamId != null && fallbackMamId.isNotEmpty) {
      return fallbackMamId.startsWith('mam_') ? fallbackMamId.substring(4) : fallbackMamId;
    }
    return null;
  }

  /// Extracts XEP-0461 `<reply>` & XEP-0428 `<fallback for="urn:xmpp:reply:0">` metadata.
  static ({String? replyToId, String? replyToJid, int? fallbackStart, int? fallbackEnd})
      extractReplyMetadata(XmlElement msg) {
    final replyEl = msg.childElements
        .where((e) => e.name.local == 'reply' && e.getAttribute('xmlns') == 'urn:xmpp:reply:0')
        .firstOrNull;
    if (replyEl == null) {
      return (replyToId: null, replyToJid: null, fallbackStart: null, fallbackEnd: null);
    }
    final replyToId = replyEl.getAttribute('id')?.trim();
    final replyToJid = replyEl.getAttribute('to')?.trim();
    int? start;
    int? end;
    final fallbackEl = msg.childElements
        .where(
          (e) =>
              e.name.local == 'fallback' &&
              e.getAttribute('xmlns') == 'urn:xmpp:fallback:0' &&
              (e.getAttribute('for') == 'urn:xmpp:reply:0' || e.getAttribute('for') == null),
        )
        .firstOrNull;
    final bodyRange = fallbackEl?.childElements.where((e) => e.name.local == 'body').firstOrNull;
    if (bodyRange != null) {
      start = int.tryParse(bodyRange.getAttribute('start') ?? '0') ?? 0;
      end = int.tryParse(bodyRange.getAttribute('end') ?? '');
    }
    return (
      replyToId: (replyToId != null && replyToId.isNotEmpty) ? replyToId : null,
      replyToJid: (replyToJid != null && replyToJid.isNotEmpty) ? replyToJid : null,
      fallbackStart: start,
      fallbackEnd: end,
    );
  }

  /// Strips the XEP-0428 Unicode-codepoint fallback range from [body] cleanly.
  static String stripReplyFallback(String body, {int? start, int? end}) {
    if (start == null || end == null || start < 0 || end <= start) return body;
    final runes = body.runes.toList();
    if (end > runes.length) return body;
    final stripped = String.fromCharCodes([
      ...runes.sublist(0, start),
      ...runes.sublist(end),
    ]).trimLeft();
    return stripped.isNotEmpty ? stripped : body;
  }

  /// Extracts a XEP-0084 `<info id="SHA1"/>` avatar hash from a PEP metadata element.
  static String? parseAvatarHashFromElement(XmlElement container) {
    for (final meta in container.descendants
        .whereType<XmlElement>()
        .where((e) => e.name.local == 'metadata' && e.getAttribute('xmlns') == 'urn:xmpp:avatar:metadata')) {
      final info = meta.childElements.where((e) => e.name.local == 'info').firstOrNull;
      final id = info?.getAttribute('id')?.trim();
      if (id != null && id.isNotEmpty) return id;
    }
    return null;
  }

  static ({String senderId, String senderName, String? realBareJid}) _resolveActorIdentity(
    XmlElement msg, {
    required String chatJid,
    required bool isGroupchat,
    String? Function(String roomJid, String nick)? mucNickResolver,
  }) {
    final from = msg.getAttribute('from') ?? '';
    final fromBare = _bareJid(from);
    if (isGroupchat) {
      final slash = from.indexOf('/');
      final nick = slash > 0 ? from.substring(slash + 1) : fromBare;
      final mucItemJid = msg.childElements
          .where(
            (e) =>
                e.name.local == 'x' &&
                (e.getAttribute('xmlns')?.startsWith('http://jabber.org/protocol/muc') ?? false),
          )
          .expand((x) => x.childElements)
          .where((i) => i.name.local == 'item')
          .map((i) => _bareJid(i.getAttribute('jid') ?? ''))
          .where((j) => j.isNotEmpty && j.contains('@'))
          .firstOrNull;
      final resolvedBare = mucItemJid ?? (nick.isNotEmpty ? mucNickResolver?.call(chatJid, nick) : null);
      final senderId = (resolvedBare != null && resolvedBare.isNotEmpty)
          ? resolvedBare.toLowerCase()
          : nick.toLowerCase();
      final displayName = nick.isNotEmpty ? nick : fromBare;
      return (senderId: senderId, senderName: displayName, realBareJid: resolvedBare);
    }
    final at = fromBare.indexOf('@');
    final displayName = at > 0 ? fromBare.substring(0, at) : fromBare;
    return (senderId: fromBare.toLowerCase(), senderName: displayName, realBareJid: fromBare);
  }

  /// Parses a XEP-0333 `<displayed xmlns="urn:xmpp:chat-markers:0" id="..."/>` stanza.
  static XmppReadMarker? parseReadMarkerElement(
    XmlElement msg, {
    required String ownBareJid,
    bool forceOutgoing = false,
    DateTime? overrideTimestamp,
    String? archiveChatJid,
    bool? archiveIsMuc,
    String? Function(String roomJid, String nick)? mucNickResolver,
  }) {
    final displayed = msg.childElements
        .where(
          (e) =>
              e.name.local == 'displayed' &&
              e.getAttribute('xmlns') == 'urn:xmpp:chat-markers:0',
        )
        .firstOrNull;
    if (displayed == null) return null;
    final targetId = (displayed.getAttribute('id') ?? '').trim();
    if (targetId.isEmpty) return null;

    final from = msg.getAttribute('from') ?? '';
    final to = msg.getAttribute('to') ?? '';
    final type = msg.getAttribute('type') ?? (archiveIsMuc == true ? 'groupchat' : 'chat');
    final isGroupchat = archiveIsMuc ?? (type == 'groupchat');
    final fromBare = _bareJid(from);
    final toBare = _bareJid(to);
    final ownClean = _bareJid(ownBareJid);

    final preliminaryChat = archiveChatJid ??
        (isGroupchat ? fromBare : ((forceOutgoing || fromBare == ownClean) ? toBare : fromBare));
    if (preliminaryChat.isEmpty) return null;

    final actor = _resolveActorIdentity(
      msg,
      chatJid: preliminaryChat,
      isGroupchat: isGroupchat,
      mucNickResolver: mucNickResolver,
    );
    final isOwn = forceOutgoing ||
        (ownClean.isNotEmpty &&
            ((!isGroupchat && fromBare == ownClean) ||
                (isGroupchat && actor.realBareJid == ownClean)));

    DateTime ts = overrideTimestamp ?? DateTime.now();
    if (overrideTimestamp == null) {
      final delay = msg.childElements.where((e) => e.name.local == 'delay').firstOrNull;
      final stamp = delay?.getAttribute('stamp');
      if (stamp != null) ts = DateTime.tryParse(stamp)?.toLocal() ?? ts;
    }

    return XmppReadMarker(
      chatJid: preliminaryChat.toLowerCase(),
      readerId: actor.senderId,
      readerName: actor.senderName,
      messageId: targetId,
      timestamp: ts,
      isOwnMarker: isOwn,
    );
  }

  /// Parses a XEP-0444 `<reactions xmlns="urn:xmpp:reactions:0" id="...">` stanza.
  static XmppReactionEntry? parseReactionElement(
    XmlElement msg, {
    required String ownBareJid,
    bool forceOutgoing = false,
    DateTime? overrideTimestamp,
    String? archiveChatJid,
    bool? archiveIsMuc,
    String? Function(String roomJid, String nick)? mucNickResolver,
  }) {
    final reactionsEl = msg.childElements
        .where(
          (e) =>
              e.name.local == 'reactions' &&
              e.getAttribute('xmlns') == 'urn:xmpp:reactions:0',
        )
        .firstOrNull;
    if (reactionsEl == null) return null;
    final targetId = (reactionsEl.getAttribute('id') ?? '').trim();
    if (targetId.isEmpty) return null;

    final from = msg.getAttribute('from') ?? '';
    final to = msg.getAttribute('to') ?? '';
    final type = msg.getAttribute('type') ?? (archiveIsMuc == true ? 'groupchat' : 'chat');
    final isGroupchat = archiveIsMuc ?? (type == 'groupchat');
    final fromBare = _bareJid(from);
    final toBare = _bareJid(to);
    final ownClean = _bareJid(ownBareJid);

    final chatJid = archiveChatJid ??
        (isGroupchat ? fromBare : ((forceOutgoing || fromBare == ownClean) ? toBare : fromBare));
    if (chatJid.isEmpty) return null;

    final actor = _resolveActorIdentity(
      msg,
      chatJid: chatJid,
      isGroupchat: isGroupchat,
      mucNickResolver: mucNickResolver,
    );

    final emojis = reactionsEl.childElements
        .where((e) => e.name.local == 'reaction')
        .map((e) => e.innerText.trim())
        .where((s) => s.isNotEmpty)
        .toSet()
        .toList();

    DateTime ts = overrideTimestamp ?? DateTime.now();
    if (overrideTimestamp == null) {
      final delay = msg.childElements.where((e) => e.name.local == 'delay').firstOrNull;
      final stamp = delay?.getAttribute('stamp');
      if (stamp != null) ts = DateTime.tryParse(stamp)?.toLocal() ?? ts;
    }

    return XmppReactionEntry(
      chatJid: chatJid.toLowerCase(),
      messageId: targetId,
      senderId: actor.senderId,
      senderName: actor.senderName,
      emojis: emojis,
      timestamp: ts,
    );
  }

  /// Parses a XEP-0424 retraction stanza (both modern `urn:xmpp:message-retract:1`
  /// and legacy `<apply-to xmlns="urn:xmpp:fasten:0"><retract xmlns="urn:xmpp:message-retract:0"/>`).
  static XmppRetractionEvent? parseRetractionElement(
    XmlElement msg, {
    required String ownBareJid,
    bool forceOutgoing = false,
    String? archiveChatJid,
    bool? archiveIsMuc,
    String? Function(String roomJid, String nick)? mucNickResolver,
  }) {
    String? targetId;
    final modern = msg.childElements
        .where(
          (e) =>
              e.name.local == 'retract' &&
              e.getAttribute('xmlns') == 'urn:xmpp:message-retract:1',
        )
        .firstOrNull;
    if (modern != null) {
      targetId = modern.getAttribute('id')?.trim();
    } else {
      final fasten = msg.childElements
          .where(
            (e) =>
                e.name.local == 'apply-to' &&
                e.getAttribute('xmlns') == 'urn:xmpp:fasten:0' &&
                e.childElements.any(
                  (c) =>
                      c.name.local == 'retract' &&
                      c.getAttribute('xmlns') == 'urn:xmpp:message-retract:0',
                ),
          )
          .firstOrNull;
      if (fasten != null) {
        targetId = fasten.getAttribute('id')?.trim();
      }
    }
    if (targetId == null || targetId.isEmpty) return null;

    final from = msg.getAttribute('from') ?? '';
    final to = msg.getAttribute('to') ?? '';
    final type = msg.getAttribute('type') ?? (archiveIsMuc == true ? 'groupchat' : 'chat');
    final isGroupchat = archiveIsMuc ?? (type == 'groupchat');
    final fromBare = _bareJid(from);
    final toBare = _bareJid(to);
    final ownClean = _bareJid(ownBareJid);

    final chatJid = archiveChatJid ??
        (isGroupchat ? fromBare : ((forceOutgoing || fromBare == ownClean) ? toBare : fromBare));
    if (chatJid.isEmpty) return null;

    final actor = _resolveActorIdentity(
      msg,
      chatJid: chatJid,
      isGroupchat: isGroupchat,
      mucNickResolver: mucNickResolver,
    );
    final isOwn = forceOutgoing ||
        (ownClean.isNotEmpty &&
            ((!isGroupchat && fromBare == ownClean) ||
                (isGroupchat && actor.realBareJid == ownClean)));

    return XmppRetractionEvent(
      chatJid: chatJid.toLowerCase(),
      targetMessageId: targetId,
      senderId: actor.senderId,
      senderName: actor.senderName,
      isGroupchat: isGroupchat,
      isOutgoing: isOwn,
    );
  }

  /// Parses an XMPP `<message>` stanza (live, carbon, or XEP-0313 MAM forwarded)
  /// into an [XmppChatMessage], including XEP-0359 `<stanza-id>`, XEP-0308 `<replace>`,
  /// and XEP-0461 `<reply>` + XEP-0428 `<fallback>` stripping.
  static XmppChatMessage? parseChatMessageElement(
    XmlElement msg, {
    required String ownBareJid,
    bool forceOutgoing = false,
    bool isArchive = false,
    DateTime? overrideTimestamp,
    String? fallbackId,
    String? archiveChatJid,
    bool? archiveIsMuc,
  }) {
    final from = msg.getAttribute('from') ?? '';
    final to = msg.getAttribute('to') ?? '';
    final type = msg.getAttribute('type') ?? (archiveIsMuc == true ? 'groupchat' : 'chat');

    // Prefer stanza `id`, then XEP-0359 `<origin-id>` / `<stanza-id>`, then MAM fallbackId.
    String msgId = (msg.getAttribute('id') ?? '').trim();
    if (msgId.isEmpty) {
      final originId = msg.childElements
          .where((e) => e.name.local == 'origin-id' && e.getAttribute('xmlns') == 'urn:xmpp:sid:0')
          .map((e) => e.getAttribute('id') ?? '')
          .firstOrNull;
      if (originId != null && originId.isNotEmpty) msgId = originId;
    }
    if (msgId.isEmpty) {
      final stanzaId = msg.childElements
          .where((e) => e.name.local == 'stanza-id' && e.getAttribute('xmlns') == 'urn:xmpp:sid:0')
          .map((e) => e.getAttribute('id') ?? '')
          .firstOrNull;
      if (stanzaId != null && stanzaId.isNotEmpty) msgId = stanzaId;
    }
    if (msgId.isEmpty) {
      msgId = fallbackId ?? 'xmpp_${DateTime.now().microsecondsSinceEpoch}';
    }

    final rawBody = msg.childElements
        .where((e) => e.name.local == 'body')
        .map((e) => e.innerText)
        .firstOrNull;
    if (rawBody == null || rawBody.isEmpty) return null;

    final replyMeta = extractReplyMetadata(msg);
    final body = replyMeta.replyToId != null
        ? stripReplyFallback(
            rawBody,
            start: replyMeta.fallbackStart,
            end: replyMeta.fallbackEnd,
          )
        : rawBody;

    // XEP-0308 Last Message Correction (<replace xmlns="urn:xmpp:message-correct:0" id="..."/>)
    final replaceEl = msg.childElements
        .where(
          (e) =>
              e.name.local == 'replace' &&
              e.getAttribute('xmlns') == 'urn:xmpp:message-correct:0',
        )
        .firstOrNull;
    final replacesId = replaceEl?.getAttribute('id')?.trim();

    DateTime timestamp = overrideTimestamp ?? DateTime.now();
    if (overrideTimestamp == null) {
      final delay = msg.childElements.where((e) => e.name.local == 'delay').firstOrNull;
      final stamp = delay?.getAttribute('stamp');
      if (stamp != null) {
        timestamp = DateTime.tryParse(stamp)?.toLocal() ?? timestamp;
      }
    }

    final fromBare = _bareJid(from);
    final toBare = _bareJid(to);
    final isGroupchat = archiveIsMuc ?? (type == 'groupchat');
    // For non-anonymous MUCs (Prosody/ejabberd live + MAM), detect own messages even when
    // another device joined with a different nickname via <x xmlns="...muc#user"><item jid="..."/>.
    String? mucRealSenderBare;
    if (isGroupchat) {
      mucRealSenderBare = msg.childElements
          .where(
            (e) =>
                e.name.local == 'x' &&
                (e.getAttribute('xmlns')?.startsWith('http://jabber.org/protocol/muc') ?? false),
          )
          .expand((x) => x.childElements)
          .where((i) => i.name.local == 'item')
          .map((i) => _bareJid(i.getAttribute('jid') ?? ''))
          .where((j) => j.isNotEmpty && j.contains('@'))
          .firstOrNull;
    }
    final isOutgoing = forceOutgoing ||
        (ownBareJid.isNotEmpty &&
            ((!isGroupchat && fromBare == ownBareJid) ||
                (isGroupchat && mucRealSenderBare == ownBareJid)));
    final chatJid = archiveChatJid ?? (isGroupchat ? fromBare : (isOutgoing ? toBare : fromBare));
    if (chatJid.isEmpty) return null;

    final stanzaId = extractStanzaId(
      msg,
      preferredBy: isGroupchat ? chatJid : ownBareJid,
      fallbackMamId: fallbackId,
    );

    String senderName;
    if (isGroupchat) {
      final slash = from.indexOf('/');
      senderName = slash > 0 ? from.substring(slash + 1) : fromBare;
    } else {
      final at = fromBare.indexOf('@');
      senderName = at > 0 ? fromBare.substring(0, at) : fromBare;
    }

    return XmppChatMessage(
      id: msgId,
      chatJid: chatJid,
      senderJid: from,
      senderName: senderName,
      body: body,
      timestamp: timestamp,
      isOutgoing: isOutgoing,
      isGroupchat: isGroupchat,
      isArchive: isArchive,
      replacesId: (replacesId != null && replacesId.isNotEmpty) ? replacesId : null,
      stanzaId: stanzaId,
      replyToId: replyMeta.replyToId,
      replyToJid: replyMeta.replyToJid,
    );
  }

  void _processMessageElement(
    XmlElement msg, {
    bool forceOutgoing = false,
    bool isArchive = false,
    DateTime? overrideTimestamp,
    String? fallbackId,
    String? archiveChatJid,
    bool? archiveIsMuc,
  }) {
    final from = msg.getAttribute('from') ?? '';
    final type = msg.getAttribute('type') ?? 'chat';
    final fromBare = _bareJid(from);
    final ownBare = _config?.bareJid ?? '';

    // Process XEP-0333 Displayed Markers, XEP-0444 Reactions & XEP-0424 Retractions
    // BOTH live/Carbons AND from XEP-0313 MAM archives so state survives restarts!
    final readMarker = parseReadMarkerElement(
      msg,
      ownBareJid: ownBare,
      forceOutgoing: forceOutgoing,
      overrideTimestamp: overrideTimestamp,
      archiveChatJid: archiveChatJid,
      archiveIsMuc: archiveIsMuc,
      mucNickResolver: resolveMucSenderBareJid,
    );
    if (readMarker != null) {
      onReadMarkerReceived?.call(readMarker);
    }

    final reaction = parseReactionElement(
      msg,
      ownBareJid: ownBare,
      forceOutgoing: forceOutgoing,
      overrideTimestamp: overrideTimestamp,
      archiveChatJid: archiveChatJid,
      archiveIsMuc: archiveIsMuc,
      mucNickResolver: resolveMucSenderBareJid,
    );
    if (reaction != null) {
      onReactionReceived?.call(reaction);
    }

    final retraction = parseRetractionElement(
      msg,
      ownBareJid: ownBare,
      forceOutgoing: forceOutgoing,
      archiveChatJid: archiveChatJid,
      archiveIsMuc: archiveIsMuc,
      mucNickResolver: resolveMucSenderBareJid,
    );
    if (retraction != null) {
      onRetractionReceived?.call(retraction);
      return; // Do not render fallback retraction body as a regular message
    }

    if (!isArchive) {
      // XEP-0184 Delivery Receipt
      final receivedReceipt = msg.childElements
          .where((e) => e.name.local == 'received' && e.getAttribute('xmlns') == 'urn:xmpp:receipts')
          .firstOrNull;
      if (receivedReceipt != null) {
        final ackId = receivedReceipt.getAttribute('id');
        if (ackId != null && ackId.isNotEmpty) {
          onReceiptReceived(ackId);
        }
      }

      // XEP-0085 Chat State Notifications (composing / active / paused)
      if (fromBare.isNotEmpty && type != 'groupchat') {
        final states = msg.childElements
            .where((e) => e.getAttribute('xmlns') == 'http://jabber.org/protocol/chatstates')
            .map((e) => e.name.local)
            .toList();
        if (states.contains('composing')) {
          onChatStateReceived(fromBare, true);
        } else if (states.any((s) => s == 'active' || s == 'paused' || s == 'inactive' || s == 'gone')) {
          onChatStateReceived(fromBare, false);
        }
      }
    }

    // Check for XEP-0384 OMEMO <encrypted xmlns="eu.siacs.conversations.axolotl">
    final encryptedEl = msg.childElements
        .where((e) => e.name.local == 'encrypted' && e.getAttribute('xmlns') == omemoNs)
        .firstOrNull;
    if (encryptedEl != null && onEncryptedMessageReceived != null) {
      final to = msg.getAttribute('to') ?? '';
      final toBare = _bareJid(to);
      final ownBare = _config?.bareJid ?? '';
      final isGroupchat = archiveIsMuc ?? (type == 'groupchat');
      final isOutgoing =
          forceOutgoing || (!isGroupchat && ownBare.isNotEmpty && fromBare == ownBare);
      final chatJid = archiveChatJid ?? (isGroupchat ? fromBare : (isOutgoing ? toBare : fromBare));
      if (chatJid.isEmpty) return;

      String msgId = (msg.getAttribute('id') ?? '').trim();
      if (msgId.isEmpty) {
        final originId = msg.childElements
            .where((e) => e.name.local == 'origin-id' && e.getAttribute('xmlns') == 'urn:xmpp:sid:0')
            .map((e) => e.getAttribute('id') ?? '')
            .firstOrNull;
        if (originId != null && originId.isNotEmpty) msgId = originId;
      }
      if (msgId.isEmpty) {
        final stanzaId = msg.childElements
            .where((e) => e.name.local == 'stanza-id' && e.getAttribute('xmlns') == 'urn:xmpp:sid:0')
            .map((e) => e.getAttribute('id') ?? '')
            .firstOrNull;
        if (stanzaId != null && stanzaId.isNotEmpty) msgId = stanzaId;
      }
      if (msgId.isEmpty) {
        msgId = fallbackId ?? 'xmpp_${DateTime.now().microsecondsSinceEpoch}';
      }

      DateTime timestamp = overrideTimestamp ?? DateTime.now();
      if (overrideTimestamp == null) {
        final delay = msg.childElements.where((e) => e.name.local == 'delay').firstOrNull;
        final stamp = delay?.getAttribute('stamp');
        if (stamp != null) {
          timestamp = DateTime.tryParse(stamp)?.toLocal() ?? timestamp;
        }
      }

      String senderName;
      String senderBare = fromBare;
      if (isGroupchat) {
        final slash = from.indexOf('/');
        senderName = slash > 0 ? from.substring(slash + 1) : fromBare;
        // Prefer embedded MUC <x><item jid="..."/> (present in Prosody/ejabberd MAM)
        final mucItemJid = msg.childElements
            .where(
              (e) =>
                  e.name.local == 'x' &&
                  (e.getAttribute('xmlns')?.startsWith('http://jabber.org/protocol/muc') ?? false),
            )
            .expand((x) => x.childElements)
            .where((i) => i.name.local == 'item')
            .map((i) => _bareJid(i.getAttribute('jid') ?? ''))
            .where((j) => j.isNotEmpty && j.contains('@'))
            .firstOrNull;
        if (mucItemJid != null) {
          senderBare = mucItemJid;
          (_mucMembers[chatJid] ??= <String>{}).add(mucItemJid);
          if (senderName.isNotEmpty) {
            (_mucNickToBareJid[chatJid] ??= <String, String>{})[senderName.toLowerCase()] =
                mucItemJid;
          }
        } else {
          final mapped = resolveMucSenderBareJid(chatJid, senderName);
          if (mapped != null) senderBare = mapped;
        }
      } else {
        final at = fromBare.indexOf('@');
        senderName = at > 0 ? fromBare.substring(0, at) : fromBare;
      }

      final replaceEl = msg.childElements
          .where(
            (e) =>
                e.name.local == 'replace' &&
                e.getAttribute('xmlns') == 'urn:xmpp:message-correct:0',
          )
          .firstOrNull;
      final replacesId = replaceEl?.getAttribute('id')?.trim();
      final fallbackBody = msg.childElements
          .where((e) => e.name.local == 'body')
          .map((e) => e.innerText)
          .firstOrNull ??
          '';

      if (!isArchive) {
        if (fromBare.isNotEmpty && !isGroupchat) {
          onChatStateReceived(fromBare, false);
        }
        final wantsReceipt = msg.childElements.any(
          (e) => e.name.local == 'request' && e.getAttribute('xmlns') == 'urn:xmpp:receipts',
        );
        if (wantsReceipt && !isOutgoing && from.isNotEmpty) {
          _sendRaw(
            '<message to="${_xmlEscape(from)}" id="rcpt_${_iqSeq++}">'
            '<received xmlns="urn:xmpp:receipts" id="${_xmlEscape(msgId)}"/>'
            '</message>',
          );
        }
      }

      final stanzaId = extractStanzaId(
        msg,
        preferredBy: isGroupchat ? chatJid : ownBare,
        fallbackMamId: fallbackId,
      );
      final replyMeta = extractReplyMetadata(msg);

      onEncryptedMessageReceived!(
        XmppIncomingEncryptedMessage(
          id: msgId,
          chatJid: chatJid,
          senderJid: from,
          senderBareJid: senderBare,
          senderName: senderName,
          timestamp: timestamp,
          isOutgoing: isOutgoing,
          isGroupchat: isGroupchat,
          isArchive: isArchive,
          encryptedElement: encryptedEl,
          replacesId: (replacesId != null && replacesId.isNotEmpty) ? replacesId : null,
          fallbackBody: fallbackBody,
          stanzaId: stanzaId,
          replyToId: replyMeta.replyToId,
          replyToJid: replyMeta.replyToJid,
        ),
      );
      return;
    }

    final parsed = parseChatMessageElement(
      msg,
      ownBareJid: _config?.bareJid ?? '',
      forceOutgoing: forceOutgoing,
      isArchive: isArchive,
      overrideTimestamp: overrideTimestamp,
      fallbackId: fallbackId,
      archiveChatJid: archiveChatJid,
      archiveIsMuc: archiveIsMuc,
    );
    if (parsed == null) return;

    if (!isArchive) {
      if (fromBare.isNotEmpty && !parsed.isGroupchat) {
        onChatStateReceived(fromBare, false);
      }

      // Send XEP-0184 receipt if requested (never for archive replay!)
      final wantsReceipt = msg.childElements.any(
        (e) => e.name.local == 'request' && e.getAttribute('xmlns') == 'urn:xmpp:receipts',
      );
      if (wantsReceipt && !parsed.isOutgoing && from.isNotEmpty) {
        _sendRaw(
          '<message to="${_xmlEscape(from)}" id="rcpt_${_iqSeq++}">'
          '<received xmlns="urn:xmpp:receipts" id="${_xmlEscape(parsed.id)}"/>'
          '</message>',
        );
      }
    }

    onMessageReceived(parsed);
  }

  /// Requests archived chat history from the XMPP server via **XEP-0313 (MAM v2)**.
  /// - For 1:1 chats: queries the user's own server archive filtered by `with = chatJid`.
  /// - For MUC rooms: queries the room directly (`to = chatJid`).
  /// Pass [beforeId] (RSM `<first>` cursor from previous `<fin>`) to page backwards
  /// into older history; omit [beforeId] to fetch the latest [max] messages.
  void requestMamHistory({
    required String chatJid,
    required bool isMuc,
    String? beforeId,
    int max = 50,
  }) {
    if (!isConnected) return;
    final clean = chatJid.trim().toLowerCase();
    if (clean.isEmpty) return;

    final qid = 'mam_${_iqSeq++}';
    _pendingMamQueries[qid] = (chatJid: clean, isMuc: isMuc);

    final beforeTag = (beforeId != null && beforeId.isNotEmpty)
        ? '<before>${_xmlEscape(beforeId)}</before>'
        : '<before/>';

    if (isMuc) {
      _sendRaw(
        '<iq type="set" to="${_xmlEscape(clean)}" id="$qid">'
        '<query xmlns="urn:xmpp:mam:2" queryid="$qid">'
        '<set xmlns="http://jabber.org/protocol/rsm">'
        '<max>$max</max>'
        '$beforeTag'
        '</set>'
        '</query>'
        '</iq>',
      );
    } else {
      _sendRaw(
        '<iq type="set" id="$qid">'
        '<query xmlns="urn:xmpp:mam:2" queryid="$qid">'
        '<x xmlns="jabber:x:data" type="submit">'
        '<field var="FORM_TYPE" type="hidden"><value>urn:xmpp:mam:2</value></field>'
        '<field var="with"><value>${_xmlEscape(clean)}</value></field>'
        '</x>'
        '<set xmlns="http://jabber.org/protocol/rsm">'
        '<max>$max</max>'
        '$beforeTag'
        '</set>'
        '</query>'
        '</iq>',
      );
    }
    onDiagnosticLog?.call(
      'MAM Anfrage ($qid) -> $clean (${isMuc ? "MUC" : "1:1"}, before=${beforeId ?? "neueste"})',
    );
  }

  // ---------------------------------------------------------------------------
  // Outgoing Actions
  // ---------------------------------------------------------------------------

  /// Discovers the server's XEP-0363 HTTP File Upload component (`urn:xmpp:http:upload:0`)
  /// and requests an upload slot for [filename] ([sizeBytes], [contentType]).
  Future<({String putUrl, String getUrl, Map<String, String> putHeaders, int? maxFileSize})?>
      requestHttpUploadSlot({
    required String filename,
    required int sizeBytes,
    required String contentType,
  }) async {
    if (!isConnected || _config == null) return null;

    if (_httpUploadServiceJid == null) {
      final domain = _config!.domain;
      // 1. Check domain itself first
      final rootInfo = await _queryUploadInfo(domain);
      if (rootInfo.hasUpload) {
        _httpUploadServiceJid = domain;
        _httpUploadMaxFileSize = rootInfo.maxSize;
      } else {
        // 2. Discover domain items (e.g. upload.opensocial.space)
        final items = await _queryDiscoItems(domain);
        // Prefer items whose JID contains 'upload' first for speed
        items.sort((a, b) {
          final aUp = a.toLowerCase().contains('upload') ? 0 : 1;
          final bUp = b.toLowerCase().contains('upload') ? 0 : 1;
          return aUp.compareTo(bUp);
        });
        for (final itemJid in items) {
          final info = await _queryUploadInfo(itemJid);
          if (info.hasUpload) {
            _httpUploadServiceJid = itemJid;
            _httpUploadMaxFileSize = info.maxSize;
            onDiagnosticLog?.call(
              'XEP-0363 Upload-Dienst gefunden: $itemJid (max=${info.maxSize ?? "?"} B)',
            );
            break;
          }
        }
      }
    }

    final service = _httpUploadServiceJid;
    if (service == null) {
      onDiagnosticLog?.call('XEP-0363: Server bietet keinen HTTP-Upload-Dienst an.');
      return null;
    }
    if (_httpUploadMaxFileSize != null &&
        _httpUploadMaxFileSize! > 0 &&
        sizeBytes > _httpUploadMaxFileSize!) {
      return (
        putUrl: '',
        getUrl: '',
        putHeaders: const <String, String>{},
        maxFileSize: _httpUploadMaxFileSize,
      );
    }

    final id = 'up_slot_${_iqSeq++}';
    final completer =
        Completer<({String putUrl, String getUrl, Map<String, String> putHeaders})?>();
    _pendingUploadSlots[id] = completer;
    _sendRaw(
      '<iq type="get" to="${_xmlEscape(service)}" id="$id">'
      '<request xmlns="urn:xmpp:http:upload:0" '
      'filename="${_xmlEscape(filename)}" '
      'size="$sizeBytes" '
      'content-type="${_xmlEscape(contentType)}"/>'
      '</iq>',
    );
    final slot = await completer.future.timeout(
      const Duration(seconds: 10),
      onTimeout: () {
        _pendingUploadSlots.remove(id);
        return null;
      },
    );
    if (slot == null) return null;
    return (
      putUrl: slot.putUrl,
      getUrl: slot.getUrl,
      putHeaders: slot.putHeaders,
      maxFileSize: _httpUploadMaxFileSize,
    );
  }

  Future<List<String>> _queryDiscoItems(String toJid) {
    final id = 'disco_items_${_iqSeq++}';
    final c = Completer<List<String>>();
    _pendingDiscoItems[id] = c;
    _sendRaw(
      '<iq type="get" to="${_xmlEscape(toJid)}" id="$id">'
      '<query xmlns="http://jabber.org/protocol/disco#items"/>'
      '</iq>',
    );
    return c.future.timeout(
      const Duration(seconds: 6),
      onTimeout: () {
        _pendingDiscoItems.remove(id);
        return const [];
      },
    );
  }

  Future<({bool hasUpload, int? maxSize})> _queryUploadInfo(String toJid) {
    final id = 'disco_info_${_iqSeq++}';
    final c = Completer<({bool hasUpload, int? maxSize})>();
    _pendingDiscoInfo[id] = c;
    _sendRaw(
      '<iq type="get" to="${_xmlEscape(toJid)}" id="$id">'
      '<query xmlns="http://jabber.org/protocol/disco#info"/>'
      '</iq>',
    );
    return c.future.timeout(
      const Duration(seconds: 5),
      onTimeout: () {
        _pendingDiscoInfo.remove(id);
        return (hasUpload: false, maxSize: null);
      },
    );
  }

  XmppChatMessage sendMessage({
    required String toBareJid,
    required String body,
    bool isGroupchat = false,
    String? oobUrl,
    String? replacesId,
    String? replyToId,
    String? replyToJid,
    String? replyFallbackPrefix,
  }) {
    final id = 'fv_${DateTime.now().millisecondsSinceEpoch}_${_iqSeq++}';
    final type = isGroupchat ? 'groupchat' : 'chat';
    final wireBody = (replyToId != null &&
            replyToId.isNotEmpty &&
            replyFallbackPrefix != null &&
            replyFallbackPrefix.isNotEmpty)
        ? '$replyFallbackPrefix$body'
        : body;
    final oobTag = (oobUrl != null && oobUrl.isNotEmpty)
        ? '<x xmlns="jabber:x:oob"><url>${_xmlEscape(oobUrl)}</url></x>'
        : '';
    final replaceTag = (replacesId != null && replacesId.isNotEmpty)
        ? '<replace xmlns="urn:xmpp:message-correct:0" id="${_xmlEscape(replacesId)}"/>'
        : '';
    final replyTags = StringBuffer();
    if (replyToId != null && replyToId.isNotEmpty) {
      final toAttr = (replyToJid != null && replyToJid.isNotEmpty)
          ? ' to="${_xmlEscape(replyToJid)}"'
          : '';
      replyTags.write('<reply xmlns="urn:xmpp:reply:0"$toAttr id="${_xmlEscape(replyToId)}"/>');
      if (replyFallbackPrefix != null && replyFallbackPrefix.isNotEmpty) {
        final endCodepoints = replyFallbackPrefix.runes.length;
        replyTags.write(
          '<fallback xmlns="urn:xmpp:fallback:0" for="urn:xmpp:reply:0">'
          '<body start="0" end="$endCodepoints"/>'
          '</fallback>',
        );
      }
    }
    _sendRaw(
      '<message to="${_xmlEscape(toBareJid)}" type="$type" id="$id">'
      '<origin-id xmlns="urn:xmpp:sid:0" id="$id"/>'
      '<body>${_xmlEscape(wireBody)}</body>'
      '$oobTag'
      '$replaceTag'
      '$replyTags'
      '<active xmlns="http://jabber.org/protocol/chatstates"/>'
      '${isGroupchat ? "" : '<request xmlns="urn:xmpp:receipts"/><markable xmlns="urn:xmpp:chat-markers:0"/>'}'
      '</message>',
    );
    return XmppChatMessage(
      id: id,
      chatJid: toBareJid,
      senderJid: _config?.bareJid ?? '',
      senderName: _config?.localPart ?? 'Ich',
      body: body,
      timestamp: DateTime.now(),
      isOutgoing: true,
      isGroupchat: isGroupchat,
      replacesId: replacesId,
      edited: replacesId != null && replacesId.isNotEmpty,
      replyToId: replyToId,
      replyToJid: replyToJid,
    );
  }

  XmppChatMessage sendEncryptedMessage({
    required String toBareJid,
    required String encryptedXml,
    required String plaintext,
    bool isGroupchat = false,
    String? replacesId,
    String? replyToId,
    String? replyToJid,
  }) {
    final id = 'fv_${DateTime.now().millisecondsSinceEpoch}_${_iqSeq++}';
    final type = isGroupchat ? 'groupchat' : 'chat';
    final replaceTag = (replacesId != null && replacesId.isNotEmpty)
        ? '<replace xmlns="urn:xmpp:message-correct:0" id="${_xmlEscape(replacesId)}"/>'
        : '';
    final replyTag = (replyToId != null && replyToId.isNotEmpty)
        ? '<reply xmlns="urn:xmpp:reply:0"${(replyToJid != null && replyToJid.isNotEmpty) ? ' to="${_xmlEscape(replyToJid)}"' : ''} id="${_xmlEscape(replyToId)}"/>'
        : '';
    _sendRaw(
      '<message to="${_xmlEscape(toBareJid)}" type="$type" id="$id">'
      '<origin-id xmlns="urn:xmpp:sid:0" id="$id"/>'
      '$encryptedXml'
      '<encryption xmlns="urn:xmpp:eme:0" namespace="$omemoNs" name="OMEMO"/>'
      '$replaceTag'
      '$replyTag'
      '<store xmlns="urn:xmpp:hints"/>'
      '<active xmlns="http://jabber.org/protocol/chatstates"/>'
      '${isGroupchat ? "" : '<request xmlns="urn:xmpp:receipts"/><markable xmlns="urn:xmpp:chat-markers:0"/>'}'
      '<body>${_xmlEscape(omemoFallbackBody)}</body>'
      '</message>',
    );
    return XmppChatMessage(
      id: id,
      chatJid: toBareJid,
      senderJid: _config?.bareJid ?? '',
      senderName: _config?.localPart ?? 'Ich',
      body: plaintext,
      timestamp: DateTime.now(),
      isOutgoing: true,
      isGroupchat: isGroupchat,
      isEncrypted: true,
      replacesId: replacesId,
      edited: replacesId != null && replacesId.isNotEmpty,
      replyToId: replyToId,
      replyToJid: replyToJid,
    );
  }

  /// Sends a XEP-0333 `<displayed>` read marker for [messageId] in [chatJid].
  void sendDisplayedMarker({
    required String chatJid,
    required String messageId,
    required bool isGroupchat,
  }) {
    if (!isConnected || chatJid.isEmpty || messageId.isEmpty) return;
    final id = 'disp_${DateTime.now().millisecondsSinceEpoch}_${_iqSeq++}';
    final type = isGroupchat ? 'groupchat' : 'chat';
    _sendRaw(
      '<message to="${_xmlEscape(chatJid)}" type="$type" id="$id">'
      '<displayed xmlns="urn:xmpp:chat-markers:0" id="${_xmlEscape(messageId)}"/>'
      '<store xmlns="urn:xmpp:hints"/>'
      '</message>',
    );
  }

  /// Sends a XEP-0444 `<reactions>` stanza replacing our reaction set for [targetMessageId].
  void sendReactions({
    required String chatJid,
    required String targetMessageId,
    required List<String> emojis,
    required bool isGroupchat,
  }) {
    if (!isConnected || chatJid.isEmpty || targetMessageId.isEmpty) return;
    final id = 'react_${DateTime.now().millisecondsSinceEpoch}_${_iqSeq++}';
    final type = isGroupchat ? 'groupchat' : 'chat';
    final inner = emojis.map((e) => '<reaction>${_xmlEscape(e)}</reaction>').join();
    _sendRaw(
      '<message to="${_xmlEscape(chatJid)}" type="$type" id="$id">'
      '<reactions xmlns="urn:xmpp:reactions:0" id="${_xmlEscape(targetMessageId)}">$inner</reactions>'
      '<store xmlns="urn:xmpp:hints"/>'
      '</message>',
    );
  }

  /// Sends a XEP-0424 message retraction stanza (`urn:xmpp:message-retract:1`).
  void sendRetraction({
    required String chatJid,
    required String targetMessageId,
    required bool isGroupchat,
  }) {
    if (!isConnected || chatJid.isEmpty || targetMessageId.isEmpty) return;
    final id = 'retract_${DateTime.now().millisecondsSinceEpoch}_${_iqSeq++}';
    final type = isGroupchat ? 'groupchat' : 'chat';
    _sendRaw(
      '<message to="${_xmlEscape(chatJid)}" type="$type" id="$id">'
      '<retract xmlns="urn:xmpp:message-retract:1" id="${_xmlEscape(targetMessageId)}"/>'
      '<fallback xmlns="urn:xmpp:fallback:0" for="urn:xmpp:message-retract:1"/>'
      '<body>This person attempted to retract a previous message, but your client does not support it.</body>'
      '<store xmlns="urn:xmpp:hints"/>'
      '</message>',
    );
  }

  /// Queries XEP-0084 User Avatar PEP metadata (`urn:xmpp:avatar:metadata`) for [bareJid].
  void requestAvatarMetadata(String bareJid) {
    if (!isConnected) return;
    final clean = _bareJid(bareJid);
    if (clean.isEmpty || !clean.contains('@')) return;
    final id = 'av_meta_${_iqSeq++}';
    _pendingAvatarMetadata[id] = clean;
    _sendRaw(
      '<iq type="get" to="${_xmlEscape(clean)}" id="$id">'
      '<pubsub xmlns="http://jabber.org/protocol/pubsub">'
      '<items node="urn:xmpp:avatar:metadata" max_items="1"/>'
      '</pubsub>'
      '</iq>',
    );
  }

  /// Queries XEP-0084 User Avatar PEP binary payload (`urn:xmpp:avatar:data`) for [hash].
  void requestAvatarData(String bareJid, String hash) {
    if (!isConnected) return;
    final clean = _bareJid(bareJid);
    if (clean.isEmpty || hash.isEmpty) return;
    final id = 'av_data_${_iqSeq++}';
    _pendingAvatarData[id] = (bareJid: clean, hash: hash);
    _sendRaw(
      '<iq type="get" to="${_xmlEscape(clean)}" id="$id">'
      '<pubsub xmlns="http://jabber.org/protocol/pubsub">'
      '<items node="urn:xmpp:avatar:data">'
      '<item id="${_xmlEscape(hash)}"/>'
      '</items>'
      '</pubsub>'
      '</iq>',
    );
  }

  /// Queries PEP `eu.siacs.conversations.axolotl.devicelist` for [bareJid].
  void requestOmemoDeviceList(String bareJid) {
    if (!isConnected) return;
    final clean = _bareJid(bareJid);
    if (clean.isEmpty || !clean.contains('@')) return;
    final id = 'omemo_dl_${_iqSeq++}';
    _pendingOmemoDeviceLists[id] = clean;
    _sendRaw(
      '<iq type="get" to="${_xmlEscape(clean)}" id="$id">'
      '<pubsub xmlns="http://jabber.org/protocol/pubsub">'
      '<items node="$omemoDeviceListNode"/>'
      '</pubsub>'
      '</iq>',
    );
  }

  /// Publishes our OMEMO device list to PEP with `access_model=open` (and automatic fallback).
  void publishOmemoDeviceList(List<int> deviceIds) {
    if (!isConnected || _config == null) return;
    final id = 'omemo_pub_dl_${_iqSeq++}';
    final listXml = OmemoManager.buildDeviceListXml(deviceIds);
    final fallback =
        '<iq type="set" id="omemo_pub_dl_fb_${_iqSeq++}">'
        '<pubsub xmlns="http://jabber.org/protocol/pubsub">'
        '<publish node="$omemoDeviceListNode">'
        '<item id="current">$listXml</item>'
        '</publish>'
        '</pubsub>'
        '</iq>';
    _pendingOmemoPublishFallbacks[id] = fallback;
    _sendRaw(
      '<iq type="set" id="$id">'
      '<pubsub xmlns="http://jabber.org/protocol/pubsub">'
      '<publish node="$omemoDeviceListNode">'
      '<item id="current">$listXml</item>'
      '</publish>'
      '<publish-options>'
      '<x xmlns="jabber:x:data" type="submit">'
      '<field var="FORM_TYPE" type="hidden">'
      '<value>http://jabber.org/protocol/pubsub#publish-options</value>'
      '</field>'
      '<field var="pubsub#access_model"><value>open</value></field>'
      '<field var="pubsub#persist_items"><value>true</value></field>'
      '<field var="pubsub#max_items"><value>1</value></field>'
      '</x>'
      '</publish-options>'
      '</pubsub>'
      '</iq>',
    );
  }

  /// Queries PEP `eu.siacs.conversations.axolotl.bundles:<deviceId>` for [bareJid].
  void requestOmemoBundle(String bareJid, int deviceId) {
    if (!isConnected) return;
    final clean = _bareJid(bareJid);
    if (clean.isEmpty || !clean.contains('@') || deviceId <= 0) return;
    final id = 'omemo_bnd_${_iqSeq++}';
    _pendingOmemoBundles[id] = (bareJid: clean, deviceId: deviceId);
    _sendRaw(
      '<iq type="get" to="${_xmlEscape(clean)}" id="$id">'
      '<pubsub xmlns="http://jabber.org/protocol/pubsub">'
      '<items node="$omemoBundleNodePrefix$deviceId"/>'
      '</pubsub>'
      '</iq>',
    );
  }

  /// Publishes our OMEMO PreKey bundle to PEP with `access_model=open` (and automatic fallback).
  void publishOmemoBundle(int deviceId, String bundleXml) {
    if (!isConnected || _config == null) return;
    final id = 'omemo_pub_bnd_${_iqSeq++}';
    final node = '$omemoBundleNodePrefix$deviceId';
    final fallback =
        '<iq type="set" id="omemo_pub_bnd_fb_${_iqSeq++}">'
        '<pubsub xmlns="http://jabber.org/protocol/pubsub">'
        '<publish node="$node">'
        '<item id="current">$bundleXml</item>'
        '</publish>'
        '</pubsub>'
        '</iq>';
    _pendingOmemoPublishFallbacks[id] = fallback;
    _sendRaw(
      '<iq type="set" id="$id">'
      '<pubsub xmlns="http://jabber.org/protocol/pubsub">'
      '<publish node="$node">'
      '<item id="current">$bundleXml</item>'
      '</publish>'
      '<publish-options>'
      '<x xmlns="jabber:x:data" type="submit">'
      '<field var="FORM_TYPE" type="hidden">'
      '<value>http://jabber.org/protocol/pubsub#publish-options</value>'
      '</field>'
      '<field var="pubsub#access_model"><value>open</value></field>'
      '<field var="pubsub#persist_items"><value>true</value></field>'
      '<field var="pubsub#max_items"><value>1</value></field>'
      '</x>'
      '</publish-options>'
      '</pubsub>'
      '</iq>',
    );
  }

  /// Queries MUC room affiliation lists (member/admin/owner) to discover offline
  /// room members' real JIDs for group OMEMO encryption.
  void requestMucMembers(String roomBareJid) {
    if (!isConnected) return;
    final clean = _bareJid(roomBareJid);
    if (clean.isEmpty) return;
    for (final aff in const ['member', 'admin', 'owner']) {
      final id = 'muc_aff_${aff}_${_iqSeq++}';
      _pendingMucMemberQueries[id] = clean;
      _sendRaw(
        '<iq type="get" to="${_xmlEscape(clean)}" id="$id">'
        '<query xmlns="http://jabber.org/protocol/muc#admin">'
        '<item affiliation="$aff"/>'
        '</query>'
        '</iq>',
      );
    }
  }

  void sendChatState(String toBareJid, String state) {
    if (!isConnected) return;
    _sendRaw(
      '<message to="${_xmlEscape(toBareJid)}" type="chat">'
      '<$state xmlns="http://jabber.org/protocol/chatstates"/>'
      '</message>',
    );
  }

  void setOwnPresence(XmppPresenceState presence, {String statusText = ''}) {
    if (_socket == null || !_bound) return;
    if (presence == XmppPresenceState.offline) {
      _sendRaw('<presence type="unavailable"/>');
      return;
    }
    final showTag = presence == XmppPresenceState.online
        ? ''
        : '<show>${presence.xmppShow}</show>';
    final statusTag =
        statusText.trim().isNotEmpty ? '<status>${_xmlEscape(statusText.trim())}</status>' : '';
    _sendRaw('<presence>$showTag$statusTag</presence>');
  }

  void addContact(String bareJid, {String name = ''}) {
    if (!isConnected) return;
    final clean = _bareJid(bareJid);
    final nameAttr = name.trim().isNotEmpty ? ' name="${_xmlEscape(name.trim())}"' : '';
    _sendRaw(
      '<iq type="set" id="radd_${_iqSeq++}">'
      '<query xmlns="jabber:iq:roster">'
      '<item jid="${_xmlEscape(clean)}"$nameAttr/>'
      '</query></iq>',
    );
    _sendRaw('<presence to="${_xmlEscape(clean)}" type="subscribe"/>');
  }

  void acceptSubscription(String bareJid) {
    if (!isConnected) return;
    final clean = _bareJid(bareJid);
    _sendRaw('<presence to="${_xmlEscape(clean)}" type="subscribed"/>');
    _sendRaw('<presence to="${_xmlEscape(clean)}" type="subscribe"/>');
  }

  bool joinMucRoom(
    String roomBareJid,
    String nickname, {
    String? password,
    int maxHistoryStanzas = 40,
  }) {
    if (!isConnected) return false;
    final clean = _bareJid(roomBareJid);
    final full = '$clean/$nickname';
    final passTag = (password != null && password.isNotEmpty)
        ? '<password>${_xmlEscape(password)}</password>'
        : '';
    _sendRaw(
      '<presence to="${_xmlEscape(full)}">'
      '<x xmlns="http://jabber.org/protocol/muc">'
      '$passTag'
      '<history maxstanzas="$maxHistoryStanzas"/>'
      '</x></presence>',
    );
    _joinedMucRooms.add(clean);
    // Discover offline room members' real JIDs (for non-anonymous MUC OMEMO & member list)
    requestMucMembers(clean);
    return true;
  }

  /// Queries all XMPP MUC bookmark stores on the server (`urn:xmpp:bookmarks:1`,
  /// `urn:xmpp:bookmarks:0`, PEP `storage:bookmarks`, and `jabber:iq:private`).
  void requestBookmarks() {
    if (!isConnected || _config == null) return;
    final toSelf = _xmlEscape(_config!.bareJid);
    _sendRaw(
      '<iq type="get" to="$toSelf" id="bm2_${_iqSeq++}">'
      '<pubsub xmlns="http://jabber.org/protocol/pubsub">'
      '<items node="urn:xmpp:bookmarks:1"/>'
      '</pubsub>'
      '</iq>',
    );
    _sendRaw(
      '<iq type="get" to="$toSelf" id="bm0_${_iqSeq++}">'
      '<pubsub xmlns="http://jabber.org/protocol/pubsub">'
      '<items node="urn:xmpp:bookmarks:0"/>'
      '</pubsub>'
      '</iq>',
    );
    _sendRaw(
      '<iq type="get" to="$toSelf" id="bm1_pep_${_iqSeq++}">'
      '<pubsub xmlns="http://jabber.org/protocol/pubsub">'
      '<items node="storage:bookmarks"/>'
      '</pubsub>'
      '</iq>',
    );
    _sendRaw(
      '<iq type="get" id="bm1_priv_${_iqSeq++}">'
      '<query xmlns="jabber:iq:private">'
      '<storage xmlns="storage:bookmarks"/>'
      '</query>'
      '</iq>',
    );
    // Also discover PEP nodes on the user's account for diagnostics
    _sendRaw(
      '<iq type="get" to="$toSelf" id="pep_disco_${_iqSeq++}">'
      '<query xmlns="http://jabber.org/protocol/disco#items"/>'
      '</iq>',
    );
  }

  /// Publishes/updates a XEP-0402 (`urn:xmpp:bookmarks:1`) MUC bookmark on the server
  /// so Conversations and other XMPP clients stay in sync.
  void publishMucBookmark({
    required String roomBareJid,
    required String nickname,
    String name = '',
    bool autojoin = true,
    String password = '',
  }) {
    if (!isConnected || _config == null) return;
    final clean = _bareJid(roomBareJid);
    final toSelf = _xmlEscape(_config!.bareJid);
    final nameAttr = name.trim().isNotEmpty ? ' name="${_xmlEscape(name.trim())}"' : '';
    final passTag =
        password.isNotEmpty ? '<password>${_xmlEscape(password)}</password>' : '';
    _sendRaw(
      '<iq type="set" to="$toSelf" id="bm2_pub_${_iqSeq++}">'
      '<pubsub xmlns="http://jabber.org/protocol/pubsub">'
      '<publish node="urn:xmpp:bookmarks:1">'
      '<item id="${_xmlEscape(clean)}">'
      '<conference xmlns="urn:xmpp:bookmarks:1" autojoin="${autojoin ? 'true' : 'false'}"$nameAttr>'
      '<nick>${_xmlEscape(nickname)}</nick>'
      '$passTag'
      '</conference>'
      '</item>'
      '</publish>'
      '</pubsub>'
      '</iq>',
    );
  }

  /// Retracts a XEP-0402 MUC bookmark when the user leaves a room.
  void retractMucBookmark(String roomBareJid) {
    if (!isConnected || _config == null) return;
    final clean = _bareJid(roomBareJid);
    final toSelf = _xmlEscape(_config!.bareJid);
    _sendRaw(
      '<iq type="set" to="$toSelf" id="bm2_del_${_iqSeq++}">'
      '<pubsub xmlns="http://jabber.org/protocol/pubsub">'
      '<retract node="urn:xmpp:bookmarks:1" notify="true">'
      '<item id="${_xmlEscape(clean)}"/>'
      '</retract>'
      '</pubsub>'
      '</iq>',
    );
  }

  static List<XmppBookmark> parseBookmarksFromElement(XmlElement container) {
    final result = <XmppBookmark>[];
    final seen = <String>{};

    // XEP-0402: <item id="room@conf"><conference xmlns="urn:xmpp:bookmarks:1" ...>
    for (final item in container.descendants.whereType<XmlElement>().where((e) => e.name.local == 'item')) {
      final itemJid = _bareJid(item.getAttribute('id') ?? '');
      for (final conf in item.childElements.where((e) => e.name.local == 'conference')) {
        final roomJid = _bareJid(conf.getAttribute('jid') ?? itemJid);
        if (roomJid.isEmpty || !roomJid.contains('@') || !seen.add(roomJid)) continue;
        final autoAttr = (conf.getAttribute('autojoin') ?? '').toLowerCase();
        final autojoin = autoAttr == 'true' || autoAttr == '1';
        final name = conf.getAttribute('name') ?? '';
        final nick = conf.childElements
                .where((e) => e.name.local == 'nick')
                .map((e) => e.innerText.trim())
                .firstOrNull ??
            '';
        final password = conf.childElements
                .where((e) => e.name.local == 'password')
                .map((e) => e.innerText)
                .firstOrNull ??
            '';
        result.add(XmppBookmark(
          roomJid: roomJid,
          name: name,
          nick: nick,
          autojoin: autojoin,
          password: password,
        ));
      }
    }

    // XEP-0048: <storage xmlns="storage:bookmarks"><conference jid="room@conf" ...>
    for (final conf in container.descendants
        .whereType<XmlElement>()
        .where((e) => e.name.local == 'conference')) {
      final roomJid = _bareJid(conf.getAttribute('jid') ?? '');
      if (roomJid.isEmpty || !roomJid.contains('@') || !seen.add(roomJid)) continue;
      final autoAttr = (conf.getAttribute('autojoin') ?? '').toLowerCase();
      final autojoin = autoAttr == 'true' || autoAttr == '1';
      final name = conf.getAttribute('name') ?? '';
      final nick = conf.childElements
              .where((e) => e.name.local == 'nick')
              .map((e) => e.innerText.trim())
              .firstOrNull ??
          '';
      final password = conf.childElements
              .where((e) => e.name.local == 'password')
              .map((e) => e.innerText)
              .firstOrNull ??
          '';
      result.add(XmppBookmark(
        roomJid: roomJid,
        name: name,
        nick: nick,
        autojoin: autojoin,
        password: password,
      ));
    }

    return result;
  }

  /// Leaves a XEP-0045 MUC room cleanly (`<presence type="unavailable"/>`).
  void leaveMucRoom(String roomBareJid, String nickname) {
    final clean = _bareJid(roomBareJid);
    _joinedMucRooms.remove(clean);
    if (!isConnected) return;
    final full = '$clean/$nickname';
    _sendRaw('<presence to="${_xmlEscape(full)}" type="unavailable"/>');
  }

  /// Removes a contact from the RFC 6121 XMPP roster.
  void removeRosterContact(String bareJid) {
    if (!isConnected) return;
    final clean = _bareJid(bareJid);
    _sendRaw(
      '<iq type="set" id="rdel_${_iqSeq++}">'
      '<query xmlns="jabber:iq:roster">'
      '<item jid="${_xmlEscape(clean)}" subscription="remove"/>'
      '</query></iq>',
    );
  }

  void _startPingTimer() {
    _pingTimer?.cancel();
    _pingTimer = Timer.periodic(const Duration(seconds: 45), (_) {
      if (!isConnected || _config == null) return;
      if (_smEnabled) {
        _sendRaw('<r xmlns="urn:xmpp:sm:3"/>', trackSm: false);
      }
      _sendRaw(
        '<iq to="${_xmlEscape(_config!.domain)}" type="get" id="ping_${_iqSeq++}">'
        '<ping xmlns="urn:xmpp:ping"/>'
        '</iq>',
      );
    });
  }

  /// Discovers XMPP client endpoints via RFC 6120 (`_xmpp-client._tcp`) and
  /// XEP-0368 (`_xmpps-client._tcp`) DNS SRV records across all platforms
  /// (Windows, Linux, Android, iOS) using DoH JSON with local OS DNS fallback.
  Future<List<({String host, int port, bool directTls})>> _discoverXmppEndpoints(
    String domain,
  ) async {
    final entries = <({int priority, String host, int port, bool directTls})>[];

    final results = await Future.wait([
      _querySrvRecords('_xmpp-client._tcp.$domain'),
      _querySrvRecords('_xmpps-client._tcp.$domain'),
    ]);

    for (final r in results[0]) {
      entries.add((priority: r.priority, host: r.host, port: r.port, directTls: false));
    }
    for (final r in results[1]) {
      entries.add((priority: r.priority, host: r.host, port: r.port, directTls: true));
    }

    entries.sort((a, b) => a.priority.compareTo(b.priority));
    return entries.map((e) => (host: e.host, port: e.port, directTls: e.directTls)).toList();
  }

  Future<List<({int priority, String host, int port})>> _querySrvRecords(String qname) async {
    // 1. Cross-platform DNS-over-HTTPS (works identically on Windows, Linux, Android, iOS)
    for (final uri in [
      Uri.https('cloudflare-dns.com', '/dns-query', {'name': qname, 'type': 'SRV'}),
      Uri.https('dns.google', '/resolve', {'name': qname, 'type': 'SRV'}),
    ]) {
      final http = HttpClient()..connectionTimeout = const Duration(seconds: 4);
      try {
        final req = await http.getUrl(uri).timeout(const Duration(seconds: 4));
        req.headers.set('Accept', 'application/dns-json');
        final resp = await req.close().timeout(const Duration(seconds: 4));
        if (resp.statusCode == 200) {
          final body = await resp.transform(utf8.decoder).join();
          final json = jsonDecode(body);
          if (json is Map<String, dynamic> && json['Answer'] is List) {
            final parsed = <({int priority, String host, int port})>[];
            for (final ans in (json['Answer'] as List).whereType<Map<String, dynamic>>()) {
              // SRV data format: "<priority> <weight> <port> <target.>"
              final data = ans['data']?.toString().trim() ?? '';
              final parts = data.split(RegExp(r'\s+'));
              if (parts.length >= 4) {
                final prio = int.tryParse(parts[0]) ?? 10;
                final port = int.tryParse(parts[2]) ?? 0;
                final target = parts[3].replaceAll(RegExp(r'\.$'), '');
                if (port > 0 && target.isNotEmpty && target != '.') {
                  parsed.add((priority: prio, host: target, port: port));
                }
              }
            }
            if (parsed.isNotEmpty) return parsed;
          }
        }
      } catch (_) {
      } finally {
        http.close(force: true);
      }
    }

    // 2. Local OS fallback (Windows nslookup / Linux dig)
    try {
      if (Platform.isWindows) {
        final res = await Process.run(
          'nslookup',
          ['-type=SRV', qname],
        ).timeout(const Duration(seconds: 4));
        final out = res.stdout.toString();
        final portMatch = RegExp(r'port\s*=\s*(\d+)', caseSensitive: false).firstMatch(out);
        final hostMatch = RegExp(
          r'svr[\s\-]+hostname\s*=\s*([^\s\r\n]+)',
          caseSensitive: false,
        ).firstMatch(out);
        if (hostMatch != null) {
          final target = hostMatch.group(1)!.replaceAll(RegExp(r'\.$'), '');
          final port = int.tryParse(portMatch?.group(1) ?? '5222') ?? 5222;
          if (target.isNotEmpty && target != '.') {
            return [(priority: 10, host: target, port: port)];
          }
        }
      }
    } catch (_) {}
    return const [];
  }

  static String _bareJid(String raw) {
    final trimmed = raw.trim();
    final slash = trimmed.indexOf('/');
    return (slash > 0 ? trimmed.substring(0, slash) : trimmed).toLowerCase();
  }

  static String _xmlEscape(String input) => input
      .replaceAll('&', '&amp;')
      .replaceAll('<', '&lt;')
      .replaceAll('>', '&gt;')
      .replaceAll('"', '&quot;')
      .replaceAll("'", '&apos;');
}

/// Incremental XML stanza extractor for continuous RFC 6120 XMPP streams.
class XmlStanzaFramer {
  String _buf = '';

  void reset() => _buf = '';

  List<String> feed(String chunk) {
    _buf += chunk;
    final stanzas = <String>[];

    while (true) {
      _buf = _buf.trimLeft();
      if (_buf.isEmpty) break;

      // Strip XML prolog <?xml ...?>
      if (_buf.startsWith('<?')) {
        final end = _buf.indexOf('?>');
        if (end < 0) break;
        _buf = _buf.substring(end + 2);
        continue;
      }

      // Strip XML comments <!-- ... -->
      if (_buf.startsWith('<!--')) {
        final end = _buf.indexOf('-->');
        if (end < 0) break;
        _buf = _buf.substring(end + 3);
        continue;
      }

      // Strip opening <stream:stream ...> wrapper so inner stanzas are top-level
      if (_buf.startsWith('<stream:stream')) {
        final end = _findTagEnd(_buf, 0);
        if (end < 0) break;
        _buf = _buf.substring(end + 1);
        continue;
      }

      // Handle closing </stream:stream>
      if (_buf.startsWith('</stream:stream')) {
        final end = _buf.indexOf('>');
        if (end < 0) break;
        stanzas.add(_buf.substring(0, end + 1));
        _buf = _buf.substring(end + 1);
        continue;
      }

      if (!_buf.startsWith('<')) {
        final nextLt = _buf.indexOf('<');
        if (nextLt < 0) {
          _buf = '';
          break;
        }
        _buf = _buf.substring(nextLt);
        continue;
      }

      final extracted = _extractNextElement();
      if (extracted == null) break;
      stanzas.add(extracted);
    }

    return stanzas;
  }

  String? _extractNextElement() {
    var depth = 0;
    var i = 0;
    final len = _buf.length;

    while (i < len) {
      if (_buf[i] == '<') {
        if (i + 3 < len && _buf.startsWith('<!--', i)) {
          final end = _buf.indexOf('-->', i + 4);
          if (end < 0) return null;
          i = end + 3;
          continue;
        }
        if (i + 8 < len && _buf.startsWith('<![CDATA[', i)) {
          final end = _buf.indexOf(']]>', i + 9);
          if (end < 0) return null;
          i = end + 3;
          continue;
        }

        final tagEnd = _findTagEnd(_buf, i);
        if (tagEnd < 0) return null;

        final isClosing = i + 1 < len && _buf[i + 1] == '/';
        final isSelfClosing = tagEnd > i + 1 && _buf[tagEnd - 1] == '/';

        if (isClosing) {
          depth--;
        } else if (!isSelfClosing) {
          depth++;
        }

        i = tagEnd + 1;
        if (depth == 0) {
          final stanza = _buf.substring(0, i);
          _buf = _buf.substring(i);
          return stanza;
        }
      } else {
        i++;
      }
    }
    return null;
  }

  int _findTagEnd(String s, int start) {
    String? quote;
    for (var i = start + 1; i < s.length; i++) {
      final ch = s[i];
      if (quote != null) {
        if (ch == quote) quote = null;
      } else {
        if (ch == '"' || ch == "'") {
          quote = ch;
        } else if (ch == '>') {
          return i;
        }
      }
    }
    return -1;
  }
}
