// SPDX-License-Identifier: AGPL-3.0-or-later

import 'package:flutter/gestures.dart';
import 'package:material_ui/material_ui.dart';
import 'package:url_launcher/url_launcher.dart';

enum XmppInlineKind { plain, bold, italic, strike, code, link }

class XmppStyledSpan {
  const XmppStyledSpan(this.kind, this.text);

  final XmppInlineKind kind;
  final String text;
}

enum XmppBlockKind { paragraph, quote, codeBlock }

class XmppStyledBlock {
  const XmppStyledBlock({
    required this.kind,
    this.text = '',
    this.spans = const [],
    this.quoteDepth = 0,
  });

  final XmppBlockKind kind;
  final String text;
  final List<XmppStyledSpan> spans;
  final int quoteDepth;
}

/// Pure-Dart XEP-0393 (Message Styling) parser & Flutter renderer compatible with
/// Conversations, Dino, and Gajim (`*bold*`, `_italic_`, `~strike~`, `` `code` ``,
/// fenced ```code blocks```, `> blockquotes`, and clickable URLs).
class XmppMessageStyling {
  static final _urlRegex = RegExp(
    r'https?://[^\s<>"]+',
    caseSensitive: false,
  );

  /// Parses raw XMPP message body into XEP-0393 blocks.
  static List<XmppStyledBlock> parseBlocks(String input) {
    final normalized = input.replaceAll('\r\n', '\n');
    final lines = normalized.split('\n');
    final blocks = <XmppStyledBlock>[];

    int i = 0;
    while (i < lines.length) {
      final line = lines[i];

      // 1. Fenced preformatted code block (``` ... ```)
      if (line.trimLeft().startsWith('```')) {
        final trimmed = line.trimLeft();
        // Single-line ```code``` shorthand
        if (trimmed.length > 6 && trimmed.endsWith('```')) {
          final inner = trimmed.substring(3, trimmed.length - 3);
          blocks.add(XmppStyledBlock(kind: XmppBlockKind.codeBlock, text: inner));
          i++;
          continue;
        }
        final codeLines = <String>[];
        i++;
        while (i < lines.length && !lines[i].trimLeft().startsWith('```')) {
          codeLines.add(lines[i]);
          i++;
        }
        if (i < lines.length && lines[i].trimLeft().startsWith('```')) {
          i++; // consume closing fence
        }
        blocks.add(XmppStyledBlock(kind: XmppBlockKind.codeBlock, text: codeLines.join('\n')));
        continue;
      }

      // 2. Blockquote lines starting with `>` (XEP-0393 §4.1.1)
      if (line.startsWith('>')) {
        final quoteLines = <String>[];
        var depth = 0;
        while (i < lines.length && lines[i].startsWith('>')) {
          final rawQ = lines[i];
          var d = 0;
          var pos = 0;
          while (pos < rawQ.length && rawQ[pos] == '>') {
            d++;
            pos++;
            if (pos < rawQ.length && rawQ[pos] == ' ') pos++;
          }
          if (depth == 0) depth = d;
          quoteLines.add(rawQ.substring(pos));
          i++;
        }
        final joined = quoteLines.join('\n');
        blocks.add(
          XmppStyledBlock(
            kind: XmppBlockKind.quote,
            text: joined,
            spans: parseInline(joined),
            quoteDepth: depth.clamp(1, 3),
          ),
        );
        continue;
      }

      // 3. Regular paragraph lines (grouped until next block boundary)
      final paraLines = <String>[];
      while (i < lines.length &&
          !lines[i].startsWith('>') &&
          !lines[i].trimLeft().startsWith('```')) {
        paraLines.add(lines[i]);
        i++;
      }
      final joined = paraLines.join('\n');
      if (joined.isNotEmpty) {
        blocks.add(
          XmppStyledBlock(
            kind: XmppBlockKind.paragraph,
            text: joined,
            spans: parseInline(joined),
          ),
        );
      }
    }

    return blocks;
  }

  /// Parses inline XEP-0393 spans (`*bold*`, `_italic_`, `~strike~`, `` `code` ``)
  /// while keeping URLs intact so underscores/tildes inside URLs are never broken.
  static List<XmppStyledSpan> parseInline(String text) {
    if (text.isEmpty) return const [];
    final out = <XmppStyledSpan>[];

    // First split around URLs so URLs are never parsed for `_`, `~`, `*`, `` ` ``.
    int cursor = 0;
    for (final m in _urlRegex.allMatches(text)) {
      if (m.start > cursor) {
        _parseInlineSegment(text.substring(cursor, m.start), out);
      }
      var url = m.group(0)!;
      var trailing = '';
      // Strip common sentence-ending punctuation from URLs (.,;:!?) unless balanced parens
      while (url.isNotEmpty && '.,;:!?'.contains(url[url.length - 1])) {
        trailing = '${url[url.length - 1]}$trailing';
        url = url.substring(0, url.length - 1);
      }
      if (url.isNotEmpty) {
        out.add(XmppStyledSpan(XmppInlineKind.link, url));
      }
      if (trailing.isNotEmpty) {
        _parseInlineSegment(trailing, out);
      }
      cursor = m.end;
    }
    if (cursor < text.length) {
      _parseInlineSegment(text.substring(cursor), out);
    }
    return out;
  }

  static void _parseInlineSegment(String text, List<XmppStyledSpan> out) {
    final buf = StringBuffer();
    void flushPlain() {
      if (buf.isNotEmpty) {
        out.add(XmppStyledSpan(XmppInlineKind.plain, buf.toString()));
        buf.clear();
      }
    }

    int i = 0;
    while (i < text.length) {
      final ch = text[i];
      final kind = switch (ch) {
        '*' => XmppInlineKind.bold,
        '_' => XmppInlineKind.italic,
        '~' => XmppInlineKind.strike,
        '`' => XmppInlineKind.code,
        _ => null,
      };

      if (kind != null && _isValidOpeningBoundary(text, i)) {
        final closeIdx = _findClosingDirective(text, i + 1, ch);
        if (closeIdx > i + 1) {
          flushPlain();
          out.add(XmppStyledSpan(kind, text.substring(i + 1, closeIdx)));
          i = closeIdx + 1;
          continue;
        }
      }
      buf.write(ch);
      i++;
    }
    flushPlain();
  }

  /// Per XEP-0393 §4.1.2, an opening directive must be preceded by start-of-string,
  /// whitespace, or opening punctuation, and NOT followed immediately by whitespace.
  static bool _isValidOpeningBoundary(String text, int index) {
    if (index + 1 >= text.length) return false;
    final next = text[index + 1];
    if (next == ' ' || next == '\t' || next == '\n' || next == text[index]) {
      return false;
    }
    if (index == 0) return true;
    final prev = text[index - 1];
    return prev == ' ' ||
        prev == '\t' ||
        prev == '\n' ||
        prev == '(' ||
        prev == '[' ||
        prev == '{' ||
        prev == '"' ||
        prev == "'" ||
        prev == '„' ||
        prev == '«';
  }

  static int _findClosingDirective(String text, int start, String directive) {
    for (int j = start; j < text.length; j++) {
      final c = text[j];
      if (c == '\n') return -1; // Inline spans never cross newlines in XEP-0393
      if (c == directive) {
        // Closing directive cannot be preceded by whitespace
        if (text[j - 1] == ' ' || text[j - 1] == '\t') continue;
        // Closing directive must be followed by end-of-text, whitespace, or punctuation
        if (j + 1 >= text.length) return j;
        final after = text[j + 1];
        if (after == ' ' ||
            after == '\t' ||
            after == '\n' ||
            '.,;:!?)]}"\'“»'.contains(after)) {
          return j;
        }
      }
    }
    return -1;
  }

  /// Renders XEP-0393 styled text cleanly inside an XMPP chat bubble.
  static Widget buildWidget(
    BuildContext context,
    String body, {
    required TextStyle baseStyle,
    required bool isOutgoing,
  }) {
    final cs = Theme.of(context).colorScheme;
    final blocks = parseBlocks(body);
    if (blocks.isEmpty) {
      return SelectableText(body, style: baseStyle);
    }

    final codeBg = isOutgoing
        ? cs.onPrimary.withValues(alpha: 0.16)
        : cs.surfaceContainerHighest.withValues(alpha: 0.9);
    final quoteBorder = isOutgoing
        ? cs.onPrimary.withValues(alpha: 0.65)
        : cs.primary.withValues(alpha: 0.75);
    final quoteBg = isOutgoing
        ? cs.onPrimary.withValues(alpha: 0.10)
        : cs.surfaceContainerHighest.withValues(alpha: 0.45);
    final linkColor = isOutgoing ? cs.onPrimary : cs.primary;

    TextSpan buildSpanTree(List<XmppStyledSpan> spans) {
      return TextSpan(
        style: baseStyle,
        children: [
          for (final s in spans)
            switch (s.kind) {
              XmppInlineKind.plain => TextSpan(text: s.text),
              XmppInlineKind.bold => TextSpan(
                  text: s.text,
                  style: const TextStyle(fontWeight: FontWeight.w800),
                ),
              XmppInlineKind.italic => TextSpan(
                  text: s.text,
                  style: const TextStyle(fontStyle: FontStyle.italic),
                ),
              XmppInlineKind.strike => TextSpan(
                  text: s.text,
                  style: const TextStyle(decoration: TextDecoration.lineThrough),
                ),
              XmppInlineKind.code => TextSpan(
                  text: ' ${s.text} ',
                  style: TextStyle(
                    fontFamily: 'monospace',
                    fontSize: (baseStyle.fontSize ?? 13) - 1,
                    backgroundColor: codeBg,
                  ),
                ),
              XmppInlineKind.link => TextSpan(
                  text: s.text,
                  style: TextStyle(
                    color: linkColor,
                    decoration: TextDecoration.underline,
                    decorationColor: linkColor,
                  ),
                  recognizer: TapGestureRecognizer()
                    ..onTap = () {
                      final uri = Uri.tryParse(s.text);
                      if (uri != null) {
                        launchUrl(uri, mode: LaunchMode.externalApplication);
                      }
                    },
                ),
            },
        ],
      );
    }

    if (blocks.length == 1 && blocks.first.kind == XmppBlockKind.paragraph) {
      return SelectableText.rich(buildSpanTree(blocks.first.spans));
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        for (int idx = 0; idx < blocks.length; idx++) ...[
          if (idx > 0) const SizedBox(height: 5),
          switch (blocks[idx].kind) {
            XmppBlockKind.paragraph => SelectableText.rich(buildSpanTree(blocks[idx].spans)),
            XmppBlockKind.quote => Container(
                width: double.infinity,
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                decoration: BoxDecoration(
                  color: quoteBg,
                  borderRadius: BorderRadius.circular(6),
                  border: Border(
                    left: BorderSide(color: quoteBorder, width: 2.5),
                  ),
                ),
                child: SelectableText.rich(
                  buildSpanTree(blocks[idx].spans),
                  style: baseStyle.copyWith(
                    fontSize: (baseStyle.fontSize ?? 13) - 0.5,
                    color: baseStyle.color?.withValues(alpha: 0.88),
                  ),
                ),
              ),
            XmppBlockKind.codeBlock => Container(
                width: double.infinity,
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
                decoration: BoxDecoration(
                  color: codeBg,
                  borderRadius: BorderRadius.circular(7),
                ),
                child: SelectableText(
                  blocks[idx].text,
                  style: baseStyle.copyWith(
                    fontFamily: 'monospace',
                    fontSize: (baseStyle.fontSize ?? 13) - 1,
                    height: 1.35,
                  ),
                ),
              ),
          },
        ],
      ],
    );
  }
}
