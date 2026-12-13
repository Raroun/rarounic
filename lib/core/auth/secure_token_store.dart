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
///   with **AES-256-GCM** (`aes256gcm:...`).
/// - **iOS**: Native **iOS Keychain** (`kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`
///   via `AppDelegate.swift`) protecting a 256-bit master key -> **AES-256-GCM**.
/// - **macOS**: Native **macOS Keychain** (`/usr/bin/security`) protecting a 256-bit
///   master key -> **AES-256-GCM**.
/// - **Linux**: Native **Secret Service / GNOME Keyring / KWallet** (`secret-tool`),
///   with automatic machine-bound HKDF-SHA256 (`/etc/machine-id` + `0600` salt) fallback
///   on minimal/headless distros -> **AES-256-GCM**.
///
/// Legacy `b64:` entries are transparently migrated to encrypted storage on read.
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
      map[key] = await encryptAes256Gcm(value, mk);
    } else if (MasterPasswordService.activeKey != null) {
      // Master Password mode (e.g. Portable USB): encrypt with user-derived AES-256-GCM key
      // so the vault is protected against theft AND works seamlessly across different PCs.
      map[key] = await encryptAes256Gcm(value, MasterPasswordService.activeKey!);
    } else if (Platform.isWindows) {
      final encrypted = _WinDpapi.protect(Uint8List.fromList(utf8.encode(value)));
      map[key] = 'dpapi:${base64Encode(encrypted)}';
    } else {
      final mk = await _getMasterKey();
      map[key] = await encryptAes256Gcm(value, mk);
    }
    await _writeAllRaw(map);
  }

  /// Reads every currently decryptable entry and re-encrypts the vault with [newKey].
  Future<void> reencryptAllWithKey(Uint8List newKey) async {
    final raw = await _readAllRaw();
    if (raw.isEmpty) return;
    final updated = <String, String>{};
    for (final entry in raw.entries) {
      final plain = await read(key: entry.key);
      if (plain != null) {
        updated[entry.key] = await encryptAes256Gcm(plain, newKey);
      } else {
        updated[entry.key] = entry.value;
      }
    }
    await _writeAllRaw(updated);
  }

  Future<String?> read({required String key}) async {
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

    if (stored.startsWith(_aesPrefix)) {
      try {
        final mk = (_customMasterKeyProvider == null && MasterPasswordService.activeKey != null)
            ? MasterPasswordService.activeKey!
            : await _getMasterKey();
        return await decryptAes256Gcm(stored, mk);
      } catch (_) {
        return null;
      }
    }

    if (stored.startsWith('b64:')) {
      try {
        final plain = utf8.decode(base64Decode(stored.substring(4)));
        // Transparently upgrade legacy b64 entry to strong authenticated encryption!
        await write(key: key, value: plain);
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
  // AES-256-GCM Authenticated Encryption (Android, iOS, macOS, Linux)
  // ---------------------------------------------------------------------------

  /// Encrypts [plaintext] using AES-256-GCM with a fresh 12-byte CSPRNG nonce.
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
