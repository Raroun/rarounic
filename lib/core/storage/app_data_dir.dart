// SPDX-License-Identifier: AGPL-3.0-or-later

import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

/// Returns `true` when Rarounic is running in portable mode (either via
/// `Rarounic-Portable.exe` setting `RAROUNIC_DATA_DIR`, or via a `portable.txt`
/// marker / `RarounicData` folder next to the desktop executable).
Future<bool> isPortableMode() async {
  final envDir = Platform.environment['RAROUNIC_DATA_DIR']?.trim();
  if (envDir != null && envDir.isNotEmpty) return true;

  if (Platform.isWindows || Platform.isLinux) {
    try {
      final exeDir = p.dirname(Platform.resolvedExecutable);
      final marker = File(p.join(exeDir, 'portable.txt'));
      final portableFolder = Directory(p.join(exeDir, 'RarounicData'));
      if (await marker.exists() || await portableFolder.exists()) {
        return true;
      }
    } catch (_) {}
  }
  return false;
}

/// Resolves the active Rarounic application data directory.
///
/// Portable mode precedence:
/// 1. Explicit `RAROUNIC_DATA_DIR` environment variable (set by `Rarounic-Portable.exe`).
/// 2. Desktop portable marker: if `portable.txt` or a `RarounicData` folder exists next
///    to the executable, store all data in `<exeDir>/RarounicData`.
/// 3. Default OS application support directory (`getApplicationSupportDirectory`).
Future<Directory> resolveAppDataDirectory() async {
  final envDir = Platform.environment['RAROUNIC_DATA_DIR']?.trim();
  if (envDir != null && envDir.isNotEmpty) {
    final dir = Directory(envDir);
    await dir.create(recursive: true);
    return dir;
  }

  if (Platform.isWindows || Platform.isLinux) {
    try {
      final exeDir = p.dirname(Platform.resolvedExecutable);
      final marker = File(p.join(exeDir, 'portable.txt'));
      final portableFolder = Directory(p.join(exeDir, 'RarounicData'));
      if (await marker.exists() || await portableFolder.exists()) {
        await portableFolder.create(recursive: true);
        return portableFolder;
      }
    } catch (_) {}
  }

  final dir = await getApplicationSupportDirectory();
  await dir.create(recursive: true);
  return dir;
}
