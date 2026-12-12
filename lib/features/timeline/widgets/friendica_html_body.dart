// SPDX-License-Identifier: AGPL-3.0-or-later

import 'package:cached_network_image/cached_network_image.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_widget_from_html_core/flutter_widget_from_html_core.dart';
import 'package:url_launcher/url_launcher.dart';

/// Native Flutter widget renderer for Friendica's rich HTML (`status.friendica.content`
/// produced by `BBCode::EXTERNAL`), supporting tables, code blocks, blockquotes,
/// headings, inline images, and interactive collapsible `[spoiler]` blocks.
class FriendicaHtmlBody extends StatelessWidget {
  const FriendicaHtmlBody({
    super.key,
    required this.html,
    this.onHashtagTap,
    this.textStyle,
    this.imageHeaders,
  });

  final String html;
  final ValueChanged<String>? onHashtagTap;
  final TextStyle? textStyle;
  final Map<String, String>? imageHeaders;

  @override
  Widget build(BuildContext context) {
    final cleaned = html.trim();
    if (cleaned.isEmpty) return const SizedBox.shrink();

    final cs = Theme.of(context).colorScheme;
    final baseStyle = textStyle ?? Theme.of(context).textTheme.bodyMedium!;

    return HtmlWidget(
      cleaned,
      textStyle: baseStyle.copyWith(height: 1.45),
      onTapUrl: (url) async {
        // Detect Friendica hashtag links like `/search?tag=Friendica`
        final uri = Uri.tryParse(url);
        if (uri != null && onHashtagTap != null) {
          final tag = uri.queryParameters['tag'];
          if (tag != null && tag.isNotEmpty) {
            onHashtagTap!(tag);
            return true;
          }
        }
        if (uri != null) {
          await launchUrl(uri, mode: LaunchMode.externalApplication);
        }
        return true;
      },
      customStylesBuilder: (element) {
        switch (element.localName) {
          case 'a':
            return {
              'color': _hexColor(cs.primary),
              'text-decoration': 'none',
            };
          case 'blockquote':
            if (element.classes.contains('spoiler')) return null;
            return {
              'border-left': '3px solid ${_hexColor(cs.primary)}',
              'padding-left': '10px',
              'margin': '6px 0',
              'opacity': '0.9',
            };
          case 'pre':
          case 'code':
            return {
              'font-family': 'monospace',
              'background-color': _hexColor(cs.surfaceContainerHighest),
              'padding': '2px 5px',
            };
          case 'table':
            return {
              'border-collapse': 'collapse',
              'margin': '8px 0',
            };
          case 'th':
          case 'td':
            return {
              'border': '1px solid ${_hexColor(cs.outlineVariant)}',
              'padding': '4px 8px',
            };
          case 'hr':
            return {
              'border-top': '1px solid ${_hexColor(cs.outlineVariant)}',
              'margin': '8px 0',
            };
        }
        return null;
      },
      customWidgetBuilder: (element) {
        // Hide Friendica's web-only JS spoiler toggle spans
        if (element.classes.contains('spoiler-wrap')) {
          return const SizedBox.shrink();
        }
        // Render Friendica `[spoiler]` blockquotes as native collapsible Flutter widgets!
        if (element.localName == 'blockquote' && element.classes.contains('spoiler')) {
          return _InlineSpoilerWidget(htmlContent: element.innerHtml);
        }
        // Render inline `<img>` cleanly with optional auth headers (essential for private photo previews!)
        if (element.localName == 'img') {
          final src = element.attributes['src']?.trim() ?? '';
          if (src.startsWith('http://') || src.startsWith('https://')) {
            return Padding(
              padding: const EdgeInsets.symmetric(vertical: 6),
              child: ClipRRect(
                borderRadius: BorderRadius.circular(10),
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxHeight: 340),
                  child: CachedNetworkImage(
                    imageUrl: src,
                    httpHeaders: imageHeaders,
                    fit: BoxFit.contain,
                    fadeInDuration: Duration.zero,
                    fadeOutDuration: Duration.zero,
                    placeholder: (_, _) => Container(
                      height: 120,
                      color: cs.surfaceContainerHighest,
                      child: const Center(child: CircularProgressIndicator(strokeWidth: 2)),
                    ),
                    errorWidget: (_, _, _) => Container(
                      padding: const EdgeInsets.all(12),
                      color: cs.surfaceContainerHighest,
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          const Icon(Icons.broken_image_outlined, size: 18),
                          const SizedBox(width: 6),
                          Flexible(
                            child: Text(src, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 11)),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            );
          }
        }
        return null;
      },
    );
  }

  static String _hexColor(Color c) {
    final r = (c.r * 255).round().toRadixString(16).padLeft(2, '0');
    final g = (c.g * 255).round().toRadixString(16).padLeft(2, '0');
    final b = (c.b * 255).round().toRadixString(16).padLeft(2, '0');
    return '#$r$g$b';
  }
}

class _InlineSpoilerWidget extends StatefulWidget {
  const _InlineSpoilerWidget({required this.htmlContent});
  final String htmlContent;

  @override
  State<_InlineSpoilerWidget> createState() => _InlineSpoilerWidgetState();
}

class _InlineSpoilerWidgetState extends State<_InlineSpoilerWidget> {
  bool _open = false;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Container(
      margin: const EdgeInsets.symmetric(vertical: 6),
      decoration: BoxDecoration(
        color: cs.surfaceContainerHighest.withValues(alpha: 0.6),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: cs.outlineVariant),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          InkWell(
            borderRadius: BorderRadius.circular(8),
            onTap: () => setState(() => _open = !_open),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
              child: Row(
                children: [
                  Icon(
                    _open ? Icons.expand_less : Icons.expand_more,
                    size: 18,
                    color: cs.primary,
                  ),
                  const SizedBox(width: 6),
                  Text(
                    _open ? 'Spoiler ausblenden' : 'Spoiler anzeigen',
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                      color: cs.primary,
                    ),
                  ),
                ],
              ),
            ),
          ),
          if (_open)
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 0, 12, 10),
              child: FriendicaHtmlBody(html: widget.htmlContent),
            ),
        ],
      ),
    );
  }
}
