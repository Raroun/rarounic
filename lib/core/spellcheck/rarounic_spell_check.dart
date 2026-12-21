// SPDX-License-Identifier: AGPL-3.0-or-later

import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import 'linux_hunspell_bridge.dart';

/// Privacy-first, 100% local offline spell checking for Rarounic across all platforms:
/// - **Android & iOS**: Flutter's built-in `DefaultSpellCheckService` (OS text service).
/// - **Windows**: Native Win32 COM `ISpellChecker` (`rarounic/spell_check` channel, read-only).
/// - **macOS**: Native Apple `NSSpellChecker` (`rarounic/spell_check` channel, read-only).
/// - **Linux**: System `libhunspell` via `dart:ffi` (`/usr/share/hunspell`, graceful fallback).
///
/// Automatically masks Friendica BBCode tags, `[code]` blocks, URLs, `@mentions`,
/// `!groups`, and `#hashtags` with equal-length spaces so character offsets stay exact
/// and Fediverse syntax is never underlined in red.
class RarounicSpellCheck {
  RarounicSpellCheck._();

  static final _codeBlockRegex = RegExp(r'\[code\b[^\]]*\][\s\S]*?\[/code\]', caseSensitive: false);
  static final _bbcodeTagRegex = RegExp(r'\[/?[a-zA-Z][a-zA-Z0-9_-]*(?:=[^\]]*)?\]');
  static final _urlRegex = RegExp(r'(?:https?|xmpp):[^\s\]]+', caseSensitive: false);
  static final _mentionRegex = RegExp(
    r'(?<![A-Za-z0-9._-])[@!][A-Za-z0-9._-]+(?:@[A-Za-z0-9.-]+\.[A-Za-z]{2,})?',
  );
  static final _hashtagRegex = RegExp(r'(?<![A-Za-z0-9_])#[A-Za-z0-9_\u00C0-\u024F-]+');

  static bool get isDesktopPlatform =>
      !kIsWeb && (Platform.isWindows || Platform.isLinux || Platform.isMacOS);

  /// Replaces BBCode tags, `[code]` blocks, URLs, `@mentions`, `!groups`, and
  /// `#hashtags` with spaces of the exact same UTF-16 length so downstream OS
  /// spell checkers return accurate offsets without flagging Fediverse syntax.
  static ({String masked, List<TextRange> ignoredRanges}) maskIgnoredTokens(String text) {
    if (text.isEmpty) {
      return (masked: '', ignoredRanges: const []);
    }
    final units = text.codeUnits.toList(growable: false);
    final ignored = <TextRange>[];

    void maskMatches(RegExp re) {
      for (final m in re.allMatches(text)) {
        if (m.start >= m.end) continue;
        ignored.add(TextRange(start: m.start, end: m.end));
        for (var i = m.start; i < m.end; i++) {
          // Preserve newlines so sentence boundaries stay intact.
          if (units[i] != 0x0A && units[i] != 0x0D) {
            units[i] = 0x20;
          }
        }
      }
    }

    maskMatches(_codeBlockRegex);
    maskMatches(_bbcodeTagRegex);
    maskMatches(_urlRegex);
    maskMatches(_mentionRegex);
    maskMatches(_hashtagRegex);

    return (
      masked: String.fromCharCodes(units),
      ignoredRanges: ignored,
    );
  }

  static bool _overlapsIgnored(TextRange range, List<TextRange> ignoredRanges) {
    for (final ig in ignoredRanges) {
      if (range.start < ig.end && range.end > ig.start) return true;
    }
    return false;
  }

  /// Returns a [SpellCheckConfiguration] for `TextField`, or disabled if [enabled] is `false`.
  static SpellCheckConfiguration configuration(
    BuildContext context, {
    required bool enabled,
  }) {
    if (!enabled || kIsWeb) {
      return const SpellCheckConfiguration.disabled();
    }

    final cs = Theme.of(context).colorScheme;
    return SpellCheckConfiguration(
      spellCheckService: RarounicSpellCheckService.instance,
      misspelledTextStyle: TextStyle(
        decoration: TextDecoration.underline,
        decorationColor: cs.error,
        decorationStyle: TextDecorationStyle.wavy,
        decorationThickness: 1.6,
      ),
      spellCheckSuggestionsToolbarBuilder: (ctx, editableTextState) {
        return SpellCheckSuggestionsToolbar.editableText(
          editableTextState: editableTextState,
        );
      },
    );
  }

  /// Desktop-aware right-click context menu builder that prepends spelling
  /// suggestions whenever the user right-clicks a misspelled word, while keeping
  /// standard Cut / Copy / Paste / Select All actions intact.
  static Widget contextMenuBuilder(
    BuildContext context,
    EditableTextState editableTextState,
  ) {
    final items = List<ContextMenuButtonItem>.from(editableTextState.contextMenuButtonItems);

    if (isDesktopPlatform) {
      final value = editableTextState.currentTextEditingValue;
      final cursor = value.selection.baseOffset;
      if (cursor >= 0 && cursor <= value.text.length) {
        final span = editableTextState.findSuggestionSpanAtCursorIndex(cursor) ??
            RarounicSpellCheckService.instance.findSpanAt(value.text, cursor);

        if (span != null && span.suggestions.isNotEmpty) {
          final suggestionItems = span.suggestions.take(5).map((suggestion) {
            return ContextMenuButtonItem(
              label: suggestion,
              onPressed: () {
                ContextMenuController.removeAny();
                final current = editableTextState.currentTextEditingValue;
                if (span.range.start >= 0 && span.range.end <= current.text.length) {
                  final replaced = current.text.replaceRange(
                    span.range.start,
                    span.range.end,
                    suggestion,
                  );
                  editableTextState.userUpdateTextEditingValue(
                    TextEditingValue(
                      text: replaced,
                      selection: TextSelection.collapsed(
                        offset: span.range.start + suggestion.length,
                      ),
                    ),
                    SelectionChangedCause.toolbar,
                  );
                }
              },
            );
          }).toList();
          items.insertAll(0, suggestionItems);
        }
      }
    }

    return AdaptiveTextSelectionToolbar.buttonItems(
      anchors: editableTextState.contextMenuAnchors,
      buttonItems: items,
    );
  }
}

class RarounicSpellCheckService implements SpellCheckService {
  RarounicSpellCheckService._();
  static final RarounicSpellCheckService instance = RarounicSpellCheckService._();

  static const _channel = MethodChannel('rarounic/spell_check');
  final DefaultSpellCheckService _mobileFallback = DefaultSpellCheckService();

  String _lastText = '';
  String _lastLocale = '';
  List<SuggestionSpan> _lastSpans = const [];

  SuggestionSpan? findSpanAt(String text, int cursorOffset) {
    if (text != _lastText) return null;
    for (final span in _lastSpans) {
      if (cursorOffset >= span.range.start && cursorOffset <= span.range.end) {
        return span;
      }
    }
    return null;
  }

  @override
  Future<List<SuggestionSpan>?> fetchSpellCheckSuggestions(
    Locale locale,
    String text,
  ) async {
    if (text.trim().isEmpty) {
      _lastText = text;
      _lastSpans = const [];
      return const [];
    }

    final localeTag = locale.toLanguageTag();
    if (text == _lastText && localeTag == _lastLocale) {
      return _lastSpans;
    }

    final maskedResult = RarounicSpellCheck.maskIgnoredTokens(text);
    if (maskedResult.masked.trim().isEmpty) {
      _lastText = text;
      _lastLocale = localeTag;
      _lastSpans = const [];
      return const [];
    }

    List<SuggestionSpan>? rawSpans;
    try {
      if (!kIsWeb && (Platform.isWindows || Platform.isMacOS)) {
        final raw = await _channel.invokeListMethod<dynamic>(
          'checkText',
          <String, dynamic>{
            'text': maskedResult.masked,
            'locale': localeTag,
          },
        );
        rawSpans = _parseChannelSpans(raw, text.length);
      } else if (!kIsWeb && Platform.isLinux) {
        rawSpans = LinuxHunspellBridge.instance.checkText(
          maskedResult.masked,
          localeTag: localeTag,
        );
      } else if (!kIsWeb && (Platform.isAndroid || Platform.isIOS)) {
        rawSpans = await _mobileFallback.fetchSpellCheckSuggestions(
          locale,
          maskedResult.masked,
        );
      }
    } catch (_) {
      return null;
    }

    if (rawSpans == null) return null;

    final filtered = rawSpans.where((span) {
      if (span.range.start < 0 ||
          span.range.end > text.length ||
          span.range.start >= span.range.end) {
        return false;
      }
      return !RarounicSpellCheck._overlapsIgnored(span.range, maskedResult.ignoredRanges);
    }).toList(growable: false);

    _lastText = text;
    _lastLocale = localeTag;
    _lastSpans = filtered;
    return filtered;
  }

  static List<SuggestionSpan> _parseChannelSpans(List<dynamic>? raw, int maxLen) {
    if (raw == null || raw.isEmpty) return const [];
    final out = <SuggestionSpan>[];
    for (final item in raw) {
      if (item is! Map) continue;
      final start = (item['start'] as num?)?.toInt();
      final end = (item['end'] as num?)?.toInt();
      if (start == null || end == null || start < 0 || end > maxLen || start >= end) {
        continue;
      }
      final rawSugg = item['suggestions'];
      final suggestions = rawSugg is List
          ? rawSugg.map((e) => e.toString()).where((s) => s.isNotEmpty).toList()
          : const <String>[];
      out.add(SuggestionSpan(TextRange(start: start, end: end), suggestions));
    }
    return out;
  }
}
