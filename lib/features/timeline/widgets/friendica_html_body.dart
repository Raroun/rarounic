// SPDX-License-Identifier: AGPL-3.0-or-later

import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter/gestures.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_widget_from_html_core/flutter_widget_from_html_core.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../../core/l10n/app_l10n.dart';

/// Native Flutter widget renderer for Friendica's rich HTML (`status.friendica.content`
/// produced by `BBCode::EXTERNAL`), supporting tables, code blocks, blockquotes,
/// headings, inline images, and interactive collapsible `[spoiler]` blocks.
class FriendicaHtmlBody extends StatefulWidget {
  const FriendicaHtmlBody({
    super.key,
    required this.html,
    this.onHashtagTap,
    this.onBodyTap,
    this.textStyle,
    this.imageHeaders,
    this.linkColor,
    this.livePreview = false,
    this.selectable = true,
  });

  final String html;
  final ValueChanged<String>? onHashtagTap;

  /// Optional callback fired on a single short primary click/tap on plain body
  /// text — even when [selectable] wraps the body in a [SelectionArea] (which
  /// normally swallows taps in the gesture arena before an outer `InkWell` sees them).
  /// Drag-to-select, right-click, long-press, active selection clearing, and
  /// inner links/images/spoilers never trigger [onBodyTap].
  final VoidCallback? onBodyTap;

  final TextStyle? textStyle;
  final Map<String, String>? imageHeaders;
  final Color? linkColor;
  final bool livePreview;
  final bool selectable;

  @override
  State<FriendicaHtmlBody> createState() => _FriendicaHtmlBodyState();
}

class _FriendicaHtmlBodyState extends State<FriendicaHtmlBody> {
  Offset? _downPos;
  DateTime? _downTime;
  bool _primaryDown = false;
  bool _moved = false;
  bool _hadSelectionAtDown = false;
  bool _hasSelection = false;
  bool _innerInteractiveTapped = false;

  void _markInnerInteractiveTap() {
    _innerInteractiveTapped = true;
  }

  @override
  Widget build(BuildContext context) {
    final cleaned = widget.html.trim();
    if (cleaned.isEmpty) return const SizedBox.shrink();

    final cs = Theme.of(context).colorScheme;
    final baseStyle = widget.textStyle ?? Theme.of(context).textTheme.bodyMedium!;

    final htmlWidget = HtmlWidget(
      cleaned,
      buildAsync: widget.livePreview ? false : null,
      enableCaching: widget.livePreview ? false : null,
      textStyle: baseStyle.copyWith(height: 1.45),
      onTapUrl: (url) async {
        _markInnerInteractiveTap();
        // Detect Friendica hashtag links like `/search?tag=Friendica`
        final uri = Uri.tryParse(url);
        if (uri != null && widget.onHashtagTap != null) {
          final tag = uri.queryParameters['tag'];
          if (tag != null && tag.isNotEmpty) {
            widget.onHashtagTap!(tag);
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
              'color': _hexColor(widget.linkColor ?? cs.primary),
              'text-decoration': widget.linkColor != null ? 'underline' : 'none',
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
          return _InlineSpoilerWidget(
            htmlContent: element.innerHtml,
            onInteractiveTap: _markInnerInteractiveTap,
          );
        }
        // Render clickable linked inline images (`<a href="..."><img src="..." /></a>`)
        // with our native fullscreen zoomable Lightbox when `href` targets an image!
        if (element.localName == 'a' &&
            element.children.length == 1 &&
            element.children.first.localName == 'img' &&
            element.text.trim().isEmpty) {
          final imgEl = element.children.first;
          final src = imgEl.attributes['src']?.trim() ?? '';
          final href = element.attributes['href']?.trim() ?? '';
          final alt = (imgEl.attributes['alt'] ?? imgEl.attributes['title'] ?? '').trim();
          if (src.startsWith('http://') || src.startsWith('https://')) {
            final fullUrl = _resolveLightboxImageUrl(href: href, imgSrc: src);
            return _buildInlineImage(
              context: context,
              cs: cs,
              previewUrl: src,
              lightboxUrl: fullUrl,
              externalHref: fullUrl == null && href.isNotEmpty ? href : null,
              altText: alt,
            );
          }
        }
        // Render standalone inline `<img>` cleanly with optional auth headers & fullscreen lightbox
        if (element.localName == 'img') {
          final src = element.attributes['src']?.trim() ?? '';
          final alt = (element.attributes['alt'] ?? element.attributes['title'] ?? '').trim();
          if (src.startsWith('http://') || src.startsWith('https://')) {
            return _buildInlineImage(
              context: context,
              cs: cs,
              previewUrl: src,
              lightboxUrl: src,
              altText: alt,
            );
          }
        }
        return null;
      },
    );
    if (!widget.selectable || widget.livePreview) return htmlWidget;

    final selectableWidget = SelectionArea(
      onSelectionChanged: (content) {
        _hasSelection = content != null && content.plainText.isNotEmpty;
      },
      child: htmlWidget,
    );

    if (widget.onBodyTap == null) return selectableWidget;

    return Listener(
      behavior: HitTestBehavior.translucent,
      onPointerDown: (e) {
        _innerInteractiveTapped = false;
        _primaryDown =
            (e.kind == PointerDeviceKind.touch) || (e.buttons == kPrimaryMouseButton);
        _downPos = e.position;
        _downTime = DateTime.now();
        _moved = false;
        _hadSelectionAtDown = _hasSelection;
      },
      onPointerMove: (e) {
        if (!_primaryDown || _downPos == null) return;
        if ((e.position - _downPos!).distance > 6.0) {
          _moved = true;
        }
      },
      onPointerCancel: (_) {
        _primaryDown = false;
      },
      onPointerUp: (e) {
        final shouldCheckTap = _primaryDown &&
            !_moved &&
            !_hadSelectionAtDown &&
            _downTime != null &&
            DateTime.now().difference(_downTime!).inMilliseconds < 450;
        _primaryDown = false;
        if (!shouldCheckTap) return;
        // Run after synchronous gesture callbacks (links, inline images, spoilers,
        // or SelectionArea double-tap word selection) have resolved.
        Future.microtask(() {
          if (!mounted) return;
          if (_innerInteractiveTapped || _hasSelection) return;
          widget.onBodyTap?.call();
        });
      },
      child: selectableWidget,
    );
  }

  /// Resolves the full-resolution image URL when an `<a>` wraps an inline `<img>`.
  /// Returns `null` if `href` points to a regular webpage (not an image/photo page).
  static String? _resolveLightboxImageUrl({
    required String href,
    required String imgSrc,
  }) {
    if (href.isEmpty) return imgSrc;
    final lower = href.toLowerCase();
    final isDirectImage = lower.contains('/photo/') ||
        lower.contains('/proxy/') ||
        RegExp(r'\.(?:png|jpe?g|gif|webp|avif|bmp)(?:[?#]|$)').hasMatch(lower);
    if (isDirectImage) return href;

    // Friendica photo page link (`/photos/<nick>/image/<resource-id>`) wrapping `/photo/<id>-1.ext`
    if (RegExp(r'/photos/[^/]+/image/', caseSensitive: false).hasMatch(href)) {
      final upgraded = imgSrc.replaceFirstMapped(
        RegExp(r'(/photo/[^/?#]+)-[12](\.[a-z0-9]+)', caseSensitive: false),
        (m) => '${m.group(1)}-0${m.group(2)}',
      );
      return upgraded;
    }

    return null;
  }

  Widget _buildInlineImage({
    required BuildContext context,
    required ColorScheme cs,
    required String previewUrl,
    required String? lightboxUrl,
    String? externalHref,
    String altText = '',
  }) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 6),
      child: Align(
        alignment: Alignment.centerLeft,
        child: MouseRegion(
          cursor: SystemMouseCursors.click,
          child: GestureDetector(
            onTap: () {
              _markInnerInteractiveTap();
              if (lightboxUrl != null) {
                _openImageLightbox(context, lightboxUrl, altText: altText);
              } else if (externalHref != null) {
                final uri = Uri.tryParse(externalHref);
                if (uri != null) {
                  launchUrl(uri, mode: LaunchMode.externalApplication);
                }
              }
            },
            child: ClipRRect(
              borderRadius: BorderRadius.circular(10),
              child: Stack(
                children: [
                  ConstrainedBox(
                    constraints: const BoxConstraints(maxHeight: 340),
                    child: CachedNetworkImage(
                      imageUrl: previewUrl,
                      httpHeaders: widget.imageHeaders,
                      fit: BoxFit.contain,
                      fadeInDuration: Duration.zero,
                      fadeOutDuration: Duration.zero,
                      placeholder: (_, _) => Container(
                        height: 120,
                        width: 180,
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
                              child: Text(
                                previewUrl,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(fontSize: 11),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                  if (lightboxUrl != null)
                    Positioned(
                      right: 8,
                      bottom: 8,
                      child: Container(
                        padding: const EdgeInsets.all(5),
                        decoration: BoxDecoration(
                          color: Colors.black.withValues(alpha: 0.55),
                          borderRadius: BorderRadius.circular(8),
                        ),
                        child: const Icon(
                          Icons.zoom_in_rounded,
                          size: 16,
                          color: Colors.white,
                        ),
                      ),
                    ),
                  if (altText.isNotEmpty)
                    Positioned(
                      left: 8,
                      bottom: 8,
                      child: Container(
                        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                        decoration: BoxDecoration(
                          color: Colors.black.withValues(alpha: 0.65),
                          borderRadius: BorderRadius.circular(4),
                        ),
                        child: const Text(
                          'ALT',
                          style: TextStyle(
                            color: Colors.white,
                            fontSize: 10,
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  void _openImageLightbox(BuildContext context, String imageUrl, {String altText = ''}) {
    showDialog<void>(
      context: context,
      barrierColor: Colors.black.withValues(alpha: 0.88),
      builder: (ctx) => Dialog(
        backgroundColor: Colors.transparent,
        insetPadding: const EdgeInsets.all(20),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Row(
              mainAxisAlignment: MainAxisAlignment.end,
              children: [
                TextButton.icon(
                  style: TextButton.styleFrom(foregroundColor: Colors.white),
                  onPressed: () {
                    final uri = Uri.tryParse(imageUrl);
                    if (uri != null) {
                      launchUrl(uri, mode: LaunchMode.externalApplication);
                    }
                  },
                  icon: const Icon(Icons.open_in_new, size: 16),
                  label: Text(ctx.tr('Original öffnen', 'Open original')),
                ),
                const SizedBox(width: 8),
                FilledButton.icon(
                  onPressed: () => Navigator.of(ctx).pop(),
                  icon: const Icon(Icons.close_rounded, size: 16),
                  label: Text(ctx.tr('Schließen', 'Close')),
                ),
              ],
            ),
            const SizedBox(height: 10),
            Flexible(
              child: ClipRRect(
                borderRadius: BorderRadius.circular(12),
                child: InteractiveViewer(
                  minScale: 0.5,
                  maxScale: 5.0,
                  child: CachedNetworkImage(
                    imageUrl: imageUrl,
                    httpHeaders: widget.imageHeaders,
                    fit: BoxFit.contain,
                    fadeInDuration: Duration.zero,
                    fadeOutDuration: Duration.zero,
                    placeholder: (_, _) => const SizedBox(
                      width: 120,
                      height: 120,
                      child: Center(child: CircularProgressIndicator(color: Colors.white)),
                    ),
                  ),
                ),
              ),
            ),
            if (altText.isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(top: 10),
                child: Container(
                  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                  decoration: BoxDecoration(
                    color: Colors.black.withValues(alpha: 0.72),
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: Text(
                    altText,
                    style: const TextStyle(color: Colors.white, fontSize: 12),
                  ),
                ),
              ),
          ],
        ),
      ),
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
  const _InlineSpoilerWidget({
    required this.htmlContent,
    this.onInteractiveTap,
  });
  final String htmlContent;
  final VoidCallback? onInteractiveTap;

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
            onTap: () {
              widget.onInteractiveTap?.call();
              setState(() => _open = !_open);
            },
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
