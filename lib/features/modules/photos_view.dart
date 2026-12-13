// SPDX-License-Identifier: AGPL-3.0-or-later

import 'dart:io';

import 'package:cached_network_image/cached_network_image.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../app/theme.dart';
import '../../core/models/friendica_models.dart';
import '../../core/state/app_providers.dart';
import '../../shared/file_drop_zone.dart';
import '../../shared/responsive_dialog.dart';
import '../composer/composer_dialog.dart';

enum _PhotoFilter { all, used, unused, restricted }

enum _PhotoSort { newest, oldest, largest, name }

/// Pro Friendica Photo Management Studio:
/// - Create empty albums locally (no forced file dialog!) and persist seamlessly
/// - Multi-file upload with description & circle visibility (multipart `$_FILES['media']`)
/// - Automatic Post-Usage Scanner ("In welchen Beiträgen verwendet?") + live `rights_mismatch` check
/// - Split-view Inspector: edit description, move between albums, edit circle ACL,
///   1-click post in Composer, copy BBCode/URL, save to disk, set as profile avatar
/// - Bulk multi-select (move or delete multiple photos at once)
/// - Filter (All / Used in Posts / Unused / Private) & Sort + Fullscreen Lightbox
class PhotosView extends ConsumerStatefulWidget {
  const PhotosView({
    super.key,
    this.embedded = false,
    this.onSelectStatus,
  });

  /// When embedded inside ProfileView, hides the redundant top header.
  final bool embedded;
  final ValueChanged<FriendicaStatus>? onSelectStatus;

  @override
  ConsumerState<PhotosView> createState() => _PhotosViewState();
}

class _PhotosViewState extends ConsumerState<PhotosView> {
  List<FriendicaPhotoAlbum> _albums = [];
  List<String> _localEmptyAlbums = [];
  List<FriendicaPhoto> _photos = [];
  String? _selectedAlbum;
  FriendicaPhoto? _selectedPhoto;
  FriendicaPhotoDetail? _selectedDetail;
  bool _loadingDetail = false;

  bool _loadingAlbums = true;
  bool _loadingPhotos = false;
  bool _loadingMore = false;
  bool _loadingAllAlbum = false;
  bool _hasMore = false;
  String? _error;

  // Upload progress
  String? _uploadProgress;

  // Filtering, search & sorting
  final _searchCtrl = TextEditingController();
  _PhotoFilter _filter = _PhotoFilter.all;
  _PhotoSort _sort = _PhotoSort.newest;

  // Bulk selection mode
  bool _selectionMode = false;
  final Set<String> _selectedIds = {};

  // Post-Usage Index (photo.id -> list of posts referencing it)
  bool _scanningPosts = false;
  List<FriendicaStatus> _indexedPosts = [];
  final Map<String, List<FriendicaStatus>> _usageCache = {};

  // Inspector editing state
  final _descCtrl = TextEditingController();
  bool _savingMeta = false;
  bool _mobileFiltersExpanded = false;

  static const _pageSize = 60;

  @override
  void initState() {
    super.initState();
    _loadAlbums();
    _scanPostUsages();
  }

  @override
  void dispose() {
    _searchCtrl.dispose();
    _descCtrl.dispose();
    super.dispose();
  }

  // Memoized auth header map so CachedNetworkImage doesn't restart GIF animations on setState
  String? _cachedAuthHeaderValue;
  Map<String, String>? _cachedAuthHeaders;

  Map<String, String>? _authHeaders() {
    final hdr = ref.read(accountsProvider).activeAuthHeader;
    if (hdr == null) {
      _cachedAuthHeaderValue = null;
      _cachedAuthHeaders = null;
      return null;
    }
    if (hdr != _cachedAuthHeaderValue) {
      _cachedAuthHeaderValue = hdr;
      _cachedAuthHeaders = Map.unmodifiable({'Authorization': hdr});
    }
    return _cachedAuthHeaders;
  }

  String? get _activeAccountKey => ref.read(accountsProvider).activeAccount?.id;

  // ---------------------------------------------------------------------------
  // Post-Usage Scanner: finds which posts reference any photo
  // ---------------------------------------------------------------------------

  Future<void> _scanPostUsages() async {
    final client = ref.read(apiClientProvider);
    final active = ref.read(accountsProvider).activeAccount;
    if (client == null || active == null) return;
    setState(() => _scanningPosts = true);
    try {
      final byId = <String, FriendicaStatus>{};

      // 1. Instant local SQLite cache (all cached streams)
      final cached = await ref
          .read(localDatabaseProvider)
          .loadAllCachedStatusesForAccount(active.id, limit: 400);
      for (final s in cached) {
        final d = s.displayStatus;
        byId[d.id] = d;
      }

      // 2. Fetch up to 120 of the user's own posts (including media & replies) from server
      String? cursor;
      for (int page = 0; page < 3; page++) {
        final res = await client.getAccountStatuses(
          active.accountId,
          order: TimelineOrder.created,
          limit: 40,
          maxId: cursor,
          excludeReplies: false,
        );
        for (final s in res.items) {
          final d = s.displayStatus;
          byId[d.id] = d;
        }
        if (res.nextCursor == null || res.items.isEmpty) break;
        cursor = res.nextCursor;
      }

      if (!mounted) return;
      final all = byId.values.toList()
        ..sort((a, b) => b.createdAt.compareTo(a.createdAt));
      setState(() {
        _indexedPosts = all;
        _usageCache.clear();
      });
    } catch (_) {
      // Non-fatal: usage scanning is an enhancement
    } finally {
      if (mounted) setState(() => _scanningPosts = false);
    }
  }

  List<FriendicaStatus> _postsUsingPhoto(FriendicaPhoto photo) {
    if (photo.id.isEmpty) return const [];
    final cached = _usageCache[photo.id];
    if (cached != null) return cached;

    final needle = photo.id.toLowerCase();
    final hits = <FriendicaStatus>[];
    for (final s in _indexedPosts) {
      bool matched = false;
      for (final m in s.mediaAttachments) {
        if (m.url.toLowerCase().contains(needle) ||
            (m.previewUrl?.toLowerCase().contains(needle) ?? false) ||
            (photo.mediaId != null && m.id == photo.mediaId.toString())) {
          matched = true;
          break;
        }
      }
      if (!matched) {
        final html = '${s.content} ${s.friendica?.content ?? ''}'.toLowerCase();
        if (html.contains(needle)) {
          matched = true;
        }
      }
      if (matched) hits.add(s);
    }
    _usageCache[photo.id] = hits;
    return hits;
  }

  // ---------------------------------------------------------------------------
  // Album & Photo Loading (merges Server Albums + Local Empty Albums)
  // ---------------------------------------------------------------------------

  Future<void> _loadAlbums({String? selectAlbumName}) async {
    final client = ref.read(apiClientProvider);
    final accKey = _activeAccountKey;
    if (client == null) return;
    setState(() {
      _loadingAlbums = true;
      _error = null;
    });
    try {
      final serverAlbums = await client.getPhotoAlbums();
      final localEmpty = accKey != null
          ? await ref.read(localDatabaseProvider).loadLocalEmptyAlbums(accKey)
          : const <String>[];

      // Drop any local empty album that now exists on the server
      final serverNames = serverAlbums.map((a) => a.name.toLowerCase()).toSet();
      final stillLocal =
          localEmpty.where((n) => !serverNames.contains(n.toLowerCase())).toList();
      if (accKey != null && stillLocal.length != localEmpty.length) {
        await ref.read(localDatabaseProvider).saveLocalEmptyAlbums(accKey, stillLocal);
      }

      final merged = <FriendicaPhotoAlbum>[
        ...stillLocal.map(
          (name) => FriendicaPhotoAlbum(name: name, count: 0, isLocalDraft: true),
        ),
        ...serverAlbums,
      ];

      if (!mounted) return;
      setState(() {
        _localEmptyAlbums = stillLocal;
        _albums = merged;
      });

      final savedAlbum = (selectAlbumName == null && _selectedAlbum == null && accKey != null)
          ? await ref.read(localDatabaseProvider).getPref('last_photo_album_$accKey')
          : null;
      final target = selectAlbumName ?? _selectedAlbum ?? savedAlbum;
      if (merged.isNotEmpty) {
        final keep = target != null && merged.any((a) => a.name == target)
            ? target
            : merged.first.name;
        await _selectAlbum(keep);
      } else {
        setState(() {
          _selectedAlbum = null;
          _photos = [];
          _selectedPhoto = null;
          _selectedDetail = null;
        });
      }
    } catch (e) {
      if (mounted) setState(() => _error = e.toString());
    } finally {
      if (mounted) setState(() => _loadingAlbums = false);
    }
  }

  bool _isAlbumLocalOnly(String name) =>
      _albums.any((a) => a.name == name && a.isLocalDraft);

  Future<void> _selectAlbum(String name) async {
    final client = ref.read(apiClientProvider);
    if (client == null) return;
    final accKey = _activeAccountKey;
    if (accKey != null) {
      ref.read(localDatabaseProvider).setPref('last_photo_album_$accKey', name);
    }
    setState(() {
      _selectedAlbum = name;
      _selectedIds.clear();
      _selectionMode = false;
      _error = null;
    });

    // Empty local draft album — no server call needed
    if (_isAlbumLocalOnly(name)) {
      setState(() {
        _photos = [];
        _hasMore = false;
        _loadingPhotos = false;
        _selectedPhoto = null;
        _selectedDetail = null;
      });
      return;
    }

    setState(() => _loadingPhotos = true);
    try {
      final photos = await client.getPhotoAlbumPhotos(
        name,
        limit: _pageSize,
        offset: 0,
        latestFirst: true,
      );
      if (!mounted) return;
      setState(() {
        _photos = photos;
        _hasMore = photos.length >= _pageSize;
        if (_selectedPhoto != null && photos.any((p) => p.id == _selectedPhoto!.id)) {
          _selectedPhoto = photos.firstWhere((p) => p.id == _selectedPhoto!.id);
        } else {
          _selectedPhoto = photos.isNotEmpty ? photos.first : null;
        }
      });
      if (_selectedPhoto != null) {
        _inspectPhoto(_selectedPhoto!, openMobileSheet: false);
      } else {
        setState(() => _selectedDetail = null);
      }
    } catch (e) {
      if (mounted) setState(() => _error = e.toString());
    } finally {
      if (mounted) setState(() => _loadingPhotos = false);
    }
  }

  Future<void> _loadMorePhotos() async {
    final client = ref.read(apiClientProvider);
    final album = _selectedAlbum;
    if (client == null || album == null || _loadingMore || _isAlbumLocalOnly(album)) return;
    setState(() => _loadingMore = true);
    try {
      final more = await client.getPhotoAlbumPhotos(
        album,
        limit: _pageSize,
        offset: _photos.length,
        latestFirst: true,
      );
      if (mounted) {
        setState(() {
          _photos = [..._photos, ...more];
          _hasMore = more.length >= _pageSize;
        });
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Fehler: $e')));
      }
    } finally {
      if (mounted) setState(() => _loadingMore = false);
    }
  }

  /// Loads all remaining pages of the currently selected album so search & filters
  /// cover every single photo (e.g. all 402 photos instead of only the first 60).
  Future<void> _loadAllAlbumPhotos() async {
    final client = ref.read(apiClientProvider);
    final album = _selectedAlbum;
    if (client == null ||
        album == null ||
        _loadingAllAlbum ||
        _loadingMore ||
        !_hasMore ||
        _isAlbumLocalOnly(album)) {
      return;
    }

    setState(() => _loadingAllAlbum = true);
    try {
      while (mounted && _selectedAlbum == album && _hasMore) {
        final more = await client.getPhotoAlbumPhotos(
          album,
          limit: _pageSize,
          offset: _photos.length,
          latestFirst: true,
        );
        if (!mounted || _selectedAlbum != album) break;
        if (more.isEmpty) {
          setState(() => _hasMore = false);
          break;
        }
        final existingIds = _photos.map((p) => p.id).toSet();
        final fresh = more.where((p) => !existingIds.contains(p.id)).toList();
        setState(() {
          _photos = [..._photos, ...fresh];
          _hasMore = more.length >= _pageSize && fresh.isNotEmpty;
        });
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Fehler: $e')));
      }
    } finally {
      if (mounted) setState(() => _loadingAllAlbum = false);
    }
  }

  Future<void> _inspectPhoto(FriendicaPhoto photo, {bool openMobileSheet = true}) async {
    setState(() {
      _selectedPhoto = photo;
      _descCtrl.text = photo.desc;
      _selectedDetail = null;
      _loadingDetail = true;
    });

    final isWide = MediaQuery.sizeOf(context).width >= 960;
    if (!isWide && openMobileSheet && mounted) {
      showModalBottomSheet<void>(
        context: context,
        isScrollControlled: true,
        useSafeArea: true,
        builder: (ctx) => SizedBox(
          height: MediaQuery.sizeOf(ctx).height * 0.88,
          child: StatefulBuilder(
            builder: (_, _) => _buildInspectorPane(ctx, isSheet: true),
          ),
        ),
      );
    }

    final client = ref.read(apiClientProvider);
    if (client == null) return;
    try {
      final detail = await client.getPhotoDetail(photo.id);
      if (mounted && _selectedPhoto?.id == photo.id) {
        setState(() {
          _selectedDetail = detail;
          if (detail != null) {
            _selectedPhoto = detail.photo;
            _descCtrl.text = detail.photo.desc;
            // Update list entry with richer metadata (ACL, datasize, scales)
            _photos = _photos
                .map((item) => item.id == detail.photo.id ? detail.photo : item)
                .toList();
          }
          _loadingDetail = false;
        });
      }
    } catch (_) {
      if (mounted && _selectedPhoto?.id == photo.id) {
        setState(() => _loadingDetail = false);
      }
    }
  }

  // ---------------------------------------------------------------------------
  // Empty Album Creation (NO forced file dialog!)
  // ---------------------------------------------------------------------------

  Future<void> _createEmptyAlbum() async {
    final accKey = _activeAccountKey;
    if (accKey == null) return;
    final ctrl = TextEditingController();
    bool uploadRightAway = false;

    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDialogState) => AlertDialog(
          insetPadding: responsiveDialogInsetPadding(ctx),
          title: const Text('Neues Fotoalbum anlegen'),
          content: ResponsiveDialogContent(
            size: DialogSize.medium,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                TextField(
                  controller: ctrl,
                  autofocus: true,
                  decoration: const InputDecoration(
                    labelText: 'Albumname',
                    hintText: 'z. B. Urlaub 2026, Wallpapers, Blog-Grafiken…',
                  ),
                  onSubmitted: (_) => Navigator.pop(ctx, true),
                ),
                const SizedBox(height: 10),
                Text(
                  'Du kannst das Album leer anlegen und später Fotos hochladen oder aus anderen Alben hierher verschieben.',
                  style: Theme.of(ctx)
                      .textTheme
                      .bodySmall
                      ?.copyWith(color: Theme.of(ctx).colorScheme.onSurfaceVariant),
                ),
                const SizedBox(height: 8),
                CheckboxListTile(
                  contentPadding: EdgeInsets.zero,
                  dense: true,
                  title: const Text('Direkt im Anschluss Fotos auswählen'),
                  value: uploadRightAway,
                  onChanged: (v) => setDialogState(() => uploadRightAway = v ?? false),
                ),
              ],
            ),
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Abbrechen')),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('Album erstellen'),
            ),
          ],
        ),
      ),
    );

    final name = ctrl.text.trim();
    if (confirmed != true || name.isEmpty) return;

    // Check if album already exists
    if (_albums.any((a) => a.name.toLowerCase() == name.toLowerCase())) {
      final existing = _albums.firstWhere((a) => a.name.toLowerCase() == name.toLowerCase());
      await _selectAlbum(existing.name);
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Album „${existing.name}“ existiert bereits und wurde geöffnet.')),
        );
      }
      return;
    }

    final updatedLocal = [name, ..._localEmptyAlbums];
    await ref.read(localDatabaseProvider).saveLocalEmptyAlbums(accKey, updatedLocal);
    if (!mounted) return;
    setState(() {
      _localEmptyAlbums = updatedLocal;
      _albums = [
        FriendicaPhotoAlbum(name: name, count: 0, isLocalDraft: true),
        ..._albums,
      ];
    });
    await _selectAlbum(name);

    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Leeres Album „$name“ angelegt.')),
      );
    }
    if (uploadRightAway) {
      await _uploadPhotos(targetAlbum: name);
    }
  }

  // ---------------------------------------------------------------------------
  // Multi-File Upload with Description & Circle Visibility
  // ---------------------------------------------------------------------------

  Future<void> _uploadPhotos({String? targetAlbum, List<File>? preselectedFiles}) async {
    final client = ref.read(apiClientProvider);
    if (client == null) return;
    final album = targetAlbum ?? _selectedAlbum;
    if (album == null) {
      await _createEmptyAlbum();
      return;
    }

    final List<File> files;
    if (preselectedFiles != null) {
      files = preselectedFiles;
    } else {
      final picked = await FilePicker.pickFiles(
        type: FileType.image,
        dialogTitle: 'Fotos für „$album“ auswählen (Mehrfachauswahl möglich)',
      );
      files = picked.where((f) => f.path != null).map((f) => File(f.path!)).toList();
    }
    if (files.isEmpty || !mounted) return;

    // Show quick upload options dialog (description + optional circle restriction)
    final descCtrl = TextEditingController();
    final circles = ref.read(circlesWithMembersProvider).asData?.value ?? const <FriendicaCircle>[];
    final selectedGids = <int>{};

    final proceed = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDialogState) {
          final isDesktop = isDesktopDialogViewport(ctx);
          return AlertDialog(
            insetPadding: responsiveDialogInsetPadding(ctx),
            title: Text(
              files.length == 1
                  ? '1 Foto nach „$album“ hochladen'
                  : '${files.length} Fotos nach „$album“ hochladen',
            ),
            content: ResponsiveDialogContent(
              size: DialogSize.medium,
              child: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      files.map((f) => p.basename(f.path)).take(5).join(', ') +
                          (files.length > 5 ? ' (+${files.length - 5} weitere)' : ''),
                      style: Theme.of(ctx).textTheme.bodySmall,
                    ),
                    const SizedBox(height: 12),
                    TextField(
                      controller: descCtrl,
                      decoration: const InputDecoration(
                        labelText: 'Beschreibung / Alt-Text (Klartext, optional)',
                        hintText: 'Bildbeschreibung für Barrierefreiheit & Fotosuche (reiner Text, kein BBCode)',
                        alignLabelWithHint: true,
                      ),
                      minLines: isDesktop ? 5 : 3,
                      maxLines: isDesktop ? 10 : 5,
                    ),
                    if (circles.isNotEmpty) ...[
                      const SizedBox(height: 14),
                      Text(
                        'Sichtbarkeit (leer = öffentlich):',
                        style: Theme.of(ctx)
                            .textTheme
                            .labelMedium
                            ?.copyWith(fontWeight: FontWeight.w700),
                      ),
                      const SizedBox(height: 6),
                      Wrap(
                        spacing: 6,
                        runSpacing: 6,
                        children: circles.map((c) {
                          final active = selectedGids.contains(c.gid);
                          return FilterChip(
                            label: Text('${c.name} (${c.members.length})'),
                            selected: active,
                            onSelected: (v) => setDialogState(() {
                              if (v) {
                                selectedGids.add(c.gid);
                              } else {
                                selectedGids.remove(c.gid);
                              }
                            }),
                          );
                        }).toList(),
                      ),
                    ],
                  ],
                ),
              ),
            ),
            actions: [
              TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Abbrechen')),
              FilledButton.icon(
                onPressed: () => Navigator.pop(ctx, true),
                icon: const Icon(Icons.cloud_upload_rounded, size: 17),
                label: const Text('Hochladen'),
              ),
            ],
          );
        },
      ),
    );

    if (proceed != true) return;

    int uploaded = 0;
    String? lastError;
    for (int i = 0; i < files.length; i++) {
      if (mounted) {
        setState(() => _uploadProgress = 'Lade hoch (${i + 1}/${files.length}): ${p.basename(files[i].path)}');
      }
      try {
        await client.uploadPhotoToAlbum(
          file: files[i],
          album: album,
          description: descCtrl.text.trim(),
          allowGids: selectedGids.toList(),
        );
        uploaded++;
      } catch (e) {
        lastError = '$e';
      }
    }

    if (mounted) {
      setState(() => _uploadProgress = null);
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            lastError == null
                ? '$uploaded Foto(s) in „$album“ hochgeladen.'
                : '$uploaded/${files.length} hochgeladen. Fehler: $lastError',
          ),
        ),
      );
      await _loadAlbums(selectAlbumName: album);
    }
  }

  // ---------------------------------------------------------------------------
  // Album Rename & Delete
  // ---------------------------------------------------------------------------

  Future<void> _renameSelectedAlbum() async {
    final album = _selectedAlbum;
    final client = ref.read(apiClientProvider);
    final accKey = _activeAccountKey;
    if (album == null || client == null) return;

    final ctrl = TextEditingController(text: album);
    final next = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        insetPadding: responsiveDialogInsetPadding(ctx),
        title: const Text('Album umbenennen'),
        content: ResponsiveDialogContent(
          size: DialogSize.compact,
          child: TextField(
            controller: ctrl,
            autofocus: true,
            decoration: const InputDecoration(labelText: 'Neuer Albumname'),
            onSubmitted: (v) => Navigator.pop(ctx, v),
          ),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Abbrechen')),
          FilledButton(onPressed: () => Navigator.pop(ctx, ctrl.text), child: const Text('Speichern')),
        ],
      ),
    );
    if (next == null || next.trim().isEmpty || next.trim() == album) return;

    if (_isAlbumLocalOnly(album)) {
      if (accKey != null) {
        final updated = _localEmptyAlbums.map((n) => n == album ? next.trim() : n).toList();
        await ref.read(localDatabaseProvider).saveLocalEmptyAlbums(accKey, updated);
      }
      await _loadAlbums(selectAlbumName: next.trim());
      return;
    }

    try {
      await client.renamePhotoAlbum(album, next.trim());
      await _loadAlbums(selectAlbumName: next.trim());
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Fehler: $e')));
      }
    }
  }

  Future<void> _deleteSelectedAlbum() async {
    final album = _selectedAlbum;
    final client = ref.read(apiClientProvider);
    final accKey = _activeAccountKey;
    if (album == null || client == null) return;

    final isLocal = _isAlbumLocalOnly(album);
    final albumObj = _albums.firstWhere((a) => a.name == album);

    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(isLocal ? 'Leeres Album entfernen?' : 'Album „$album“ komplett löschen?'),
        content: Text(
          isLocal
              ? 'Das lokale leere Album „$album“ wird aus deiner Liste entfernt.'
              : 'ACHTUNG: Alle ${albumObj.count} Fotos in „$album“ werden dauerhaft vom Friendica-Server gelöscht!',
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Abbrechen')),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: Theme.of(ctx).colorScheme.error),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Löschen'),
          ),
        ],
      ),
    );
    if (ok != true) return;

    if (isLocal) {
      if (accKey != null) {
        final updated = _localEmptyAlbums.where((n) => n != album).toList();
        await ref.read(localDatabaseProvider).saveLocalEmptyAlbums(accKey, updated);
      }
      _selectedAlbum = null;
      await _loadAlbums();
      return;
    }

    try {
      await client.deletePhotoAlbum(album);
      _selectedAlbum = null;
      await _loadAlbums();
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Fehler: $e')));
      }
    }
  }

  // ---------------------------------------------------------------------------
  // Photo Actions: Update Metadata, Move, ACL, Delete, Save, Avatar, Post
  // ---------------------------------------------------------------------------

  Future<void> _openLargeAltTextDialog(FriendicaPhoto photo) async {
    final ctrl = TextEditingController(text: _descCtrl.text);
    final headers = _authHeaders();
    final previewUrl = photo.fullUrl;
    bool? saved;
    try {
      saved = await showDialog<bool>(
        context: context,
        builder: (ctx) => StatefulBuilder(
          builder: (ctx, setLocal) {
            final isDesktop = isDesktopDialogViewport(ctx);
            final cs = Theme.of(ctx).colorScheme;

            final photoPreview = Container(
              height: isDesktop ? 360 : 180,
              decoration: BoxDecoration(
                color: cs.surfaceContainerHighest.withValues(alpha: 0.45),
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: cs.outlineVariant.withValues(alpha: 0.5)),
              ),
              clipBehavior: Clip.antiAlias,
              child: previewUrl.isNotEmpty
                  ? InteractiveViewer(
                      maxScale: 4,
                      child: CachedNetworkImage(
                        imageUrl: previewUrl,
                        httpHeaders: headers,
                        fit: BoxFit.contain,
                        placeholder: (_, _) => const Center(child: CircularProgressIndicator()),
                        errorWidget: (_, _, _) => const Center(
                          child: Icon(Icons.broken_image_outlined, size: 36),
                        ),
                      ),
                    )
                  : const Center(child: Icon(Icons.photo_outlined, size: 36)),
            );

            final textArea = Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              mainAxisSize: MainAxisSize.min,
              children: [
                TextField(
                  controller: ctrl,
                  autofocus: true,
                  onChanged: (_) => setLocal(() {}),
                  minLines: isDesktop ? 12 : 5,
                  maxLines: isDesktop ? 18 : 10,
                  decoration: const InputDecoration(
                    labelText: 'Beschreibung / Alt-Text',
                    hintText:
                        'Beschreibe, was auf dem Bild zu sehen ist (reiner Text, kein BBCode — wird von Friendica als Bildbeschreibung & Alt-Text genutzt)…',
                    alignLabelWithHint: true,
                    border: OutlineInputBorder(),
                  ),
                ),
                const SizedBox(height: 6),
                Text(
                  '${ctrl.text.trim().length} Zeichen • Reiner Text (Friendica rendert in Foto-Alt-Texten kein BBCode)',
                  style: Theme.of(ctx)
                      .textTheme
                      .bodySmall
                      ?.copyWith(color: cs.onSurfaceVariant),
                ),
              ],
            );

            return AlertDialog(
              insetPadding: responsiveDialogInsetPadding(ctx),
              title: Row(
                children: [
                  Icon(Icons.subtitles_outlined, color: cs.primary, size: 22),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Text(
                      'Alt-Text & Beschreibung — ${photo.filename}',
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                ],
              ),
              content: ResponsiveDialogContent(
                size: DialogSize.large,
                child: SingleChildScrollView(
                  child: isDesktop
                      ? Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Expanded(flex: 4, child: photoPreview),
                            const SizedBox(width: 16),
                            Expanded(flex: 6, child: textArea),
                          ],
                        )
                      : Column(
                          mainAxisSize: MainAxisSize.min,
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            photoPreview,
                            const SizedBox(height: 12),
                            textArea,
                          ],
                        ),
                ),
              ),
              actions: [
                TextButton(
                  onPressed: () => Navigator.pop(ctx, false),
                  child: const Text('Abbrechen'),
                ),
                FilledButton.icon(
                  onPressed: () => Navigator.pop(ctx, true),
                  icon: const Icon(Icons.save_rounded, size: 17),
                  label: const Text('Speichern'),
                ),
              ],
            );
          },
        ),
      );
      if (saved == true && mounted) {
        _descCtrl.text = ctrl.text;
        await _savePhotoDescription(photo);
      }
    } finally {
      ctrl.dispose();
    }
  }

  Future<void> _savePhotoDescription(FriendicaPhoto photo) async {
    final client = ref.read(apiClientProvider);
    if (client == null || _savingMeta) return;
    setState(() => _savingMeta = true);
    try {
      final desc = _descCtrl.text.trim();
      await client.updatePhoto(
        photoId: photo.id,
        album: photo.album,
        description: desc,
      );
      final updated = photo.copyWith(desc: desc);
      if (mounted) {
        setState(() {
          _selectedPhoto = updated;
          _photos = _photos.map((p) => p.id == photo.id ? updated : p).toList();
          _savingMeta = false;
        });
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Beschreibung gespeichert.')),
        );
      }
    } catch (e) {
      if (mounted) {
        setState(() => _savingMeta = false);
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Fehler: $e')));
      }
    }
  }

  Future<void> _movePhotosToAlbum(List<FriendicaPhoto> photosToMove, String targetAlbum) async {
    final client = ref.read(apiClientProvider);
    if (client == null || photosToMove.isEmpty) return;

    int moved = 0;
    for (final photo in photosToMove) {
      if (photo.album == targetAlbum) continue;
      try {
        await client.updatePhoto(
          photoId: photo.id,
          album: photo.album,
          newAlbum: targetAlbum,
        );
        moved++;
      } catch (_) {}
    }

    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('$moved Foto(s) nach „$targetAlbum“ verschoben.')),
      );
      setState(() {
        _selectionMode = false;
        _selectedIds.clear();
      });
      await _loadAlbums(selectAlbumName: _selectedAlbum);
    }
  }

  Future<void> _promptMovePhotos(List<FriendicaPhoto> photosToMove) async {
    final choices = _albums.map((a) => a.name).where((n) => n != _selectedAlbum).toList();
    final newAlbumCtrl = TextEditingController();
    String? chosen = choices.isNotEmpty ? choices.first : null;

    final target = await showDialog<String>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDialogState) => AlertDialog(
          insetPadding: responsiveDialogInsetPadding(ctx),
          title: Text(
            photosToMove.length == 1
                ? 'Foto in anderes Album verschieben'
                : '${photosToMove.length} Fotos verschieben',
          ),
          content: ResponsiveDialogContent(
            size: DialogSize.compact,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (choices.isNotEmpty) ...[
                  const Text('Ziel-Album wählen:'),
                  const SizedBox(height: 8),
                  DropdownButtonFormField<String>(
                    initialValue: chosen,
                    isExpanded: true,
                    items: choices
                        .map((n) => DropdownMenuItem(value: n, child: Text(n)))
                        .toList(),
                    onChanged: (v) => setDialogState(() => chosen = v),
                  ),
                  const SizedBox(height: 12),
                  const Text('Oder neuen Albumnamen eingeben:'),
                  const SizedBox(height: 6),
                ],
                TextField(
                  controller: newAlbumCtrl,
                  decoration: const InputDecoration(
                    hintText: 'Neuer Albumname (optional)',
                  ),
                ),
              ],
            ),
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Abbrechen')),
            FilledButton(
              onPressed: () {
                final custom = newAlbumCtrl.text.trim();
                Navigator.pop(ctx, custom.isNotEmpty ? custom : chosen);
              },
              child: const Text('Verschieben'),
            ),
          ],
        ),
      ),
    );
    if (target != null && target.trim().isNotEmpty) {
      await _movePhotosToAlbum(photosToMove, target.trim());
    }
  }

  Future<void> _editPhotoVisibility(FriendicaPhoto photo) async {
    final client = ref.read(apiClientProvider);
    if (client == null) return;
    final circles = ref.read(circlesWithMembersProvider).asData?.value ?? const <FriendicaCircle>[];
    final selectedGids = photo.allowGidList.toSet();

    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDialogState) => AlertDialog(
          insetPadding: responsiveDialogInsetPadding(ctx),
          title: const Text('Sichtbarkeit / Kreise ändern'),
          content: ResponsiveDialogContent(
            size: DialogSize.medium,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  selectedGids.isEmpty
                      ? 'Aktuell: Öffentlich (alle dürfen das Foto sehen)'
                      : 'Aktuell: Nur ausgewählte Kreise (${selectedGids.length})',
                  style: Theme.of(ctx).textTheme.bodySmall,
                ),
                const SizedBox(height: 12),
                if (circles.isEmpty)
                  const Text('Keine Kreise gefunden.')
                else
                  Wrap(
                    spacing: 6,
                    runSpacing: 6,
                    children: circles.map((c) {
                      final active = selectedGids.contains(c.gid);
                      return FilterChip(
                        label: Text('${c.name} (${c.members.length})'),
                        selected: active,
                        onSelected: (v) => setDialogState(() {
                          if (v) {
                            selectedGids.add(c.gid);
                          } else {
                            selectedGids.remove(c.gid);
                          }
                        }),
                      );
                    }).toList(),
                  ),
                const SizedBox(height: 10),
                TextButton(
                  onPressed: () => setDialogState(() => selectedGids.clear()),
                  child: const Text('Auf „Öffentlich“ zurücksetzen'),
                ),
              ],
            ),
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Abbrechen')),
            FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Speichern')),
          ],
        ),
      ),
    );
    if (ok != true) return;

    try {
      await client.updatePhoto(
        photoId: photo.id,
        album: photo.album,
        allowGids: selectedGids.toList(),
        allowCids: const [],
        denyGids: const [],
        denyCids: const [],
      );
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Zugriffsrechte aktualisiert.')),
        );
        await _inspectPhoto(photo, openMobileSheet: false);
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Fehler: $e')));
      }
    }
  }

  Future<void> _deletePhotos(List<FriendicaPhoto> toDelete) async {
    final client = ref.read(apiClientProvider);
    if (client == null || toDelete.isEmpty) return;

    final usedCount = toDelete.where((p) => _postsUsingPhoto(p).isNotEmpty).length;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(
          toDelete.length == 1
              ? 'Foto endgültig löschen?'
              : '${toDelete.length} Fotos endgültig löschen?',
        ),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              toDelete.length == 1
                  ? 'Das Foto „${toDelete.first.filename}“ wird dauerhaft vom Server entfernt.'
                  : 'Die ${toDelete.length} ausgewählten Fotos werden dauerhaft vom Server entfernt.',
            ),
            if (usedCount > 0) ...[
              const SizedBox(height: 12),
              Container(
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: Theme.of(ctx).colorScheme.errorContainer.withValues(alpha: 0.4),
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Row(
                  children: [
                    Icon(Icons.warning_amber_rounded, color: Theme.of(ctx).colorScheme.error),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        '$usedCount davon wird aktuell in Beiträgen verwendet! Nach dem Löschen ist das Bild dort nicht mehr sichtbar.',
                        style: TextStyle(
                          fontSize: 12.5,
                          fontWeight: FontWeight.w600,
                          color: Theme.of(ctx).colorScheme.onErrorContainer,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ],
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Abbrechen')),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: Theme.of(ctx).colorScheme.error),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Löschen'),
          ),
        ],
      ),
    );
    if (ok != true) return;

    final deletedIds = <String>{};
    for (final photo in toDelete) {
      try {
        await client.deletePhoto(photo.id);
        deletedIds.add(photo.id);
      } catch (_) {}
    }

    if (mounted) {
      setState(() {
        _photos.removeWhere((p) => deletedIds.contains(p.id));
        _selectedIds.removeAll(deletedIds);
        if (_selectedPhoto != null && deletedIds.contains(_selectedPhoto!.id)) {
          _selectedPhoto = _photos.isNotEmpty ? _photos.first : null;
          _selectedDetail = null;
        }
        if (_selectedIds.isEmpty) _selectionMode = false;
      });
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('${deletedIds.length} Foto(s) gelöscht.')),
      );
      await _loadAlbums(selectAlbumName: _selectedAlbum);
    }
  }

  Future<void> _downloadPhoto(FriendicaPhoto photo) async {
    final client = ref.read(apiClientProvider);
    if (client == null) return;
    try {
      final bytes = await client.downloadBytes(photo.fullUrl);
      final name = photo.filename.isNotEmpty ? photo.filename : '${photo.id}.jpg';
      final saved = await FilePicker.saveFile(
        fileName: name,
        bytes: bytes,
        mimeType: photo.mimeType.isNotEmpty ? photo.mimeType : 'image/jpeg',
        dialogTitle: 'Foto speichern',
      );
      if (saved != null && mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Foto „$name“ gespeichert.')),
        );
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Download-Fehler: $e')));
      }
    }
  }

  Future<void> _setAsProfileAvatar(FriendicaPhoto photo) async {
    final client = ref.read(apiClientProvider);
    if (client == null) return;

    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        insetPadding: responsiveDialogInsetPadding(ctx),
        title: const Text('Als Profilbild verwenden?'),
        content: ResponsiveDialogContent(
          size: DialogSize.compact,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              ClipRRect(
                borderRadius: BorderRadius.circular(12),
                child: SizedBox(
                  height: 160,
                  child: CachedNetworkImage(
                    imageUrl: photo.thumbUrl,
                    httpHeaders: _authHeaders(),
                    fit: BoxFit.contain,
                    errorWidget: (_, _, _) =>
                        const Center(child: Icon(Icons.photo_outlined, size: 36)),
                  ),
                ),
              ),
              const SizedBox(height: 12),
              Text(
                '„${photo.filename}“ ersetzt dein aktuelles Profilbild. '
                'Das neue Bild ist sofort für alle sichtbar, die dein Profil sehen.',
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Abbrechen'),
          ),
          FilledButton.icon(
            onPressed: () => Navigator.pop(ctx, true),
            icon: const Icon(Icons.account_circle_outlined, size: 17),
            label: const Text('Profilbild ändern'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;

    try {
      final bytes = await client.downloadBytes(photo.fullUrl);
      final tmpDir = await getTemporaryDirectory();
      final ext = p.extension(photo.filename).isNotEmpty ? p.extension(photo.filename) : '.jpg';
      final tmpFile = File(p.join(tmpDir.path, 'rarounic_avatar_${photo.id}$ext'));
      await tmpFile.writeAsBytes(bytes, flush: true);
      final fresh = await client.updateProfileImage(tmpFile);
      await ref.read(accountsProvider.notifier).refreshActiveAccount(fresh);
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Foto als Profilbild übernommen!')),
        );
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Fehler: $e')));
      }
    }
  }

  // ---------------------------------------------------------------------------
  // Filtered & Sorted Photos
  // ---------------------------------------------------------------------------

  List<FriendicaPhoto> _visiblePhotos() {
    final rawQ = _searchCtrl.text.trim().toLowerCase();
    final terms = rawQ.isEmpty
        ? const <String>[]
        : rawQ.split(RegExp(r'\s+')).where((t) => t.isNotEmpty).toList();

    var list = _photos.where((photo) {
      if (terms.isNotEmpty) {
        final linkedPosts = _postsUsingPhoto(photo);
        final buf = StringBuffer()
          ..write(photo.filename.toLowerCase())
          ..write(' ')
          ..write(photo.desc.toLowerCase())
          ..write(' ')
          ..write(photo.title.toLowerCase())
          ..write(' ')
          ..write(photo.id.toLowerCase());
        for (final post in linkedPosts) {
          buf
            ..write(' ')
            ..write(post.plainText.toLowerCase())
            ..write(' ')
            ..write((post.friendica?.title ?? '').toLowerCase())
            ..write(' ')
            ..write(post.spoilerText.toLowerCase());
          for (final tag in post.tags) {
            final cleanTag = tag.toLowerCase();
            buf
              ..write(' #')
              ..write(cleanTag)
              ..write(' ')
              ..write(cleanTag);
          }
        }
        final haystack = buf.toString();
        for (final term in terms) {
          if (!haystack.contains(term)) return false;
        }
      }
      return switch (_filter) {
        _PhotoFilter.all => true,
        _PhotoFilter.used => _postsUsingPhoto(photo).isNotEmpty,
        _PhotoFilter.unused => _postsUsingPhoto(photo).isEmpty,
        _PhotoFilter.restricted => photo.isPrivate,
      };
    }).toList();

    switch (_sort) {
      case _PhotoSort.newest:
        list.sort((a, b) => (b.created ?? DateTime(1970)).compareTo(a.created ?? DateTime(1970)));
      case _PhotoSort.oldest:
        list.sort((a, b) => (a.created ?? DateTime(1970)).compareTo(b.created ?? DateTime(1970)));
      case _PhotoSort.largest:
        list.sort((a, b) => b.effectiveSizeBytes.compareTo(a.effectiveSizeBytes));
      case _PhotoSort.name:
        list.sort((a, b) => a.filename.toLowerCase().compareTo(b.filename.toLowerCase()));
    }
    return list;
  }

  // ---------------------------------------------------------------------------
  // UI Build
  // ---------------------------------------------------------------------------

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final headers = _authHeaders();
    final screenWidth = MediaQuery.sizeOf(context).width;
    final isWide = screenWidth >= 960;
    final isPhone = screenWidth < 600;
    final visible = _visiblePhotos();
    final usedTotal = _photos.where((p) => _postsUsingPhoto(p).isNotEmpty).length;
    final unusedTotal = _photos.length - usedTotal;
    final hasActivePhotoFilter = _filter != _PhotoFilter.all ||
        _searchCtrl.text.trim().isNotEmpty ||
        _sort != _PhotoSort.newest;

    return Column(
      children: [
        // Studio Header Toolbar: sleek single-row action bar on mobile, full studio header on desktop
        if (!widget.embedded && !isWide)
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
            decoration: BoxDecoration(
              color: Theme.of(context).cardTheme.color,
              border: Border(bottom: BorderSide(color: cs.outlineVariant.withValues(alpha: 0.55))),
            ),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    _selectedAlbum != null
                        ? '$_selectedAlbum (${_photos.length})'
                        : '${_albums.length} Alben',
                    style: Theme.of(context)
                        .textTheme
                        .titleSmall
                        ?.copyWith(fontWeight: FontWeight.w800),
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                if (_selectedAlbum != null)
                  FilledButton.tonalIcon(
                    style: FilledButton.styleFrom(
                      visualDensity: VisualDensity.compact,
                      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                    ),
                    onPressed: _uploadProgress != null ? null : _uploadPhotos,
                    icon: const Icon(Icons.upload_rounded, size: 16),
                    label: const Text('Upload', style: TextStyle(fontSize: 12.5)),
                  ),
                IconButton(
                  tooltip: 'Neues Album',
                  visualDensity: VisualDensity.compact,
                  onPressed: _createEmptyAlbum,
                  icon: const Icon(Icons.create_new_folder_outlined, size: 20),
                ),
                if (_photos.isNotEmpty)
                  IconButton(
                    tooltip: 'Filter & Suche',
                    visualDensity: VisualDensity.compact,
                    onPressed: () =>
                        setState(() => _mobileFiltersExpanded = !_mobileFiltersExpanded),
                    icon: Badge(
                      isLabelVisible: hasActivePhotoFilter,
                      child: Icon(
                        _mobileFiltersExpanded
                            ? Icons.filter_alt_rounded
                            : Icons.filter_alt_outlined,
                        size: 20,
                        color: (_mobileFiltersExpanded || hasActivePhotoFilter)
                            ? cs.primary
                            : null,
                      ),
                    ),
                  ),
                if (_photos.isNotEmpty)
                  IconButton(
                    tooltip: _selectionMode ? 'Auswahl beenden' : 'Mehrfachauswahl',
                    visualDensity: VisualDensity.compact,
                    onPressed: () => setState(() {
                      _selectionMode = !_selectionMode;
                      if (!_selectionMode) _selectedIds.clear();
                    }),
                    icon: Icon(
                      _selectionMode ? Icons.check_box_rounded : Icons.checklist_rounded,
                      size: 20,
                      color: _selectionMode ? cs.primary : null,
                    ),
                  ),
                if (_selectedAlbum != null)
                  PopupMenuButton<String>(
                    tooltip: 'Album-Optionen',
                    padding: EdgeInsets.zero,
                    icon: const Icon(Icons.more_vert_rounded, size: 20),
                    onSelected: (val) {
                      if (val == 'rename') _renameSelectedAlbum();
                      if (val == 'delete') _deleteSelectedAlbum();
                      if (val == 'rescan') _scanPostUsages();
                      if (val == 'refresh') {
                        _loadAlbums(selectAlbumName: _selectedAlbum);
                        _scanPostUsages();
                      }
                    },
                    itemBuilder: (_) => [
                      const PopupMenuItem(
                        value: 'refresh',
                        child: ListTile(
                          dense: true,
                          contentPadding: EdgeInsets.zero,
                          leading: Icon(Icons.refresh_rounded, size: 18),
                          title: Text('Aktualisieren'),
                        ),
                      ),
                      const PopupMenuItem(
                        value: 'rename',
                        child: ListTile(
                          dense: true,
                          contentPadding: EdgeInsets.zero,
                          leading: Icon(Icons.drive_file_rename_outline_rounded, size: 18),
                          title: Text('Album umbenennen'),
                        ),
                      ),
                      const PopupMenuItem(
                        value: 'rescan',
                        child: ListTile(
                          dense: true,
                          contentPadding: EdgeInsets.zero,
                          leading: Icon(Icons.manage_search_rounded, size: 18),
                          title: Text('Beitrags-Verwendung scannen'),
                        ),
                      ),
                      const PopupMenuDivider(),
                      PopupMenuItem(
                        value: 'delete',
                        child: ListTile(
                          dense: true,
                          contentPadding: EdgeInsets.zero,
                          leading: Icon(Icons.delete_forever_rounded, size: 18, color: cs.error),
                          title: Text('Album löschen', style: TextStyle(color: cs.error)),
                        ),
                      ),
                    ],
                  ),
              ],
            ),
          )
        else if (!widget.embedded)
          Container(
            width: double.infinity,
            constraints: const BoxConstraints(minHeight: RarounicTheme.topBarHeight),
            alignment: Alignment.centerLeft,
            padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 6),
            decoration: BoxDecoration(
              color: Theme.of(context).cardTheme.color,
              border: Border(bottom: BorderSide(color: cs.outlineVariant.withValues(alpha: 0.6))),
            ),
            child: Wrap(
              spacing: 10,
              runSpacing: 6,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Container(
                      padding: const EdgeInsets.all(8),
                      decoration: BoxDecoration(
                        color: cs.primary.withValues(alpha: 0.14),
                        borderRadius: BorderRadius.circular(10),
                      ),
                      child: Icon(Icons.photo_library_rounded, color: cs.primary, size: 20),
                    ),
                    const SizedBox(width: 10),
                    Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          'Foto-Studio & Alben',
                          style: Theme.of(context)
                              .textTheme
                              .titleMedium
                              ?.copyWith(fontWeight: FontWeight.w800),
                        ),
                        Text(
                          '${_albums.length} Alben • ${_albums.fold<int>(0, (s, a) => s + a.count)} Fotos'
                          '${_scanningPosts ? ' • Scanne Beiträge…' : ' • ${_indexedPosts.length} Beiträge indexiert'}',
                          style: Theme.of(context)
                              .textTheme
                              .labelSmall
                              ?.copyWith(color: cs.onSurfaceVariant),
                        ),
                      ],
                    ),
                  ],
                ),
                OutlinedButton.icon(
                  onPressed: _createEmptyAlbum,
                  icon: const Icon(Icons.create_new_folder_outlined, size: 17),
                  label: const Text('Neues Album'),
                ),
                if (_selectedAlbum != null) ...[
                  FilledButton.icon(
                    onPressed: _uploadProgress != null ? null : _uploadPhotos,
                    icon: const Icon(Icons.upload_rounded, size: 17),
                    label: Text('Hochladen in „$_selectedAlbum“'),
                  ),
                  if (_photos.isNotEmpty)
                    FilterChip(
                      avatar: Icon(
                        _selectionMode ? Icons.check_box_rounded : Icons.check_box_outline_blank,
                        size: 16,
                      ),
                      label: Text(_selectionMode ? 'Auswahl (${_selectedIds.length})' : 'Auswählen'),
                      selected: _selectionMode,
                      onSelected: (v) => setState(() {
                        _selectionMode = v;
                        if (!v) _selectedIds.clear();
                      }),
                    ),
                  PopupMenuButton<String>(
                    tooltip: 'Album-Optionen',
                    icon: const Icon(Icons.more_vert_rounded),
                    onSelected: (val) {
                      if (val == 'rename') _renameSelectedAlbum();
                      if (val == 'delete') _deleteSelectedAlbum();
                      if (val == 'rescan') _scanPostUsages();
                    },
                    itemBuilder: (_) => [
                      const PopupMenuItem(
                        value: 'rename',
                        child: ListTile(
                          dense: true,
                          contentPadding: EdgeInsets.zero,
                          leading: Icon(Icons.drive_file_rename_outline_rounded, size: 18),
                          title: Text('Album umbenennen'),
                        ),
                      ),
                      const PopupMenuItem(
                        value: 'rescan',
                        child: ListTile(
                          dense: true,
                          contentPadding: EdgeInsets.zero,
                          leading: Icon(Icons.manage_search_rounded, size: 18),
                          title: Text('Beitrags-Verwendung neu scannen'),
                        ),
                      ),
                      const PopupMenuDivider(),
                      PopupMenuItem(
                        value: 'delete',
                        child: ListTile(
                          dense: true,
                          contentPadding: EdgeInsets.zero,
                          leading: Icon(Icons.delete_forever_rounded, size: 18, color: cs.error),
                          title: Text('Album löschen', style: TextStyle(color: cs.error)),
                        ),
                      ),
                    ],
                  ),
                ],
                IconButton(
                  tooltip: 'Aktualisieren',
                  onPressed: () {
                    _loadAlbums(selectAlbumName: _selectedAlbum);
                    _scanPostUsages();
                  },
                  icon: const Icon(Icons.refresh_rounded),
                ),
              ],
            ),
          ),

        if (_uploadProgress != null)
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
            color: cs.primaryContainer.withValues(alpha: 0.45),
            child: Row(
              children: [
                const SizedBox(
                  width: 16,
                  height: 16,
                  child: CircularProgressIndicator(strokeWidth: 2),
                ),
                const SizedBox(width: 10),
                Expanded(child: Text(_uploadProgress!, style: const TextStyle(fontSize: 12.5))),
              ],
            ),
          ),

        // Desktop Bulk selection bar (on Mobile, shown as a compact sticky bottom bar below the grid!)
        if (isWide && _selectionMode && _selectedIds.isNotEmpty)
          Container(
            width: double.infinity,
            alignment: Alignment.centerLeft,
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
            decoration: BoxDecoration(
              color: cs.primaryContainer.withValues(alpha: 0.5),
              border: Border(bottom: BorderSide(color: cs.outlineVariant.withValues(alpha: 0.4))),
            ),
            child: Wrap(
              spacing: 10,
              runSpacing: 6,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                Text(
                  '${_selectedIds.length} Foto(s) ausgewählt',
                  style: const TextStyle(fontWeight: FontWeight.w700),
                ),
                FilledButton.tonalIcon(
                  onPressed: () {
                    final sel = _photos.where((p) => _selectedIds.contains(p.id)).toList();
                    _promptMovePhotos(sel);
                  },
                  icon: const Icon(Icons.drive_file_move_outlined, size: 17),
                  label: const Text('In Album verschieben'),
                ),
                FilledButton.tonalIcon(
                  style: FilledButton.styleFrom(foregroundColor: cs.error),
                  onPressed: () {
                    final sel = _photos.where((p) => _selectedIds.contains(p.id)).toList();
                    _deletePhotos(sel);
                  },
                  icon: const Icon(Icons.delete_outline_rounded, size: 17),
                  label: const Text('Löschen'),
                ),
                TextButton(
                  onPressed: () => setState(() {
                    if (_selectedIds.length == visible.length) {
                      _selectedIds.clear();
                    } else {
                      _selectedIds.addAll(visible.map((e) => e.id));
                    }
                  }),
                  child: Text(
                    _selectedIds.length == visible.length ? 'Keine auswählen' : 'Alle auswählen',
                  ),
                ),
                TextButton(
                  onPressed: () => setState(() {
                    _selectionMode = false;
                    _selectedIds.clear();
                  }),
                  child: const Text('Abbrechen'),
                ),
              ],
            ),
          ),

        if (_error != null)
          Padding(
            padding: const EdgeInsets.all(10),
            child: Text(_error!, style: TextStyle(color: cs.error)),
          ),

        if (_loadingAlbums)
          const Expanded(child: Center(child: CircularProgressIndicator()))
        else if (_albums.isEmpty)
          Expanded(
            child: Center(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(Icons.photo_album_outlined, size: 52, color: cs.onSurfaceVariant),
                  const SizedBox(height: 12),
                  const Text('Noch keine Fotoalben vorhanden.'),
                  const SizedBox(height: 12),
                  FilledButton.icon(
                    onPressed: _createEmptyAlbum,
                    icon: const Icon(Icons.create_new_folder_outlined),
                    label: const Text('Erstes Album anlegen'),
                  ),
                ],
              ),
            ),
          )
        else ...[
          // Album Strip (compact single-line pills on mobile, rich cards on desktop)
          SizedBox(
            height: isWide ? 76 : 46,
            child: ListView.separated(
              scrollDirection: Axis.horizontal,
              padding: EdgeInsets.symmetric(
                horizontal: isWide ? 16 : 10,
                vertical: isWide ? 10 : 6,
              ),
              itemCount: _albums.length,
              separatorBuilder: (_, _) => SizedBox(width: isWide ? 10 : 6),
              itemBuilder: (context, i) {
                final a = _albums[i];
                final selected = _selectedAlbum == a.name;
                if (!isWide) {
                  return ChoiceChip(
                    visualDensity: VisualDensity.compact,
                    avatar: Icon(
                      a.isLocalDraft ? Icons.folder_open_rounded : Icons.photo_album_rounded,
                      size: 15,
                    ),
                    label: Text(
                      '${a.name} (${a.count})',
                      style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600),
                    ),
                    selected: selected,
                    onSelected: (_) => _selectAlbum(a.name),
                  );
                }
                return Material(
                  color: selected
                      ? cs.primary.withValues(alpha: 0.16)
                      : Theme.of(context).cardTheme.color,
                  borderRadius: BorderRadius.circular(14),
                  child: InkWell(
                    borderRadius: BorderRadius.circular(14),
                    onTap: () => _selectAlbum(a.name),
                    child: Container(
                      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
                      decoration: BoxDecoration(
                        borderRadius: BorderRadius.circular(14),
                        border: Border.all(
                          color: selected ? cs.primary : cs.outlineVariant.withValues(alpha: 0.6),
                          width: selected ? 1.8 : 1,
                        ),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            a.isLocalDraft
                                ? Icons.folder_open_rounded
                                : Icons.photo_album_rounded,
                            size: 18,
                            color: selected ? cs.primary : cs.onSurfaceVariant,
                          ),
                          const SizedBox(width: 8),
                          Column(
                            mainAxisAlignment: MainAxisAlignment.center,
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Text(
                                    a.name,
                                    style: TextStyle(
                                      fontWeight: FontWeight.w700,
                                      fontSize: 13,
                                      color: selected ? cs.primary : cs.onSurface,
                                    ),
                                  ),
                                  if (a.isLocalDraft) ...[
                                    const SizedBox(width: 6),
                                    Container(
                                      padding:
                                          const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
                                      decoration: BoxDecoration(
                                        color: cs.secondaryContainer,
                                        borderRadius: BorderRadius.circular(6),
                                      ),
                                      child: Text(
                                        'Leer',
                                        style: TextStyle(
                                          fontSize: 9.5,
                                          fontWeight: FontWeight.w700,
                                          color: cs.onSecondaryContainer,
                                        ),
                                      ),
                                    ),
                                  ],
                                ],
                              ),
                              Text(
                                '${a.count} Fotos',
                                style: TextStyle(fontSize: 11, color: cs.onSurfaceVariant),
                              ),
                            ],
                          ),
                        ],
                      ),
                    ),
                  ),
                );
              },
            ),
          ),

          // Filter, Search & Sort Bar (full-width & responsive on desktop; collapsible on mobile)
          if (_photos.isNotEmpty && (isWide || _mobileFiltersExpanded))
            Container(
              width: double.infinity,
              alignment: Alignment.centerLeft,
              padding: EdgeInsets.fromLTRB(isWide ? 16 : 10, 4, isWide ? 16 : 10, 10),
              decoration: BoxDecoration(
                border: Border(
                  bottom: BorderSide(color: cs.outlineVariant.withValues(alpha: 0.35)),
                ),
              ),
              child: isWide
                  ? LayoutBuilder(
                      builder: (context, constraints) {
                        final searchField = TextField(
                          controller: _searchCtrl,
                          onChanged: (_) => setState(() {}),
                          decoration: InputDecoration(
                            hintText: 'Dateiname, Beschreibung, Beitragstext, #Hashtag…',
                            prefixIcon: const Icon(Icons.search_rounded, size: 17),
                            suffixIcon: _searchCtrl.text.isNotEmpty
                                ? IconButton(
                                    icon: const Icon(Icons.close_rounded, size: 15),
                                    onPressed: () {
                                      _searchCtrl.clear();
                                      setState(() {});
                                    },
                                  )
                                : null,
                            isDense: true,
                            contentPadding:
                                const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                          ),
                        );

                        final filterChips = <Widget>[
                          ChoiceChip(
                            label: Text('Alle (${_photos.length})'),
                            selected: _filter == _PhotoFilter.all,
                            visualDensity: VisualDensity.compact,
                            onSelected: (_) => setState(() => _filter = _PhotoFilter.all),
                          ),
                          ChoiceChip(
                            avatar: const Icon(Icons.article_outlined, size: 15),
                            label: Text('In Beiträgen ($usedTotal)'),
                            selected: _filter == _PhotoFilter.used,
                            visualDensity: VisualDensity.compact,
                            onSelected: (_) => setState(() => _filter = _PhotoFilter.used),
                          ),
                          ChoiceChip(
                            avatar: const Icon(Icons.cleaning_services_outlined, size: 15),
                            label: Text('Unverwendet ($unusedTotal)'),
                            selected: _filter == _PhotoFilter.unused,
                            visualDensity: VisualDensity.compact,
                            onSelected: (_) => setState(() => _filter = _PhotoFilter.unused),
                          ),
                          ChoiceChip(
                            avatar: const Icon(Icons.lock_outline_rounded, size: 15),
                            label: const Text('Privat/Kreise'),
                            selected: _filter == _PhotoFilter.restricted,
                            visualDensity: VisualDensity.compact,
                            onSelected: (_) => setState(() => _filter = _PhotoFilter.restricted),
                          ),
                        ];

                        final sortControl = Container(
                          height: 36,
                          padding: const EdgeInsets.symmetric(horizontal: 10),
                          decoration: BoxDecoration(
                            color: Theme.of(context).cardTheme.color,
                            borderRadius: BorderRadius.circular(10),
                            border: Border.all(
                              color: cs.outlineVariant.withValues(alpha: 0.7),
                            ),
                          ),
                          child: DropdownButtonHideUnderline(
                            child: DropdownButton<_PhotoSort>(
                              value: _sort,
                              isDense: true,
                              borderRadius: BorderRadius.circular(10),
                              style: Theme.of(context).textTheme.bodySmall?.copyWith(
                                    fontSize: 12.5,
                                    fontWeight: FontWeight.w600,
                                  ),
                              items: const [
                                DropdownMenuItem(value: _PhotoSort.newest, child: Text('Neueste')),
                                DropdownMenuItem(value: _PhotoSort.oldest, child: Text('Älteste')),
                                DropdownMenuItem(
                                  value: _PhotoSort.largest,
                                  child: Text('Dateigröße'),
                                ),
                                DropdownMenuItem(value: _PhotoSort.name, child: Text('Name A–Z')),
                              ],
                              onChanged: (v) {
                                if (v != null) setState(() => _sort = v);
                              },
                            ),
                          ),
                        );

                        if (constraints.maxWidth >= 920) {
                          return Row(
                            children: [
                              Expanded(child: searchField),
                              const SizedBox(width: 10),
                              for (final chip in filterChips) ...[
                                chip,
                                const SizedBox(width: 6),
                              ],
                              const SizedBox(width: 4),
                              sortControl,
                            ],
                          );
                        }

                        return Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            Row(
                              children: [
                                Expanded(child: searchField),
                                const SizedBox(width: 8),
                                sortControl,
                              ],
                            ),
                            const SizedBox(height: 8),
                            Wrap(
                              spacing: 6,
                              runSpacing: 6,
                              alignment: WrapAlignment.start,
                              children: filterChips,
                            ),
                          ],
                        );
                      },
                    )
                  : Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Row(
                          children: [
                            Expanded(
                              child: TextField(
                                controller: _searchCtrl,
                                onChanged: (_) => setState(() {}),
                                decoration: InputDecoration(
                                  hintText: 'Dateiname, Beschreibung, #Tag…',
                                  prefixIcon: const Icon(Icons.search_rounded, size: 17),
                                  suffixIcon: _searchCtrl.text.isNotEmpty
                                      ? IconButton(
                                          icon: const Icon(Icons.close_rounded, size: 15),
                                          onPressed: () {
                                            _searchCtrl.clear();
                                            setState(() {});
                                          },
                                        )
                                      : null,
                                  isDense: true,
                                  contentPadding:
                                      const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                                ),
                              ),
                            ),
                            const SizedBox(width: 8),
                            DropdownButton<_PhotoSort>(
                              value: _sort,
                              isDense: true,
                              underline: const SizedBox.shrink(),
                              borderRadius: BorderRadius.circular(10),
                              items: const [
                                DropdownMenuItem(value: _PhotoSort.newest, child: Text('Neueste')),
                                DropdownMenuItem(value: _PhotoSort.oldest, child: Text('Älteste')),
                                DropdownMenuItem(value: _PhotoSort.largest, child: Text('Größe')),
                                DropdownMenuItem(value: _PhotoSort.name, child: Text('Name')),
                              ],
                              onChanged: (v) {
                                if (v != null) setState(() => _sort = v);
                              },
                            ),
                          ],
                        ),
                        const SizedBox(height: 6),
                        SingleChildScrollView(
                          scrollDirection: Axis.horizontal,
                          child: Row(
                            children: [
                              ChoiceChip(
                                visualDensity: VisualDensity.compact,
                                label: Text('Alle (${_photos.length})', style: const TextStyle(fontSize: 12)),
                                selected: _filter == _PhotoFilter.all,
                                onSelected: (_) => setState(() => _filter = _PhotoFilter.all),
                              ),
                              const SizedBox(width: 6),
                              ChoiceChip(
                                visualDensity: VisualDensity.compact,
                                label: Text('In Beiträgen ($usedTotal)', style: const TextStyle(fontSize: 12)),
                                selected: _filter == _PhotoFilter.used,
                                onSelected: (_) => setState(() => _filter = _PhotoFilter.used),
                              ),
                              const SizedBox(width: 6),
                              ChoiceChip(
                                visualDensity: VisualDensity.compact,
                                label: Text('Unverwendet ($unusedTotal)', style: const TextStyle(fontSize: 12)),
                                selected: _filter == _PhotoFilter.unused,
                                onSelected: (_) => setState(() => _filter = _PhotoFilter.unused),
                              ),
                              const SizedBox(width: 6),
                              ChoiceChip(
                                visualDensity: VisualDensity.compact,
                                label: const Text('Privat/Kreise', style: TextStyle(fontSize: 12)),
                                selected: _filter == _PhotoFilter.restricted,
                                onSelected: (_) => setState(() => _filter = _PhotoFilter.restricted),
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
            ),

          if (_hasMore && (_searchCtrl.text.trim().isNotEmpty || _filter != _PhotoFilter.all || _loadingAllAlbum))
            Builder(
              builder: (context) {
                final activeAlbum = _albums
                    .where((a) => a.name == _selectedAlbum)
                    .firstOrNull;
                final totalInAlbum = activeAlbum?.count ?? 0;
                return Container(
                  width: double.infinity,
                  padding: EdgeInsets.symmetric(horizontal: isWide ? 16 : 10, vertical: 6),
                  color: cs.primaryContainer.withValues(alpha: 0.28),
                  child: Row(
                    children: [
                      if (_loadingAllAlbum) ...[
                        const SizedBox(
                          width: 14,
                          height: 14,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            totalInAlbum > _photos.length
                                ? 'Lade komplettes Album (${_photos.length} / $totalInAlbum Fotos)…'
                                : 'Lade weitere Fotos (${_photos.length} geladen)…',
                            style: const TextStyle(fontSize: 12),
                          ),
                        ),
                      ] else ...[
                        Icon(Icons.info_outline_rounded, size: 16, color: cs.primary),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            totalInAlbum > _photos.length
                                ? 'Suche/Filter prüft aktuell ${_photos.length} von $totalInAlbum Fotos in diesem Album.'
                                : 'Es gibt noch weitere Fotos in diesem Album (${_photos.length} geladen).',
                            style: const TextStyle(fontSize: 12),
                          ),
                        ),
                        const SizedBox(width: 8),
                        FilledButton.tonalIcon(
                          style: FilledButton.styleFrom(
                            visualDensity: VisualDensity.compact,
                            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                          ),
                          onPressed: _loadAllAlbumPhotos,
                          icon: const Icon(Icons.download_for_offline_outlined, size: 16),
                          label: Text(
                            totalInAlbum > _photos.length
                                ? 'Alle $totalInAlbum Fotos laden'
                                : 'Komplettes Album laden',
                            style: const TextStyle(fontSize: 12),
                          ),
                        ),
                      ],
                    ],
                  ),
                );
              },
            ),

          const Divider(height: 1),

          // Main Split-View: Photo Grid (Left) + Inspector Panel (Right on Desktop)
          Expanded(
            child: FileDropZone(
              enabled: _uploadProgress == null && _selectedAlbum != null,
              borderRadius: BorderRadius.zero,
              overlayText: _selectedAlbum != null
                  ? 'Fotos hier ablegen für „$_selectedAlbum“'
                  : 'Fotos hier ablegen zum Hochladen',
              onFilesDropped: (files) => _uploadPhotos(preselectedFiles: files),
              child: _loadingPhotos
                  ? const Center(child: CircularProgressIndicator())
                  : _photos.isEmpty
                      ? _buildEmptyAlbumPlaceholder(cs)
                      : Row(
                          children: [
                            Expanded(
                              child: visible.isEmpty
                                  ? Center(
                                      child: Text(
                                        'Keine Fotos entsprechen diesem Filter.',
                                        style: TextStyle(color: cs.onSurfaceVariant),
                                      ),
                                    )
                                  : _buildPhotoGrid(visible, headers, cs, isPhone: isPhone),
                            ),
                            if (isWide && !widget.embedded && _selectedPhoto != null) ...[
                              const VerticalDivider(width: 1),
                              SizedBox(
                                width: 376,
                                child: _buildInspectorPane(context),
                              ),
                            ],
                          ],
                        ),
            ),
          ),

          // Mobile Sticky Single-Row Bottom Selection Bar (keeps photo grid tall & scrollable!)
          if (!isWide && _selectionMode && _selectedIds.isNotEmpty)
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
              decoration: BoxDecoration(
                color: Theme.of(context).cardTheme.color,
                border: Border(top: BorderSide(color: cs.primary.withValues(alpha: 0.45))),
                boxShadow: const [
                  BoxShadow(color: Colors.black26, blurRadius: 8, offset: Offset(0, -2)),
                ],
              ),
              child: SafeArea(
                top: false,
                child: Row(
                  children: [
                    IconButton(
                      tooltip: 'Auswahl beenden',
                      visualDensity: VisualDensity.compact,
                      onPressed: () => setState(() {
                        _selectionMode = false;
                        _selectedIds.clear();
                      }),
                      icon: const Icon(Icons.close_rounded, size: 19),
                    ),
                    Container(
                      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                      decoration: BoxDecoration(
                        color: cs.primary.withValues(alpha: 0.16),
                        borderRadius: BorderRadius.circular(10),
                      ),
                      child: Text(
                        '${_selectedIds.length}',
                        style: TextStyle(
                          fontWeight: FontWeight.w800,
                          color: cs.primary,
                          fontSize: 13,
                        ),
                      ),
                    ),
                    const SizedBox(width: 4),
                    TextButton(
                      style: TextButton.styleFrom(
                        visualDensity: VisualDensity.compact,
                        padding: const EdgeInsets.symmetric(horizontal: 6),
                      ),
                      onPressed: () => setState(() {
                        if (_selectedIds.length == visible.length) {
                          _selectedIds.clear();
                          _selectionMode = false;
                        } else {
                          _selectedIds.addAll(visible.map((e) => e.id));
                        }
                      }),
                      child: Text(
                        _selectedIds.length == visible.length ? 'Keine' : 'Alle',
                        style: const TextStyle(fontSize: 12),
                      ),
                    ),
                    const Spacer(),
                    FilledButton.tonalIcon(
                      style: FilledButton.styleFrom(
                        visualDensity: VisualDensity.compact,
                        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                      ),
                      onPressed: () {
                        final sel = _photos.where((p) => _selectedIds.contains(p.id)).toList();
                        _promptMovePhotos(sel);
                      },
                      icon: const Icon(Icons.drive_file_move_outlined, size: 16),
                      label: const Text('Verschieben', style: TextStyle(fontSize: 12)),
                    ),
                    const SizedBox(width: 6),
                    FilledButton.icon(
                      style: FilledButton.styleFrom(
                        backgroundColor: cs.error,
                        foregroundColor: cs.onError,
                        visualDensity: VisualDensity.compact,
                        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                      ),
                      onPressed: () {
                        final sel = _photos.where((p) => _selectedIds.contains(p.id)).toList();
                        _deletePhotos(sel);
                      },
                      icon: const Icon(Icons.delete_outline_rounded, size: 16),
                      label: const Text('Löschen', style: TextStyle(fontSize: 12)),
                    ),
                  ],
                ),
              ),
            ),
        ],
      ],
    );
  }

  Widget _buildEmptyAlbumPlaceholder(ColorScheme cs) {
    final album = _selectedAlbum ?? '';
    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 420),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.add_photo_alternate_outlined, size: 56, color: cs.primary.withValues(alpha: 0.7)),
            const SizedBox(height: 12),
            Text(
              'Album „$album“ ist noch leer',
              style: Theme.of(context).textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w700),
            ),
            const SizedBox(height: 6),
            Text(
              'Lade ein oder mehrere Fotos hoch – oder verschiebe bestehende Bilder aus anderen Alben hierher. Sobald das erste Foto enthalten ist, wird das Album automatisch auf dem Friendica-Server gespeichert.',
              textAlign: TextAlign.center,
              style: TextStyle(color: cs.onSurfaceVariant, fontSize: 13),
            ),
            const SizedBox(height: 16),
            FilledButton.icon(
              onPressed: () => _uploadPhotos(targetAlbum: album),
              icon: const Icon(Icons.upload_rounded),
              label: const Text('Fotos hochladen'),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildPhotoGrid(
    List<FriendicaPhoto> visible,
    Map<String, String>? headers,
    ColorScheme cs, {
    bool isPhone = false,
  }) {
    return Column(
      children: [
        Expanded(
          child: GridView.builder(
            padding: EdgeInsets.all(isPhone ? 6 : 14),
            gridDelegate: isPhone
                ? const SliverGridDelegateWithFixedCrossAxisCount(
                    crossAxisCount: 3,
                    crossAxisSpacing: 4,
                    mainAxisSpacing: 4,
                    childAspectRatio: 1.0,
                  )
                : const SliverGridDelegateWithMaxCrossAxisExtent(
                    maxCrossAxisExtent: 205,
                    crossAxisSpacing: 12,
                    mainAxisSpacing: 12,
                    childAspectRatio: 0.92,
                  ),
            itemCount: visible.length,
            itemBuilder: (context, i) {
              final photo = visible[i];
              final isSelected = _selectedPhoto?.id == photo.id;
              final isBulkChecked = _selectedIds.contains(photo.id);
              final usageCount = _postsUsingPhoto(photo).length;

              return Material(
                color: Theme.of(context).cardTheme.color,
                borderRadius: BorderRadius.circular(isPhone ? 8 : 14),
                clipBehavior: Clip.antiAlias,
                child: InkWell(
                  onTap: () {
                    if (_selectionMode) {
                      setState(() {
                        if (isBulkChecked) {
                          _selectedIds.remove(photo.id);
                          if (_selectedIds.isEmpty) _selectionMode = false;
                        } else {
                          _selectedIds.add(photo.id);
                        }
                      });
                    } else {
                      _inspectPhoto(photo);
                    }
                  },
                  onDoubleTap: () => _openLightbox(visible, i),
                  onLongPress: () {
                    setState(() {
                      _selectionMode = true;
                      _selectedIds.add(photo.id);
                    });
                  },
                  child: Container(
                    decoration: BoxDecoration(
                      borderRadius: BorderRadius.circular(isPhone ? 8 : 14),
                      border: Border.all(
                        color: (isSelected || isBulkChecked)
                            ? cs.primary
                            : cs.outlineVariant.withValues(alpha: 0.55),
                        width: (isSelected || isBulkChecked) ? 2.2 : 1,
                      ),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Expanded(
                          child: Stack(
                            fit: StackFit.expand,
                            children: [
                              CachedNetworkImage(
                                key: ValueKey('grid_${photo.id}_${photo.thumbUrl}'),
                                imageUrl: photo.thumbUrl,
                                httpHeaders: headers,
                                fit: photo.isGif ? BoxFit.contain : BoxFit.cover,
                                fadeInDuration: Duration.zero,
                                fadeOutDuration: Duration.zero,
                                useOldImageOnUrlChange: true,
                                placeholder: (_, _) => Container(
                                  color: cs.surfaceContainerHighest,
                                  child: const Center(
                                    child: CircularProgressIndicator(strokeWidth: 2),
                                  ),
                                ),
                                errorWidget: (_, _, _) => Container(
                                  color: cs.surfaceContainerHighest,
                                  child: const Icon(Icons.broken_image_outlined),
                                ),
                              ),
                              if (photo.isGif)
                                Positioned(
                                  left: 6,
                                  bottom: 6,
                                  child: Container(
                                    padding:
                                        const EdgeInsets.symmetric(horizontal: 5, vertical: 2),
                                    decoration: BoxDecoration(
                                      color: Colors.black.withValues(alpha: 0.72),
                                      borderRadius: BorderRadius.circular(6),
                                    ),
                                    child: const Text(
                                      'GIF',
                                      style: TextStyle(
                                        color: Colors.white,
                                        fontSize: 9.5,
                                        fontWeight: FontWeight.w800,
                                        letterSpacing: 0.5,
                                      ),
                                    ),
                                  ),
                                ),
                              // Top-left bulk selection circle (always 1-click accessible on Desktop,
                              // and shown in selection mode / after long-press on Mobile)
                              if (_selectionMode || !isPhone)
                                Positioned(
                                  top: 6,
                                  left: 6,
                                  child: GestureDetector(
                                    behavior: HitTestBehavior.opaque,
                                    onTap: () {
                                      setState(() {
                                        if (isBulkChecked) {
                                          _selectedIds.remove(photo.id);
                                          if (_selectedIds.isEmpty) _selectionMode = false;
                                        } else {
                                          _selectionMode = true;
                                          _selectedIds.add(photo.id);
                                        }
                                      });
                                    },
                                    child: Tooltip(
                                      message: isBulkChecked
                                          ? 'Auswahl aufheben'
                                          : 'Foto für Mehrfachauswahl markieren',
                                      child: Container(
                                        decoration: BoxDecoration(
                                          color: isBulkChecked
                                              ? cs.primary
                                              : Colors.black.withValues(
                                                  alpha: _selectionMode ? 0.58 : 0.36,
                                                ),
                                          shape: BoxShape.circle,
                                        ),
                                        padding: const EdgeInsets.all(4),
                                        child: Icon(
                                          isBulkChecked
                                              ? Icons.check_rounded
                                              : Icons.circle_outlined,
                                          size: 16,
                                          color: Colors.white.withValues(
                                            alpha: isBulkChecked || _selectionMode ? 1.0 : 0.85,
                                          ),
                                        ),
                                      ),
                                    ),
                                  ),
                                ),
                              // Top-right usage & privacy badges
                              Positioned(
                                top: 6,
                                right: 6,
                                child: Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    if (photo.isPrivate)
                                      Container(
                                        margin: const EdgeInsets.only(right: 4),
                                        padding: const EdgeInsets.all(4),
                                        decoration: BoxDecoration(
                                          color: Colors.black.withValues(alpha: 0.68),
                                          borderRadius: BorderRadius.circular(8),
                                        ),
                                        child: const Icon(
                                          Icons.lock_rounded,
                                          size: 12,
                                          color: Colors.amberAccent,
                                        ),
                                      ),
                                    if (usageCount > 0)
                                      Tooltip(
                                        message: 'In $usageCount Beitrag/Beiträgen verwendet',
                                        child: Container(
                                          padding: const EdgeInsets.symmetric(
                                              horizontal: 6, vertical: 3),
                                          decoration: BoxDecoration(
                                            color: cs.primary.withValues(alpha: 0.92),
                                            borderRadius: BorderRadius.circular(8),
                                          ),
                                          child: Row(
                                            mainAxisSize: MainAxisSize.min,
                                            children: [
                                              const Icon(Icons.article_rounded,
                                                  size: 11, color: Colors.white),
                                              const SizedBox(width: 3),
                                              Text(
                                                '$usageCount',
                                                style: const TextStyle(
                                                  color: Colors.white,
                                                  fontSize: 10.5,
                                                  fontWeight: FontWeight.w800,
                                                ),
                                              ),
                                            ],
                                          ),
                                        ),
                                      ),
                                  ],
                                ),
                              ),
                            ],
                          ),
                        ),
                        if (!isPhone)
                          Padding(
                            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
                            child: Row(
                              children: [
                                Expanded(
                                  child: Text(
                                    photo.desc.isNotEmpty ? photo.desc : photo.filename,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: const TextStyle(
                                      fontSize: 11.5,
                                      fontWeight: FontWeight.w600,
                                    ),
                                  ),
                                ),
                                if (photo.effectiveSizeBytes > 0)
                                  Text(
                                    photo.formattedSize,
                                    style: TextStyle(fontSize: 10, color: cs.onSurfaceVariant),
                                  ),
                              ],
                            ),
                          ),
                      ],
                    ),
                  ),
                ),
              );
            },
          ),
        ),
        if (_hasMore)
          Padding(
            padding: const EdgeInsets.only(bottom: 12),
            child: (_loadingMore || _loadingAllAlbum)
                ? const CircularProgressIndicator()
                : Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    alignment: WrapAlignment.center,
                    children: [
                      OutlinedButton.icon(
                        onPressed: _loadMorePhotos,
                        icon: const Icon(Icons.expand_more_rounded),
                        label: const Text('Weitere 60 laden'),
                      ),
                      FilledButton.tonalIcon(
                        onPressed: _loadAllAlbumPhotos,
                        icon: const Icon(Icons.download_for_offline_outlined, size: 17),
                        label: const Text('Komplettes Album laden'),
                      ),
                    ],
                  ),
          ),
      ],
    );
  }

  // ---------------------------------------------------------------------------
  // Right Inspector Panel ("Power Photo Manager")
  // ---------------------------------------------------------------------------

  Widget _buildInspectorPane(BuildContext context, {bool isSheet = false}) {
    final photo = _selectedPhoto;
    if (photo == null) return const SizedBox.shrink();
    final cs = Theme.of(context).colorScheme;
    final headers = _authHeaders();
    final usedIn = _postsUsingPhoto(photo);
    final detail = _selectedDetail;
    final visible = _visiblePhotos();
    final visibleIdx = visible.indexWhere((e) => e.id == photo.id);

    return Container(
      color: cs.surfaceContainerLowest,
      child: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          Row(
            children: [
              Icon(Icons.tune_rounded, size: 18, color: cs.primary),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  'Foto-Inspektor',
                  style: Theme.of(context)
                      .textTheme
                      .titleSmall
                      ?.copyWith(fontWeight: FontWeight.w800),
                ),
              ),
              if (isSheet)
                IconButton(
                  onPressed: () => Navigator.pop(context),
                  icon: const Icon(Icons.close_rounded),
                ),
            ],
          ),
          const SizedBox(height: 10),

          // Preview + Fullscreen zoom trigger
          GestureDetector(
            onTap: () => _openLightbox(visible, visibleIdx >= 0 ? visibleIdx : 0),
            child: Stack(
              children: [
                ClipRRect(
                  borderRadius: BorderRadius.circular(14),
                  child: Container(
                    color: Colors.black.withValues(alpha: 0.28),
                    child: AspectRatio(
                      aspectRatio: 16 / 10,
                      child: CachedNetworkImage(
                        key: ValueKey('inspector_${photo.id}_${photo.fullUrl}'),
                        imageUrl: photo.fullUrl,
                        httpHeaders: headers,
                        fit: BoxFit.contain,
                        fadeInDuration: Duration.zero,
                        fadeOutDuration: Duration.zero,
                        useOldImageOnUrlChange: true,
                        placeholder: (_, _) => Container(
                          color: cs.surfaceContainerHighest,
                          child: const Center(child: CircularProgressIndicator(strokeWidth: 2)),
                        ),
                      ),
                    ),
                  ),
                ),
                Positioned(
                  right: 8,
                  bottom: 8,
                  child: Container(
                    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                    decoration: BoxDecoration(
                      color: Colors.black.withValues(alpha: 0.72),
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: const Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(Icons.fullscreen_rounded, size: 15, color: Colors.white),
                        SizedBox(width: 4),
                        Text('Vollbild', style: TextStyle(color: Colors.white, fontSize: 11)),
                      ],
                    ),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 12),

          // 1-Click Quick Actions
          LayoutBuilder(
            builder: (context, constraints) {
              const gap = 8.0;
              final cols = constraints.maxWidth >= 460 ? 3 : 2;
              final btnWidth = (constraints.maxWidth - gap * (cols - 1)) / cols;
              const btnStyle = ButtonStyle(
                visualDensity: VisualDensity.compact,
                padding: WidgetStatePropertyAll(EdgeInsets.symmetric(horizontal: 8)),
              );

              Widget cell(Widget child) => SizedBox(width: btnWidth, height: 40, child: child);

              return Wrap(
                spacing: gap,
                runSpacing: gap,
                children: [
                  cell(
                    FilledButton.icon(
                      style: btnStyle,
                      onPressed: () {
                        final prefill = photo.desc.isNotEmpty
                            ? '${photo.desc}\n\n${photo.bbcode}'
                            : photo.bbcode;
                        showComposerDialog(context, initialText: prefill);
                      },
                      icon: const Icon(Icons.send_rounded, size: 15),
                      label: const Text('Posten', overflow: TextOverflow.ellipsis),
                    ),
                  ),
                  cell(
                    OutlinedButton.icon(
                      style: btnStyle,
                      onPressed: () {
                        Clipboard.setData(ClipboardData(text: photo.bbcode));
                        ScaffoldMessenger.of(context).showSnackBar(
                          const SnackBar(content: Text('BBCode [img] kopiert.')),
                        );
                      },
                      icon: const Icon(Icons.code_rounded, size: 15),
                      label: const Text('BBCode', overflow: TextOverflow.ellipsis),
                    ),
                  ),
                  cell(
                    OutlinedButton.icon(
                      style: btnStyle,
                      onPressed: () {
                        Clipboard.setData(ClipboardData(text: photo.fullUrl));
                        ScaffoldMessenger.of(context).showSnackBar(
                          const SnackBar(content: Text('Bild-URL kopiert.')),
                        );
                      },
                      icon: const Icon(Icons.link_rounded, size: 15),
                      label: const Text('URL', overflow: TextOverflow.ellipsis),
                    ),
                  ),
                  cell(
                    OutlinedButton.icon(
                      style: btnStyle,
                      onPressed: () => _downloadPhoto(photo),
                      icon: const Icon(Icons.download_rounded, size: 15),
                      label: const Text('Speichern', overflow: TextOverflow.ellipsis),
                    ),
                  ),
                  cell(
                    OutlinedButton.icon(
                      style: btnStyle,
                      onPressed: () => _setAsProfileAvatar(photo),
                      icon: const Icon(Icons.account_circle_outlined, size: 15),
                      label: const Text('Profilbild', overflow: TextOverflow.ellipsis),
                    ),
                  ),
                ],
              );
            },
          ),

          const SizedBox(height: 16),

          // Post Usage Card ("In welchen Beiträgen verwendet?")
          Container(
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: cs.surfaceContainerLow,
              borderRadius: BorderRadius.circular(14),
              border: Border.all(color: cs.outlineVariant.withValues(alpha: 0.5)),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Icon(Icons.article_rounded, size: 17, color: cs.primary),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text(
                        'Verwendung in Beiträgen (${usedIn.length})',
                        style: const TextStyle(fontWeight: FontWeight.w700, fontSize: 13),
                      ),
                    ),
                    if (_loadingDetail || _scanningPosts)
                      const SizedBox(
                        width: 14,
                        height: 14,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      ),
                  ],
                ),
                if (detail != null && detail.rightsMismatch) ...[
                  const SizedBox(height: 8),
                  Container(
                    padding: const EdgeInsets.all(8),
                    decoration: BoxDecoration(
                      color: Colors.amber.withValues(alpha: 0.16),
                      borderRadius: BorderRadius.circular(8),
                      border: Border.all(color: Colors.amber.withValues(alpha: 0.5)),
                    ),
                    child: const Row(
                      children: [
                        Icon(Icons.warning_amber_rounded, size: 16, color: Colors.amber),
                        SizedBox(width: 6),
                        Expanded(
                          child: Text(
                            'Rechte-Abweichung: Foto-ACL und Beitrags-Sichtbarkeit stimmen nicht überein.',
                            style: TextStyle(fontSize: 11.5),
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
                const SizedBox(height: 8),
                if (usedIn.isEmpty && (detail == null || detail.commentsCount == 0))
                  Text(
                    'In keinem der ${_indexedPosts.length} geprüften Beiträge gefunden (unverwendet).',
                    style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
                  )
                else ...[
                  for (final post in usedIn.take(8))
                    InkWell(
                      borderRadius: BorderRadius.circular(10),
                      onTap: widget.onSelectStatus != null
                          ? () {
                              if (isSheet) Navigator.pop(context);
                              widget.onSelectStatus!(post);
                            }
                          : null,
                      child: Padding(
                        padding: const EdgeInsets.symmetric(vertical: 6, horizontal: 4),
                        child: Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Icon(
                              post.visibility == 'public'
                                  ? Icons.public_rounded
                                  : Icons.lock_outline_rounded,
                              size: 15,
                              color: cs.primary,
                            ),
                            const SizedBox(width: 8),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    post.plainText.trim().isNotEmpty
                                        ? post.plainText.trim()
                                        : '(Bildbeitrag ohne Text)',
                                    maxLines: 2,
                                    overflow: TextOverflow.ellipsis,
                                    style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w500),
                                  ),
                                  Text(
                                    '${DateFormat('dd.MM.yyyy HH:mm').format(post.createdAt.toLocal())}'
                                    ' • ${post.repliesCount} Kommentare • ${post.favouritesCount} Likes',
                                    style: TextStyle(fontSize: 10.5, color: cs.onSurfaceVariant),
                                  ),
                                ],
                              ),
                            ),
                            if (widget.onSelectStatus != null)
                              Icon(Icons.chevron_right_rounded, size: 18, color: cs.onSurfaceVariant),
                          ],
                        ),
                      ),
                    ),
                  if (detail != null &&
                      (detail.likesCount > 0 || detail.dislikesCount > 0 || detail.commentsCount > 0))
                    Padding(
                      padding: const EdgeInsets.only(top: 6),
                      child: Text(
                        'Foto-Reaktionen: 👍 ${detail.likesCount} • 👎 ${detail.dislikesCount} • 💬 ${detail.commentsCount}',
                        style: TextStyle(fontSize: 11.5, color: cs.onSurfaceVariant),
                      ),
                    ),
                ],
              ],
            ),
          ),

          const SizedBox(height: 14),

          // Organize: Move Album & Visibility ACL
          Container(
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: cs.surfaceContainerLow,
              borderRadius: BorderRadius.circular(14),
              border: Border.all(color: cs.outlineVariant.withValues(alpha: 0.5)),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    const Expanded(
                      child: Text(
                        'Organisieren & Beschreibung',
                        style: TextStyle(fontWeight: FontWeight.w700, fontSize: 13),
                      ),
                    ),
                    TextButton.icon(
                      style: TextButton.styleFrom(
                        visualDensity: VisualDensity.compact,
                        padding: const EdgeInsets.symmetric(horizontal: 8),
                      ),
                      onPressed: _savingMeta ? null : () => _openLargeAltTextDialog(photo),
                      icon: const Icon(Icons.open_in_full_rounded, size: 14),
                      label: const Text('Groß bearbeiten', style: TextStyle(fontSize: 12)),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                TextField(
                  controller: _descCtrl,
                  minLines: 4,
                  maxLines: 8,
                  decoration: const InputDecoration(
                    labelText: 'Beschreibung / Alt-Text (Klartext)',
                    hintText: 'Bildbeschreibung (reiner Text, kein BBCode)…',
                    alignLabelWithHint: true,
                    isDense: true,
                  ),
                ),
                const SizedBox(height: 8),
                Row(
                  children: [
                    Expanded(
                      child: ValueListenableBuilder<TextEditingValue>(
                        valueListenable: _descCtrl,
                        builder: (_, val, _) => Text(
                          '${val.text.trim().length} Zeichen • Klartext',
                          style: TextStyle(fontSize: 11, color: cs.onSurfaceVariant),
                        ),
                      ),
                    ),
                    FilledButton.tonalIcon(
                      onPressed: _savingMeta ? null : () => _savePhotoDescription(photo),
                      icon: const Icon(Icons.save_rounded, size: 15),
                      label: const Text('Speichern'),
                    ),
                  ],
                ),
                const Divider(height: 20),
                Row(
                  children: [
                    const Icon(Icons.folder_outlined, size: 17),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text('Album: ${photo.album}',
                          style: const TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600)),
                    ),
                    TextButton(
                      onPressed: () => _promptMovePhotos([photo]),
                      child: const Text('Verschieben'),
                    ),
                  ],
                ),
                Row(
                  children: [
                    Icon(
                      photo.isPrivate ? Icons.lock_rounded : Icons.public_rounded,
                      size: 17,
                      color: photo.isPrivate ? Colors.amber : cs.primary,
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        photo.isPrivate
                            ? 'Eingeschränkt (${photo.allowGidList.length} Kreis(e))'
                            : 'Öffentlich sichtbar',
                        style: const TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600),
                      ),
                    ),
                    TextButton(
                      onPressed: () => _editPhotoVisibility(photo),
                      child: const Text('Rechte ändern'),
                    ),
                  ],
                ),
              ],
            ),
          ),

          const SizedBox(height: 14),

          // Technical Metadata
          Container(
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: cs.surfaceContainerLow,
              borderRadius: BorderRadius.circular(14),
              border: Border.all(color: cs.outlineVariant.withValues(alpha: 0.5)),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text(
                  'Datei-Details',
                  style: TextStyle(fontWeight: FontWeight.w700, fontSize: 13),
                ),
                const SizedBox(height: 8),
                _MetaRow('Dateiname', photo.filename.isNotEmpty ? photo.filename : '—'),
                _MetaRow(
                  'Auflösung',
                  photo.effectiveWidth > 0
                      ? '${photo.effectiveWidth} × ${photo.effectiveHeight} px'
                      : '—',
                ),
                _MetaRow('Dateigröße', photo.formattedSize),
                _MetaRow('Format', photo.mimeType.isNotEmpty ? photo.mimeType : '—'),
                if (photo.created != null)
                  _MetaRow(
                    'Hochgeladen',
                    DateFormat('dd.MM.yyyy HH:mm').format(photo.created!.toLocal()),
                  ),
                _MetaRow('Skalierungen', '${photo.scales.length} Versionen'),
              ],
            ),
          ),

          const SizedBox(height: 14),

          // Delete button
          OutlinedButton.icon(
            style: OutlinedButton.styleFrom(
              foregroundColor: cs.error,
              side: BorderSide(color: cs.error.withValues(alpha: 0.5)),
            ),
            onPressed: () {
              if (isSheet) Navigator.pop(context);
              _deletePhotos([photo]);
            },
            icon: const Icon(Icons.delete_outline_rounded, size: 18),
            label: const Text('Foto endgültig löschen'),
          ),
        ],
      ),
    );
  }

  // ---------------------------------------------------------------------------
  // Fullscreen Lightbox with Keyboard / Next / Prev Navigation
  // ---------------------------------------------------------------------------

  void _openLightbox(List<FriendicaPhoto> list, int initialIndex) {
    if (list.isEmpty) return;
    final headers = _authHeaders();
    int currentIdx = initialIndex.clamp(0, list.length - 1);

    showDialog<void>(
      context: context,
      barrierColor: Colors.black87,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setLbState) {
          final photo = list[currentIdx];
          return Dialog(
            backgroundColor: Colors.black,
            insetPadding: const EdgeInsets.all(20),
            child: Column(
              children: [
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
                  child: Row(
                    children: [
                      Expanded(
                        child: Text(
                          '${photo.filename} (${currentIdx + 1}/${list.length})'
                          '${photo.effectiveWidth > 0 ? ' • ${photo.effectiveWidth}×${photo.effectiveHeight}' : ''}',
                          style: const TextStyle(color: Colors.white, fontWeight: FontWeight.w600),
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      IconButton(
                        tooltip: 'Im Browser öffnen',
                        icon: const Icon(Icons.open_in_new, color: Colors.white),
                        onPressed: () {
                          final uri = Uri.tryParse(photo.fullUrl);
                          if (uri != null) launchUrl(uri, mode: LaunchMode.externalApplication);
                        },
                      ),
                      IconButton(
                        tooltip: 'Schließen',
                        icon: const Icon(Icons.close, color: Colors.white),
                        onPressed: () => Navigator.pop(ctx),
                      ),
                    ],
                  ),
                ),
                Expanded(
                  child: Stack(
                    alignment: Alignment.center,
                    children: [
                      InteractiveViewer(
                        minScale: 0.5,
                        maxScale: 5.0,
                        child: CachedNetworkImage(
                          key: ValueKey('lb_${photo.id}_${photo.fullUrl}'),
                          imageUrl: photo.fullUrl,
                          httpHeaders: headers,
                          fit: BoxFit.contain,
                          fadeInDuration: Duration.zero,
                          fadeOutDuration: Duration.zero,
                          useOldImageOnUrlChange: true,
                        ),
                      ),
                      if (currentIdx > 0)
                        Positioned(
                          left: 12,
                          child: IconButton.filled(
                            style: IconButton.styleFrom(backgroundColor: Colors.black54),
                            onPressed: () => setLbState(() => currentIdx--),
                            icon: const Icon(Icons.chevron_left_rounded,
                                color: Colors.white, size: 28),
                          ),
                        ),
                      if (currentIdx < list.length - 1)
                        Positioned(
                          right: 12,
                          child: IconButton.filled(
                            style: IconButton.styleFrom(backgroundColor: Colors.black54),
                            onPressed: () => setLbState(() => currentIdx++),
                            icon: const Icon(Icons.chevron_right_rounded,
                                color: Colors.white, size: 28),
                          ),
                        ),
                    ],
                  ),
                ),
              ],
            ),
          );
        },
      ),
    );
  }
}

class _MetaRow extends StatelessWidget {
  const _MetaRow(this.label, this.value);
  final String label;
  final String value;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 2.5),
      child: Row(
        children: [
          SizedBox(
            width: 96,
            child: Text(label, style: TextStyle(fontSize: 11.5, color: cs.onSurfaceVariant)),
          ),
          Expanded(
            child: Text(
              value,
              style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w500),
              overflow: TextOverflow.ellipsis,
            ),
          ),
        ],
      ),
    );
  }
}
