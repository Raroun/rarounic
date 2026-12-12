// SPDX-License-Identifier: AGPL-3.0-or-later

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import 'app/theme.dart';
import 'core/state/app_providers.dart';
import 'features/auth/login_screen.dart';
import 'features/shell/home_shell.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const ProviderScope(child: RarounicApp()));
}

class RarounicApp extends ConsumerWidget {
  const RarounicApp({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final themeMode = ref.watch(themeModeProvider);
    final accent = ref.watch(appAccentProvider);
    final accState = ref.watch(accountsProvider);

    return MaterialApp(
      title: 'Rarounic',
      debugShowCheckedModeBanner: false,
      themeMode: themeMode,
      theme: RarounicTheme.light(accent),
      darkTheme: RarounicTheme.dark(accent),
      home: !accState.initialized
          ? const Scaffold(body: Center(child: CircularProgressIndicator()))
          : accState.isLoggedIn
              ? const HomeShell()
              : const LoginScreen(),
    );
  }
}
