// SPDX-License-Identifier: AGPL-3.0-or-later

import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;
import 'package:cryptography/cryptography.dart';
import 'package:dio/dio.dart';
import 'package:path/path.dart' as p;

import '../storage/app_data_dir.dart';

class ParsedAesGcmUrl {
  const ParsedAesGcmUrl({
    required this.httpsUrl,
    required this.iv,
    required this.key,
    required this.filename,
  });

  final String httpsUrl;
  final Uint8List iv;
  final Uint8List key;
  final String filename;

  bool get isImage => XmppAesGcmMedia.isImageFilename(filename);
}

class EncryptedMediaPayload {
  const EncryptedMediaPayload({
    required this.ciphertextWithTag,
    required this.ivHex,
    required this.keyHex,
  });

  final Uint8List ciphertextWithTag;
  final String ivHex;
  final String keyHex;

  String buildAesGcmUrl(String httpsUrl) {
    final normalized = httpsUrl.startsWith('https://')
        ? 'aesgcm://${httpsUrl.substring(8)}'
        : (httpsUrl.startsWith('http://')
            ? 'aesgcm://${httpsUrl.substring(7)}'
            : httpsUrl);
    final withoutFragment = normalized.split('#').first;
    return '$withoutFragment#$ivHex$keyHex';
  }
}

/// Pure-Dart XEP-0454 (OMEMO Media Sharing: `aesgcm://`) encryption, decryption,
/// URL parser, and local file cache — fully interoperable with Conversations,
/// Gajim, Dino, and Monal (supports both 12-byte standard IV and 16-byte legacy IV).
class XmppAesGcmMedia {
  static final _aesGcmUrlRegex = RegExp(
    r'aesgcm://[^\s<>"]+#[0-9a-fA-F]{88,96}',
    caseSensitive: false,
  );

  static final Map<String, Future<File?>> _inFlight = {};

  static List<String> extractUrls(String body) =>
      _aesGcmUrlRegex.allMatches(body).map((m) => m.group(0)!).toList();

  static bool isImageFilename(String filename) {
    final lower = filename.toLowerCase();
    return lower.endsWith('.jpg') ||
        lower.endsWith('.jpeg') ||
        lower.endsWith('.png') ||
        lower.endsWith('.gif') ||
        lower.endsWith('.webp') ||
        lower.endsWith('.avif');
  }

  /// Parses an `aesgcm://host/path#HEX_IV_KEY` URL.
  /// - 88 hex chars = 12-byte IV (24 hex) + 32-byte AES-256 key (64 hex) [XEP-0454 standard]
  /// - 96 hex chars = 16-byte IV (32 hex) + 32-byte AES-256 key (64 hex) [legacy Conversations]
  static ParsedAesGcmUrl? parseUrl(String rawUrl) {
    final trimmed = rawUrl.trim();
    if (!trimmed.toLowerCase().startsWith('aesgcm://')) return null;
    final hashIdx = trimmed.indexOf('#');
    if (hashIdx <= 9 || hashIdx >= trimmed.length - 1) return null;

    final fragment = trimmed.substring(hashIdx + 1).trim();
    if (fragment.length != 88 && fragment.length != 96) return null;

    final ivHexLen = fragment.length - 64; // 24 (12 B) or 32 (16 B)
    final iv = _hexToBytes(fragment.substring(0, ivHexLen));
    final key = _hexToBytes(fragment.substring(ivHexLen));
    if (iv == null || key == null || key.length != 32) return null;

    final httpsUrl = 'https://${trimmed.substring(9, hashIdx)}';
    final uri = Uri.tryParse(httpsUrl);
    final filename = (uri != null && uri.pathSegments.isNotEmpty)
        ? uri.pathSegments.last
        : 'encrypted_file.bin';
    return ParsedAesGcmUrl(
      httpsUrl: httpsUrl,
      iv: iv,
      key: key,
      filename: filename,
    );
  }

  /// Encrypts [plaintext] using AES-256-GCM with a fresh random 12-byte IV and
  /// 32-byte key (XEP-0454), appending the 16-byte GCM authentication tag.
  static Future<EncryptedMediaPayload> encryptBytes(Uint8List plaintext) async {
    final rng = Random.secure();
    final iv = Uint8List.fromList(List<int>.generate(12, (_) => rng.nextInt(256)));
    final key = Uint8List.fromList(List<int>.generate(32, (_) => rng.nextInt(256)));

    final algo = AesGcm.with256bits(nonceLength: 12);
    final box = await algo.encrypt(
      plaintext,
      secretKey: SecretKey(key),
      nonce: iv,
    );
    final combined = Uint8List(box.cipherText.length + box.mac.bytes.length)
      ..setAll(0, box.cipherText)
      ..setAll(box.cipherText.length, box.mac.bytes);

    return EncryptedMediaPayload(
      ciphertextWithTag: combined,
      ivHex: _bytesToHex(iv),
      keyHex: _bytesToHex(key),
    );
  }

  /// Decrypts [ciphertextWithTag] (ciphertext || 16-byte GCM tag) using [iv] & [key].
  static Future<Uint8List> decryptBytes(
    Uint8List ciphertextWithTag, {
    required Uint8List iv,
    required Uint8List key,
  }) async {
    if (ciphertextWithTag.length < 16) {
      throw const FormatException('AES-GCM payload too short (missing 16-byte tag)');
    }
    final split = ciphertextWithTag.length - 16;
    final cipherText = ciphertextWithTag.sublist(0, split);
    final macBytes = ciphertextWithTag.sublist(split);

    final algo = AesGcm.with256bits(nonceLength: iv.length);
    final clear = await algo.decrypt(
      SecretBox(cipherText, nonce: iv, mac: Mac(macBytes)),
      secretKey: SecretKey(key),
    );
    return Uint8List.fromList(clear);
  }

  /// Downloads, decrypts, and caches an `aesgcm://` file locally (deduplicated
  /// across concurrent rebuilds). Returns `null` on network/auth/decrypt error.
  static Future<File?> downloadAndDecrypt(String aesgcmUrl) {
    final existing = _inFlight[aesgcmUrl];
    if (existing != null) return existing;
    final future = _downloadAndDecryptImpl(aesgcmUrl);
    _inFlight[aesgcmUrl] = future;
    future.whenComplete(() => _inFlight.remove(aesgcmUrl));
    return future;
  }

  static Future<File?> _downloadAndDecryptImpl(String aesgcmUrl) async {
    final parsed = parseUrl(aesgcmUrl);
    if (parsed == null) return null;

    final dir = await resolveAppDataDirectory();
    final cacheDir = Directory(p.join(dir.path, 'xmpp_aesgcm_cache'));
    await cacheDir.create(recursive: true);

    final digest = crypto.sha256.convert(utf8.encode(aesgcmUrl)).toString();
    final ext = p.extension(parsed.filename).replaceAll(RegExp(r'[^a-zA-Z0-9.]'), '');
    final cachedFile = File(p.join(cacheDir.path, '$digest${ext.isNotEmpty ? ext : ".bin"}'));
    if (await cachedFile.exists() && await cachedFile.length() > 0) {
      return cachedFile;
    }

    final dio = Dio(
      BaseOptions(
        connectTimeout: const Duration(seconds: 15),
        receiveTimeout: const Duration(seconds: 45),
        responseType: ResponseType.bytes,
      ),
    );
    try {
      final resp = await dio.get<List<int>>(parsed.httpsUrl);
      final raw = resp.data;
      if (raw == null || raw.length < 16) return null;
      final decrypted = await decryptBytes(
        Uint8List.fromList(raw),
        iv: parsed.iv,
        key: parsed.key,
      );
      await cachedFile.writeAsBytes(decrypted, flush: true);
      return cachedFile;
    } catch (_) {
      return null;
    } finally {
      dio.close();
    }
  }

  static Uint8List? _hexToBytes(String hex) {
    if (hex.length.isOdd) return null;
    final out = Uint8List(hex.length ~/ 2);
    for (int i = 0; i < out.length; i++) {
      final byte = int.tryParse(hex.substring(i * 2, i * 2 + 2), radix: 16);
      if (byte == null) return null;
      out[i] = byte;
    }
    return out;
  }

  static String _bytesToHex(Uint8List bytes) {
    final buf = StringBuffer();
    for (final b in bytes) {
      buf.write(b.toRadixString(16).padLeft(2, '0'));
    }
    return buf.toString();
  }
}
