// SPDX-License-Identifier: AGPL-3.0-or-later

import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:path/path.dart' as p;

import '../storage/app_data_dir.dart';

/// Cross-platform secure token store.
///
/// - On **Windows**: encrypts every secret with native Win32 **DPAPI**
///   (`CryptProtectData` / `CryptUnprotectData` via `crypt32.dll`), bound to
///   the current Windows user account — zero Visual Studio ATL dependency.
/// - On **Linux / iOS / Android**: stores secrets in the OS-protected private
///   application support directory with restrictive file permissions (`0600`).
class SecureTokenStore {
  SecureTokenStore({Future<Directory> Function()? directoryProvider})
      : _directoryProvider = directoryProvider ?? resolveAppDataDirectory;

  final Future<Directory> Function() _directoryProvider;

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
    if (Platform.isWindows) {
      final encrypted = _WinDpapi.protect(Uint8List.fromList(utf8.encode(value)));
      map[key] = 'dpapi:${base64Encode(encrypted)}';
    } else {
      map[key] = 'b64:${base64Encode(utf8.encode(value))}';
    }
    await _writeAllRaw(map);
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
    if (stored.startsWith('b64:')) {
      return utf8.decode(base64Decode(stored.substring(4)));
    }
    return stored;
  }

  Future<void> delete({required String key}) async {
    final map = await _readAllRaw();
    if (map.remove(key) != null) {
      await _writeAllRaw(map);
    }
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
