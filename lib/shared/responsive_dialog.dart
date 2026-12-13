// SPDX-License-Identifier: AGPL-3.0-or-later

import 'dart:io';

import 'package:material_ui/material_ui.dart';

/// Returns `true` on touch-first mobile platforms (Android / iOS) where
/// desktop hints like `Strg+V`, `Drag & Drop`, or `Strg+K` should not appear.
bool get isMobilePlatform => Platform.isAndroid || Platform.isIOS;

/// Semantic width classes for modal input dialogs across Desktop and Mobile.
///
/// On desktop viewports (`>= 680 px`), Flutter's [AlertDialog] otherwise shrinks
/// to its minimum intrinsic width (~280–320 px) even when wrapped in a
/// `ConstrainedBox(maxWidth: ...)`. [ResponsiveDialogContent] assigns a concrete,
/// viewport-clamped width so forms feel spacious on Windows/macOS/Linux while
/// staying compact and safe on Android/iOS phones.
enum DialogSize {
  /// Single-field or short 2-field prompts (rename, create circle, XMPP contact,
  /// master password, alt text). ~520 px on desktop.
  compact,

  /// Multi-field forms with dropdowns, chips, or short descriptions (new album,
  /// photo upload, visibility, filter rules, reactions). ~640 px on desktop.
  medium,

  /// Rich multi-line editors & detailed inspectors (new event, new direct
  /// message, OMEMO fingerprints, XMPP diagnostics). ~760 px on desktop.
  large,
}

/// Returns `true` when the current viewport has desktop/tablet width where
/// input dialogs should expand comfortably.
bool isDesktopDialogViewport(BuildContext context) {
  return MediaQuery.sizeOf(context).width >= 680;
}

/// Viewport-appropriate `insetPadding` for [AlertDialog] and [Dialog].
EdgeInsets responsiveDialogInsetPadding(BuildContext context) {
  return isDesktopDialogViewport(context)
      ? const EdgeInsets.symmetric(horizontal: 28, vertical: 24)
      : const EdgeInsets.symmetric(horizontal: 14, vertical: 20);
}

/// Wraps an [AlertDialog] `content` widget so it has a generous width on desktop
/// screens while staying compact and overflow-free on mobile phones.
class ResponsiveDialogContent extends StatelessWidget {
  const ResponsiveDialogContent({
    super.key,
    required this.child,
    this.size = DialogSize.medium,
    this.desktopHeight,
    this.mobileHeight,
  });

  final Widget child;
  final DialogSize size;

  /// Optional fixed height on desktop (clamped to viewport height).
  final double? desktopHeight;

  /// Optional fixed height on mobile (clamped to viewport height).
  final double? mobileHeight;

  @override
  Widget build(BuildContext context) {
    final screen = MediaQuery.sizeOf(context);
    final isDesktop = screen.width >= 680;

    final double targetWidth;
    if (isDesktop) {
      final preferred = switch (size) {
        DialogSize.compact => 520.0,
        DialogSize.medium => 640.0,
        DialogSize.large => screen.width >= 1200 ? 780.0 : 700.0,
      };
      // Leave room for dialog insetPadding + internal AlertDialog horizontal padding.
      final maxAvailable = (screen.width - 112).clamp(320.0, 900.0);
      targetWidth = preferred.clamp(320.0, maxAvailable);
    } else {
      final mobileCap = switch (size) {
        DialogSize.compact => 420.0,
        DialogSize.medium => 460.0,
        DialogSize.large => 500.0,
      };
      final maxAvailable = (screen.width - 76).clamp(240.0, mobileCap);
      targetWidth = maxAvailable;
    }

    final rawHeight = isDesktop ? desktopHeight : (mobileHeight ?? desktopHeight);
    final double? targetHeight = rawHeight
        ?.clamp(220.0, (screen.height * 0.68).clamp(220.0, 680.0))
        .toDouble();

    return SizedBox(
      width: targetWidth,
      height: targetHeight,
      child: child,
    );
  }
}
