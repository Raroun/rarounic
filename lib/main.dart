// SPDX-License-Identifier: AGPL-3.0-or-later

import 'dart:io';

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter_localizations/flutter_localizations.dart'
    show GlobalWidgetsLocalizations;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:media_kit/media_kit.dart' as mk;

import 'app/theme.dart';
import 'core/l10n/app_l10n.dart';
import 'core/push/unified_push_service.dart';
import 'core/state/app_providers.dart';
import 'features/auth/login_screen.dart';
import 'features/auth/master_password_gate.dart';
import 'features/shell/home_shell.dart';
import 'shared/native_video_player.dart';

/// Sets a proper application User-Agent on all `dart:io` HTTP clients
/// (including `CachedNetworkImage`), preventing remote Fediverse servers / WAFs
/// from blocking Flutter's default `Dart/3.x (dart:io)` agent with HTTP 403.
class _RarounicHttpOverrides extends HttpOverrides {
  static const String userAgent = 'Rarounic/0.9.8 (+https://rarounic.app)';

  @override
  HttpClient createHttpClient(SecurityContext? context) {
    return super.createHttpClient(context)..userAgent = userAgent;
  }
}

Future<void> main(List<String> args) async {
  WidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = _RarounicHttpOverrides();

  // Headless background wake-up invoked by Android RarounicUnifiedPushService
  // or Linux D-Bus activation when UnifiedPush delivers a message while the UI is closed.
  if (args.contains('--unifiedpush-bg')) {
    await UnifiedPushService.instance.initializeBackground();
    return;
  }

  // Initialize libmpv via media_kit on Windows & Linux only (Android/iOS/macOS
  // use Flutter's official native video_player with ExoPlayer / AVPlayer).
  // Wrapped in try/catch so Linux systems without libmpv2 still launch cleanly
  // and fall back to opening videos externally.
  if (!kIsWeb && (Platform.isWindows || Platform.isLinux)) {
    final linuxVideoPluginMissing = Platform.isLinux &&
        Platform.environment['RAROUNIC_MEDIA_KIT_VIDEO_READY'] == '0';
    if (linuxVideoPluginMissing) {
      NativeVideoPlayerCard.desktopBackendReady = false;
    } else {
      try {
        mk.MediaKit.ensureInitialized();
        NativeVideoPlayerCard.desktopBackendReady = true;
      } catch (_) {
        NativeVideoPlayerCard.desktopBackendReady = false;
      }
    }
  }
  runApp(const ProviderScope(child: RarounicApp()));
}

class RarounicApp extends ConsumerWidget {
  const RarounicApp({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final themeMode = ref.watch(themeModeProvider);
    final accent = ref.watch(appAccentProvider);
    final userLocale = ref.watch(appLocaleProvider);
    final textScale = ref.watch(textScaleProvider);

    return MaterialApp(
      title: 'Rarounic',
      debugShowCheckedModeBanner: false,
      locale: userLocale,
      supportedLocales: AppL10n.supportedLocales,
      localizationsDelegates: const [
        GlobalMaterialLocalizations.delegate,
        GlobalWidgetsLocalizations.delegate,
      ],
      localeResolutionCallback: (deviceLocale, supported) {
        final effective = userLocale ?? deviceLocale;
        return AppL10n.resolveLocale(effective, supported);
      },
      themeMode: themeMode,
      theme: RarounicTheme.light(accent),
      darkTheme: RarounicTheme.dark(accent),
      themeAnimationDuration: const Duration(milliseconds: 280),
      themeAnimationCurve: Curves.easeInOutCubic,
      builder: (context, child) {
        if ((textScale - 1.0).abs() < 0.005) {
          return child ?? const SizedBox.shrink();
        }
        final mq = MediaQuery.of(context);
        final combined = (mq.textScaler.scale(1.0) * textScale).clamp(0.80, 1.80);
        return MediaQuery(
          data: mq.copyWith(textScaler: TextScaler.linear(combined)),
          child: child ?? const SizedBox.shrink(),
        );
      },
      home: const MasterPasswordGate(child: _UnlockedRarounicRoot()),
    );
  }
}

class _UnlockedRarounicRoot extends ConsumerWidget {
  const _UnlockedRarounicRoot();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final accState = ref.watch(accountsProvider);
    if (!accState.initialized) {
      return const Scaffold(body: Center(child: CircularProgressIndicator()));
    }
    return accState.isLoggedIn ? const HomeShell() : const LoginScreen();
  }
}
