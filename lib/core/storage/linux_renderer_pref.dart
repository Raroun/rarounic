// SPDX-License-Identifier: AGPL-3.0-or-later

import 'dart:io';

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:path/path.dart' as p;

import 'app_data_dir.dart';

/// Linux OpenGL rendering mode persisted in `linux_renderer_mode.txt` inside
/// [resolveAppDataDirectory] so `linux/runner/main.cc` can read it BEFORE GTK
/// and Mesa initialize.
enum LinuxRendererMode {
  /// Use hardware GPU normally, but automatically switch to software OpenGL
  /// (`LIBGL_ALWAYS_SOFTWARE=1`) when the open-source `nouveau` driver is
  /// detected under X11 to prevent Xorg/Mesa Glamor crashes.
  auto,

  /// Always force software OpenGL (`LIBGL_ALWAYS_SOFTWARE=1`).
  software,

  /// Always force hardware GPU (bypass automatic Nouveau/X11 protection).
  gpu,
}

class LinuxRendererPref {
  LinuxRendererPref._();

  static const String fileName = 'linux_renderer_mode.txt';

  static LinuxRendererMode parseMode(String? raw) {
    final clean = (raw ?? '').trim().toLowerCase();
    return switch (clean) {
      'software' => LinuxRendererMode.software,
      'gpu' => LinuxRendererMode.gpu,
      _ => LinuxRendererMode.auto,
    };
  }

  static String serializeMode(LinuxRendererMode mode) => switch (mode) {
        LinuxRendererMode.auto => 'auto',
        LinuxRendererMode.software => 'software',
        LinuxRendererMode.gpu => 'gpu',
      };

  static String get activeRuntimeCode {
    if (kIsWeb || !Platform.isLinux) return '';
    return Platform.environment['RAROUNIC_RENDERER_ACTIVE']?.trim() ?? '';
  }

  static bool get isSoftwareActiveNow {
    if (kIsWeb || !Platform.isLinux) return false;
    final code = activeRuntimeCode;
    if (code.startsWith('software')) return true;
    final envSw = Platform.environment['LIBGL_ALWAYS_SOFTWARE']?.trim().toLowerCase();
    return envSw == '1' || envSw == 'true';
  }

  static Future<LinuxRendererMode> load() async {
    if (kIsWeb || !Platform.isLinux) return LinuxRendererMode.auto;
    try {
      final dir = await resolveAppDataDirectory();
      final file = File(p.join(dir.path, fileName));
      if (!await file.exists()) return LinuxRendererMode.auto;
      return parseMode(await file.readAsString());
    } catch (_) {
      return LinuxRendererMode.auto;
    }
  }

  static Future<void> save(LinuxRendererMode mode) async {
    if (kIsWeb || !Platform.isLinux) return;
    final dir = await resolveAppDataDirectory();
    final file = File(p.join(dir.path, fileName));
    if (mode == LinuxRendererMode.auto) {
      if (await file.exists()) {
        await file.delete();
      }
      return;
    }
    await file.writeAsString('${serializeMode(mode)}\n', flush: true);
  }
}
