// SPDX-License-Identifier: AGPL-3.0-or-later

import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

/// RFC 5802 / RFC 7677 SASL SCRAM-SHA-256 and SCRAM-SHA-1 client authenticator.
class XmppScramAuthenticator {
  XmppScramAuthenticator({
    required this.username,
    required this.password,
    required this.mechanism,
    String? clientNonce,
  })  : _hash = mechanism == 'SCRAM-SHA-256' ? sha256 : sha1,
        _clientNonce = clientNonce ?? _generateNonce();

  final String username;
  final String password;
  final String mechanism; // 'SCRAM-SHA-256' or 'SCRAM-SHA-1'
  final Hash _hash;
  final String _clientNonce;

  late String _clientFirstBare;
  Uint8List? _expectedServerSignature;

  static String _generateNonce() {
    final rng = Random.secure();
    final bytes = List<int>.generate(24, (_) => rng.nextInt(256));
    return base64Encode(bytes);
  }

  static String _escapeUsername(String u) =>
      u.replaceAll('=', '=3D').replaceAll(',', '=2C');

  /// Step 1: Returns Base64-encoded `client-first-message`.
  String buildClientFirstBase64() {
    _clientFirstBare = 'n=${_escapeUsername(username)},r=$_clientNonce';
    final clientFirst = 'n,,$_clientFirstBare';
    return base64Encode(utf8.encode(clientFirst));
  }

  /// Step 2: Processes Base64 `server-first-message` and returns Base64 `client-final-message`.
  String handleServerFirstBase64(String serverFirstB64) {
    final serverFirst = utf8.decode(base64Decode(serverFirstB64.trim()));
    final parts = <String, String>{};
    for (final kv in serverFirst.split(',')) {
      final eq = kv.indexOf('=');
      if (eq > 0) {
        parts[kv.substring(0, eq)] = kv.substring(eq + 1);
      }
    }

    final combinedNonce = parts['r'] ?? '';
    final saltB64 = parts['s'] ?? '';
    final iterations = int.tryParse(parts['i'] ?? '') ?? 4096;

    if (!combinedNonce.startsWith(_clientNonce)) {
      throw StateError('SCRAM Server-Nonce stimmt nicht mit Client-Nonce überein.');
    }

    final salt = base64Decode(saltB64);
    final saltedPassword = _pbkdf2(utf8.encode(password), salt, iterations);
    final clientKey = _hmac(saltedPassword, utf8.encode('Client Key'));
    final storedKey = Uint8List.fromList(_hash.convert(clientKey).bytes);

    final channelBinding = base64Encode(utf8.encode('n,,'));
    final clientFinalWithoutProof = 'c=$channelBinding,r=$combinedNonce';
    final authMessage = '$_clientFirstBare,$serverFirst,$clientFinalWithoutProof';

    final clientSignature = _hmac(storedKey, utf8.encode(authMessage));
    final clientProof = _xor(clientKey, clientSignature);

    final serverKey = _hmac(saltedPassword, utf8.encode('Server Key'));
    _expectedServerSignature = _hmac(serverKey, utf8.encode(authMessage));

    final clientFinal = '$clientFinalWithoutProof,p=${base64Encode(clientProof)}';
    return base64Encode(utf8.encode(clientFinal));
  }

  /// Step 3: Optionally verifies Base64 `server-final-message`.
  bool verifyServerFinalBase64(String serverFinalB64) {
    if (serverFinalB64.trim().isEmpty || _expectedServerSignature == null) return true;
    final decoded = utf8.decode(base64Decode(serverFinalB64.trim()));
    if (!decoded.startsWith('v=')) return false;
    final serverSig = base64Decode(decoded.substring(2));
    if (serverSig.length != _expectedServerSignature!.length) return false;
    for (var i = 0; i < serverSig.length; i++) {
      if (serverSig[i] != _expectedServerSignature![i]) return false;
    }
    return true;
  }

  Uint8List _hmac(List<int> key, List<int> data) {
    final hmac = Hmac(_hash, key);
    return Uint8List.fromList(hmac.convert(data).bytes);
  }

  Uint8List _pbkdf2(List<int> passwordBytes, List<int> salt, int iterations) {
    final block = Uint8List(salt.length + 4)
      ..setRange(0, salt.length, salt)
      ..[salt.length] = 0
      ..[salt.length + 1] = 0
      ..[salt.length + 2] = 0
      ..[salt.length + 3] = 1;
    var u = _hmac(passwordBytes, block);
    final result = Uint8List.fromList(u);
    for (var i = 1; i < iterations; i++) {
      u = _hmac(passwordBytes, u);
      for (var j = 0; j < result.length; j++) {
        result[j] ^= u[j];
      }
    }
    return result;
  }

  Uint8List _xor(Uint8List a, Uint8List b) {
    final out = Uint8List(a.length);
    for (var i = 0; i < a.length; i++) {
      out[i] = a[i] ^ b[i];
    }
    return out;
  }
}
