// SPDX-License-Identifier: AGPL-3.0-or-later

import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:url_launcher/url_launcher.dart';

import '../api/friendica_api_client.dart';
import '../models/friendica_models.dart';
import 'secure_token_store.dart';

class OAuthCancelledException implements Exception {
  const OAuthCancelledException();
}

class AuthResult {
  const AuthResult({
    required this.session,
    required this.authorizationHeader,
  });

  final AccountSession session;
  final String authorizationHeader;
}

class OAuthPendingSession {
  const OAuthPendingSession({
    required this.instanceUrl,
    required this.clientId,
    required this.clientSecret,
    required this.redirectUri,
    required this.authorizeUri,
    required this.state,
  });

  final String instanceUrl;
  final String clientId;
  final String clientSecret;
  final String redirectUri;
  final Uri authorizeUri;
  final String state;
}

/// Handles OAuth2 (Loopback on Desktop, OOB fallback, and Deep-Link on Mobile)
/// as well as Basic Auth / App-Specific Password authentication, storing secrets
/// in the platform's native secure keystore.
class AuthService {
  AuthService({SecureTokenStore? tokenStore})
      : _tokenStore = tokenStore ?? SecureTokenStore();

  final SecureTokenStore _tokenStore;

  static const _oauthScopes = 'read write follow push';
  static const _preferredLoopbackPort = 17842;

  String _secretKey(String sessionId) => 'rarounic_auth_$sessionId';
  String _legacySecretKey(String sessionId) => 'friendiverse_auth_$sessionId';

  Future<void> saveAuthHeader(String sessionId, String authHeader) async {
    await _tokenStore.write(key: _secretKey(sessionId), value: authHeader);
  }

  Future<String?> loadAuthHeader(String sessionId) async {
    final value = await _tokenStore.read(key: _secretKey(sessionId));
    if (value != null) return value;
    final legacy = await _tokenStore.read(key: _legacySecretKey(sessionId));
    if (legacy != null) {
      await _tokenStore.write(key: _secretKey(sessionId), value: legacy);
    }
    return legacy;
  }

  Future<void> deleteAuthHeader(String sessionId) async {
    await _tokenStore.delete(key: _secretKey(sessionId));
    await _tokenStore.delete(key: _legacySecretKey(sessionId));
  }

  /// Probes instance `/api/v2/instance` to confirm Friendica server and limits.
  Future<FriendicaInstance> probeInstance(String rawInstanceUrl) async {
    final client = FriendicaApiClient(instanceUrl: rawInstanceUrl);
    return client.getInstanceV2();
  }

  /// Desktop (Windows/Linux/macOS) automatic OAuth2 login using local loopback callback.
  ///
  /// Deliberately omits `force_login=true` so users who had to complete a 2FA
  /// TOTP challenge in the browser (which can drop Friendica's `return_authorize`
  /// redirect) can simply re-open [authorizeUri] into their active session.
  Future<AuthResult> loginWithDesktopOAuth(
    String rawInstanceUrl, {
    void Function(Uri authorizeUri)? onAuthorizeUri,
    Future<void>? cancelSignal,
  }) async {
    final instanceUrl = FriendicaApiClient.normalizeInstanceUrl(rawInstanceUrl);
    final anonClient = FriendicaApiClient(instanceUrl: instanceUrl);
    final instance = await anonClient.getInstanceV2();

    HttpServer server;
    try {
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, _preferredLoopbackPort);
    } catch (_) {
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    }

    final redirectUri = 'http://127.0.0.1:${server.port}/callback';
    final state = _randomState();

    try {
      final app = await anonClient.registerOAuthApp(
        clientName: 'Rarounic',
        redirectUri: redirectUri,
        scopes: _oauthScopes,
      );

      final authUri = Uri.parse('$instanceUrl/oauth/authorize').replace(
        queryParameters: {
          'response_type': 'code',
          'client_id': app['client_id']!,
          'redirect_uri': redirectUri,
          'scope': _oauthScopes,
          'state': state,
        },
      );

      onAuthorizeUri?.call(authUri);

      final launched = await launchUrl(authUri, mode: LaunchMode.externalApplication);
      if (!launched) {
        throw const FriendicaApiException('System-Browser konnte nicht geöffnet werden.');
      }

      final codeCompleter = Completer<String>();
      cancelSignal?.then((_) {
        if (!codeCompleter.isCompleted) {
          codeCompleter.completeError(const OAuthCancelledException());
        }
      });

      final sub = server.listen((HttpRequest request) async {
        if (request.uri.path == '/callback') {
          final code = request.uri.queryParameters['code'];
          final returnedState = request.uri.queryParameters['state'];
          final error = request.uri.queryParameters['error'];

          request.response.headers.contentType = ContentType.html;
          if (error != null) {
            request.response.write(
              '<!doctype html><html><body style="font-family:sans-serif;padding:2rem;">'
              '<h2>Anmeldung abgebrochen</h2><p>$error</p></body></html>',
            );
            await request.response.close();
            if (!codeCompleter.isCompleted) {
              codeCompleter.completeError(FriendicaApiException('OAuth-Fehler: $error'));
            }
          } else if (code != null && code.isNotEmpty && returnedState == state) {
            request.response.write(
              '<!doctype html><html><body style="font-family:sans-serif;padding:2rem;text-align:center;">'
              '<h2>Rarounic Anmeldung erfolgreich</h2>'
              '<p>Du kannst dieses Browser-Fenster jetzt schließen und zu Rarounic zurückkehren.</p>'
              '</body></html>',
            );
            await request.response.close();
            if (!codeCompleter.isCompleted) {
              codeCompleter.complete(code);
            }
          } else {
            request.response.statusCode = HttpStatus.badRequest;
            request.response.write('Invalid OAuth callback state.');
            await request.response.close();
          }
        } else {
          request.response.statusCode = HttpStatus.notFound;
          await request.response.close();
        }
      });

      late final String code;
      try {
        code = await codeCompleter.future.timeout(
          const Duration(minutes: 4),
          onTimeout: () =>
              throw const FriendicaApiException('OAuth-Anmeldung abgelaufen (Timeout).'),
        );
      } finally {
        await sub.cancel();
      }

      final accessToken = await anonClient.exchangeOAuthCode(
        clientId: app['client_id']!,
        clientSecret: app['client_secret']!,
        redirectUri: redirectUri,
        code: code,
        scopes: _oauthScopes,
      );

      final authHeader = FriendicaApiClient.buildBearerAuthHeader(accessToken);
      return await _finalizeLogin(
        instanceUrl: instanceUrl,
        instance: instance,
        authType: AuthType.oauth,
        authHeader: authHeader,
      );
    } finally {
      await server.close(force: true);
    }
  }

  /// Starts an OOB (manual code copy) OAuth2 session — works on every platform.
  Future<OAuthPendingSession> startOobOAuth(String rawInstanceUrl) async {
    final instanceUrl = FriendicaApiClient.normalizeInstanceUrl(rawInstanceUrl);
    final anonClient = FriendicaApiClient(instanceUrl: instanceUrl);
    const redirectUri = 'urn:ietf:wg:oauth:2.0:oob';
    final state = _randomState();

    final app = await anonClient.registerOAuthApp(
      clientName: 'Rarounic',
      redirectUri: redirectUri,
      scopes: _oauthScopes,
    );

    final authUri = Uri.parse('$instanceUrl/oauth/authorize').replace(
      queryParameters: {
        'response_type': 'code',
        'client_id': app['client_id']!,
        'redirect_uri': redirectUri,
        'scope': _oauthScopes,
        'state': state,
      },
    );

    await launchUrl(authUri, mode: LaunchMode.externalApplication);

    return OAuthPendingSession(
      instanceUrl: instanceUrl,
      clientId: app['client_id']!,
      clientSecret: app['client_secret']!,
      redirectUri: redirectUri,
      authorizeUri: authUri,
      state: state,
    );
  }

  Future<AuthResult> completeOobOAuth(OAuthPendingSession pending, String code) async {
    final anonClient = FriendicaApiClient(instanceUrl: pending.instanceUrl);
    final instance = await anonClient.getInstanceV2();
    final accessToken = await anonClient.exchangeOAuthCode(
      clientId: pending.clientId,
      clientSecret: pending.clientSecret,
      redirectUri: pending.redirectUri,
      code: code.trim(),
      scopes: _oauthScopes,
    );
    final authHeader = FriendicaApiClient.buildBearerAuthHeader(accessToken);
    return _finalizeLogin(
      instanceUrl: pending.instanceUrl,
      instance: instance,
      authType: AuthType.oauth,
      authHeader: authHeader,
    );
  }

  /// Direct login via Nickname + Password (or 2FA App-Specific Password).
  ///
  /// Note from Friendica's `BasicAuth.php:124`: Friendica strips `@domain` from
  /// Basic Auth usernames and authenticates against the user's nickname!
  Future<AuthResult> loginWithBasicAuth({
    required String rawInstanceUrl,
    required String username,
    required String password,
  }) async {
    final instanceUrl = FriendicaApiClient.normalizeInstanceUrl(rawInstanceUrl);
    final anonClient = FriendicaApiClient(instanceUrl: instanceUrl);
    final instance = await anonClient.getInstanceV2();

    final authHeader = FriendicaApiClient.buildBasicAuthHeader(username.trim(), password);
    return _finalizeLogin(
      instanceUrl: instanceUrl,
      instance: instance,
      authType: AuthType.basic,
      authHeader: authHeader,
    );
  }

  Future<AuthResult> _finalizeLogin({
    required String instanceUrl,
    required FriendicaInstance instance,
    required AuthType authType,
    required String authHeader,
  }) async {
    final authedClient = FriendicaApiClient(
      instanceUrl: instanceUrl,
      authorizationHeader: authHeader,
    );
    final account = await authedClient.verifyCredentials();
    final host = Uri.parse(instanceUrl).host;
    final sessionId = '${account.username}@$host';

    final session = AccountSession(
      id: sessionId,
      instanceUrl: instanceUrl,
      authType: authType,
      username: account.username,
      displayName: account.effectiveName,
      acct: account.acct,
      accountId: account.id,
      avatarUrl: account.avatar,
      instanceTitle: instance.title,
      friendicaVersion: instance.effectiveServerVersion,
      friendicaCodename: instance.friendicaCodename,
      maxCharacters: instance.maxCharacters,
    );

    await saveAuthHeader(sessionId, authHeader);
    return AuthResult(session: session, authorizationHeader: authHeader);
  }

  static String _randomState() {
    final rng = Random.secure();
    const chars = 'abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789';
    return List.generate(24, (_) => chars[rng.nextInt(chars.length)]).join();
  }
}
