// SPDX-License-Identifier: AGPL-3.0-or-later

import 'dart:async';
import 'dart:io';

import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:url_launcher/url_launcher.dart';

import '../core/l10n/app_l10n.dart';

/// Descriptor for a single image displayed inside [showPhotoLightbox].
class LightboxItem {
  const LightboxItem({
    required this.url,
    this.thumbUrl,
    this.localFile,
    this.title = '',
    this.description,
    this.dimensions,
    this.openExternalUrl,
    this.onOpenPost,
    this.onDownload,
  });

  final String url;
  final String? thumbUrl;
  final File? localFile;
  final String title;
  final String? description;
  final String? dimensions;
  final String? openExternalUrl;
  final VoidCallback? onOpenPost;
  final VoidCallback? onDownload;
}

/// Opens a full-featured, responsive photo gallery lightbox suitable for both
/// Desktop (keyboard arrows, Escape, Space slideshow, hover arrows) and Mobile
/// (swipe PageView, pinch-to-zoom, double-tap zoom, tap to hide chrome).
///
/// Optionally pass [httpHeaders] for authenticated Friendica private photos.
Future<void> showPhotoLightbox(
  BuildContext context, {
  required List<LightboxItem> items,
  int initialIndex = 0,
  Map<String, String>? httpHeaders,
}) {
  if (items.isEmpty) return Future.value();
  return showGeneralDialog<void>(
    context: context,
    barrierDismissible: true,
    barrierLabel: 'Photo Lightbox',
    barrierColor: Colors.black.withValues(alpha: 0.94),
    transitionDuration: const Duration(milliseconds: 180),
    pageBuilder: (ctx, _, _) => _PhotoLightboxView(
      items: items,
      initialIndex: initialIndex.clamp(0, items.length - 1),
      httpHeaders: httpHeaders,
    ),
    transitionBuilder: (ctx, anim, _, child) => FadeTransition(
      opacity: CurvedAnimation(parent: anim, curve: Curves.easeOut),
      child: child,
    ),
  );
}

class _PhotoLightboxView extends StatefulWidget {
  const _PhotoLightboxView({
    required this.items,
    required this.initialIndex,
    this.httpHeaders,
  });

  final List<LightboxItem> items;
  final int initialIndex;
  final Map<String, String>? httpHeaders;

  @override
  State<_PhotoLightboxView> createState() => _PhotoLightboxViewState();
}

class _PhotoLightboxViewState extends State<_PhotoLightboxView> {
  late final PageController _pageCtrl;
  final ScrollController _filmstripCtrl = ScrollController();
  final FocusNode _focusNode = FocusNode();

  late int _currentIndex;
  bool _showChrome = true;
  bool _isZoomed = false;
  bool _slideshowActive = false;
  int _slideshowSeconds = 4;
  Timer? _slideshowTimer;

  final Map<int, TransformationController> _zoomCtrls = {};

  @override
  void initState() {
    super.initState();
    _currentIndex = widget.initialIndex;
    _pageCtrl = PageController(initialPage: _currentIndex);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        _focusNode.requestFocus();
        _scrollFilmstripTo(_currentIndex, animate: false);
      }
    });
  }

  @override
  void dispose() {
    _slideshowTimer?.cancel();
    _pageCtrl.dispose();
    _filmstripCtrl.dispose();
    _focusNode.dispose();
    for (final c in _zoomCtrls.values) {
      c.dispose();
    }
    super.dispose();
  }

  TransformationController _zoomControllerFor(int index) {
    return _zoomCtrls.putIfAbsent(index, () {
      final ctrl = TransformationController();
      ctrl.addListener(() {
        if (index != _currentIndex) return;
        final scale = ctrl.value.getMaxScaleOnAxis();
        final zoomed = scale > 1.05;
        if (zoomed != _isZoomed && mounted) {
          setState(() {
            _isZoomed = zoomed;
            if (zoomed && _slideshowActive) _stopSlideshow();
          });
        }
      });
      return ctrl;
    });
  }

  void _resetZoom(int index) {
    final ctrl = _zoomCtrls[index];
    if (ctrl != null) {
      ctrl.value = Matrix4.identity();
    }
    if (_isZoomed && mounted) {
      setState(() => _isZoomed = false);
    }
  }

  void _toggleDoubleTapZoom(int index, TapDownDetails details, Size viewport) {
    final ctrl = _zoomControllerFor(index);
    final currentScale = ctrl.value.getMaxScaleOnAxis();
    if (currentScale > 1.2) {
      ctrl.value = Matrix4.identity();
    } else {
      const targetScale = 2.4;
      final tap = details.localPosition;
      final dx = -tap.dx * (targetScale - 1);
      final dy = -tap.dy * (targetScale - 1);
      ctrl.value = Matrix4.identity()
        ..translateByDouble(dx, dy, 0.0, 1.0)
        ..scaleByDouble(targetScale, targetScale, 1.0, 1.0);
    }
  }

  void _goTo(int index) {
    if (widget.items.isEmpty) return;
    final clamped = index.clamp(0, widget.items.length - 1);
    if (clamped == _currentIndex) return;
    _resetZoom(_currentIndex);
    _pageCtrl.animateToPage(
      clamped,
      duration: const Duration(milliseconds: 220),
      curve: Curves.easeOutCubic,
    );
  }

  void _next({bool wrap = false}) {
    if (widget.items.length <= 1) return;
    if (_currentIndex < widget.items.length - 1) {
      _goTo(_currentIndex + 1);
    } else if (wrap) {
      _goTo(0);
    }
  }

  void _prev() {
    if (widget.items.length <= 1) return;
    if (_currentIndex > 0) {
      _goTo(_currentIndex - 1);
    }
  }

  void _toggleSlideshow() {
    if (widget.items.length <= 1) return;
    if (_slideshowActive) {
      _stopSlideshow();
    } else {
      _resetZoom(_currentIndex);
      setState(() {
        _slideshowActive = true;
      });
      _startSlideshowTimer();
    }
  }

  void _startSlideshowTimer() {
    _slideshowTimer?.cancel();
    _slideshowTimer = Timer.periodic(Duration(seconds: _slideshowSeconds), (_) {
      if (!mounted || !_slideshowActive) return;
      _next(wrap: true);
    });
  }

  void _stopSlideshow() {
    _slideshowTimer?.cancel();
    _slideshowTimer = null;
    if (_slideshowActive && mounted) {
      setState(() => _slideshowActive = false);
    }
  }

  void _cycleSlideshowSpeed() {
    setState(() {
      _slideshowSeconds = switch (_slideshowSeconds) {
        3 => 5,
        5 => 8,
        _ => 3,
      };
    });
    if (_slideshowActive) _startSlideshowTimer();
  }

  void _scrollFilmstripTo(int index, {bool animate = true}) {
    if (!_filmstripCtrl.hasClients || widget.items.length <= 1) return;
    const itemExtent = 60.0; // 52 width + 8 spacing
    final viewport = _filmstripCtrl.position.viewportDimension;
    final target = (index * itemExtent) - (viewport / 2) + (itemExtent / 2);
    final clamped = target.clamp(
      0.0,
      _filmstripCtrl.position.maxScrollExtent,
    );
    if (animate) {
      _filmstripCtrl.animateTo(
        clamped,
        duration: const Duration(milliseconds: 220),
        curve: Curves.easeOutCubic,
      );
    } else {
      _filmstripCtrl.jumpTo(clamped);
    }
  }

  @override
  Widget build(BuildContext context) {
    final item = widget.items[_currentIndex];
    final cs = Theme.of(context).colorScheme;
    final size = MediaQuery.sizeOf(context);
    final isWide = size.width >= 700;

    return Focus(
      focusNode: _focusNode,
      autofocus: true,
      onKeyEvent: (node, event) {
        if (event is! KeyDownEvent) return KeyEventResult.ignored;
        final key = event.logicalKey;
        if (key == LogicalKeyboardKey.escape) {
          Navigator.of(context).maybePop();
          return KeyEventResult.handled;
        }
        if (key == LogicalKeyboardKey.arrowRight || key == LogicalKeyboardKey.keyD) {
          _stopSlideshow();
          _next();
          return KeyEventResult.handled;
        }
        if (key == LogicalKeyboardKey.arrowLeft || key == LogicalKeyboardKey.keyA) {
          _stopSlideshow();
          _prev();
          return KeyEventResult.handled;
        }
        if (key == LogicalKeyboardKey.space && widget.items.length > 1) {
          _toggleSlideshow();
          return KeyEventResult.handled;
        }
        return KeyEventResult.ignored;
      },
      child: Material(
        type: MaterialType.transparency,
        child: SafeArea(
          child: Stack(
            children: [
              // Main Swipeable & Zoomable Photo Canvas
              Positioned.fill(
                child: PageView.builder(
                  controller: _pageCtrl,
                  physics: _isZoomed
                      ? const NeverScrollableScrollPhysics()
                      : const PageScrollPhysics(),
                  itemCount: widget.items.length,
                  onPageChanged: (idx) {
                    _resetZoom(_currentIndex);
                    setState(() => _currentIndex = idx);
                    _scrollFilmstripTo(idx);
                  },
                  itemBuilder: (ctx, index) {
                    final pageItem = widget.items[index];
                    final zoomCtrl = _zoomControllerFor(index);
                    TapDownDetails? lastDoubleTapDetails;

                    return GestureDetector(
                      behavior: HitTestBehavior.opaque,
                      onTap: () => setState(() => _showChrome = !_showChrome),
                      onDoubleTapDown: (d) => lastDoubleTapDetails = d,
                      onDoubleTap: () {
                        if (lastDoubleTapDetails != null) {
                          _toggleDoubleTapZoom(index, lastDoubleTapDetails!, size);
                        }
                      },
                      child: InteractiveViewer(
                        transformationController: zoomCtrl,
                        minScale: 0.8,
                        maxScale: 5.0,
                        child: Center(
                          child: pageItem.localFile != null
                              ? Image.file(
                                  pageItem.localFile!,
                                  key: ValueKey('lb_file_${index}_${pageItem.localFile!.path}'),
                                  fit: BoxFit.contain,
                                )
                              : CachedNetworkImage(
                                  key: ValueKey('lb_img_${index}_${pageItem.url}'),
                                  imageUrl: pageItem.url,
                            httpHeaders: widget.httpHeaders,
                            fit: BoxFit.contain,
                            fadeInDuration: const Duration(milliseconds: 120),
                            fadeOutDuration: Duration.zero,
                            placeholder: (_, _) => pageItem.thumbUrl != null &&
                                    pageItem.thumbUrl!.isNotEmpty
                                ? Stack(
                                    alignment: Alignment.center,
                                    children: [
                                      CachedNetworkImage(
                                        imageUrl: pageItem.thumbUrl!,
                                        httpHeaders: widget.httpHeaders,
                                        fit: BoxFit.contain,
                                      ),
                                      const CircularProgressIndicator(
                                        strokeWidth: 2.5,
                                        color: Colors.white70,
                                      ),
                                    ],
                                  )
                                : const CircularProgressIndicator(
                                    strokeWidth: 2.5,
                                    color: Colors.white70,
                                  ),
                            errorWidget: (_, _, _) => Column(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                const Icon(
                                  Icons.broken_image_outlined,
                                  color: Colors.white54,
                                  size: 48,
                                ),
                                const SizedBox(height: 8),
                                Text(
                                  context.tr(
                                    'Bild konnte nicht geladen werden',
                                    'Could not load image',
                                  ),
                                  style: const TextStyle(color: Colors.white70),
                                ),
                              ],
                            ),
                          ),
                        ),
                      ),
                    );
                  },
                ),
              ),

              // Desktop / Wide Prev & Next Buttons
              if (_showChrome && isWide && widget.items.length > 1 && _currentIndex > 0)
                Positioned(
                  left: 16,
                  top: 0,
                  bottom: 0,
                  child: Center(
                    child: IconButton.filled(
                      tooltip: context.tr('Vorheriges Foto (←)', 'Previous photo (←)'),
                      style: IconButton.styleFrom(
                        backgroundColor: Colors.black.withValues(alpha: 0.74),
                        foregroundColor: Colors.white,
                        side: BorderSide(color: Colors.white.withValues(alpha: 0.22)),
                      ),
                      onPressed: () {
                        _stopSlideshow();
                        _prev();
                      },
                      icon: const Icon(Icons.chevron_left_rounded, size: 30),
                    ),
                  ),
                ),
              if (_showChrome &&
                  isWide &&
                  widget.items.length > 1 &&
                  _currentIndex < widget.items.length - 1)
                Positioned(
                  right: 16,
                  top: 0,
                  bottom: 0,
                  child: Center(
                    child: IconButton.filled(
                      tooltip: context.tr('Nächstes Foto (→)', 'Next photo (→)'),
                      style: IconButton.styleFrom(
                        backgroundColor: Colors.black.withValues(alpha: 0.74),
                        foregroundColor: Colors.white,
                        side: BorderSide(color: Colors.white.withValues(alpha: 0.22)),
                      ),
                      onPressed: () {
                        _stopSlideshow();
                        _next();
                      },
                      icon: const Icon(Icons.chevron_right_rounded, size: 30),
                    ),
                  ),
                ),

              // Top Action Bar (Animated fade)
              Positioned(
                top: 0,
                left: 0,
                right: 0,
                child: IgnorePointer(
                  ignoring: !_showChrome,
                  child: AnimatedOpacity(
                    opacity: _showChrome ? 1.0 : 0.0,
                    duration: const Duration(milliseconds: 160),
                    child: Container(
                      padding: const EdgeInsets.fromLTRB(14, 10, 14, 16),
                      decoration: BoxDecoration(
                        gradient: LinearGradient(
                          begin: Alignment.topCenter,
                          end: Alignment.bottomCenter,
                          stops: const [0.0, 0.65, 1.0],
                          colors: [
                            Colors.black.withValues(alpha: 0.84),
                            Colors.black.withValues(alpha: 0.52),
                            Colors.transparent,
                          ],
                        ),
                      ),
                      child: Row(
                        children: [
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Text(
                                  item.title.isNotEmpty
                                      ? item.title
                                      : context.tr('Foto', 'Photo'),
                                  style: const TextStyle(
                                    color: Colors.white,
                                    fontWeight: FontWeight.w700,
                                    fontSize: 14,
                                    shadows: [
                                      Shadow(color: Colors.black87, blurRadius: 6),
                                    ],
                                  ),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                ),
                                Row(
                                  children: [
                                    if (widget.items.length > 1)
                                      Text(
                                        '${_currentIndex + 1} / ${widget.items.length}',
                                        style: const TextStyle(
                                          color: Colors.white70,
                                          fontSize: 12,
                                          shadows: [
                                            Shadow(color: Colors.black87, blurRadius: 5),
                                          ],
                                        ),
                                      ),
                                    if (item.dimensions != null &&
                                        item.dimensions!.isNotEmpty) ...[
                                      if (widget.items.length > 1)
                                        const Text(
                                          '  •  ',
                                          style: TextStyle(color: Colors.white54, fontSize: 12),
                                        ),
                                      Text(
                                        item.dimensions!,
                                        style: const TextStyle(
                                          color: Colors.white70,
                                          fontSize: 12,
                                          shadows: [
                                            Shadow(color: Colors.black87, blurRadius: 5),
                                          ],
                                        ),
                                      ),
                                    ],
                                    if (_slideshowActive) ...[
                                      const SizedBox(width: 10),
                                      InkWell(
                                        onTap: _cycleSlideshowSpeed,
                                        borderRadius: BorderRadius.circular(999),
                                        child: Container(
                                          padding: const EdgeInsets.symmetric(
                                            horizontal: 8,
                                            vertical: 2,
                                          ),
                                          decoration: BoxDecoration(
                                            color: cs.primary.withValues(alpha: 0.85),
                                            borderRadius: BorderRadius.circular(999),
                                          ),
                                          child: Text(
                                            '${context.tr('Diashow', 'Slideshow')} ${_slideshowSeconds}s',
                                            style: const TextStyle(
                                              color: Colors.white,
                                              fontSize: 11,
                                              fontWeight: FontWeight.w700,
                                            ),
                                          ),
                                        ),
                                      ),
                                    ],
                                  ],
                                ),
                              ],
                            ),
                          ),
                          const SizedBox(width: 10),
                          // High-contrast floating pill so action icons remain clearly
                          // legible over bright, white, or visually busy photos on all OSes.
                          Container(
                            padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
                            decoration: BoxDecoration(
                              color: Colors.black.withValues(alpha: 0.78),
                              borderRadius: BorderRadius.circular(999),
                              border: Border.all(
                                color: Colors.white.withValues(alpha: 0.22),
                              ),
                              boxShadow: [
                                BoxShadow(
                                  color: Colors.black.withValues(alpha: 0.45),
                                  blurRadius: 10,
                                  offset: const Offset(0, 2),
                                ),
                              ],
                            ),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                if (widget.items.length > 1)
                                  IconButton(
                                    visualDensity: VisualDensity.compact,
                                    tooltip: _slideshowActive
                                        ? context.tr(
                                            'Diashow pausieren (Leertaste)',
                                            'Pause slideshow (Space)',
                                          )
                                        : context.tr(
                                            'Diashow starten (Leertaste)',
                                            'Start slideshow (Space)',
                                          ),
                                    icon: Icon(
                                      _slideshowActive
                                          ? Icons.pause_circle_filled_rounded
                                          : Icons.play_circle_outline_rounded,
                                      color: _slideshowActive ? cs.primary : Colors.white,
                                    ),
                                    onPressed: _toggleSlideshow,
                                  ),
                                if (item.onOpenPost != null)
                                  IconButton(
                                    visualDensity: VisualDensity.compact,
                                    tooltip: context.tr('Zum Beitrag', 'Open post'),
                                    icon: const Icon(Icons.forum_outlined, color: Colors.white),
                                    onPressed: () {
                                      Navigator.of(context).pop();
                                      item.onOpenPost!();
                                    },
                                  ),
                                if (item.onDownload != null)
                                  IconButton(
                                    visualDensity: VisualDensity.compact,
                                    tooltip: context.tr('Herunterladen', 'Download'),
                                    icon: const Icon(Icons.download_rounded, color: Colors.white),
                                    onPressed: item.onDownload,
                                  ),
                                IconButton(
                                  visualDensity: VisualDensity.compact,
                                  tooltip: context.tr('Im Browser öffnen', 'Open in browser'),
                                  icon: const Icon(Icons.open_in_new_rounded, color: Colors.white),
                                  onPressed: () {
                                    final uri = Uri.tryParse(item.openExternalUrl ?? item.url);
                                    if (uri != null) {
                                      launchUrl(uri, mode: LaunchMode.externalApplication);
                                    }
                                  },
                                ),
                                Container(
                                  width: 1,
                                  height: 20,
                                  margin: const EdgeInsets.symmetric(horizontal: 2),
                                  color: Colors.white.withValues(alpha: 0.20),
                                ),
                                IconButton(
                                  visualDensity: VisualDensity.compact,
                                  tooltip: context.tr('Schließen (Esc)', 'Close (Esc)'),
                                  icon: const Icon(Icons.close_rounded, color: Colors.white),
                                  onPressed: () => Navigator.of(context).maybePop(),
                                ),
                              ],
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),

              // Bottom Caption + Filmstrip Bar
              Positioned(
                left: 0,
                right: 0,
                bottom: 0,
                child: IgnorePointer(
                  ignoring: !_showChrome,
                  child: AnimatedOpacity(
                    opacity: _showChrome ? 1.0 : 0.0,
                    duration: const Duration(milliseconds: 160),
                    child: Container(
                      padding: const EdgeInsets.fromLTRB(14, 16, 14, 12),
                      decoration: BoxDecoration(
                        gradient: LinearGradient(
                          begin: Alignment.bottomCenter,
                          end: Alignment.topCenter,
                          colors: [
                            Colors.black.withValues(alpha: 0.84),
                            Colors.transparent,
                          ],
                        ),
                      ),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          if (item.description != null &&
                              item.description!.trim().isNotEmpty)
                            Container(
                              constraints: const BoxConstraints(maxWidth: 720, maxHeight: 110),
                              margin: const EdgeInsets.only(bottom: 10),
                              padding: const EdgeInsets.symmetric(
                                horizontal: 14,
                                vertical: 8,
                              ),
                              decoration: BoxDecoration(
                                color: Colors.black.withValues(alpha: 0.65),
                                borderRadius: BorderRadius.circular(12),
                                border: Border.all(
                                  color: Colors.white.withValues(alpha: 0.14),
                                ),
                              ),
                              child: SingleChildScrollView(
                                child: Text(
                                  item.description!.trim(),
                                  textAlign: TextAlign.center,
                                  style: const TextStyle(
                                    color: Colors.white,
                                    fontSize: 13,
                                    height: 1.35,
                                  ),
                                ),
                              ),
                            ),
                          if (widget.items.length > 1)
                            SizedBox(
                              height: 56,
                              child: Center(
                                child: ListView.separated(
                                  controller: _filmstripCtrl,
                                  scrollDirection: Axis.horizontal,
                                  shrinkWrap: true,
                                  itemCount: widget.items.length,
                                  separatorBuilder: (_, _) => const SizedBox(width: 8),
                                  itemBuilder: (ctx, idx) {
                                    final thumb = widget.items[idx];
                                    final active = idx == _currentIndex;
                                    return GestureDetector(
                                      onTap: () {
                                        _stopSlideshow();
                                        _goTo(idx);
                                      },
                                      child: AnimatedContainer(
                                        duration: const Duration(milliseconds: 150),
                                        width: 52,
                                        height: 52,
                                        decoration: BoxDecoration(
                                          borderRadius: BorderRadius.circular(8),
                                          border: Border.all(
                                            color: active
                                                ? cs.primary
                                                : Colors.white.withValues(alpha: 0.25),
                                            width: active ? 2.5 : 1,
                                          ),
                                        ),
                                        clipBehavior: Clip.antiAlias,
                                        child: Opacity(
                                          opacity: active ? 1.0 : 0.65,
                                          child: thumb.localFile != null
                                              ? Image.file(
                                                  thumb.localFile!,
                                                  fit: BoxFit.cover,
                                                  cacheWidth: 140,
                                                )
                                              : CachedNetworkImage(
                                                  imageUrl: thumb.thumbUrl ?? thumb.url,
                                                  httpHeaders: widget.httpHeaders,
                                                  fit: BoxFit.cover,
                                                  memCacheWidth: 140,
                                                ),
                                        ),
                                      ),
                                    );
                                  },
                                ),
                              ),
                            ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
