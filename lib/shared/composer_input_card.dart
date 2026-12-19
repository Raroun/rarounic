// SPDX-License-Identifier: AGPL-3.0-or-later

import 'package:material_ui/material_ui.dart';

/// Unified two-row composer card used by Direct Messages, Thread Quick-Reply,
/// and XMPP Chat.
///
/// Places the text input across **100% of the available width** on top and the
/// compact action toolbar (attachments, album picker, emoji picker, send
/// button) in a dedicated bottom row inside a single focus-reactive rounded
/// card — keeping typing spacious on mobile phones and narrow desktop panes.
class ComposerInputCard extends StatefulWidget {
  const ComposerInputCard({
    super.key,
    required this.textField,
    required this.leadingActions,
    required this.trailingAction,
  });

  /// Full-width text input widget (should use [ComposerInputCard.inputDecoration]).
  final Widget textField;

  /// Compact icon buttons rendered on the bottom-left (attachments, emoji, etc.).
  final List<Widget> leadingActions;

  /// Primary send/save button rendered on the bottom-right.
  final Widget trailingAction;

  /// Borderless [InputDecoration] tailored to sit seamlessly inside [ComposerInputCard].
  static InputDecoration inputDecoration({
    required String hintText,
    Widget? prefixIcon,
  }) =>
      InputDecoration(
        hintText: hintText,
        prefixIcon: prefixIcon,
        prefixIconConstraints: prefixIcon != null
            ? const BoxConstraints(minWidth: 34, minHeight: 28)
            : null,
        filled: false,
        border: InputBorder.none,
        enabledBorder: InputBorder.none,
        focusedBorder: InputBorder.none,
        disabledBorder: InputBorder.none,
        errorBorder: InputBorder.none,
        focusedErrorBorder: InputBorder.none,
        isDense: true,
        contentPadding: EdgeInsets.fromLTRB(prefixIcon != null ? 2 : 14, 10, 14, 4),
      );

  @override
  State<ComposerInputCard> createState() => _ComposerInputCardState();
}

class _ComposerInputCardState extends State<ComposerInputCard> {
  bool _hasFocus = false;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final bg = Theme.of(context).brightness == Brightness.dark
        ? cs.surfaceContainerHighest.withValues(alpha: 0.42)
        : cs.surface;

    return Focus(
      canRequestFocus: false,
      skipTraversal: true,
      onFocusChange: (focused) {
        if (_hasFocus != focused) {
          setState(() => _hasFocus = focused);
        }
      },
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 140),
        decoration: BoxDecoration(
          color: bg,
          borderRadius: BorderRadius.circular(14),
          border: Border.all(
            color: _hasFocus
                ? cs.primary
                : cs.outlineVariant.withValues(alpha: 0.85),
            width: _hasFocus ? 1.6 : 1.0,
          ),
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            widget.textField,
            Padding(
              padding: const EdgeInsets.fromLTRB(4, 0, 6, 4),
              child: Row(
                children: [
                  ...widget.leadingActions,
                  const Spacer(),
                  widget.trailingAction,
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}
