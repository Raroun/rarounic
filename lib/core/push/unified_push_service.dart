// SPDX-License-Identifier: AGPL-3.0-or-later

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart' show kIsWeb, debugPrint;
import 'package:flutter/services.dart';
import 'package:unifiedpush_android/unifiedpush_android.dart';
import 'package:unifiedpush_platform_interface/data/failed_reason.dart';
import 'package:unifiedpush_platform_interface/data/push_endpoint.dart';
import 'package:unifiedpush_platform_interface/data/push_message.dart';
import 'package:unifiedpush_platform_interface/unifiedpush_platform_interface.dart';

import '../api/friendica_api_client.dart';
import '../auth/auth_service.dart';
import '../db/local_database.dart';
import '../models/friendica_models.dart';

/// Persisted UnifiedPush configuration (strictly opt-in: [enabled] defaults to `false`).
class UnifiedPushConfig {
  const UnifiedPushConfig({
    this.enabled = false,
    this.distributorId,
    this.alerts = const PushAlertsConfig(),
    this.registeredEndpoint,
    this.registeredAccountId,
  });

  final bool enabled;
  final String? distributorId;
  final PushAlertsConfig alerts;
  final String? registeredEndpoint;
  final String? registeredAccountId;

  Map<String, dynamic> toJson() => {
        'enabled': enabled,
        'distributor_id': distributorId,
        'alerts': alerts.toApiJson(),
        'registered_endpoint': registeredEndpoint,
        'registered_account_id': registeredAccountId,
      };

  factory UnifiedPushConfig.fromJson(Map<String, dynamic>? json) {
    if (json == null) return const UnifiedPushConfig();
    final alertsRaw = json['alerts'];
    return UnifiedPushConfig(
      enabled: json['enabled'] == true,
      distributorId: (json['distributor_id']?.toString().trim().isNotEmpty ?? false)
          ? json['distributor_id'].toString().trim()
          : null,
      alerts: alertsRaw is Map
          ? PushAlertsConfig.fromJson(Map<String, dynamic>.from(alertsRaw))
          : const PushAlertsConfig(),
      registeredEndpoint:
          (json['registered_endpoint']?.toString().trim().isNotEmpty ?? false)
              ? json['registered_endpoint'].toString().trim()
              : null,
      registeredAccountId:
          (json['registered_account_id']?.toString().trim().isNotEmpty ?? false)
              ? json['registered_account_id'].toString().trim()
              : null,
    );
  }

  UnifiedPushConfig copyWith({
    bool? enabled,
    String? distributorId,
    bool clearDistributor = false,
    PushAlertsConfig? alerts,
    String? registeredEndpoint,
    bool clearRegisteredEndpoint = false,
    String? registeredAccountId,
    bool clearRegisteredAccountId = false,
  }) =>
      UnifiedPushConfig(
        enabled: enabled ?? this.enabled,
        distributorId: clearDistributor ? null : (distributorId ?? this.distributorId),
        alerts: alerts ?? this.alerts,
        registeredEndpoint: clearRegisteredEndpoint
            ? null
            : (registeredEndpoint ?? this.registeredEndpoint),
        registeredAccountId: clearRegisteredAccountId
            ? null
            : (registeredAccountId ?? this.registeredAccountId),
      );
}

enum UnifiedPushStatus {
  disabled,
  noDistributor,
  registering,
  active,
  tempUnavailable,
  error,
}

/// Decoded WebPush notification payload (Mastodon `aes128gcm` or future Friendica `aes128gcm`).
class ParsedPushPayload {
  const ParsedPushPayload({
    required this.title,
    required this.body,
    this.notificationId,
    this.notificationType,
  });

  final String title;
  final String body;
  final String? notificationId;
  final String? notificationType;
}

/// Event emitted to the UI layer whenever background/foreground UnifiedPush state changes.
class UnifiedPushEvent {
  const UnifiedPushEvent({
    required this.status,
    this.endpoint,
    this.accountId,
    this.errorMessage,
  });

  final UnifiedPushStatus status;
  final String? endpoint;
  final String? accountId;
  final String? errorMessage;
}

/// Privacy-first UnifiedPush + native Android notification engine.
///
/// - **Strictly Opt-In**: Does not initialize UnifiedPush or contact any
///   distributor while [UnifiedPushConfig.enabled] is `false`.
/// - **Zero Rarounic Relay Server**: Only communicates between the user's chosen
///   UnifiedPush distributor (e.g. ntfy, Sunup, NextPush) and the user's own
///   Friendica/Mastodon instance.
/// - **Dual-Path Delivery**:
///   1. Direct decryption for RFC 8291 (`aes128gcm`) payloads (Mastodon & future Friendica).
///   2. Instant wake-up fetch from `/api/v1/notifications` for Friendica `aesgcm`
///      legacy WebPush deliveries (whose HTTP encryption headers are not forwarded
///      by UnifiedPush distributors) — guaranteeing 100% reliability on Friendica.
class UnifiedPushService {
  UnifiedPushService._();

  static final UnifiedPushService instance = UnifiedPushService._();

  static const String configPrefKey = 'unified_push_config_v1';
  static const String androidChannelName = 'Benachrichtigungen';
  static const String androidChannelDesc =
      'Push-Benachrichtigungen für Antworten, Likes, Teilen und neue Follower';
  static const String _instancePrefix = 'rarounic_';
  static const MethodChannel _notifChannel =
      MethodChannel('space.opensocial.rarounic/notifications');

  /// UnifiedPush is enabled natively on Android.
  /// Windows, macOS, Linux, and iOS remain completely untouched (zero extra native
  /// plugins, zero cloud push relays, zero permission prompts).
  static bool get isSupportedPlatform => !kIsWeb && Platform.isAndroid;

  final StreamController<UnifiedPushEvent> _eventController =
      StreamController<UnifiedPushEvent>.broadcast();
  final StreamController<String> _tapController =
      StreamController<String>.broadcast();
  final StreamController<void> _incomingMessageController =
      StreamController<void>.broadcast();

  Stream<UnifiedPushEvent> get events => _eventController.stream;
  Stream<String> get notificationTaps => _tapController.stream;
  Stream<void> get incomingMessages => _incomingMessageController.stream;

  bool _localNotifsInitialized = false;
  bool _upInitialized = false;
  LocalDatabase? _db;
  AuthService? _auth;

  // ---------------------------------------------------------------------------
  // Pure helpers (unit-testable across all platforms)
  // ---------------------------------------------------------------------------

  static String instanceIdForAccount(String accountId) =>
      '$_instancePrefix${accountId.trim()}';

  static String? accountIdFromInstance(String instance) {
    if (instance.startsWith(_instancePrefix) &&
        instance.length > _instancePrefix.length) {
      return instance.substring(_instancePrefix.length);
    }
    return null;
  }

  /// Attempts to decode an RFC 8291 decrypted WebPush JSON payload.
  /// Returns `null` when [decrypted] is `false` (e.g. Friendica `aesgcm`) or
  /// the content is not a valid notification JSON object, signalling the caller
  /// to perform a direct wake-up fetch from the user's instance instead.
  static ParsedPushPayload? tryParsePayload(
    Uint8List content, {
    required bool decrypted,
  }) {
    if (!decrypted || content.isEmpty) return null;
    try {
      final text = utf8.decode(content, allowMalformed: false).trim();
      if (!text.startsWith('{')) return null;
      final decoded = jsonDecode(text);
      if (decoded is! Map) return null;
      final map = Map<String, dynamic>.from(decoded);
      final inner = map['notification'] is Map
          ? Map<String, dynamic>.from(map['notification'] as Map)
          : map;
      final title = (inner['title'] ?? map['title'] ?? '').toString().trim();
      final body = (inner['body'] ?? map['body'] ?? '').toString().trim();
      if (title.isEmpty && body.isEmpty) return null;
      final notifId = (inner['notification_id'] ??
              map['notification_id'] ??
              inner['id'] ??
              map['id'])
          ?.toString()
          .trim();
      final notifType = (inner['notification_type'] ??
              map['notification_type'] ??
              inner['type'])
          ?.toString()
          .trim();
      return ParsedPushPayload(
        title: title.isNotEmpty ? title : 'Rarounic',
        body: body,
        notificationId: (notifId != null && notifId.isNotEmpty) ? notifId : null,
        notificationType:
            (notifType != null && notifType.isNotEmpty) ? notifType : null,
      );
    } catch (_) {
      return null;
    }
  }

  /// Maps common UnifiedPush distributor package identifiers to friendly names.
  static String friendlyDistributorName(String rawId) {
    final lower = rawId.trim().toLowerCase();
    if (lower.isEmpty) return rawId;
    if (lower == 'io.heckel.ntfy' ||
        lower.endsWith('.ntfy') ||
        lower.contains('ntfy')) {
      return 'ntfy';
    }
    if (lower.contains('sunup')) return 'Sunup';
    if (lower.contains('nextpush')) return 'NextPush';
    if (lower.contains('noprovider2push')) return 'NoProvider2Push';
    if (lower.contains('molly')) return 'MollySocket';
    if (lower.contains('conversations') || lower.contains('pixart.messenger')) {
      return 'Conversations (XMPP)';
    }
    if (lower.contains('distributor.fcm') || lower.contains('gcompat')) {
      return 'UP-FCM Distributor';
    }
    if (lower.contains('gotify')) return 'Gotify (UP)';
    final segments = rawId.split('.');
    final tail = segments.isNotEmpty ? segments.last.trim() : rawId;
    if (tail.isEmpty) return rawId;
    return tail[0].toUpperCase() + tail.substring(1);
  }

  /// Masks secret path tokens in push endpoint URLs for safe display in Settings.
  static String shortenEndpoint(String url) {
    final uri = Uri.tryParse(url.trim());
    if (uri == null || uri.host.isEmpty) return url;
    final path = uri.path;
    if (path.length <= 12) {
      return '${uri.scheme}://${uri.host}$path';
    }
    final prefix = path.substring(0, 6);
    final suffix = path.substring(path.length - 4);
    return '${uri.scheme}://${uri.host}$prefix••••$suffix';
  }

  static String formatNotificationTitle(
    FriendicaNotification n, {
    bool isGerman = true,
  }) {
    final who = n.account.effectiveName.isNotEmpty
        ? n.account.effectiveName
        : '@${n.account.acct}';
    return switch (n.type.toLowerCase()) {
      'mention' || 'comment' || 'reply' =>
        isGerman ? '$who hat dich erwähnt' : '$who mentioned you',
      'favourite' || 'like' =>
        isGerman ? '$who gefällt dein Beitrag' : '$who favourited your post',
      'reblog' || 'boost' || 'reshare' =>
        isGerman ? '$who hat deinen Beitrag geteilt' : '$who boosted your post',
      'follow' => isGerman ? '$who folgt dir jetzt' : '$who followed you',
      'follow_request' =>
        isGerman ? 'Folgeanfrage von $who' : 'Follow request from $who',
      'poll' => isGerman ? 'Umfrage beendet' : 'Poll ended',
      'status' => isGerman ? 'Neuer Beitrag von $who' : 'New post from $who',
      _ => isGerman ? 'Benachrichtigung von $who' : 'Notification from $who',
    };
  }

  static String formatNotificationBody(FriendicaNotification n) {
    final text = n.status?.displayStatus.plainText.trim() ?? '';
    if (text.isEmpty) return '@${n.account.acct}';
    final compact = text.replaceAll(RegExp(r'\s+'), ' ').trim();
    if (compact.length <= 180) return compact;
    return '${compact.substring(0, 177)}…';
  }

  // ---------------------------------------------------------------------------
  // Config persistence
  // ---------------------------------------------------------------------------

  Future<UnifiedPushConfig> loadConfig(LocalDatabase db) async {
    final raw = await db.getPref(configPrefKey);
    if (raw == null || raw.isEmpty) return const UnifiedPushConfig();
    try {
      final decoded = jsonDecode(raw);
      if (decoded is Map) {
        return UnifiedPushConfig.fromJson(Map<String, dynamic>.from(decoded));
      }
    } catch (_) {}
    return const UnifiedPushConfig();
  }

  Future<void> saveConfig(LocalDatabase db, UnifiedPushConfig config) async {
    await db.setPref(configPrefKey, jsonEncode(config.toJson()));
  }

  // ---------------------------------------------------------------------------
  // Native Android Local Notifications Bridge
  // ---------------------------------------------------------------------------

  void _ensurePlatformRegistered() {
    if (Platform.isAndroid && UnifiedPushPlatform.instance is DefaultUnifiedPush) {
      UnifiedPushAndroid.registerWith();
    }
  }

  Future<void> ensureLocalNotificationsInitialized() async {
    if (!isSupportedPlatform || _localNotifsInitialized) return;
    try {
      _notifChannel.setMethodCallHandler((call) async {
        if (call.method == 'onNotificationTap') {
          final payload = call.arguments?.toString() ?? 'notifications';
          if (!_tapController.isClosed) {
            _tapController.add(payload);
          }
        }
      });
      await _notifChannel.invokeMethod<bool>('ensureChannel', {
        'name': androidChannelName,
        'description': androidChannelDesc,
      });
      _localNotifsInitialized = true;
    } catch (e) {
      debugPrint('Rarounic LocalNotifications init error: $e');
    }
  }

  Future<bool> launchedFromNotification() async {
    if (!isSupportedPlatform) return false;
    try {
      await ensureLocalNotificationsInitialized();
      final payload =
          await _notifChannel.invokeMethod<String>('consumeLaunchPayload');
      return payload != null && payload.isNotEmpty;
    } catch (_) {
      return false;
    }
  }

  Future<bool> requestNotificationPermission() async {
    if (!isSupportedPlatform) return false;
    await ensureLocalNotificationsInitialized();
    try {
      final granted =
          await _notifChannel.invokeMethod<bool>('requestPermission');
      return granted ?? false;
    } catch (_) {
      return false;
    }
  }

  Future<bool> areNotificationsEnabled() async {
    if (!isSupportedPlatform) return false;
    await ensureLocalNotificationsInitialized();
    try {
      final enabled =
          await _notifChannel.invokeMethod<bool>('areNotificationsEnabled');
      return enabled ?? false;
    } catch (_) {
      return false;
    }
  }

  Future<void> showLocalNotification({
    required int id,
    required String title,
    required String body,
    String payload = 'notifications',
  }) async {
    if (!isSupportedPlatform) return;
    await ensureLocalNotificationsInitialized();
    try {
      await _notifChannel.invokeMethod<bool>('showNotification', {
        'id': id,
        'title': title,
        'body': body,
        'payload': payload,
        'channelName': androidChannelName,
        'channelDescription': androidChannelDesc,
      });
    } catch (e) {
      debugPrint('Rarounic showLocalNotification error: $e');
    }
  }

  // ---------------------------------------------------------------------------
  // UnifiedPush Initialization, Discovery & Registration
  // ---------------------------------------------------------------------------

  Future<void> ensureUnifiedPushInitialized({
    required LocalDatabase db,
    required AuthService auth,
    bool background = false,
  }) async {
    if (!isSupportedPlatform) return;
    _db = db;
    _auth = auth;
    if (_upInitialized) return;

    _ensurePlatformRegistered();
    await ensureLocalNotificationsInitialized();

    await UnifiedPushPlatform.instance.initializeCallback(
      onNewEndpoint: (e, i) => unawaited(_handleNewEndpoint(e, i)),
      onRegistrationFailed: (r, i) => unawaited(_handleRegistrationFailed(r, i)),
      onUnregistered: (i) => unawaited(_handleUnregistered(i)),
      onMessage: (m, i) => unawaited(_handleMessage(m, i)),
    );
    await UnifiedPushPlatform.instance.initializeOnTempUnavailable(
      (i) => unawaited(_handleTempUnavailable(i)),
    );
    _upInitialized = true;
  }

  /// Headless entry point invoked by `main(args)` when launched with
  /// `--unifiedpush-bg` by Android [RarounicUnifiedPushService].
  Future<void> initializeBackground() async {
    if (!isSupportedPlatform) return;
    final db = LocalDatabase();
    final auth = AuthService();
    final config = await loadConfig(db);
    if (!config.enabled) {
      // Strictly respect opt-in: never process push events if disabled.
      return;
    }
    await ensureUnifiedPushInitialized(db: db, auth: auth, background: true);
  }

  /// Lists all UnifiedPush distributors currently installed on the Android device.
  /// Safe to call even when Push is disabled (does not register anything).
  Future<List<String>> listDistributors({
    required LocalDatabase db,
    required AuthService auth,
  }) async {
    if (!isSupportedPlatform) return const [];
    try {
      _ensurePlatformRegistered();
      final list = await UnifiedPushPlatform.instance.getDistributors(const []);
      final deduped = <String>{...list}.toList()..sort();
      return deduped;
    } catch (e) {
      debugPrint('Rarounic UnifiedPush listDistributors error: $e');
      return const [];
    }
  }

  /// Saves [distributorId] and registers [account] with UnifiedPush.
  /// The distributor replies asynchronously via [_handleNewEndpoint], which then
  /// registers the WebPush subscription on the user's Friendica/Mastodon server.
  Future<void> registerForAccount({
    required LocalDatabase db,
    required AuthService auth,
    required AccountSession account,
    required String distributorId,
  }) async {
    if (!isSupportedPlatform) return;
    await ensureUnifiedPushInitialized(db: db, auth: auth, background: false);
    await UnifiedPushPlatform.instance.saveDistributor(distributorId);
    final instanceId = instanceIdForAccount(account.id);
    await UnifiedPushPlatform.instance.register(
      instanceId,
      const [],
      'Rarounic (${account.acct})',
      null,
    );
  }

  /// Updates alert categories on the server for [accountId], even if a different
  /// account is currently active in the UI.
  Future<void> updateAlertsForAccount({
    required LocalDatabase db,
    required AuthService auth,
    required String accountId,
    required PushAlertsConfig alerts,
    FriendicaApiClient? activeClient,
    String? activeAccountId,
  }) async {
    if (activeClient != null && activeAccountId == accountId) {
      await activeClient.updatePushSubscription(alerts: alerts);
      return;
    }
    final resolved = await _resolveClientForAccount(db, auth, accountId);
    if (resolved != null) {
      await resolved.client.updatePushSubscription(alerts: alerts);
    }
  }

  /// Unregisters [accountId] from both the remote server (best-effort) and the
  /// local UnifiedPush distributor.
  Future<void> unregisterForAccount({
    required LocalDatabase db,
    required AuthService auth,
    required String accountId,
    FriendicaApiClient? client,
  }) async {
    if (!isSupportedPlatform) return;
    if (client != null) {
      try {
        await client.deletePushSubscription();
      } catch (_) {}
    } else {
      try {
        final resolved = await _resolveClientForAccount(db, auth, accountId);
        if (resolved != null) {
          await resolved.client.deletePushSubscription();
        }
      } catch (_) {}
    }
    try {
      _ensurePlatformRegistered();
      await UnifiedPushPlatform.instance
          .unregister(instanceIdForAccount(accountId));
    } catch (e) {
      debugPrint('Rarounic UnifiedPush unregister error: $e');
    }
  }

  // ---------------------------------------------------------------------------
  // UnifiedPush Native Callbacks
  // ---------------------------------------------------------------------------

  Future<void> _handleNewEndpoint(PushEndpoint endpoint, String instance) async {
    final db = _db ?? LocalDatabase();
    final auth = _auth ?? AuthService();
    try {
      final config = await loadConfig(db);
      if (!config.enabled) return;

      final targetAccountId =
          accountIdFromInstance(instance) ?? config.registeredAccountId;
      final resolved = await _resolveClientForAccount(db, auth, targetAccountId);
      if (resolved == null) {
        _emit(const UnifiedPushEvent(
          status: UnifiedPushStatus.error,
          errorMessage: 'Kein aktives OAuth-Konto für Push gefunden.',
        ));
        return;
      }

      if (resolved.session.authType != AuthType.oauth) {
        _emit(const UnifiedPushEvent(
          status: UnifiedPushStatus.error,
          errorMessage:
              'Push-Benachrichtigungen benötigen eine OAuth-Anmeldung (kein App-Passwort).',
        ));
        return;
      }

      final p256dh = endpoint.pubKeySet?.pubKey ?? '';
      final authSecret = endpoint.pubKeySet?.auth ?? '';
      if (p256dh.isEmpty || authSecret.isEmpty) {
        _emit(const UnifiedPushEvent(
          status: UnifiedPushStatus.error,
          errorMessage:
              'Distributor hat keine WebPush-Schlüssel (p256dh/auth) geliefert.',
        ));
        return;
      }

      final alreadyRegisteredSame =
          config.registeredEndpoint == endpoint.url &&
          config.registeredAccountId == resolved.session.id;

      try {
        await resolved.client.createPushSubscription(
          endpoint: endpoint.url,
          p256dh: p256dh,
          auth: authSecret,
          alerts: config.alerts,
        );
      } on FriendicaApiException catch (apiErr) {
        // On startup re-registration while offline (no HTTP status), keep the
        // existing active state instead of flashing a transient network error.
        if (alreadyRegisteredSame && apiErr.statusCode == null) {
          _emit(UnifiedPushEvent(
            status: UnifiedPushStatus.active,
            endpoint: endpoint.url,
            accountId: resolved.session.id,
          ));
          return;
        }
        rethrow;
      }

      final updated = config.copyWith(
        registeredEndpoint: endpoint.url,
        registeredAccountId: resolved.session.id,
      );
      await saveConfig(db, updated);

      // Seed currently unread notification IDs so initial activation doesn't replay old alerts.
      await _seedSeenNotificationIds(db, resolved.session, resolved.client);

      _emit(UnifiedPushEvent(
        status: UnifiedPushStatus.active,
        endpoint: endpoint.url,
        accountId: resolved.session.id,
      ));
    } catch (e) {
      debugPrint('Rarounic UnifiedPush onNewEndpoint error: $e');
      _emit(UnifiedPushEvent(
        status: UnifiedPushStatus.error,
        errorMessage: e.toString(),
      ));
    }
  }

  Future<void> _handleRegistrationFailed(
    FailedReason reason,
    String instance,
  ) async {
    final msg = switch (reason) {
      FailedReason.network => 'Distributor hat keine Netzwerkverbindung.',
      FailedReason.actionRequired =>
        'Aktion im Distributor erforderlich (bitte Distributor-App öffnen).',
      FailedReason.vapidRequired => 'Distributor verlangt einen VAPID-Schlüssel.',
      FailedReason.internalError => 'Interner Fehler im UnifiedPush-Distributor.',
    };
    _emit(UnifiedPushEvent(
      status: UnifiedPushStatus.error,
      errorMessage: msg,
    ));
  }

  Future<void> _handleTempUnavailable(String instance) async {
    _emit(const UnifiedPushEvent(
      status: UnifiedPushStatus.tempUnavailable,
      errorMessage: 'Push-Distributor ist vorübergehend nicht erreichbar.',
    ));
  }

  Future<void> _handleUnregistered(String instance) async {
    final db = _db ?? LocalDatabase();
    final config = await loadConfig(db);
    if (config.registeredEndpoint != null) {
      await saveConfig(
        db,
        config.copyWith(clearRegisteredEndpoint: true),
      );
    }
    _emit(UnifiedPushEvent(
      status: config.enabled
          ? UnifiedPushStatus.noDistributor
          : UnifiedPushStatus.disabled,
    ));
  }

  Future<void> _handleMessage(PushMessage message, String instance) async {
    final db = _db ?? LocalDatabase();
    final auth = _auth ?? AuthService();
    try {
      final config = await loadConfig(db);
      if (!config.enabled) return;

      if (!_incomingMessageController.isClosed) {
        _incomingMessageController.add(null);
      }

      final targetAccountId =
          accountIdFromInstance(instance) ?? config.registeredAccountId;
      final isGerman = await _isGermanLocalePref(db);

      // Path A: Direct decrypted WebPush payload (Mastodon & future Friendica aes128gcm).
      final parsed = tryParsePayload(
        message.content,
        decrypted: message.decrypted,
      );
      if (parsed != null) {
        if (parsed.notificationType != null &&
            !config.alerts.matchesNotificationType(parsed.notificationType!)) {
          return;
        }
        final accountKey = targetAccountId ?? 'default';
        if (parsed.notificationId != null) {
          final seen = await _loadSeenPushIds(db, accountKey);
          if (seen.contains(parsed.notificationId)) return;
          await _rememberSeenPushIds(db, accountKey, [parsed.notificationId!]);
        }
        final notifId = parsed.notificationId?.hashCode.abs().remainder(1 << 30) ??
            DateTime.now().millisecondsSinceEpoch.remainder(1 << 30);
        await showLocalNotification(
          id: notifId,
          title: parsed.title,
          body: parsed.body.isNotEmpty
              ? parsed.body
              : (isGerman ? 'Neue Benachrichtigung' : 'New notification'),
          payload: 'notifications:${parsed.notificationId ?? ''}',
        );
        return;
      }

      // Path B: Wake-up fetch directly from the user's Friendica/Mastodon instance.
      // Handles Friendica's legacy `aesgcm` WebPush encoding seamlessly while
      // keeping all notification content 100% private between client and instance.
      final resolved = await _resolveClientForAccount(db, auth, targetAccountId);
      if (resolved == null) {
        // E.g. Master Password vault locked in background: still alert privately.
        await showLocalNotification(
          id: DateTime.now().millisecondsSinceEpoch.remainder(1 << 30),
          title: 'Rarounic',
          body: isGerman
              ? 'Du hast eine neue Benachrichtigung.'
              : 'You have a new notification.',
        );
        return;
      }

      final accountKey = resolved.session.id;
      final seen = await _loadSeenPushIds(db, accountKey);
      final fetched = await _fetchLatestUnread(resolved.session, resolved.client);
      final fresh = fetched
          .where((n) => n.id.isNotEmpty && !seen.contains(n.id))
          .where((n) => config.alerts.matchesNotificationType(n.type))
          .toList();

      if (fresh.isEmpty) {
        return;
      }

      await _rememberSeenPushIds(
        db,
        accountKey,
        fresh.map((n) => n.id).toList(),
      );

      final toShow = fresh.take(3).toList();
      for (final n in toShow) {
        await showLocalNotification(
          id: n.id.hashCode.abs().remainder(1 << 30),
          title: formatNotificationTitle(n, isGerman: isGerman),
          body: formatNotificationBody(n),
          payload: 'notifications:${n.id}',
        );
      }
      if (fresh.length > 3) {
        final extra = fresh.length - 3;
        await showLocalNotification(
          id: 'summary_$accountKey'.hashCode.abs().remainder(1 << 30),
          title: 'Rarounic',
          body: isGerman
              ? 'Und $extra weitere neue Benachrichtigungen'
              : 'And $extra more new notifications',
        );
      }
    } catch (e) {
      debugPrint('Rarounic UnifiedPush onMessage error: $e');
      try {
        final isGerman = await _isGermanLocalePref(db);
        await showLocalNotification(
          id: DateTime.now().millisecondsSinceEpoch.remainder(1 << 30),
          title: 'Rarounic',
          body: isGerman
              ? 'Du hast eine neue Benachrichtigung.'
              : 'You have a new notification.',
        );
      } catch (_) {}
    }
  }

  // ---------------------------------------------------------------------------
  // Internal helpers
  // ---------------------------------------------------------------------------

  void _emit(UnifiedPushEvent event) {
    if (!_eventController.isClosed) {
      _eventController.add(event);
    }
  }

  Future<({AccountSession session, FriendicaApiClient client})?>
      _resolveClientForAccount(
    LocalDatabase db,
    AuthService auth,
    String? accountId,
  ) async {
    AccountSession? session;
    if (accountId != null && accountId.isNotEmpty) {
      final accounts = await db.getAccounts();
      for (final a in accounts) {
        if (a.id == accountId) {
          session = a;
          break;
        }
      }
    }
    session ??= await db.getActiveAccount();
    if (session == null) return null;
    final header = await auth.loadAuthHeader(session.id);
    if (header == null || header.isEmpty) return null;
    return (
      session: session,
      client: FriendicaApiClient(
        instanceUrl: session.instanceUrl,
        authorizationHeader: header,
      ),
    );
  }

  Future<List<FriendicaNotification>> _fetchLatestUnread(
    AccountSession session,
    FriendicaApiClient client,
  ) async {
    final v1 = await client.getNotifications(includeAll: false, limit: 8);
    if (v1.isNotEmpty || !ServerCapabilities.forSession(session).isFriendica) {
      return v1;
    }
    try {
      return await client.getUnseenNativeNotifications();
    } catch (_) {
      return v1;
    }
  }

  String _seenIdsPrefKey(String accountId) => 'up_seen_notif_ids_$accountId';

  Future<Set<String>> _loadSeenPushIds(
    LocalDatabase db,
    String accountId,
  ) async {
    final raw = await db.getPref(_seenIdsPrefKey(accountId));
    if (raw == null || raw.isEmpty) return <String>{};
    try {
      final decoded = jsonDecode(raw);
      if (decoded is List) {
        return decoded.map((e) => e.toString()).toSet();
      }
    } catch (_) {}
    return <String>{};
  }

  Future<void> _rememberSeenPushIds(
    LocalDatabase db,
    String accountId,
    List<String> newIds,
  ) async {
    if (newIds.isEmpty) return;
    final existing = (await _loadSeenPushIds(db, accountId)).toList();
    final combined = <String>[
      ...newIds,
      ...existing.where((e) => !newIds.contains(e)),
    ];
    final trimmed = combined.take(60).toList();
    await db.setPref(_seenIdsPrefKey(accountId), jsonEncode(trimmed));
  }

  Future<void> _seedSeenNotificationIds(
    LocalDatabase db,
    AccountSession session,
    FriendicaApiClient client,
  ) async {
    try {
      final existing = await _loadSeenPushIds(db, session.id);
      if (existing.isNotEmpty) return;
      final current = await _fetchLatestUnread(session, client);
      if (current.isNotEmpty) {
        await _rememberSeenPushIds(
          db,
          session.id,
          current.map((n) => n.id).where((id) => id.isNotEmpty).toList(),
        );
      }
    } catch (_) {}
  }

  Future<bool> _isGermanLocalePref(LocalDatabase db) async {
    final pref = await db.getPref('app_locale_v1');
    if (pref == 'en') return false;
    if (pref == 'de') return true;
    return Platform.localeName.toLowerCase().startsWith('de');
  }
}
