// SPDX-License-Identifier: AGPL-3.0-or-later

import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../core/l10n/app_l10n.dart';
import '../core/models/friendica_models.dart';
import '../core/state/app_providers.dart';

/// Opens a responsive Friendica Photo Album picker (Dialog on Desktop, BottomSheet
/// on Mobile) allowing the user to pick one or multiple existing photos from
/// their Friendica albums to insert into Direct Messages, Posts, or Comments.
Future<List<FriendicaPhoto>?> showAlbumPhotoPicker(
  BuildContext context, {
  bool showDmVisibilityHint = false,
}) {
  final isWide = MediaQuery.sizeOf(context).width >= 760;
  if (isWide) {
    return showDialog<List<FriendicaPhoto>>(
      context: context,
      builder: (ctx) => Dialog(
        insetPadding: const EdgeInsets.all(24),
        clipBehavior: Clip.antiAlias,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(18)),
        child: SizedBox(
          width: 760,
          height: 620,
          child: _AlbumPhotoPickerBody(showDmVisibilityHint: showDmVisibilityHint),
        ),
      ),
    );
  }
  return showModalBottomSheet<List<FriendicaPhoto>>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    builder: (ctx) => Padding(
      padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(ctx).bottom),
      child: SizedBox(
        height: MediaQuery.sizeOf(ctx).height * 0.85,
        child: _AlbumPhotoPickerBody(showDmVisibilityHint: showDmVisibilityHint),
      ),
    ),
  );
}

class _AlbumPhotoPickerBody extends ConsumerStatefulWidget {
  const _AlbumPhotoPickerBody({this.showDmVisibilityHint = false});
  final bool showDmVisibilityHint;

  @override
  ConsumerState<_AlbumPhotoPickerBody> createState() => _AlbumPhotoPickerBodyState();
}

class _AlbumPhotoPickerBodyState extends ConsumerState<_AlbumPhotoPickerBody> {
  static const _pageSize = 60;

  List<FriendicaPhotoAlbum> _albums = [];
  String? _selectedAlbum;
  List<FriendicaPhoto> _photos = [];
  bool _loadingAlbums = true;
  bool _loadingPhotos = false;
  bool _loadingMore = false;
  bool _hasMore = false;
  String? _error;

  final _searchCtrl = TextEditingController();
  final List<FriendicaPhoto> _pickedOrder = [];

  Map<String, String>? _authHeaders() {
    final hdr = ref.read(accountsProvider).activeAuthHeader;
    return hdr == null ? null : {'Authorization': hdr};
  }

  @override
  void initState() {
    super.initState();
    _loadAlbums();
  }

  @override
  void dispose() {
    _searchCtrl.dispose();
    super.dispose();
  }

  Future<void> _loadAlbums() async {
    final client = ref.read(apiClientProvider);
    if (client == null) return;
    setState(() {
      _loadingAlbums = true;
      _error = null;
    });
    try {
      final albums = await client.getPhotoAlbums();
      if (!mounted) return;
      setState(() {
        _albums = albums;
        _loadingAlbums = false;
      });
      if (albums.isNotEmpty) {
        await _selectAlbum(albums.first.name);
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _error = '$e';
          _loadingAlbums = false;
        });
      }
    }
  }

  Future<void> _selectAlbum(String name) async {
    final client = ref.read(apiClientProvider);
    if (client == null) return;
    setState(() {
      _selectedAlbum = name;
      _loadingPhotos = true;
      _photos = [];
      _hasMore = false;
      _error = null;
    });
    try {
      final list = await client.getPhotoAlbumPhotos(
        name,
        limit: _pageSize,
        offset: 0,
        latestFirst: true,
      );
      if (!mounted || _selectedAlbum != name) return;
      setState(() {
        _photos = list;
        _hasMore = list.length >= _pageSize;
      });
    } catch (e) {
      if (mounted) setState(() => _error = '$e');
    } finally {
      if (mounted) setState(() => _loadingPhotos = false);
    }
  }

  Future<void> _loadMore() async {
    final client = ref.read(apiClientProvider);
    final album = _selectedAlbum;
    if (client == null || album == null || _loadingMore || !_hasMore) return;
    setState(() => _loadingMore = true);
    try {
      final more = await client.getPhotoAlbumPhotos(
        album,
        limit: _pageSize,
        offset: _photos.length,
        latestFirst: true,
      );
      if (!mounted || _selectedAlbum != album) return;
      final existingIds = _photos.map((p) => p.id).toSet();
      final fresh = more.where((p) => !existingIds.contains(p.id)).toList();
      setState(() {
        _photos = [..._photos, ...fresh];
        _hasMore = more.length >= _pageSize && fresh.isNotEmpty;
      });
    } finally {
      if (mounted) setState(() => _loadingMore = false);
    }
  }

  void _togglePick(FriendicaPhoto photo) {
    setState(() {
      final idx = _pickedOrder.indexWhere((p) => p.id == photo.id);
      if (idx >= 0) {
        _pickedOrder.removeAt(idx);
      } else {
        _pickedOrder.add(photo);
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final headers = _authHeaders();
    final isWide = MediaQuery.sizeOf(context).width >= 600;
    final q = _searchCtrl.text.trim().toLowerCase();
    final visible = q.isEmpty
        ? _photos
        : _photos.where((p) {
            return p.filename.toLowerCase().contains(q) ||
                p.desc.toLowerCase().contains(q) ||
                p.title.toLowerCase().contains(q);
          }).toList();
    final hasPrivateSelected = _pickedOrder.any((p) => p.isPrivate);

    return Column(
      children: [
        // Header
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 8, 8),
          child: Row(
            children: [
              Icon(Icons.photo_library_outlined, color: cs.primary, size: 21),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  context.tr('Foto aus Alben auswählen', 'Pick photo from albums'),
                  style: Theme.of(context)
                      .textTheme
                      .titleMedium
                      ?.copyWith(fontWeight: FontWeight.w800),
                ),
              ),
              IconButton(
                tooltip: context.tr('Schließen', 'Close'),
                icon: const Icon(Icons.close_rounded, size: 20),
                onPressed: () => Navigator.of(context).pop(),
              ),
            ],
          ),
        ),
        const Divider(height: 1),

        if (_loadingAlbums)
          const Expanded(child: Center(child: CircularProgressIndicator()))
        else if (_albums.isEmpty)
          Expanded(
            child: Center(
              child: Text(
                context.tr('Noch keine Fotoalben vorhanden.', 'No photo albums yet.'),
                style: TextStyle(color: cs.onSurfaceVariant),
              ),
            ),
          )
        else ...[
          // Album chips strip
          SizedBox(
            height: 48,
            child: ListView.separated(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
              itemCount: _albums.length,
              separatorBuilder: (_, _) => const SizedBox(width: 6),
              itemBuilder: (_, i) {
                final a = _albums[i];
                final active = a.name == _selectedAlbum;
                return ChoiceChip(
                  visualDensity: VisualDensity.compact,
                  avatar: const Icon(Icons.photo_album_rounded, size: 15),
                  label: Text(
                    '${a.name} (${a.count})',
                    style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600),
                  ),
                  selected: active,
                  onSelected: (_) => _selectAlbum(a.name),
                );
              },
            ),
          ),

          // Quick search bar
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 2, 12, 8),
            child: TextField(
              controller: _searchCtrl,
              onChanged: (_) => setState(() {}),
              decoration: InputDecoration(
                hintText: context.tr(
                  'Fotos nach Dateiname oder Beschreibung filtern…',
                  'Filter photos by filename or description…',
                ),
                prefixIcon: const Icon(Icons.search_rounded, size: 18),
                suffixIcon: q.isNotEmpty
                    ? IconButton(
                        icon: const Icon(Icons.close_rounded, size: 16),
                        onPressed: () {
                          _searchCtrl.clear();
                          setState(() {});
                        },
                      )
                    : null,
                isDense: true,
                contentPadding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
              ),
            ),
          ),

          if (_error != null)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
              child: Text(_error!, style: TextStyle(color: cs.error, fontSize: 12)),
            ),

          // Photo Grid
          Expanded(
            child: _loadingPhotos
                ? const Center(child: CircularProgressIndicator())
                : visible.isEmpty
                    ? Center(
                        child: Text(
                          context.tr('Keine Fotos in diesem Album.', 'No photos in this album.'),
                          style: TextStyle(color: cs.onSurfaceVariant),
                        ),
                      )
                    : GridView.builder(
                        padding: const EdgeInsets.fromLTRB(12, 2, 12, 12),
                        gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                          crossAxisCount: isWide ? 4 : 3,
                          crossAxisSpacing: 8,
                          mainAxisSpacing: 8,
                          childAspectRatio: 1.0,
                        ),
                        itemCount: visible.length + (_hasMore ? 1 : 0),
                        itemBuilder: (ctx, idx) {
                          if (idx >= visible.length) {
                            return Center(
                              child: OutlinedButton(
                                onPressed: _loadingMore ? null : _loadMore,
                                child: _loadingMore
                                    ? const SizedBox(
                                        width: 16,
                                        height: 16,
                                        child: CircularProgressIndicator(strokeWidth: 2),
                                      )
                                    : Text(context.tr('Mehr', 'More')),
                              ),
                            );
                          }
                          final photo = visible[idx];
                          final pickedIdx = _pickedOrder.indexWhere((p) => p.id == photo.id);
                          final isPicked = pickedIdx >= 0;

                          return GestureDetector(
                            onTap: () => _togglePick(photo),
                            child: AnimatedContainer(
                              duration: const Duration(milliseconds: 120),
                              decoration: BoxDecoration(
                                borderRadius: BorderRadius.circular(10),
                                border: Border.all(
                                  color: isPicked
                                      ? cs.primary
                                      : cs.outlineVariant.withValues(alpha: 0.5),
                                  width: isPicked ? 2.5 : 1,
                                ),
                              ),
                              clipBehavior: Clip.antiAlias,
                              child: Stack(
                                fit: StackFit.expand,
                                children: [
                                  CachedNetworkImage(
                                    imageUrl: photo.thumbUrl,
                                    httpHeaders: headers,
                                    fit: BoxFit.cover,
                                    memCacheWidth: 320,
                                    placeholder: (_, _) =>
                                        Container(color: cs.surfaceContainerHighest),
                                    errorWidget: (_, _, _) => Container(
                                      color: cs.surfaceContainerHighest,
                                      child: const Icon(Icons.broken_image_outlined),
                                    ),
                                  ),
                                  if (isPicked)
                                    Container(color: cs.primary.withValues(alpha: 0.22)),
                                  Positioned(
                                    top: 6,
                                    right: 6,
                                    child: Container(
                                      width: 24,
                                      height: 24,
                                      decoration: BoxDecoration(
                                        color: isPicked
                                            ? cs.primary
                                            : Colors.black.withValues(alpha: 0.50),
                                        shape: BoxShape.circle,
                                        border: Border.all(color: Colors.white, width: 1.5),
                                      ),
                                      child: Center(
                                        child: isPicked
                                            ? Text(
                                                '${pickedIdx + 1}',
                                                style: TextStyle(
                                                  color: cs.onPrimary,
                                                  fontSize: 11.5,
                                                  fontWeight: FontWeight.w800,
                                                ),
                                              )
                                            : const SizedBox.shrink(),
                                      ),
                                    ),
                                  ),
                                  if (photo.isPrivate)
                                    Positioned(
                                      left: 5,
                                      bottom: 5,
                                      child: Container(
                                        padding: const EdgeInsets.all(3),
                                        decoration: BoxDecoration(
                                          color: Colors.black.withValues(alpha: 0.65),
                                          borderRadius: BorderRadius.circular(6),
                                        ),
                                        child: const Icon(
                                          Icons.lock_rounded,
                                          size: 12,
                                          color: Colors.amber,
                                        ),
                                      ),
                                    ),
                                  if (photo.desc.trim().isNotEmpty)
                                    Positioned(
                                      right: 5,
                                      bottom: 5,
                                      child: Tooltip(
                                        message: photo.desc.trim(),
                                        child: Container(
                                          padding: const EdgeInsets.symmetric(
                                            horizontal: 5,
                                            vertical: 2,
                                          ),
                                          decoration: BoxDecoration(
                                            color: Colors.black.withValues(alpha: 0.76),
                                            borderRadius: BorderRadius.circular(5),
                                            border: Border.all(
                                              color: Colors.white.withValues(alpha: 0.24),
                                              width: 0.8,
                                            ),
                                          ),
                                          child: const Text(
                                            'ALT',
                                            style: TextStyle(
                                              color: Colors.white,
                                              fontSize: 9.5,
                                              fontWeight: FontWeight.w800,
                                              letterSpacing: 0.5,
                                            ),
                                          ),
                                        ),
                                      ),
                                    ),
                                ],
                              ),
                            ),
                          );
                        },
                      ),
          ),
        ],

        // Optional DM visibility hint when selecting restricted album photos
        if (widget.showDmVisibilityHint && hasPrivateSelected)
          Container(
            width: double.infinity,
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
            color: Colors.amber.withValues(alpha: 0.14),
            child: Row(
              children: [
                const Icon(Icons.info_outline_rounded, size: 15, color: Colors.amber),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    context.tr(
                      'Hinweis: Eingeschränkte Album-Fotos sind für den Empfänger nur sichtbar, wenn er Zugriffsrechte auf das Foto hat.',
                      'Note: Restricted album photos are only visible to the recipient if they have permission to view them.',
                    ),
                    style: const TextStyle(fontSize: 11.5),
                  ),
                ),
              ],
            ),
          ),

        // Footer Action Bar
        const Divider(height: 1),
        Padding(
          padding: const EdgeInsets.fromLTRB(14, 10, 14, 10),
          child: Row(
            children: [
              Text(
                _pickedOrder.isEmpty
                    ? context.tr('Tippe Fotos zum Auswählen an', 'Tap photos to select')
                    : context.tr(
                        '${_pickedOrder.length} Foto(s) ausgewählt',
                        '${_pickedOrder.length} photo(s) selected',
                      ),
                style: Theme.of(context)
                    .textTheme
                    .bodySmall
                    ?.copyWith(fontWeight: FontWeight.w600, color: cs.onSurfaceVariant),
              ),
              const Spacer(),
              TextButton(
                onPressed: () => Navigator.of(context).pop(),
                child: Text(context.tr('Abbrechen', 'Cancel')),
              ),
              const SizedBox(width: 8),
              FilledButton.icon(
                onPressed: _pickedOrder.isEmpty
                    ? null
                    : () => Navigator.of(context).pop(List<FriendicaPhoto>.from(_pickedOrder)),
                icon: const Icon(Icons.check_rounded, size: 17),
                label: Text(
                  _pickedOrder.length <= 1
                      ? context.tr('Einfügen', 'Insert')
                      : context.tr(
                          '${_pickedOrder.length} einfügen',
                          'Insert ${_pickedOrder.length}',
                        ),
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }
}
