// SPDX-License-Identifier: AGPL-3.0-or-later

import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:math';

import 'package:cryptography/cryptography.dart' as crypto;
import 'package:ffi/ffi.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;

import '../storage/app_data_dir.dart';
import 'master_password_service.dart';

/// Cross-platform authenticated secure token store:
///
/// - **Windows**: Native Win32 **DPAPI** (`CryptProtectData` / `CryptUnprotectData`
///   via `crypt32.dll`), bound to the current Windows user account (`dpapi:...`).
/// - **Android**: Hardware-backed **AndroidKeyStore** (AES-256-GCM KEK via native
///   `MainActivity.kt`) protecting a 256-bit master key -> vault entries encrypted
///   with a dual-cipher **AES-256-GCM + XChaCha20-Poly1305** cascade (`vault2:...`).
/// - **iOS**: Native **iOS Keychain** (`kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`
///   via `AppDelegate.swift`) protecting a 256-bit master key -> `vault2:...`.
/// - **macOS**: Native **macOS Keychain** (`/usr/bin/security`) protecting a 256-bit
///   master key -> `vault2:...`.
/// - **Linux**: Native **Secret Service / GNOME Keyring / KWallet** (`secret-tool`),
///   with automatic machine-bound HKDF-SHA256 (`/etc/machine-id` + `0600` salt) fallback
///   on minimal/headless distros -> `vault2:...`.
///
/// Legacy `aes256gcm:` and `b64:` entries remain fully readable and are
/// transparently upgraded on disk to `vault2:` on read.
class SecureTokenStore {
  SecureTokenStore({
    Future<Directory> Function()? directoryProvider,
    Future<Uint8List> Function()? masterKeyProvider,
  })  : _directoryProvider = directoryProvider ?? resolveAppDataDirectory,
        _customMasterKeyProvider = masterKeyProvider;

  static const _channel = MethodChannel('space.opensocial.rarounic/keystore');
  static const _keychainService = 'space.opensocial.rarounic';
  static const _keychainAccount = 'vault_master_key_v1';
  static const _aesPrefix = 'aes256gcm:';
  static const _vaultV2Prefix = 'vault2:';

  /// Returns true if [value] uses any Rarounic authenticated local vault cipher
  /// (`vault2:` AES-256-GCM + XChaCha20-Poly1305 cascade, or legacy `aes256gcm:`).
  static bool isEncryptedPayload(String value) =>
      value.startsWith(_vaultV2Prefix) || value.startsWith(_aesPrefix);

  final Future<Directory> Function() _directoryProvider;
  final Future<Uint8List> Function()? _customMasterKeyProvider;
  Uint8List? _cachedMasterKey;

  Future<File> _vaultFile() async {
    final dir = await _directoryProvider();
    await dir.create(recursive: true);
    final file = File(p.join(dir.path, 'rarounic_vault.json'));
    if (!await file.exists()) {
      for (final legacyPath in [
        p.join(dir.path, 'friendiverse_vault.json'),
        p.join(dir.parent.path, 'friendiverse', 'friendiverse_vault.json'),
      ]) {
        final legacy = File(legacyPath);
        if (await legacy.exists()) {
          await legacy.copy(file.path);
          break;
        }
      }
    }
    return file;
  }

  Future<Map<String, String>> _readAllRaw() async {
    final file = await _vaultFile();
    if (!await file.exists()) return {};
    try {
      final decoded = jsonDecode(await file.readAsString());
      if (decoded is Map) {
        return decoded.map((k, v) => MapEntry(k.toString(), v.toString()));
      }
    } catch (_) {}
    return {};
  }

  Future<void> _writeAllRaw(Map<String, String> data) async {
    final file = await _vaultFile();
    await file.writeAsString(jsonEncode(data), flush: true);
    if (Platform.isLinux || Platform.isMacOS) {
      try {
        await Process.run('chmod', ['600', file.path]);
      } catch (_) {}
    }
  }

  Future<void> write({required String key, required String value}) async {
    final map = await _readAllRaw();
    if (_customMasterKeyProvider != null) {
      final mk = await _getMasterKey();
      map[key] = await encryptVaultValue(value, mk);
    } else if (MasterPasswordService.activeKey != null) {
      // Master Password mode (e.g. Portable USB): encrypt with user-derived
      // AES-256-GCM + XChaCha20-Poly1305 cascade so the vault is protected
      // against theft AND works seamlessly across different PCs.
      map[key] = await encryptVaultValue(value, MasterPasswordService.activeKey!);
    } else if (Platform.isWindows) {
      final encrypted = _WinDpapi.protect(Uint8List.fromList(utf8.encode(value)));
      map[key] = 'dpapi:${base64Encode(encrypted)}';
    } else {
      final mk = await _getMasterKey();
      map[key] = await encryptVaultValue(value, mk);
    }
    await _writeAllRaw(map);
  }

  /// Reads every currently decryptable entry and re-encrypts the vault with [newKey]
  /// using the hardened `vault2:` (AES-256-GCM + XChaCha20-Poly1305) cascade.
  Future<void> reencryptAllWithKey(Uint8List newKey) async {
    final raw = await _readAllRaw();
    if (raw.isEmpty) return;
    final updated = <String, String>{};
    for (final entry in raw.entries) {
      final plain = await read(key: entry.key, upgradeLegacyOnRead: false);
      if (plain != null) {
        updated[entry.key] = await encryptVaultValue(plain, newKey);
      } else {
        updated[entry.key] = entry.value;
      }
    }
    await _writeAllRaw(updated);
  }

  Future<String?> read({required String key, bool upgradeLegacyOnRead = true}) async {
    final map = await _readAllRaw();
    final stored = map[key];
    if (stored == null) return null;

    if (stored.startsWith('dpapi:') && Platform.isWindows) {
      try {
        final cipher = base64Decode(stored.substring(6));
        final plain = _WinDpapi.unprotect(cipher);
        return utf8.decode(plain);
      } catch (_) {
        // Portable vault moved to a different Windows user/PC: require fresh sign-in
        return null;
      }
    }

    if (stored.startsWith(_vaultV2Prefix)) {
      try {
        final mk = (_customMasterKeyProvider == null && MasterPasswordService.activeKey != null)
            ? MasterPasswordService.activeKey!
            : await _getMasterKey();
        return await decryptVaultValue(stored, mk);
      } catch (_) {
        return null;
      }
    }

    if (stored.startsWith(_aesPrefix)) {
      try {
        final mk = (_customMasterKeyProvider == null && MasterPasswordService.activeKey != null)
            ? MasterPasswordService.activeKey!
            : await _getMasterKey();
        final plain = await decryptAes256Gcm(stored, mk);
        if (upgradeLegacyOnRead) {
          // Transparently upgrade legacy aes256gcm: entry on disk to vault2: cascade
          // (preserving the same master key).
          map[key] = await encryptVaultValue(plain, mk);
          await _writeAllRaw(map);
        }
        return plain;
      } catch (_) {
        return null;
      }
    }

    if (stored.startsWith('b64:')) {
      try {
        final plain = utf8.decode(base64Decode(stored.substring(4)));
        if (upgradeLegacyOnRead) {
          // Transparently upgrade legacy b64 entry to strong authenticated encryption!
          await write(key: key, value: plain);
        }
        return plain;
      } catch (_) {
        return null;
      }
    }

    return stored;
  }

  Future<void> delete({required String key}) async {
    final map = await _readAllRaw();
    if (map.remove(key) != null) {
      await _writeAllRaw(map);
    }
  }

  // ---------------------------------------------------------------------------
  // Dual-Cipher AEAD Cascade (vault2: AES-256-GCM + XChaCha20-Poly1305)
  // & Legacy AES-256-GCM Compatibility
  // ---------------------------------------------------------------------------

  static Future<({Uint8List aesKey, Uint8List xchachaKey})> _deriveCascadeSubkeys(
    Uint8List masterKey32,
  ) async {
    final hkdf = crypto.Hkdf(hmac: crypto.Hmac.sha256(), outputLength: 32);
    final ikm = crypto.SecretKey(masterKey32);
    final salt = utf8.encode('rarounic-vault-v2');
    final k1 = await hkdf.deriveKey(
      secretKey: ikm,
      nonce: salt,
      info: utf8.encode('layer1-aes256gcm'),
    );
    final k2 = await hkdf.deriveKey(
      secretKey: ikm,
      nonce: salt,
      info: utf8.encode('layer2-xchacha20poly1305'),
    );
    return (
      aesKey: Uint8List.fromList(await k1.extractBytes()),
      xchachaKey: Uint8List.fromList(await k2.extractBytes()),
    );
  }

  /// Encrypts [plaintext] using a two-layer authenticated cipher cascade:
  /// 1. Inner layer: **AES-256-GCM** (fresh 12-byte CSPRNG nonce, HKDF subkey #1)
  /// 2. Outer layer: **XChaCha20-Poly1305** (fresh 24-byte CSPRNG nonce, HKDF subkey #2)
  ///
  /// Output format: `vault2:<base64(nonce2[24] || outerCiphertext || poly1305Mac[16])>`.
  static Future<String> encryptVaultValue(String plaintext, Uint8List key32) async {
    final subkeys = await _deriveCascadeSubkeys(key32);
    try {
      // Inner layer: AES-256-GCM
      final nonce1 = _randomBytes(12);
      final aes = crypto.AesGcm.with256bits();
      final innerBox = await aes.encrypt(
        utf8.encode(plaintext),
        secretKey: crypto.SecretKey(subkeys.aesKey),
        nonce: nonce1,
      );
      final innerBytes = Uint8List(12 + innerBox.cipherText.length + innerBox.mac.bytes.length)
        ..setRange(0, 12, nonce1)
        ..setRange(12, 12 + innerBox.cipherText.length, innerBox.cipherText)
        ..setRange(
          12 + innerBox.cipherText.length,
          12 + innerBox.cipherText.length + innerBox.mac.bytes.length,
          innerBox.mac.bytes,
        );

      // Outer layer: XChaCha20-Poly1305 (256-bit key, 192-bit nonce)
      final nonce2 = _randomBytes(24);
      final xchacha = crypto.Xchacha20.poly1305Aead();
      final outerBox = await xchacha.encrypt(
        innerBytes,
        secretKey: crypto.SecretKey(subkeys.xchachaKey),
        nonce: nonce2,
      );
      final outerBytes = Uint8List(24 + outerBox.cipherText.length + outerBox.mac.bytes.length)
        ..setRange(0, 24, nonce2)
        ..setRange(24, 24 + outerBox.cipherText.length, outerBox.cipherText)
        ..setRange(
          24 + outerBox.cipherText.length,
          24 + outerBox.cipherText.length + outerBox.mac.bytes.length,
          outerBox.mac.bytes,
        );
      return '$_vaultV2Prefix${base64Encode(outerBytes)}';
    } finally {
      subkeys.aesKey.fillRange(0, subkeys.aesKey.length, 0);
      subkeys.xchachaKey.fillRange(0, subkeys.xchachaKey.length, 0);
    }
  }

  /// Decrypts and authenticates either a hardened `vault2:...` cascade payload
  /// or a legacy `aes256gcm:...` payload using [key32].
  static Future<String> decryptVaultValue(String encoded, Uint8List key32) async {
    if (encoded.startsWith(_aesPrefix)) {
      return decryptAes256Gcm(encoded, key32);
    }
    if (!encoded.startsWith(_vaultV2Prefix)) {
      throw const FormatException('Missing vault2/aes256gcm prefix');
    }
    final outerRaw = base64Decode(encoded.substring(_vaultV2Prefix.length));
    if (outerRaw.length < 24 + 16 + 12 + 16) {
      throw const FormatException('Truncated vault2 payload');
    }
    final subkeys = await _deriveCascadeSubkeys(key32);
    try {
      // Unwrap outer XChaCha20-Poly1305 layer first (verifies Poly1305 MAC)
      final nonce2 = outerRaw.sublist(0, 24);
      final outerCt = outerRaw.sublist(24, outerRaw.length - 16);
      final outerMac = outerRaw.sublist(outerRaw.length - 16);
      final xchacha = crypto.Xchacha20.poly1305Aead();
      final innerRaw = await xchacha.decrypt(
        crypto.SecretBox(outerCt, nonce: nonce2, mac: crypto.Mac(outerMac)),
        secretKey: crypto.SecretKey(subkeys.xchachaKey),
      );
      if (innerRaw.length < 12 + 16) {
        throw const FormatException('Truncated vault2 inner payload');
      }

      // Unwrap inner AES-256-GCM layer (verifies GCM MAC)
      final nonce1 = innerRaw.sublist(0, 12);
      final innerCt = innerRaw.sublist(12, innerRaw.length - 16);
      final innerMac = innerRaw.sublist(innerRaw.length - 16);
      final aes = crypto.AesGcm.with256bits();
      final plainBytes = await aes.decrypt(
        crypto.SecretBox(innerCt, nonce: nonce1, mac: crypto.Mac(innerMac)),
        secretKey: crypto.SecretKey(subkeys.aesKey),
      );
      return utf8.decode(plainBytes);
    } finally {
      subkeys.aesKey.fillRange(0, subkeys.aesKey.length, 0);
      subkeys.xchachaKey.fillRange(0, subkeys.xchachaKey.length, 0);
    }
  }

  /// Legacy AES-256-GCM encryption helper kept for backward-compatibility tests.
  /// Output format: `aes256gcm:<base64(nonce[12] || ciphertext || mac[16])>`.
  static Future<String> encryptAes256Gcm(String plaintext, Uint8List key32) async {
    final rng = Random.secure();
    final nonce = Uint8List.fromList(List<int>.generate(12, (_) => rng.nextInt(256)));
    final aes = crypto.AesGcm.with256bits();
    final box = await aes.encrypt(
      utf8.encode(plaintext),
      secretKey: crypto.SecretKey(key32),
      nonce: nonce,
    );
    final combined = Uint8List(12 + box.cipherText.length + box.mac.bytes.length)
      ..setRange(0, 12, nonce)
      ..setRange(12, 12 + box.cipherText.length, box.cipherText)
      ..setRange(12 + box.cipherText.length, 12 + box.cipherText.length + box.mac.bytes.length,
          box.mac.bytes);
    return '$_aesPrefix${base64Encode(combined)}';
  }

  /// Decrypts and authenticates an `aes256gcm:...` payload using [key32].
  static Future<String> decryptAes256Gcm(String encoded, Uint8List key32) async {
    if (!encoded.startsWith(_aesPrefix)) {
      throw const FormatException('Missing aes256gcm prefix');
    }
    final raw = base64Decode(encoded.substring(_aesPrefix.length));
    if (raw.length < 12 + 16) {
      throw const FormatException('Truncated AES-256-GCM payload');
    }
    final nonce = raw.sublist(0, 12);
    final cipherText = raw.sublist(12, raw.length - 16);
    final macBytes = raw.sublist(raw.length - 16);
    final aes = crypto.AesGcm.with256bits();
    final plainBytes = await aes.decrypt(
      crypto.SecretBox(cipherText, nonce: nonce, mac: crypto.Mac(macBytes)),
      secretKey: crypto.SecretKey(key32),
    );
    return utf8.decode(plainBytes);
  }

  Future<Uint8List> _getMasterKey() async {
    if (_cachedMasterKey != null && _cachedMasterKey!.length == 32) {
      return _cachedMasterKey!;
    }
    if (_customMasterKeyProvider != null) {
      _cachedMasterKey = await _customMasterKeyProvider();
      return _cachedMasterKey!;
    }

    Uint8List? key;
    if (Platform.isAndroid || Platform.isIOS) {
      key = await _loadFromNativeMobileKeystore();
    } else if (Platform.isMacOS) {
      key = await _loadOrCreateMacOsKeychainKey();
    } else if (Platform.isLinux) {
      key = await _loadOrCreateLinuxSecretServiceKey();
    }

    // Machine-bound HKDF-SHA256 fallback (if OS keyring daemon is unavailable, e.g. headless Linux)
    key ??= await _loadOrCreateMachineBoundFallbackKey();
    _cachedMasterKey = key;
    return key;
  }

  Future<Uint8List?> _loadFromNativeMobileKeystore() async {
    try {
      final b64 = await _channel.invokeMethod<String>('getOrCreateMasterKey');
      if (b64 != null && b64.isNotEmpty) {
        final bytes = Uint8List.fromList(base64Decode(b64));
        if (bytes.length == 32) return bytes;
      }
    } catch (_) {}
    return null;
  }

  Future<Uint8List?> _loadOrCreateMacOsKeychainKey() async {
    try {
      final find = await Process.run('/usr/bin/security', [
        'find-generic-password',
        '-s',
        _keychainService,
        '-a',
        _keychainAccount,
        '-w',
      ]);
      if (find.exitCode == 0) {
        final existing = find.stdout.toString().trim();
        if (existing.isNotEmpty) {
          final bytes = Uint8List.fromList(base64Decode(existing));
          if (bytes.length == 32) return bytes;
        }
      }

      final fresh = _randomBytes(32);
      final add = await Process.run('/usr/bin/security', [
        'add-generic-password',
        '-U',
        '-s',
        _keychainService,
        '-a',
        _keychainAccount,
        '-w',
        base64Encode(fresh),
      ]);
      if (add.exitCode == 0) return fresh;
    } catch (_) {}
    return null;
  }

  Future<Uint8List?> _loadOrCreateLinuxSecretServiceKey() async {
    try {
      final lookup = await Process.run('secret-tool', [
        'lookup',
        'service',
        _keychainService,
        'account',
        _keychainAccount,
      ]);
      if (lookup.exitCode == 0) {
        final existing = lookup.stdout.toString().trim();
        if (existing.isNotEmpty) {
          final bytes = Uint8List.fromList(base64Decode(existing));
          if (bytes.length == 32) return bytes;
        }
      }

      final fresh = _randomBytes(32);
      final proc = await Process.start('secret-tool', [
        'store',
        '--label=Rarounic Vault Master Key',
        'service',
        _keychainService,
        'account',
        _keychainAccount,
      ]);
      proc.stdin.write(base64Encode(fresh));
      await proc.stdin.close();
      final exit = await proc.exitCode;
      if (exit == 0) return fresh;
    } catch (_) {}
    return null;
  }

  /// Derives a 256-bit key via HKDF-SHA256 combining a per-installation 0600 random
  /// seed with OS machine-identity material (`/etc/machine-id` + user info) so a
  /// copied `rarounic_vault.json` alone cannot be decrypted on another machine.
  Future<Uint8List> _loadOrCreateMachineBoundFallbackKey() async {
    final dir = await _directoryProvider();
    await dir.create(recursive: true);
    final seedFile = File(p.join(dir.path, '.rarounic_kdf_seed'));
    Uint8List seed;
    if (await seedFile.exists()) {
      final raw = await seedFile.readAsBytes();
      seed = raw.length == 32 ? raw : _randomBytes(32);
    } else {
      seed = _randomBytes(32);
      await seedFile.writeAsBytes(seed, flush: true);
      if (Platform.isLinux || Platform.isMacOS) {
        try {
          await Process.run('chmod', ['600', seedFile.path]);
        } catch (_) {}
      }
    }

    String machineId = '';
    for (final path in const ['/etc/machine-id', '/var/lib/dbus/machine-id']) {
      try {
        final f = File(path);
        if (await f.exists()) {
          machineId = (await f.readAsString()).trim();
          if (machineId.isNotEmpty) break;
        }
      } catch (_) {}
    }
    final user = Platform.environment['USER'] ?? Platform.environment['USERNAME'] ?? '';
    final info = utf8.encode('rarounic-vault-v1|$machineId|$user|${Platform.operatingSystem}');

    final hkdf = crypto.Hkdf(hmac: crypto.Hmac.sha256(), outputLength: 32);
    final derived = await hkdf.deriveKey(
      secretKey: crypto.SecretKey(seed),
      nonce: utf8.encode(_keychainService),
      info: info,
    );
    return Uint8List.fromList(await derived.extractBytes());
  }

  static Uint8List _randomBytes(int length) {
    final rng = Random.secure();
    return Uint8List.fromList(List<int>.generate(length, (_) => rng.nextInt(256)));
  }
}

final class _DataBlob extends Struct {
  @Uint32()
  external int cbData;

  external Pointer<Uint8> pbData;
}

typedef _CryptProtectNative = Int32 Function(
  Pointer<_DataBlob> pDataIn,
  Pointer<Void> szDataDescr,
  Pointer<_DataBlob> pOptionalEntropy,
  Pointer<Void> pvReserved,
  Pointer<Void> pPromptStruct,
  Uint32 dwFlags,
  Pointer<_DataBlob> pDataOut,
);
typedef _CryptProtectDart = int Function(
  Pointer<_DataBlob> pDataIn,
  Pointer<Void> szDataDescr,
  Pointer<_DataBlob> pOptionalEntropy,
  Pointer<Void> pvReserved,
  Pointer<Void> pPromptStruct,
  int dwFlags,
  Pointer<_DataBlob> pDataOut,
);

typedef _CryptUnprotectNative = Int32 Function(
  Pointer<_DataBlob> pDataIn,
  Pointer<Void> ppszDataDescr,
  Pointer<_DataBlob> pOptionalEntropy,
  Pointer<Void> pvReserved,
  Pointer<Void> pPromptStruct,
  Uint32 dwFlags,
  Pointer<_DataBlob> pDataOut,
);
typedef _CryptUnprotectDart = int Function(
  Pointer<_DataBlob> pDataIn,
  Pointer<Void> ppszDataDescr,
  Pointer<_DataBlob> pOptionalEntropy,
  Pointer<Void> pvReserved,
  Pointer<Void> pPromptStruct,
  int dwFlags,
  Pointer<_DataBlob> pDataOut,
);

typedef _LocalFreeNative = Pointer<Void> Function(Pointer<Void> hMem);
typedef _LocalFreeDart = Pointer<Void> Function(Pointer<Void> hMem);

/// Direct Win32 DPAPI bindings (`crypt32.dll` + `kernel32.dll`).
class _WinDpapi {
  static const int _cryptProtectUiForbidden = 0x1;

  static final DynamicLibrary _crypt32 = DynamicLibrary.open('crypt32.dll');
  static final DynamicLibrary _kernel32 = DynamicLibrary.open('kernel32.dll');

  static final _CryptProtectDart _cryptProtectData = _crypt32
      .lookupFunction<_CryptProtectNative, _CryptProtectDart>('CryptProtectData');
  static final _CryptUnprotectDart _cryptUnprotectData = _crypt32
      .lookupFunction<_CryptUnprotectNative, _CryptUnprotectDart>('CryptUnprotectData');
  static final _LocalFreeDart _localFree =
      _kernel32.lookupFunction<_LocalFreeNative, _LocalFreeDart>('LocalFree');

  static Uint8List protect(Uint8List plainBytes) {
    final inBuf = calloc<Uint8>(plainBytes.length);
    final inBlob = calloc<_DataBlob>();
    final outBlob = calloc<_DataBlob>();
    try {
      inBuf.asTypedList(plainBytes.length).setAll(0, plainBytes);
      inBlob.ref.cbData = plainBytes.length;
      inBlob.ref.pbData = inBuf;

      final ok = _cryptProtectData(
        inBlob,
        nullptr,
        nullptr,
        nullptr,
        nullptr,
        _cryptProtectUiForbidden,
        outBlob,
      );
      if (ok == 0) {
        throw StateError('Win32 CryptProtectData failed.');
      }
      final result = Uint8List.fromList(
        outBlob.ref.pbData.asTypedList(outBlob.ref.cbData),
      );
      _localFree(outBlob.ref.pbData.cast<Void>());
      return result;
    } finally {
      calloc.free(inBuf);
      calloc.free(inBlob);
      calloc.free(outBlob);
    }
  }

  static Uint8List unprotect(Uint8List cipherBytes) {
    final inBuf = calloc<Uint8>(cipherBytes.length);
    final inBlob = calloc<_DataBlob>();
    final outBlob = calloc<_DataBlob>();
    try {
      inBuf.asTypedList(cipherBytes.length).setAll(0, cipherBytes);
      inBlob.ref.cbData = cipherBytes.length;
      inBlob.ref.pbData = inBuf;

      final ok = _cryptUnprotectData(
        inBlob,
        nullptr,
        nullptr,
        nullptr,
        nullptr,
        _cryptProtectUiForbidden,
        outBlob,
      );
      if (ok == 0) {
        throw StateError('Win32 CryptUnprotectData failed.');
      }
      final result = Uint8List.fromList(
        outBlob.ref.pbData.asTypedList(outBlob.ref.cbData),
      );
      _localFree(outBlob.ref.pbData.cast<Void>());
      return result;
    } finally {
      calloc.free(inBuf);
      calloc.free(inBlob);
      calloc.free(outBlob);
    }
  }
}
