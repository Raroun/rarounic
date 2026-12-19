// SPDX-License-Identifier: AGPL-3.0-or-later

import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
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

/// Manages an optional (default-prompted in Portable Mode) **Argon2id** +
/// **AES-256-GCM + XChaCha20-Poly1305** cascade Master Password that protects
/// `rarounic_vault.json` and SQLite OMEMO keys across PCs (e.g. on a USB drive)
/// while keeping the derived key strictly in RAM.
///
/// Legacy `pbkdf2_v1` vaults remain 100 % readable and are transparently
/// upgraded to `argon2id_v2` + `vault2:` on unlock.
class MasterPasswordService {
  MasterPasswordService({
    Future<Directory> Function()? directoryProvider,
    Future<bool> Function()? portableModeDetector,
    int? pbkdf2Iterations,
    int? argon2MemoryKiB,
    int? argon2Iterations,
    int? argon2Parallelism,
  })  : _directoryProvider = directoryProvider ?? resolveAppDataDirectory,
        _portableModeDetector = portableModeDetector ?? isPortableMode,
        _pbkdf2Iterations = pbkdf2Iterations ?? defaultPbkdf2Iterations,
        _argon2MemoryKiB = argon2MemoryKiB ?? defaultArgon2MemoryKiB,
        _argon2Iterations = argon2Iterations ?? defaultArgon2Iterations,
        _argon2Parallelism = argon2Parallelism ?? defaultArgon2Parallelism;

  /// Legacy PBKDF2 default (retained for backward compatibility & migration).
  static const int defaultIterations = 210000;
  static const int defaultPbkdf2Iterations = defaultIterations;

  /// OWASP-recommended memory-hard Argon2id defaults (19 MiB, 2 iterations, 1 lane).
  static const int defaultArgon2MemoryKiB = 19456;
  static const int defaultArgon2Iterations = 2;
  static const int defaultArgon2Parallelism = 1;

  static const String _modeArgon2V2 = 'argon2id_v2';
  static const String _modePbkdf2V1 = 'pbkdf2_v1';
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
  final int _pbkdf2Iterations;
  final int _argon2MemoryKiB;
  final int _argon2Iterations;
  final int _argon2Parallelism;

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
      if (mode == _modeArgon2V2 || mode == _modePbkdf2V1) {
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

  /// Derives a 256-bit key using memory-hard **Argon2id** in a background
  /// isolate so the UI remains responsive during unlock/setup.
  static Future<Uint8List> deriveKeyArgon2id({
    required String password,
    required Uint8List salt,
    int memoryKiB = defaultArgon2MemoryKiB,
    int iterations = defaultArgon2Iterations,
    int parallelism = defaultArgon2Parallelism,
  }) async {
    final saltCopy = Uint8List.fromList(salt);
    return Isolate.run(() async {
      final kdf = crypto.Argon2id(
        parallelism: parallelism,
        memory: memoryKiB,
        iterations: iterations,
        hashLength: 32,
      );
      final secretKey = await kdf.deriveKeyFromPassword(
        password: password,
        nonce: saltCopy,
      );
      return Uint8List.fromList(await secretKey.extractBytes());
    });
  }

  /// Legacy PBKDF2-HMAC-SHA256 derivation (kept for backward-compatible unlock
  /// and automatic migration of existing `pbkdf2_v1` vaults).
  static Future<Uint8List> deriveKey({
    required String password,
    required Uint8List salt,
    int iterations = defaultPbkdf2Iterations,
  }) async {
    final saltCopy = Uint8List.fromList(salt);
    return Isolate.run(() async {
      final pbkdf2 = crypto.Pbkdf2(
        macAlgorithm: crypto.Hmac.sha256(),
        iterations: iterations,
        bits: 256,
      );
      final secretKey = await pbkdf2.deriveKeyFromPassword(
        password: password,
        nonce: saltCopy,
      );
      return Uint8List.fromList(await secretKey.extractBytes());
    });
  }

  Future<void> _writeArgon2Meta({
    required Uint8List salt,
    required String verifier,
  }) async {
    final file = await _metaFile();
    await file.writeAsString(
      jsonEncode({
        'mode': _modeArgon2V2,
        'memoryKiB': _argon2MemoryKiB,
        'iterations': _argon2Iterations,
        'parallelism': _argon2Parallelism,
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
  }

  /// Configures a new Master Password using **Argon2id + AES-256-GCM/XChaCha20-Poly1305**,
  /// activates it in RAM, and re-encrypts any existing vault secrets & OMEMO keys.
  Future<void> setupMasterPassword(
    String password, {
    LocalDatabase? database,
  }) async {
    final rng = Random.secure();
    final salt = Uint8List.fromList(List<int>.generate(16, (_) => rng.nextInt(256)));
    final newKey = await deriveKeyArgon2id(
      password: password,
      salt: salt,
      memoryKiB: _argon2MemoryKiB,
      iterations: _argon2Iterations,
      parallelism: _argon2Parallelism,
    );
    final verifier = await SecureTokenStore.encryptVaultValue(_magicSentinel, newKey);

    // Re-encrypt existing vault & OMEMO entries before activating new key
    final tokenStore = SecureTokenStore(directoryProvider: _directoryProvider);
    await tokenStore.reencryptAllWithKey(newKey);
    if (database != null) {
      await database.reencryptAllOmemoEntries(newKey: newKey, oldKey: _activeKey);
    }

    await _writeArgon2Meta(salt: salt, verifier: verifier);
    _activeKey = newKey;
  }

  /// Verifies [password] against `rarounic_master.json` and unlocks the session key in RAM.
  ///
  /// Legacy `pbkdf2_v1` vaults are automatically and seamlessly migrated to
  /// `argon2id_v2` + `vault2:` (AES-256-GCM + XChaCha20-Poly1305) upon successful unlock.
  Future<bool> unlock(String password, {LocalDatabase? database}) async {
    final meta = await _readMeta();
    if (meta == null) return false;
    final mode = meta['mode']?.toString() ?? '';
    final saltB64 = meta['salt']?.toString() ?? '';
    final verifier = meta['verifier']?.toString() ?? '';
    if (saltB64.isEmpty || verifier.isEmpty) return false;

    try {
      final salt = Uint8List.fromList(base64Decode(saltB64));
      if (mode == _modeArgon2V2) {
        final memoryKiB = (meta['memoryKiB'] as num?)?.toInt() ?? defaultArgon2MemoryKiB;
        final iterations = (meta['iterations'] as num?)?.toInt() ?? defaultArgon2Iterations;
        final parallelism = (meta['parallelism'] as num?)?.toInt() ?? defaultArgon2Parallelism;
        final candidate = await deriveKeyArgon2id(
          password: password,
          salt: salt,
          memoryKiB: memoryKiB,
          iterations: iterations,
          parallelism: parallelism,
        );
        final check = await SecureTokenStore.decryptVaultValue(verifier, candidate);
        if (check != _magicSentinel) return false;
        _activeKey = candidate;
        return true;
      }

      if (mode == _modePbkdf2V1) {
        final iterations = (meta['iterations'] as num?)?.toInt() ?? _pbkdf2Iterations;
        final legacyKey = await deriveKey(
          password: password,
          salt: salt,
          iterations: iterations,
        );
        final check = await SecureTokenStore.decryptVaultValue(verifier, legacyKey);
        if (check != _magicSentinel) {
          legacyKey.fillRange(0, legacyKey.length, 0);
          return false;
        }
        // Activate legacy key first so SecureTokenStore.reencryptAllWithKey can
        // decrypt existing entries, then transparently upgrade to Argon2id + vault2!
        _activeKey = legacyKey;
        try {
          final rng = Random.secure();
          final newSalt = Uint8List.fromList(List<int>.generate(16, (_) => rng.nextInt(256)));
          final newKey = await deriveKeyArgon2id(
            password: password,
            salt: newSalt,
            memoryKiB: _argon2MemoryKiB,
            iterations: _argon2Iterations,
            parallelism: _argon2Parallelism,
          );
          final newVerifier = await SecureTokenStore.encryptVaultValue(_magicSentinel, newKey);
          final tokenStore = SecureTokenStore(directoryProvider: _directoryProvider);
          await tokenStore.reencryptAllWithKey(newKey);
          if (database != null) {
            await database.reencryptAllOmemoEntries(newKey: newKey, oldKey: legacyKey);
          }
          await _writeArgon2Meta(salt: newSalt, verifier: newVerifier);
          legacyKey.fillRange(0, legacyKey.length, 0);
          _activeKey = newKey;
        } catch (_) {
          // If migration I/O fails for any reason, keep legacy unlocked session intact.
        }
        return true;
      }

      return false;
    } catch (_) {
      return false;
    }
  }

  /// Verifies [currentPassword], then rotates to [newPassword] using `argon2id_v2`
  /// and re-encrypts all vault secrets and SQLite OMEMO keys seamlessly.
  Future<bool> changeMasterPassword({
    required String currentPassword,
    required String newPassword,
    LocalDatabase? database,
  }) async {
    final verified = await unlock(currentPassword, database: database);
    if (!verified) return false;
    final oldKey = _activeKey;
    final rng = Random.secure();
    final salt = Uint8List.fromList(List<int>.generate(16, (_) => rng.nextInt(256)));
    final newKey = await deriveKeyArgon2id(
      password: newPassword,
      salt: salt,
      memoryKiB: _argon2MemoryKiB,
      iterations: _argon2Iterations,
      parallelism: _argon2Parallelism,
    );
    final verifier = await SecureTokenStore.encryptVaultValue(_magicSentinel, newKey);

    final tokenStore = SecureTokenStore(directoryProvider: _directoryProvider);
    await tokenStore.reencryptAllWithKey(newKey);
    if (database != null) {
      await database.reencryptAllOmemoEntries(newKey: newKey, oldKey: oldKey);
    }

    await _writeArgon2Meta(salt: salt, verifier: verifier);

    if (oldKey != null) {
      oldKey.fillRange(0, oldKey.length, 0);
    }
    _activeKey = newKey;
    return true;
  }
}
