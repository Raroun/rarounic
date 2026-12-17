// SPDX-License-Identifier: AGPL-3.0-or-later

import 'package:material_ui/material_ui.dart';

enum AppAccent {
  frio('frio', 'Frio Petrol', Color(0xFF38BDF8), Color(0xFF0284C7)),
  ocean('ocean', 'Friendica Ocean', Color(0xFF0EA5E9), Color(0xFF2563EB)),
  mastodon('mastodon', 'Mastodon Blurple', Color(0xFF6364FF), Color(0xFF563ACC)),
  elephantIndigo('elephant_indigo', 'Elephant Indigo', Color(0xFF818CF8), Color(0xFF4F46E5)),
  amethyst('amethyst', 'Fediverse Violet', Color(0xFFA78BFA), Color(0xFF7C3AED)),
  tuskyTeal('tusky_teal', 'Tusky Teal', Color(0xFF14B8A6), Color(0xFF0D9488)),
  emerald('emerald', 'Forest Emerald', Color(0xFF10B981), Color(0xFF059669)),
  nordFrost('nord_frost', 'Nord Frost', Color(0xFF88C0D0), Color(0xFF5E81AC)),
  solarAmber('solar_amber', 'Solar Amber', Color(0xFFF59E0B), Color(0xFFD97706)),
  sunset('sunset', 'Warm Sunset', Color(0xFFFB923C), Color(0xFFEA580C)),
  rose('rose', 'Crimson Rose', Color(0xFFF43F5E), Color(0xFFE11D48)),
  graphite('graphite', 'Minimal Graphite', Color(0xFF94A3B8), Color(0xFF475569));

  const AppAccent(this.id, this.label, this.primary, this.secondary);
  final String id;
  final String label;
  final Color primary;
  final Color secondary;

  static AppAccent fromId(String? id) =>
      AppAccent.values.firstWhere((a) => a.id == id, orElse: () => AppAccent.frio);
}

class SidebarPalette extends ThemeExtension<SidebarPalette> {
  const SidebarPalette({
    required this.bg,
    required this.surface,
    required this.border,
    required this.text,
    required this.muted,
    required this.hover,
    required this.selectedRing,
  });

  final Color bg;
  final Color surface;
  final Color border;
  final Color text;
  final Color muted;
  final Color hover;
  final Color selectedRing;

  @override
  SidebarPalette copyWith({
    Color? bg,
    Color? surface,
    Color? border,
    Color? text,
    Color? muted,
    Color? hover,
    Color? selectedRing,
  }) =>
      SidebarPalette(
        bg: bg ?? this.bg,
        surface: surface ?? this.surface,
        border: border ?? this.border,
        text: text ?? this.text,
        muted: muted ?? this.muted,
        hover: hover ?? this.hover,
        selectedRing: selectedRing ?? this.selectedRing,
      );

  @override
  SidebarPalette lerp(covariant ThemeExtension<SidebarPalette>? other, double t) {
    if (other is! SidebarPalette) return this;
    return SidebarPalette(
      bg: Color.lerp(bg, other.bg, t)!,
      surface: Color.lerp(surface, other.surface, t)!,
      border: Color.lerp(border, other.border, t)!,
      text: Color.lerp(text, other.text, t)!,
      muted: Color.lerp(muted, other.muted, t)!,
      hover: Color.lerp(hover, other.hover, t)!,
      selectedRing: Color.lerp(selectedRing, other.selectedRing, t)!,
    );
  }
}

class RarounicTheme {
  /// Shared desktop header height so Sidebar, Stream/Deck, Thread, and XMPP
  /// form one continuous horizontal line across the entire window.
  static const double topBarHeight = 56.0;

  // Deep Petrol-Slate Sidebar (Dark Mode)
  static const Color sidebarBg = Color(0xFF111C26);
  static const Color sidebarSurface = Color(0xFF1A2936);
  static const Color sidebarBorder = Color(0xFF243849);
  static const Color sidebarText = Color(0xFFF1F5F9);
  static const Color sidebarMuted = Color(0xFF8FA6BA);

  static const SidebarPalette darkSidebar = SidebarPalette(
    bg: sidebarBg,
    surface: sidebarSurface,
    border: sidebarBorder,
    text: sidebarText,
    muted: sidebarMuted,
    hover: Color(0x0FFFFFFF),
    selectedRing: Colors.white,
  );

  static const SidebarPalette lightSidebar = SidebarPalette(
    bg: Color(0xFFF8FAFC),
    surface: Color(0xFFEEF3F7),
    border: Color(0xFFDCE5EE),
    text: Color(0xFF0F172A),
    muted: Color(0xFF5A6E82),
    hover: Color(0x0D0F172A),
    selectedRing: Color(0xFF0F172A),
  );

  /// Returns the theme-appropriate (and smoothly interpolated) sidebar palette.
  static SidebarPalette sidebarOf(BuildContext context) {
    return Theme.of(context).extension<SidebarPalette>() ??
        (Theme.of(context).brightness == Brightness.dark ? darkSidebar : lightSidebar);
  }

  static ThemeData light(AppAccent accent) {
    final cs = ColorScheme.fromSeed(
      seedColor: accent.primary,
      secondary: accent.secondary,
      brightness: Brightness.light,
      surface: const Color(0xFFEEF3F7),
    );

    return ThemeData(
      useMaterial3: true,
      colorScheme: cs,
      scaffoldBackgroundColor: const Color(0xFFEEF3F7),
      cardTheme: CardThemeData(
        color: Colors.white,
        surfaceTintColor: Colors.transparent,
        elevation: 0,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(16),
          side: const BorderSide(color: Color(0xFFDCE5EE)),
        ),
      ),
      dividerTheme: const DividerThemeData(color: Color(0xFFDCE5EE), thickness: 1),
      inputDecorationTheme: InputDecorationTheme(
        filled: true,
        fillColor: Colors.white,
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(12),
          borderSide: const BorderSide(color: Color(0xFFCBD5E1)),
        ),
        enabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(12),
          borderSide: const BorderSide(color: Color(0xFFCBD5E1)),
        ),
        focusedBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(12),
          borderSide: BorderSide(color: accent.primary, width: 1.8),
        ),
      ),
      chipTheme: ChipThemeData(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
        side: const BorderSide(color: Color(0xFFDCE5EE)),
      ),
      appBarTheme: const AppBarTheme(
        backgroundColor: Colors.white,
        surfaceTintColor: Colors.transparent,
        elevation: 0,
      ),
      snackBarTheme: SnackBarThemeData(
        behavior: SnackBarBehavior.floating,
        backgroundColor: Color.alphaBlend(accent.primary.withValues(alpha: 0.08), Colors.white),
        contentTextStyle: const TextStyle(
          color: Color(0xFF0F172A),
          fontSize: 13.5,
          fontWeight: FontWeight.w500,
        ),
        actionTextColor: accent.primary,
        closeIconColor: const Color(0xFF64748B),
        elevation: 6,
        insetPadding: const EdgeInsets.symmetric(horizontal: 20, vertical: 16),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(14),
          side: BorderSide(color: accent.primary.withValues(alpha: 0.38), width: 1.2),
        ),
      ),
      extensions: const [lightSidebar],
    );
  }

  static ThemeData dark(AppAccent accent) {
    final isFrio = accent == AppAccent.frio;
    final scaffoldBg = isFrio ? const Color(0xFF15222E) : const Color(0xFF0B1120);
    final cardBg = isFrio ? const Color(0xFF1E2F3D) : const Color(0xFF131C31);
    final borderCol = isFrio ? const Color(0xFF2B4154) : const Color(0xFF1E293B);

    final cs = ColorScheme.fromSeed(
      seedColor: accent.primary,
      secondary: accent.secondary,
      brightness: Brightness.dark,
      surface: scaffoldBg,
    );

    return ThemeData(
      useMaterial3: true,
      colorScheme: cs,
      scaffoldBackgroundColor: scaffoldBg,
      cardTheme: CardThemeData(
        color: cardBg,
        surfaceTintColor: Colors.transparent,
        elevation: 0,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(16),
          side: BorderSide(color: borderCol),
        ),
      ),
      dividerTheme: DividerThemeData(color: borderCol, thickness: 1),
      inputDecorationTheme: InputDecorationTheme(
        filled: true,
        fillColor: cardBg,
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(12),
          borderSide: BorderSide(color: borderCol),
        ),
        enabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(12),
          borderSide: BorderSide(color: borderCol),
        ),
        focusedBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(12),
          borderSide: BorderSide(color: accent.primary, width: 1.8),
        ),
      ),
      chipTheme: ChipThemeData(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
        side: BorderSide(color: borderCol),
      ),
      appBarTheme: AppBarTheme(
        backgroundColor: sidebarBg,
        surfaceTintColor: Colors.transparent,
        elevation: 0,
      ),
      snackBarTheme: SnackBarThemeData(
        behavior: SnackBarBehavior.floating,
        backgroundColor: Color.alphaBlend(accent.primary.withValues(alpha: 0.14), cardBg),
        contentTextStyle: const TextStyle(
          color: Color(0xFFF1F5F9),
          fontSize: 13.5,
          fontWeight: FontWeight.w500,
        ),
        actionTextColor: cs.primary,
        closeIconColor: const Color(0xFF94A3B8),
        elevation: 6,
        insetPadding: const EdgeInsets.symmetric(horizontal: 20, vertical: 16),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(14),
          side: BorderSide(color: accent.primary.withValues(alpha: 0.50), width: 1.2),
        ),
      ),
      extensions: const [darkSidebar],
    );
  }

  /// Brand colors for federated platforms & protocols shown in Friendica status badges.
  static Color platformColor(String? platform) {
    final p = (platform ?? '').toLowerCase();
    if (p.contains('friendica') || p.contains('dfrn')) return const Color(0xFF38BDF8);
    if (p.contains('mastodon') || p.contains('activitypub')) return const Color(0xFF818CF8);
    if (p.contains('diaspora')) return const Color(0xFF94A3B8);
    if (p.contains('bluesky') || p.contains('bsky') || p.contains('at')) {
      return const Color(0xFF0EA5E9);
    }
    if (p.contains('pixelfed')) return const Color(0xFFEC4899);
    if (p.contains('peertube')) return const Color(0xFFF97316);
    if (p.contains('lemmy') || p.contains('kbin')) return const Color(0xFF10B981);
    if (p.contains('rss') || p.contains('feed')) return const Color(0xFFF59E0B);
    if (p.contains('mail')) return const Color(0xFF14B8A6);
    if (p.contains('hubzilla') || p.contains('streams')) return const Color(0xFFA78BFA);
    return const Color(0xFF38BDF8);
  }

  static IconData platformIcon(String? platform) {
    final p = (platform ?? '').toLowerCase();
    if (p.contains('friendica') || p.contains('dfrn')) return Icons.hub_rounded;
    if (p.contains('mastodon') || p.contains('activitypub')) return Icons.public_rounded;
    if (p.contains('bluesky') || p.contains('at')) return Icons.cloud_outlined;
    if (p.contains('diaspora')) return Icons.star_outline_rounded;
    if (p.contains('rss') || p.contains('feed')) return Icons.rss_feed_rounded;
    if (p.contains('mail')) return Icons.mail_outline_rounded;
    return Icons.language_rounded;
  }
}
