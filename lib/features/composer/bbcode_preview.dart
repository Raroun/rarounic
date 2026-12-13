// SPDX-License-Identifier: AGPL-3.0-or-later

/// Local zero-latency converter from Friendica BBCode + Markdown to HTML
/// compatible with `FriendicaHtmlBody` (including `<blockquote class="spoiler">`,
/// inline `[img]`, tables, quotes, code blocks, headings, links & hashtags).
class FriendicaBbcodePreview {
  static String toHtml(String input) {
    if (input.trim().isEmpty) return '';

    // 1. Extract [code]...[/code] blocks first so inner tags stay literal
    final codePlaceholders = <String>[];
    var text = input.replaceAllMapped(
      RegExp(r'\[code(?:=[^\]]*)?\]([\s\S]*?)\[/code\]', caseSensitive: false),
      (m) {
        final raw = (m.group(1) ?? '').replaceFirst(RegExp(r'^\r?\n'), '').replaceFirst(RegExp(r'\r?\n$'), '');
        final escaped = _escapeHtml(raw);
        final idx = codePlaceholders.length;
        codePlaceholders.add('<pre><code>$escaped</code></pre>');
        return '\u0000CODEBLOCK_$idx\u0000';
      },
    );

    // Also handle Markdown fenced code blocks ```...```
    text = text.replaceAllMapped(
      RegExp(r'```[^\n]*\n([\s\S]*?)```'),
      (m) {
        final escaped = _escapeHtml(m.group(1) ?? '');
        final idx = codePlaceholders.length;
        codePlaceholders.add('<pre><code>$escaped</code></pre>');
        return '\u0000CODEBLOCK_$idx\u0000';
      },
    );

    // 2. Escape raw HTML so preview is safe
    text = _escapeHtml(text);

    // 3. Linked inline images (Friendica clickable Lightbox BBCode):
    //    `[url=FULL][img=PREVIEW]alt[/img][/url]` and `[url=FULL][img]PREVIEW[/img][/url]`
    //    Handled before standalone `[img]`/`[url]` so `<p>` never nests inside `<a>`.
    text = text.replaceAllMapped(
      RegExp(
        r'\[url=([^\]]+)\]\s*\[img=(https?://[^\]]+)\]([^\[]*)\[/img\]\s*\[/url\]',
        caseSensitive: false,
      ),
      (m) {
        final href = (m.group(1) ?? '').trim();
        final src = (m.group(2) ?? '').trim();
        final alt = (m.group(3) ?? '').trim();
        if (src.isEmpty) return '';
        final altAttr = alt.isNotEmpty ? ' alt="$alt" title="$alt"' : '';
        return '<p><a href="$href"><img src="$src"$altAttr /></a></p>';
      },
    );
    text = text.replaceAllMapped(
      RegExp(
        r'\[url=([^\]]+)\]\s*\[img(?:=\d*x\d*)?\]([^\[]+?)\[/img\]\s*\[/url\]',
        caseSensitive: false,
      ),
      (m) {
        final href = (m.group(1) ?? '').trim();
        final src = (m.group(2) ?? '').trim();
        if (src.isEmpty) return '';
        return '<p><a href="$href"><img src="$src" /></a></p>';
      },
    );

    // 3b. Standalone inline images: `[img=URL]alt[/img]`, `[img=WxH]url[/img]`, `[img]url[/img]`
    text = text.replaceAllMapped(
      RegExp(r'\[img=(https?://[^\]]+)\]([^\[]*)\[/img\]', caseSensitive: false),
      (m) {
        final src = (m.group(1) ?? '').trim();
        final alt = (m.group(2) ?? '').trim();
        if (src.isEmpty) return '';
        final altAttr = alt.isNotEmpty ? ' alt="$alt" title="$alt"' : '';
        return '<p><img src="$src"$altAttr /></p>';
      },
    );
    text = text.replaceAllMapped(
      RegExp(r'\[img(?:=[^\]]*)?\]([^\[]+?)\[/img\]', caseSensitive: false),
      (m) {
        final rawUrl = (m.group(1) ?? '').trim();
        if (rawUrl.isEmpty) return '';
        return '<p><img src="$rawUrl" /></p>';
      },
    );

    // 4. Links: [url=href]label[/url] and [url]href[/url]
    text = text.replaceAllMapped(
      RegExp(r'\[url=([^\]]+)\]([\s\S]*?)\[/url\]', caseSensitive: false),
      (m) => '<a href="${(m.group(1) ?? '').trim()}">${m.group(2) ?? ''}</a>',
    );
    text = text.replaceAllMapped(
      RegExp(r'\[url\]([^\[]+?)\[/url\]', caseSensitive: false),
      (m) {
        final u = (m.group(1) ?? '').trim();
        return '<a href="$u">$u</a>';
      },
    );

    // 5. Spoilers (Friendica native `<blockquote class="spoiler">`)
    text = text.replaceAllMapped(
      RegExp(r'\[spoiler(?:=([^\]]*))?\]([\s\S]*?)\[/spoiler\]', caseSensitive: false),
      (m) {
        final label = (m.group(1) ?? '').trim();
        final body = m.group(2) ?? '';
        final header = label.isNotEmpty ? '<p><strong>$label</strong></p>' : '';
        return '<blockquote class="spoiler">$header$body</blockquote>';
      },
    );

    // 6. Quotes: [quote=Author]...[/quote] and [quote]...[/quote]
    text = text.replaceAllMapped(
      RegExp(r'\[quote=([^\]]+)\]([\s\S]*?)\[/quote\]', caseSensitive: false),
      (m) => '<blockquote><p><strong>${(m.group(1) ?? '').trim()}:</strong></p>${m.group(2) ?? ''}</blockquote>',
    );
    text = text.replaceAllMapped(
      RegExp(r'\[quote\]([\s\S]*?)\[/quote\]', caseSensitive: false),
      (m) => '<blockquote>${m.group(1) ?? ''}</blockquote>',
    );

    // 7. Basic inline & block BBCode tags
    text = text.replaceAllMapped(
      RegExp(r'\[b\]([\s\S]*?)\[/b\]', caseSensitive: false),
      (m) => '<strong>${m.group(1)}</strong>',
    );
    text = text.replaceAllMapped(
      RegExp(r'\[i\]([\s\S]*?)\[/i\]', caseSensitive: false),
      (m) => '<em>${m.group(1)}</em>',
    );
    text = text.replaceAllMapped(
      RegExp(r'\[u\]([\s\S]*?)\[/u\]', caseSensitive: false),
      (m) => '<u>${m.group(1)}</u>',
    );
    text = text.replaceAllMapped(
      RegExp(r'\[s\]([\s\S]*?)\[/s\]', caseSensitive: false),
      (m) => '<s>${m.group(1)}</s>',
    );
    for (int h = 1; h <= 6; h++) {
      text = text.replaceAllMapped(
        RegExp('\\[h$h\\]([\\s\\S]*?)\\[/h$h\\]', caseSensitive: false),
        (m) => '<h$h>${m.group(1)}</h$h>',
      );
    }
    text = text.replaceAllMapped(
      RegExp(r'\[color=([#a-zA-Z0-9]+)\]([\s\S]*?)\[/color\]', caseSensitive: false),
      (m) => '<span style="color:${m.group(1)}">${m.group(2)}</span>',
    );
    text = text.replaceAll(RegExp(r'\[hr\s*/?\]', caseSensitive: false), '<hr/>');

    // Tables & lists
    for (final tag in ['table', 'tr', 'th', 'td', 'ul', 'ol', 'li']) {
      text = text
          .replaceAll(RegExp('\\[$tag\\]', caseSensitive: false), '<$tag>')
          .replaceAll(RegExp('\\[/$tag\\]', caseSensitive: false), '</$tag>');
    }

    // 8. Lightweight Markdown support (matching Friendica's Markdown/BBCode hybrid)
    text = text.replaceAllMapped(
      RegExp(r'`([^`\n]+)`'),
      (m) => '<code>${m.group(1)}</code>',
    );
    text = text.replaceAllMapped(
      RegExp(r'\*\*([^\*\n]+)\*\*'),
      (m) => '<strong>${m.group(1)}</strong>',
    );
    text = text.replaceAllMapped(
      RegExp(r'(?<!\*)\*([^\*\n]+)\*(?!\*)'),
      (m) => '<em>${m.group(1)}</em>',
    );

    // Line-level Markdown headings & blockquotes
    final lines = text.split('\n');
    final processedLines = <String>[];
    for (final line in lines) {
      final hMatch = RegExp(r'^(#{1,4})\s+(.+)$').firstMatch(line);
      if (hMatch != null) {
        final lvl = hMatch.group(1)!.length;
        processedLines.add('<h$lvl>${hMatch.group(2)}</h$lvl>');
      } else if (line.startsWith('&gt; ')) {
        processedLines.add('<blockquote>${line.substring(5)}</blockquote>');
      } else {
        processedLines.add(line);
      }
    }
    text = processedLines.join('<br/>');

    // Clean excessive <br/> around block elements
    text = text
        .replaceAllMapped(
          RegExp(r'(<br/>)+(<(?:p|pre|blockquote|table|ul|ol|h[1-6]|hr))'),
          (m) => m.group(2)!,
        )
        .replaceAllMapped(
          RegExp(r'(</(?:p|pre|blockquote|table|ul|ol|h[1-6])>|<hr/>)(<br/>)+'),
          (m) => m.group(1)!,
        );

    // 9. Highlight #hashtags (avoiding HTML entities / URLs)
    text = text.replaceAllMapped(
      RegExp(r'(^|[\s>])#([A-Za-zÄÖÜäöüß0-9_]{2,})'),
      (m) => '${m.group(1)}<a href="#tag-${m.group(2)}">#${m.group(2)}</a>',
    );

    // 10. Restore code block placeholders
    for (int i = 0; i < codePlaceholders.length; i++) {
      text = text.replaceAll('\u0000CODEBLOCK_$i\u0000', codePlaceholders[i]);
    }

    return text;
  }

  /// Extracts unique `#hashtag` names from raw composer text for preview pills.
  static List<String> extractHashtags(String input) {
    final matches = RegExp(r'(?:^|\s)#([A-Za-zÄÖÜäöüß0-9_]{2,})').allMatches(input);
    final seen = <String>{};
    final out = <String>[];
    for (final m in matches) {
      final tag = m.group(1) ?? '';
      if (tag.isNotEmpty && seen.add(tag.toLowerCase())) {
        out.add(tag);
      }
    }
    return out;
  }

  static String _escapeHtml(String s) => s
      .replaceAll('&', '&amp;')
      .replaceAll('<', '&lt;')
      .replaceAll('>', '&gt;')
      .replaceAll('"', '&quot;');
}
