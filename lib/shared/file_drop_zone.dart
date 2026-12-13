// SPDX-License-Identifier: AGPL-3.0-or-later

import 'dart:io';

import 'package:desktop_drop/desktop_drop.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

/// Reusable cross-platform file Drag & Drop wrapper with a clean visual highlight
/// overlay while dragging supported files over the target area.
class FileDropZone extends StatefulWidget {
  const FileDropZone({
    super.key,
    required this.child,
    required this.onFilesDropped,
    this.allowedExtensions = imageExtensions,
    this.overlayText = 'Bilder hier ablegen zum Hochladen',
    this.enabled = true,
    this.borderRadius = const BorderRadius.all(Radius.circular(14)),
  });

  static const Set<String> imageExtensions = {
    '.png',
    '.jpg',
    '.jpeg',
    '.gif',
    '.webp',
    '.bmp',
    '.avif',
    '.heic',
  };

  static const Set<String> mediaExtensions = {
    ...imageExtensions,
    '.mp4',
    '.webm',
    '.mov',
    '.m4v',
    '.mp3',
    '.ogg',
    '.opus',
    '.wav',
    '.flac',
    '.m4a',
  };

  final Widget child;
  final ValueChanged<List<File>> onFilesDropped;
  final Set<String> allowedExtensions;
  final String overlayText;
  final bool enabled;
  final BorderRadius borderRadius;

  @override
  State<FileDropZone> createState() => _FileDropZoneState();
}

class _FileDropZoneState extends State<FileDropZone> {
  bool _dragging = false;

  Future<void> _handleDrop(DropDoneDetails details) async {
    if (mounted && _dragging) {
      setState(() => _dragging = false);
    }
    if (!widget.enabled) return;

    final matched = <File>[];
    for (final item in details.files) {
      final path = item.path;
      if (path.isEmpty) continue;
      final ext = p.extension(path).toLowerCase();
      if (widget.allowedExtensions.isNotEmpty && !widget.allowedExtensions.contains(ext)) {
        continue;
      }
      final file = File(path);
      if (await file.exists()) {
        matched.add(file);
      }
    }

    if (matched.isNotEmpty && mounted) {
      widget.onFilesDropped(matched);
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return DropTarget(
      enable: widget.enabled,
      onDragEntered: (_) {
        if (mounted && !_dragging) setState(() => _dragging = true);
      },
      onDragExited: (_) {
        if (mounted && _dragging) setState(() => _dragging = false);
      },
      onDragDone: _handleDrop,
      child: Stack(
        fit: StackFit.passthrough,
        children: [
          widget.child,
          if (_dragging)
            Positioned.fill(
              child: IgnorePointer(
                child: AnimatedContainer(
                  duration: const Duration(milliseconds: 120),
                  decoration: BoxDecoration(
                    color: cs.primary.withValues(alpha: 0.14),
                    borderRadius: widget.borderRadius,
                    border: Border.all(
                      color: cs.primary,
                      width: 2.2,
                    ),
                  ),
                  child: Center(
                    child: Container(
                      padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 12),
                      decoration: BoxDecoration(
                        color: Theme.of(context).cardTheme.color?.withValues(alpha: 0.96) ??
                            cs.surface,
                        borderRadius: BorderRadius.circular(14),
                        border: Border.all(color: cs.primary.withValues(alpha: 0.65)),
                        boxShadow: [
                          BoxShadow(
                            color: Colors.black.withValues(alpha: 0.25),
                            blurRadius: 16,
                            offset: const Offset(0, 6),
                          ),
                        ],
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(Icons.file_upload_outlined, color: cs.primary, size: 22),
                          const SizedBox(width: 10),
                          Flexible(
                            child: Text(
                              widget.overlayText,
                              style: TextStyle(
                                fontWeight: FontWeight.w700,
                                fontSize: 13.5,
                                color: cs.onSurface,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}
