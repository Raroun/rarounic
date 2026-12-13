// SPDX-License-Identifier: AGPL-3.0-or-later

import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart' as crypto;
import 'package:path/path.dart' as p;

import '../db/local_database.dart';
import '../storage/app_data_dir.dart';
import 'secure_token_store.dart';

enum MasterPasswordStatus {
  /// Portable first-run: prompt user to set a Master Password (or skip).
  needsSetup,

  /// Master Password is configured and must be entered to unlock secrets & OMEMO keys.
  locked,

  /// Master Password is active and currently unlocked in RAM.
  unlocked,

  /// Not required (normal OS-keystore install or user opted out in portable mode).
  notRequired,
}

/// Manages an optional (default-prompted in Portable Mode) PBKDF2-HMAC-SHA256 +
/// AES-256-GCM Master Password that protects `rarounic_vault.json` and SQLite OMEMO
/// keys across PCs (e.g. on a USB drive) while keeping the derived key strictly in RAM.
class MasterPasswordService {
  MasterPasswordService({
    Future<Directory> Function()? directoryProvider,
    Future<bool> Function()? portableModeDetector,
    int? pbkdf2Iterations,
  })  : _directoryProvider = directoryProvider ?? resolveAppDataDirectory,
        _portableModeDetector = portableModeDetector ?? isPortableMode,
        _iterations = pbkdf2Iterations ?? defaultIterations;

  static const int defaultIterations = 210000;
  static const String _magicSentinel = 'rarounic-master-v1';
  static const String _metaFileName = 'rarounic_master.json';

  /// Active 256-bit key in RAM while unlocked (never written to disk).
  static Uint8List? _activeKey;
  static Uint8List? get activeKey => _activeKey;
  static bool get isActive => _activeKey != null;

  /// Clears and wipes the active key from memory.
  static void lock() {
    final k = _activeKey;
    if (k != null) {
      k.fillRange(0, k.length, 0);
      _activeKey = null;
    }
  }

  /// For tests only: directly set/clear the in-memory key.
  static void setActiveKeyForTest(Uint8List? key) {
    _activeKey = key;
  }

  final Future<Directory> Function() _directoryProvider;
  final Future<bool> Function() _portableModeDetector;
  final int _iterations;

  Future<File> _metaFile() async {
    final dir = await _directoryProvider();
    await dir.create(recursive: true);
    return File(p.join(dir.path, _metaFileName));
  }

  Future<Map<String, dynamic>?> _readMeta() async {
    final file = await _metaFile();
    if (!await file.exists()) return null;
    try {
      final decoded = jsonDecode(await file.readAsString());
      if (decoded is Map<String, dynamic>) return decoded;
    } catch (_) {}
    return null;
  }

  Future<MasterPasswordStatus> checkStatus() async {
    final meta = await _readMeta();
    if (meta != null) {
      final mode = meta['mode']?.toString();
      if (mode == 'pbkdf2_v1') {
        return _activeKey != null ? MasterPasswordStatus.unlocked : MasterPasswordStatus.locked;
      }
      if (mode == 'skipped') {
        return MasterPasswordStatus.notRequired;
      }
    }
    final portable = await _portableModeDetector();
    return portable ? MasterPasswordStatus.needsSetup : MasterPasswordStatus.notRequired;
  }

  Future<void> skipPortableSetup() async {
    final file = await _metaFile();
    await file.writeAsString(jsonEncode({'mode': 'skipped'}), flush: true);
  }

  /// Derives a 256-bit key from [password] and [salt] using PBKDF2-HMAC-SHA256.
  static Future<Uint8List> deriveKey({
    required String password,
    required Uint8List salt,
    int iterations = defaultIterations,
  }) async {
    final pbkdf2 = crypto.Pbkdf2(
      macAlgorithm: crypto.Hmac.sha256(),
      iterations: iterations,
      bits: 256,
    );
    final secretKey = await pbkdf2.deriveKeyFromPassword(
      password: password,
      nonce: salt,
    );
    return Uint8List.fromList(await secretKey.extractBytes());
  }

  /// Configures a new Master Password, activates it in RAM, and re-encrypts any
  /// existing vault secrets & OMEMO keys under the new key.
  Future<void> setupMasterPassword(
    String password, {
    LocalDatabase? database,
  }) async {
    final rng = Random.secure();
    final salt = Uint8List.fromList(List<int>.generate(16, (_) => rng.nextInt(256)));
    final newKey = await deriveKey(
      password: password,
      salt: salt,
      iterations: _iterations,
    );
    final verifier = await SecureTokenStore.encryptAes256Gcm(_magicSentinel, newKey);

    // Re-encrypt existing vault & OMEMO entries before activating new key
    final tokenStore = SecureTokenStore(directoryProvider: _directoryProvider);
    await tokenStore.reencryptAllWithKey(newKey);
    if (database != null) {
      await database.reencryptAllOmemoEntries(newKey: newKey, oldKey: _activeKey);
    }

    final file = await _metaFile();
    await file.writeAsString(
      jsonEncode({
        'mode': 'pbkdf2_v1',
        'iterations': _iterations,
        'salt': base64Encode(salt),
        'verifier': verifier,
      }),
      flush: true,
    );
    if (Platform.isLinux || Platform.isMacOS) {
      try {
        await Process.run('chmod', ['600', file.path]);
      } catch (_) {}
    }

    _activeKey = newKey;
  }

  /// Verifies [password] against `rarounic_master.json` and unlocks the session key in RAM.
  Future<bool> unlock(String password) async {
    final meta = await _readMeta();
    if (meta == null || meta['mode'] != 'pbkdf2_v1') return false;
    final saltB64 = meta['salt']?.toString() ?? '';
    final verifier = meta['verifier']?.toString() ?? '';
    final iterations = (meta['iterations'] as num?)?.toInt() ?? defaultIterations;
    if (saltB64.isEmpty || verifier.isEmpty) return false;

    try {
      final salt = Uint8List.fromList(base64Decode(saltB64));
      final candidate = await deriveKey(
        password: password,
        salt: salt,
        iterations: iterations,
      );
      final check = await SecureTokenStore.decryptAes256Gcm(verifier, candidate);
      if (check != _magicSentinel) return false;
      _activeKey = candidate;
      return true;
    } catch (_) {
      return false;
    }
  }

  /// Verifies [currentPassword], then rotates to [newPassword] and re-encrypts
  /// all vault secrets and SQLite OMEMO keys seamlessly.
  Future<bool> changeMasterPassword({
    required String currentPassword,
    required String newPassword,
    LocalDatabase? database,
  }) async {
    final verified = await unlock(currentPassword);
    if (!verified) return false;
    final oldKey = _activeKey;
    final rng = Random.secure();
    final salt = Uint8List.fromList(List<int>.generate(16, (_) => rng.nextInt(256)));
    final newKey = await deriveKey(
      password: newPassword,
      salt: salt,
      iterations: _iterations,
    );
    final verifier = await SecureTokenStore.encryptAes256Gcm(_magicSentinel, newKey);

    final tokenStore = SecureTokenStore(directoryProvider: _directoryProvider);
    await tokenStore.reencryptAllWithKey(newKey);
    if (database != null) {
      await database.reencryptAllOmemoEntries(newKey: newKey, oldKey: oldKey);
    }

    final file = await _metaFile();
    await file.writeAsString(
      jsonEncode({
        'mode': 'pbkdf2_v1',
        'iterations': _iterations,
        'salt': base64Encode(salt),
        'verifier': verifier,
      }),
      flush: true,
    );

    if (oldKey != null) {
      oldKey.fillRange(0, oldKey.length, 0);
    }
    _activeKey = newKey;
    return true;
  }
}
