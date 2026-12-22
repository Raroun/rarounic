// SPDX-License-Identifier: AGPL-3.0-or-later

import 'dart:io';

import 'package:cached_network_image/cached_network_image.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pasteboard/pasteboard.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../../app/theme.dart';
import '../../core/api/friendica_api_client.dart';
import '../../core/l10n/app_l10n.dart';
import '../../core/models/friendica_models.dart';
import '../../core/spellcheck/rarounic_spell_check.dart';
import '../../core/state/app_providers.dart';
import '../../shared/album_photo_picker.dart';
import '../../shared/composer_input_card.dart';
import '../../shared/emoji_picker_sheet.dart';
import '../../shared/file_drop_zone.dart';
import '../../shared/responsive_dialog.dart';
import '../composer/bbcode_preview.dart';
import '../timeline/widgets/friendica_html_body.dart';

enum _DmGroupMode { conversation, contact }

class _DmGroup {
  _DmGroup({
    required this.key,
    required this.title,
    required this.peerName,
    required this.peerScreenName,
    required this.peerAvatar,
    required this.peerId,
    required this.peerCid,
    required this.messages,
    this.parentUri = '',
  });

  final String key;
  final String title;
  final String peerName;
  final String peerScreenName;
  final String peerAvatar;
  final int peerId;
  /// User-scoped Friendica `contact.id` (`cid`) for photo ACLs (`allow_cid`).
  final int peerCid;
  final String parentUri;
  final List<FriendicaDirectMessage> messages;

  FriendicaDirectMessage get latest => messages.last;
  int get unreadCount => messages.where((m) => !m.seen).length;
}

/// Native Friendica Private Messages with proper grouping:
/// - **Konversationen**: Grouped by `friendica_parent_uri` (loads full thread history on select!)
/// - **Kontakte**: Grouped by chat partner (Messenger style)
class MessagesView extends ConsumerStatefulWidget {
  const MessagesView({super.key});

  @override
  ConsumerState<MessagesView> createState() => _MessagesViewState();
}

class _MessagesViewState extends ConsumerState<MessagesView> {
  static const int _inboxPageSize = 35;
  static const int _threadPageSize = 30;

  final ValueNotifier<int> _mobilePaneTick = ValueNotifier<int>(0);
  bool _loading = true;
  bool _refreshing = false;
  bool _loadingMore = false;
  bool _hasMore = true;
  bool _loadingThread = false;
  bool _loadingOlderInThread = false;
  bool _sending = false;
  bool _uploadingImage = false;
  bool _newMessageDialogOpen = false;
  bool _searchActive = false;
  List<FriendicaDirectMessage> _searchResults = const [];
  String? _error;

  final List<int> _markSeenQueue = [];
  final Set<int> _markSeenEnqueued = {};
  bool _drainingMarkSeen = false;

  _DmGroupMode _groupMode = _DmGroupMode.conversation;
  String? _selectedGroupKey;
  int _activePeerCid = 0;
  String _activePeerScreenName = '';
  bool _showingChatInSinglePane = false;
  bool? _wasSplitLayout;
  String? _activeDraftKey;
  bool _suppressDraftListener = false;
  late final ConversationDraftsNotifier _draftsNotifier;
  final _searchCtrl = TextEditingController();
  final _replyCtrl = TextEditingController();
  late final FocusNode _replyFocusNode;
  final _chatScrollCtrl = ScrollController();

  static const _imageExtensions = {'.png', '.jpg', '.jpeg', '.gif', '.webp', '.bmp'};

  @override
  void initState() {
    super.initState();
    _draftsNotifier = ref.read(conversationDraftsProvider.notifier);
    _replyCtrl.addListener(_onReplyTextChanged);
    _replyFocusNode = FocusNode(onKeyEvent: _handleReplyKeyEvent);
    final cached = ref.read(cachedDirectMessagesProvider);
    if (cached.messages.isNotEmpty) {
      _loading = false;
    }
    _initAndSync();
  }

  Future<void> _initAndSync() async {
    final notifier = ref.read(cachedDirectMessagesProvider.notifier);
    await notifier.ensureHydrated();
    if (!mounted) return;
    final hydrated = ref.read(cachedDirectMessagesProvider);
    if (hydrated.messages.isNotEmpty && _loading) {
      setState(() => _loading = false);
      _notifyMobilePane();
    }
    await _load(forceFull: false);
  }

  @override
  void dispose() {
    _saveCurrentDraft(immediate: true);
    _draftsNotifier.flush();
    _replyCtrl.removeListener(_onReplyTextChanged);
    _mobilePaneTick.dispose();
    _searchCtrl.dispose();
    _replyCtrl.dispose();
    _replyFocusNode.dispose();
    _chatScrollCtrl.dispose();
    super.dispose();
  }

  void _notifyMobilePane() {
    if (mounted) _mobilePaneTick.value++;
  }

  String? _dmDraftKeyFor(String? groupKey) {
    if (groupKey == null || groupKey.isEmpty) return null;
    final accountId = ref.read(accountsProvider).activeAccount?.id ?? '';
    if (accountId.isEmpty) return null;
    return ConversationDraftsNotifier.dmKey(accountId, groupKey);
  }

  void _onReplyTextChanged() {
    if (_suppressDraftListener) return;
    final key = _activeDraftKey;
    if (key == null) return;
    _draftsNotifier.setDraft(key, _replyCtrl.text);
  }

  void _saveCurrentDraft({bool immediate = false}) {
    final key = _activeDraftKey;
    if (key == null) return;
    _draftsNotifier.setDraft(key, _replyCtrl.text, immediate: immediate);
  }

  void _setReplyTextSilently(String text) {
    _suppressDraftListener = true;
    try {
      _replyCtrl.value = TextEditingValue(
        text: text,
        selection: TextSelection.collapsed(offset: text.length),
      );
    } finally {
      _suppressDraftListener = false;
    }
  }

  void _applyDraftKey(String? nextKey) {
    if (nextKey == _activeDraftKey) return;
    _saveCurrentDraft(immediate: true);
    _activeDraftKey = nextKey;
    final saved = nextKey != null ? ref.read(conversationDraftsProvider)[nextKey] ?? '' : '';
    _setReplyTextSilently(saved);
  }

  Map<String, String>? _imageHeadersForUrl(String url) {
    final accState = ref.read(accountsProvider);
    return accState.activeAccount?.authHeadersForUrl(url, accState.activeAuthHeader);
  }

  Future<int?> _resolveRecipientCid({
    int? explicitCid,
    String? peerScreenName,
  }) async {
    if (explicitCid != null && explicitCid > 0) return explicitCid;
    if ((peerScreenName == null || peerScreenName.isEmpty) && _activePeerCid > 0) {
      return _activePeerCid;
    }
    final targetScreen = (peerScreenName ?? _activePeerScreenName).trim().toLowerCase();
    if (targetScreen.isEmpty) return null;
    try {
      final circles = await ref.read(circlesWithMembersProvider.future);
      for (final c in circles) {
        for (final m in c.members) {
          if (m.screenName.trim().toLowerCase() == targetScreen && m.cid > 0) {
            return m.cid;
          }
        }
      }
    } catch (_) {}
    return null;
  }

  /// Uploads an image for a Direct Message via Friendica's native
  /// `/api/friendica/photo/create` endpoint with explicit `allow_cid` for the
  /// recipient (into the `Direct Messages` album).
  ///
  /// Avoids `/api/v1/media`, where Friendica defaults `allow_cid` strictly to
  /// the uploader's own account and never updates permissions for DMs.
  Future<({String bbcode, bool restrictedToRecipient})?> _uploadDmImageFile(
    FriendicaApiClient client,
    File file, {
    int? recipientCid,
    String? peerScreenName,
  }) async {
    final cid = await _resolveRecipientCid(
      explicitCid: recipientCid,
      peerScreenName: peerScreenName,
    );
    if (cid != null && cid > 0) {
      try {
        final photo = await client.uploadPhotoToAlbum(
          file: file,
          album: 'Direct Messages',
          allowCids: [cid],
        );
        if (photo != null && photo.fullUrl.isNotEmpty) {
          return (bbcode: photo.bbcode, restrictedToRecipient: true);
        }
      } catch (_) {
        // Fallback below if the contact ACL is rejected by an older/custom server.
      }
    }
    final media = await client.uploadMedia(file);
    if (media.url.isEmpty) return null;
    return (bbcode: media.bbcode, restrictedToRecipient: false);
  }

  KeyEventResult _handleReplyKeyEvent(FocusNode node, KeyEvent event) {
    if (event is KeyDownEvent &&
        event.logicalKey == LogicalKeyboardKey.keyV &&
        (HardwareKeyboard.instance.isControlPressed ||
            HardwareKeyboard.instance.isMetaPressed)) {
      _handleClipboardPasteForController(_replyCtrl);
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  void _insertTextAtCursor(TextEditingController ctrl, String snippet) {
    final text = ctrl.text;
    final sel = ctrl.selection;
    final start = sel.isValid && sel.start >= 0 ? sel.start : text.length;
    final end = sel.isValid && sel.end >= 0 ? sel.end : text.length;
    final updated = text.replaceRange(start, end, snippet);
    ctrl.value = TextEditingValue(
      text: updated,
      selection: TextSelection.collapsed(offset: start + snippet.length),
    );
  }

  Future<void> _handleClipboardPasteForController(
    TextEditingController ctrl, {
    int? recipientCid,
    String? peerScreenName,
    void Function(bool uploading)? onUploadingChanged,
  }) async {
    final pastedImg = await _pasteImagesFromClipboardInto(
      ctrl,
      showEmptyMessage: false,
      recipientCid: recipientCid,
      peerScreenName: peerScreenName,
      onUploadingChanged: onUploadingChanged,
    );
    if (pastedImg) return;

    final data = await Clipboard.getData(Clipboard.kTextPlain);
    final plain = data?.text;
    if (plain != null && plain.isNotEmpty) {
      _insertTextAtCursor(ctrl, plain);
    }
  }

  /// Reads raw screenshot bytes or copied image file paths from the clipboard,
  /// uploads them to Friendica with explicit recipient-only `allow_cid` ACL,
  /// and inserts clickable Friendica BBCode (`[url=...][img=...][/img][/url]`).
  Future<bool> _pasteImagesFromClipboardInto(
    TextEditingController ctrl, {
    bool showEmptyMessage = true,
    int? recipientCid,
    String? peerScreenName,
    void Function(bool uploading)? onUploadingChanged,
  }) async {
    if (_uploadingImage) return true;
    final client = ref.read(apiClientProvider);
    if (client == null) return false;

    final filesToUpload = <({File file, bool deleteAfter})>[];
    try {
      final imageBytes = await Pasteboard.image;
      if (imageBytes != null && imageBytes.isNotEmpty) {
        final tmpDir = await getTemporaryDirectory();
        final tmpPath = p.join(
          tmpDir.path,
          'rarounic_dm_${DateTime.now().millisecondsSinceEpoch}.png',
        );
        final f = await File(tmpPath).writeAsBytes(imageBytes, flush: true);
        filesToUpload.add((file: f, deleteAfter: true));
      } else {
        final paths = await Pasteboard.files();
        for (final path in paths) {
          final ext = p.extension(path).toLowerCase();
          if (_imageExtensions.contains(ext)) {
            final f = File(path);
            if (await f.exists()) {
              filesToUpload.add((file: f, deleteAfter: false));
            }
          }
        }
      }
    } catch (_) {
      // Fall back to regular text paste
    }

    if (filesToUpload.isEmpty) {
      if (showEmptyMessage && mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              context.tr(
                'Kein Bild in der Zwischenablage gefunden.',
                'No image found in clipboard.',
              ),
            ),
          ),
        );
      }
      return false;
    }

    void setBusy(bool v) {
      if (mounted) setState(() => _uploadingImage = v);
      onUploadingChanged?.call(v);
    }

    setBusy(true);
    int insertedCount = 0;
    bool allRestricted = true;
    try {
      for (final item in filesToUpload) {
        final uploaded = await _uploadDmImageFile(
          client,
          item.file,
          recipientCid: recipientCid,
          peerScreenName: peerScreenName,
        );
        if (uploaded != null && uploaded.bbcode.isNotEmpty) {
          if (!uploaded.restrictedToRecipient) allRestricted = false;
          final needsNewline =
              ctrl.text.isNotEmpty && !ctrl.text.endsWith('\n') && !ctrl.text.endsWith(' ');
          _insertTextAtCursor(ctrl, '${needsNewline ? '\n' : ''}${uploaded.bbcode}\n');
          insertedCount++;
        }
      }
      if (mounted && insertedCount > 0) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              insertedCount == 1
                  ? (allRestricted
                      ? context.tr(
                          'Bild hochgeladen & eingefügt (für Empfänger freigegeben).',
                          'Image uploaded & inserted (shared with recipient).',
                        )
                      : context.tr(
                          'Bild hochgeladen & eingefügt.',
                          'Image uploaded & inserted.',
                        ))
                  : context.tr(
                      '$insertedCount Bilder hochgeladen & eingefügt.',
                      '$insertedCount images uploaded & inserted.',
                    ),
            ),
          ),
        );
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              context.tr('Bild-Upload fehlgeschlagen: $e', 'Image upload failed: $e'),
            ),
          ),
        );
      }
    } finally {
      for (final item in filesToUpload) {
        if (item.deleteAfter) {
          try {
            if (await item.file.exists()) await item.file.delete();
          } catch (_) {}
        }
      }
      setBusy(false);
    }
    return true;
  }

  Future<void> _pickAndInsertAlbumPhotosInto(TextEditingController ctrl) async {
    final photos = await showAlbumPhotoPicker(context, showDmVisibilityHint: true);
    if (photos == null || photos.isEmpty || !mounted) return;
    final needsNewline =
        ctrl.text.isNotEmpty && !ctrl.text.endsWith('\n') && !ctrl.text.endsWith(' ');
    final bbcode = photos.map((p) => p.bbcode).join('\n');
    _insertTextAtCursor(ctrl, '${needsNewline ? '\n' : ''}$bbcode\n');
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          photos.length == 1
              ? context.tr('Foto aus Album eingefügt.', 'Photo inserted from album.')
              : context.tr(
                  '${photos.length} Fotos aus Alben eingefügt.',
                  '${photos.length} photos inserted from albums.',
                ),
        ),
      ),
    );
  }

  Future<void> _pickAndInsertImageInto(
    TextEditingController ctrl, {
    int? recipientCid,
    String? peerScreenName,
    void Function(bool uploading)? onUploadingChanged,
  }) async {
    if (_uploadingImage) return;
    final client = ref.read(apiClientProvider);
    if (client == null) return;

    final picked = await FilePicker.pickFiles(type: FileType.image);
    if (picked.isEmpty) return;

    void setBusy(bool v) {
      if (mounted) setState(() => _uploadingImage = v);
      onUploadingChanged?.call(v);
    }

    setBusy(true);
    int insertedCount = 0;
    bool allRestricted = true;
    try {
      for (final f in picked) {
        if (f.path == null) continue;
        final uploaded = await _uploadDmImageFile(
          client,
          File(f.path!),
          recipientCid: recipientCid,
          peerScreenName: peerScreenName,
        );
        if (uploaded != null && uploaded.bbcode.isNotEmpty) {
          if (!uploaded.restrictedToRecipient) allRestricted = false;
          final needsNewline =
              ctrl.text.isNotEmpty && !ctrl.text.endsWith('\n') && !ctrl.text.endsWith(' ');
          _insertTextAtCursor(ctrl, '${needsNewline ? '\n' : ''}${uploaded.bbcode}\n');
          insertedCount++;
        }
      }
      if (mounted && insertedCount > 0) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              insertedCount == 1
                  ? (allRestricted
                      ? context.tr(
                          'Bild hochgeladen & eingefügt (für Empfänger freigegeben).',
                          'Image uploaded & inserted (shared with recipient).',
                        )
                      : context.tr('Bild hochgeladen & eingefügt.', 'Image uploaded & inserted.'))
                  : context.tr(
                      '$insertedCount Bilder hochgeladen & eingefügt.',
                      '$insertedCount images uploaded & inserted.',
                    ),
            ),
          ),
        );
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              context.tr('Bild-Upload fehlgeschlagen: $e', 'Image upload failed: $e'),
            ),
          ),
        );
      }
    } finally {
      setBusy(false);
    }
  }

  Future<void> _uploadDroppedImagesInto(
    List<File> files,
    TextEditingController ctrl, {
    int? recipientCid,
    String? peerScreenName,
    void Function(bool uploading)? onUploadingChanged,
  }) async {
    if (_uploadingImage || files.isEmpty) return;
    final client = ref.read(apiClientProvider);
    if (client == null) return;

    void setBusy(bool v) {
      if (mounted) setState(() => _uploadingImage = v);
      onUploadingChanged?.call(v);
    }

    setBusy(true);
    int insertedCount = 0;
    bool allRestricted = true;
    try {
      for (final file in files) {
        final uploaded = await _uploadDmImageFile(
          client,
          file,
          recipientCid: recipientCid,
          peerScreenName: peerScreenName,
        );
        if (uploaded != null && uploaded.bbcode.isNotEmpty) {
          if (!uploaded.restrictedToRecipient) allRestricted = false;
          final needsNewline =
              ctrl.text.isNotEmpty && !ctrl.text.endsWith('\n') && !ctrl.text.endsWith(' ');
          _insertTextAtCursor(ctrl, '${needsNewline ? '\n' : ''}${uploaded.bbcode}\n');
          insertedCount++;
        }
      }
      if (mounted && insertedCount > 0) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              insertedCount == 1
                  ? (allRestricted
                      ? context.tr(
                          'Bild per Drag & Drop hochgeladen (für Empfänger freigegeben).',
                          'Image uploaded via drag & drop (shared with recipient).',
                        )
                      : context.tr(
                          'Bild per Drag & Drop hochgeladen & eingefügt.',
                          'Image uploaded & inserted via drag & drop.',
                        ))
                  : context.tr(
                      '$insertedCount Bilder per Drag & Drop hochgeladen & eingefügt.',
                      '$insertedCount images uploaded & inserted via drag & drop.',
                    ),
            ),
          ),
        );
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              context.tr(
                'Drag & Drop Upload fehlgeschlagen: $e',
                'Drag & drop upload failed: $e',
              ),
            ),
          ),
        );
      }
    } finally {
      setBusy(false);
    }
  }

  void _scrollToLatest({bool animate = false}) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!_chatScrollCtrl.hasClients) return;
      if (animate) {
        _chatScrollCtrl.animateTo(
          0,
          duration: const Duration(milliseconds: 220),
          curve: Curves.easeOut,
        );
      } else {
        _chatScrollCtrl.jumpTo(0);
      }
    });
  }

  List<FriendicaDirectMessage> _activeMessages() =>
      _searchActive ? _searchResults : ref.read(cachedDirectMessagesProvider).messages;

  void _syncLocalUnreadCount(List<FriendicaDirectMessage> messages) {
    final myUser = (ref.read(accountsProvider).activeAccount?.username ?? '').toLowerCase();
    int unseen = 0;
    for (final m in messages) {
      if (!m.seen && m.senderScreenName.toLowerCase() != myUser) {
        unseen++;
      }
    }
    ref.read(unreadDmCountProvider.notifier).setLocalCount(unseen);
  }

  /// Marks messages as seen sequentially in the background so multiple unread
  /// POSTs do not saturate Friendica's PHP workers while fetching conversations.
  void _queueMarkSeenOnServer(FriendicaApiClient client, Iterable<int> ids) {
    for (final id in ids) {
      if (id > 0 && _markSeenEnqueued.add(id)) {
        _markSeenQueue.add(id);
      }
    }
    if (_drainingMarkSeen || _markSeenQueue.isEmpty) return;
    _drainingMarkSeen = true;
    Future<void>(() async {
      try {
        while (_markSeenQueue.isNotEmpty) {
          final nextId = _markSeenQueue.removeAt(0);
          try {
            await client.markDirectMessageSeen(nextId);
          } catch (_) {}
          _markSeenEnqueued.remove(nextId);
        }
      } finally {
        _drainingMarkSeen = false;
      }
    });
  }

  Future<void> _load({
    bool forceFull = false,
    bool reloadActiveConversation = true,
  }) async {
    final client = ref.read(apiClientProvider);
    if (client == null) return;

    final cacheNotifier = ref.read(cachedDirectMessagesProvider.notifier);
    final before = ref.read(cachedDirectMessagesProvider);
    final hasCached = before.messages.isNotEmpty;

    setState(() {
      if (!hasCached) _loading = true;
      _refreshing = true;
      _error = null;
    });
    _notifyMobilePane();

    try {
      if (!forceFull && hasCached && before.highestId > 0) {
        // Fast delta sync: only fetch messages newer than our highest cached ID.
        // When there are no new messages, Friendica returns [] in milliseconds
        // with zero BBCode conversion or user lookups.
        final delta = await client.getDirectMessages(
          count: 40,
          sinceId: before.highestId,
        );
        if (!mounted) return;
        if (delta.isNotEmpty) {
          cacheNotifier.mergeMessages(delta, isInboxBatch: true);
        }
      } else {
        // Cold start or manual refresh: fetch a compact top window (35 instead of 80).
        final msgs = await client.getDirectMessages(count: _inboxPageSize, page: 1);
        if (!mounted) return;
        if (forceFull && hasCached) {
          cacheNotifier.reconcileTopWindow(msgs);
        } else {
          cacheNotifier.mergeMessages(msgs, isInboxBatch: true);
        }
        setState(() {
          _hasMore = msgs.length >= _inboxPageSize;
        });
      }

      final updated = ref.read(cachedDirectMessagesProvider);
      _syncLocalUnreadCount(updated.messages);
      _notifyMobilePane();

      if (reloadActiveConversation && _groupMode == _DmGroupMode.conversation) {
        final myUser = ref.read(accountsProvider).activeAccount?.username ?? '';
        final groups = _buildGroups(myUser, updated.messages);
        if (groups.isNotEmpty) {
          final target = groups.firstWhere(
            (g) => g.key == _selectedGroupKey,
            orElse: () => groups.first,
          );
          final selectedChanged = _selectedGroupKey == null;
          if (selectedChanged && mounted) {
            setState(() => _selectedGroupKey = target.key);
          }
          final alreadyFetched =
              target.parentUri.isNotEmpty && updated.fetchedThreadUris.contains(target.parentUri);
          if (target.parentUri.isNotEmpty && !alreadyFetched) {
            await _fetchConversationPage(target, loadOlder: false);
          }
        }
      }
      if (!hasCached) {
        _scrollToLatest();
      }
    } catch (e) {
      if (mounted) setState(() => _error = e.toString());
    } finally {
      if (mounted) {
        setState(() {
          _loading = false;
          _refreshing = false;
        });
        _notifyMobilePane();
      }
    }
  }

  Future<void> _loadMore() async {
    final client = ref.read(apiClientProvider);
    if (client == null || _loadingMore || !_hasMore) return;
    setState(() => _loadingMore = true);
    try {
      final cacheState = ref.read(cachedDirectMessagesProvider);
      final cursorMaxId = cacheState.oldestInboxId > 0
          ? cacheState.oldestInboxId
          : (cacheState.messages.isNotEmpty ? cacheState.messages.last.id : 0);
      final more = cursorMaxId > 0
          ? await client.getDirectMessages(count: _inboxPageSize, maxId: cursorMaxId)
          : await client.getDirectMessages(count: _inboxPageSize, page: 2);
      if (!mounted) return;
      if (more.isNotEmpty) {
        ref.read(cachedDirectMessagesProvider.notifier).mergeMessages(
              more,
              isInboxBatch: true,
            );
      }
      setState(() {
        _hasMore = more.length >= _inboxPageSize;
      });
      _notifyMobilePane();
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('${context.tr('Fehler', 'Error')}: $e')),
        );
      }
    } finally {
      if (mounted) setState(() => _loadingMore = false);
    }
  }

  Future<void> _search() async {
    final q = _searchCtrl.text.trim();
    if (q.isEmpty) {
      if (_searchActive) {
        setState(() {
          _searchActive = false;
          _searchResults = const [];
          _error = null;
        });
        _notifyMobilePane();
      }
      return;
    }
    final client = ref.read(apiClientProvider);
    if (client == null) return;
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final msgs = await client.searchDirectMessages(q);
      if (mounted) {
        setState(() {
          _searchActive = true;
          _searchResults = msgs;
        });
        _notifyMobilePane();
        _scrollToLatest();
      }
    } catch (e) {
      if (mounted) setState(() => _error = e.toString());
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  List<_DmGroup> _buildGroups(String myUsername, [List<FriendicaDirectMessage>? source]) {
    final list = source ?? _activeMessages();
    final buckets = <String, List<FriendicaDirectMessage>>{};
    for (final m in list) {
      final peer = m.peerFor(myUsername);
      final tUri = m.threadUri;
      final key = _groupMode == _DmGroupMode.contact
          ? 'peer:${peer.id != 0 ? peer.id : peer.screenName.toLowerCase()}'
          : (tUri.isNotEmpty
              ? 'uri:$tUri'
              : 'subj:${peer.screenName.toLowerCase()}|${m.title.trim().toLowerCase()}');
      buckets.putIfAbsent(key, () => []).add(m);
    }

    final groups = <_DmGroup>[];
    for (final entry in buckets.entries) {
      final msgs = entry.value..sort((a, b) => a.createdAt.compareTo(b.createdAt));
      final latest = msgs.last;
      final peer = latest.peerFor(myUsername);
      final subject = msgs.firstWhere(
        (m) => m.title.trim().isNotEmpty,
        orElse: () => latest,
      ).title.trim();

      groups.add(
        _DmGroup(
          key: entry.key,
          title: _groupMode == _DmGroupMode.contact
              ? peer.name
              : (subject.isNotEmpty ? subject : peer.name),
          peerName: peer.name,
          peerScreenName: peer.screenName,
          peerAvatar: peer.avatar,
          peerId: peer.id,
          peerCid: peer.cid,
          parentUri: latest.threadUri,
          messages: msgs,
        ),
      );
    }

    // Newest conversation on top
    groups.sort((a, b) => b.latest.createdAt.compareTo(a.latest.createdAt));
    return groups;
  }

  void _markGroupMessagesRead(_DmGroup group) {
    final client = ref.read(apiClientProvider);
    final unread = group.messages.where((m) => !m.seen).toList();
    if (unread.isEmpty) return;

    final unreadIds = unread.map((m) => m.id).toSet();
    if (_searchActive && mounted) {
      setState(() {
        _searchResults = _searchResults
            .map((m) => unreadIds.contains(m.id) ? m.copyWith(seen: true) : m)
            .toList();
      });
    }
    ref.read(cachedDirectMessagesProvider.notifier).markSeenLocally(unreadIds);
    _syncLocalUnreadCount(ref.read(cachedDirectMessagesProvider).messages);
    _notifyMobilePane();
    if (client != null) {
      _queueMarkSeenOnServer(client, unreadIds);
    }
  }

  Future<void> _selectGroup(_DmGroup group, {bool forceFetch = false}) async {
    _applyDraftKey(_dmDraftKeyFor(group.key));
    setState(() {
      _selectedGroupKey = group.key;
    });
    _notifyMobilePane();
    _scrollToLatest();

    final client = ref.read(apiClientProvider);
    if (client == null) return;

    // Mark unread messages seen locally (instant UI + SQLite + badge update)
    // and queue server markSeen calls sequentially in the background.
    _markGroupMessagesRead(group);

    if (!_searchActive &&
        _groupMode == _DmGroupMode.conversation &&
        group.parentUri.isNotEmpty) {
      final cacheState = ref.read(cachedDirectMessagesProvider);
      if (forceFetch || !cacheState.fetchedThreadUris.contains(group.parentUri)) {
        await _fetchConversationPage(group, loadOlder: false);
      }
    }
  }

  Future<void> _fetchConversationPage(
    _DmGroup group, {
    required bool loadOlder,
    int? oldestLoadedId,
  }) async {
    final client = ref.read(apiClientProvider);
    if (client == null || group.parentUri.isEmpty) return;
    if (loadOlder && _loadingOlderInThread) return;

    setState(() {
      if (loadOlder) {
        _loadingOlderInThread = true;
      } else {
        _loadingThread = true;
      }
    });
    _notifyMobilePane();

    try {
      final fetched = await client.getDirectMessageConversation(
        group.parentUri,
        count: _threadPageSize,
        maxId: loadOlder ? oldestLoadedId : null,
      );
      if (!mounted) return;

      final extraUnreadIds = fetched.where((m) => !m.seen).map((m) => m.id).toSet();
      final normalized = extraUnreadIds.isEmpty
          ? fetched
          : fetched
              .map((m) => extraUnreadIds.contains(m.id) ? m.copyWith(seen: true) : m)
              .toList();

      ref.read(cachedDirectMessagesProvider.notifier).mergeMessages(
            normalized,
            fetchedThreadUri: group.parentUri,
            threadHasMore: fetched.length >= _threadPageSize,
          );
      if (extraUnreadIds.isNotEmpty) {
        _syncLocalUnreadCount(ref.read(cachedDirectMessagesProvider).messages);
        _queueMarkSeenOnServer(client, extraUnreadIds);
      }
      _notifyMobilePane();
    } catch (_) {
      // Fallback silently to already cached messages
    } finally {
      if (mounted) {
        setState(() {
          if (loadOlder) {
            _loadingOlderInThread = false;
          } else {
            _loadingThread = false;
          }
        });
        _notifyMobilePane();
      }
    }
  }

  Future<void> _deleteSingleMessage(FriendicaDirectMessage msg) async {
    final client = ref.read(apiClientProvider);
    if (client == null) return;

    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        insetPadding: responsiveDialogInsetPadding(ctx),
        title: Text(ctx.tr('Private Nachricht löschen?', 'Delete private message?')),
        content: ResponsiveDialogContent(
          size: DialogSize.compact,
          child: Text(
            ctx.tr(
              'Diese private Nachricht wird dauerhaft aus deinem Friendica-Postfach entfernt.',
              'This private message will be permanently removed from your Friendica inbox.',
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: Text(ctx.tr('Abbrechen', 'Cancel')),
          ),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: Theme.of(ctx).colorScheme.error),
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(ctx.tr('Löschen', 'Delete')),
          ),
        ],
      ),
    );
    if (confirmed != true) return;

    try {
      await client.deleteDirectMessage(msg.id);
      if (mounted) {
        ref.read(cachedDirectMessagesProvider.notifier).removeMessages([msg.id]);
        if (_searchActive) {
          setState(() {
            _searchResults = _searchResults.where((m) => m.id != msg.id).toList();
          });
        }
        _syncLocalUnreadCount(ref.read(cachedDirectMessagesProvider).messages);
        _notifyMobilePane();
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(context.tr('Private Nachricht gelöscht.', 'Private message deleted.')),
          ),
        );
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(context.tr('Löschen fehlgeschlagen: $e', 'Delete failed: $e'))),
        );
      }
    }
  }

  Future<void> _deleteConversation(_DmGroup group, List<FriendicaDirectMessage> msgs) async {
    final client = ref.read(apiClientProvider);
    if (client == null || msgs.isEmpty) return;

    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        insetPadding: responsiveDialogInsetPadding(ctx),
        title: Text(
          msgs.length == 1
              ? ctx.tr('Nachricht löschen?', 'Delete message?')
              : ctx.tr(
                  'Gesamte Konversation (${msgs.length} Nachrichten) löschen?',
                  'Delete entire conversation (${msgs.length} messages)?',
                ),
        ),
        content: ResponsiveDialogContent(
          size: DialogSize.compact,
          child: Text(
            msgs.length == 1
                ? ctx.tr(
                    'Die Nachricht in „${group.title}“ wird dauerhaft aus deinem Postfach entfernt.',
                    'The message in "${group.title}" will be permanently removed from your inbox.',
                  )
                : ctx.tr(
                    'Alle ${msgs.length} Nachrichten in „${group.title}“ mit ${group.peerName} werden dauerhaft aus deinem Friendica-Postfach entfernt.',
                    'All ${msgs.length} messages in "${group.title}" with ${group.peerName} will be permanently removed from your Friendica inbox.',
                  ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: Text(ctx.tr('Abbrechen', 'Cancel')),
          ),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: Theme.of(ctx).colorScheme.error),
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(ctx.tr('Löschen', 'Delete')),
          ),
        ],
      ),
    );
    if (confirmed != true) return;

    setState(() => _sending = true);
    int deleted = 0;
    final deletedIds = <int>{};
    Object? lastError;
    try {
      for (final m in msgs) {
        try {
          await client.deleteDirectMessage(m.id);
          deletedIds.add(m.id);
          deleted++;
        } catch (e) {
          lastError = e;
        }
      }
      if (mounted) {
        final delKey = _dmDraftKeyFor(group.key);
        if (delKey != null) {
          _draftsNotifier.clearDraft(delKey);
        }
        if (_activeDraftKey == delKey) {
          _activeDraftKey = null;
          _setReplyTextSilently('');
        }
        ref.read(cachedDirectMessagesProvider.notifier).removeMessages(deletedIds);
        setState(() {
          if (_searchActive) {
            _searchResults = _searchResults.where((m) => !deletedIds.contains(m.id)).toList();
          }
          _selectedGroupKey = null;
          _showingChatInSinglePane = false;
        });
        _syncLocalUnreadCount(ref.read(cachedDirectMessagesProvider).messages);
        _notifyMobilePane();
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              lastError == null
                  ? context.tr(
                      '$deleted private Nachricht(en) gelöscht.',
                      '$deleted private message(s) deleted.',
                    )
                  : context.tr(
                      '$deleted/${msgs.length} gelöscht. Fehler: $lastError',
                      '$deleted/${msgs.length} deleted. Error: $lastError',
                    ),
            ),
          ),
        );
      }
    } finally {
      if (mounted) setState(() => _sending = false);
    }
  }

  Future<void> _sendReply(_DmGroup group, List<FriendicaDirectMessage> msgs) async {
    final text = _replyCtrl.text.trim();
    final client = ref.read(apiClientProvider);
    if (text.isEmpty || client == null || msgs.isEmpty) return;

    setState(() => _sending = true);
    _notifyMobilePane();
    try {
      final created = await client.sendDirectMessage(
        recipientUserId: group.peerId,
        text: text,
        title: group.latest.title,
        replyToId: msgs.last.id,
      );
      final sentKey = _dmDraftKeyFor(group.key);
      _setReplyTextSilently('');
      if (sentKey != null) {
        _draftsNotifier.clearDraft(sentKey);
      }
      if (created != null) {
        // Insert Friendica's returned message directly into RAM + SQLite cache —
        // zero follow-up GET requests needed!
        ref.read(cachedDirectMessagesProvider.notifier).mergeMessages([created]);
        _syncLocalUnreadCount(ref.read(cachedDirectMessagesProvider).messages);
        _notifyMobilePane();
        _scrollToLatest(animate: true);
      } else {
        // Fallback if server didn't return the created DM object: tiny delta sync
        await _load(forceFull: false, reloadActiveConversation: false);
        _scrollToLatest(animate: true);
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(context.tr('Fehler: $e', 'Error: $e'))),
        );
      }
    } finally {
      if (mounted) {
        setState(() => _sending = false);
        _notifyMobilePane();
      }
    }
  }

  Future<void> _newMessageDialog() async {
    final circles = await ref.read(circlesWithMembersProvider.future);
    final contactMap = <int, CircleContact>{};
    for (final c in circles) {
      for (final m in c.members) {
        contactMap[m.cid] = m;
      }
    }
    final contacts = contactMap.values.toList()
      ..sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));

    if (!mounted) return;
    CircleContact? selected;
    final recipientCtrl = TextEditingController();
    final recipientFocus = FocusNode();
    bool showRecipientList = false;
    final titleCtrl = TextEditingController();
    final bodyCtrl = TextEditingController();
    bool dialogUploading = false;
    void Function(bool)? setDialogUploading;
    final dialogBodyFocus = FocusNode(
      onKeyEvent: (node, event) {
        if (event is KeyDownEvent &&
            event.logicalKey == LogicalKeyboardKey.keyV &&
            (HardwareKeyboard.instance.isControlPressed ||
                HardwareKeyboard.instance.isMetaPressed)) {
          _handleClipboardPasteForController(
            bodyCtrl,
            onUploadingChanged: (v) => setDialogUploading?.call(v),
          );
          return KeyEventResult.handled;
        }
        return KeyEventResult.ignored;
      },
    );

    if (mounted) setState(() => _newMessageDialogOpen = true);
    FriendicaDirectMessage? createdMessage;
    bool? sent;
    try {
      sent = await showDialog<bool>(
        context: context,
        builder: (ctx) => StatefulBuilder(
          builder: (ctx, setLocal) {
            setDialogUploading = (v) {
              if (ctx.mounted) setLocal(() => dialogUploading = v);
            };
            final isDesktop = isDesktopDialogViewport(ctx);
            final csDialog = Theme.of(ctx).colorScheme;
            final recipientQuery = recipientCtrl.text.trim().toLowerCase();
            final matchingContacts = contacts.where((c) {
              if (recipientQuery.isEmpty) return true;
              final cleanQ = recipientQuery.startsWith('@')
                  ? recipientQuery.substring(1)
                  : recipientQuery;
              return c.name.toLowerCase().contains(cleanQ) ||
                  c.screenName.toLowerCase().contains(cleanQ);
            }).toList();

            return AlertDialog(
              insetPadding: responsiveDialogInsetPadding(ctx),
              title: Text(ctx.tr('Neue private Nachricht', 'New private message')),
              content: ResponsiveDialogContent(
                size: DialogSize.large,
                child: FileDropZone(
                  enabled: !dialogUploading,
                  overlayText: ctx.tr(
                    'Bilder hier ablegen zum Einfügen',
                    'Drop images here to insert',
                  ),
                  onFilesDropped: (files) => _uploadDroppedImagesInto(
                    files,
                    bodyCtrl,
                    onUploadingChanged: (v) => setDialogUploading?.call(v),
                  ),
                  child: SingleChildScrollView(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        if (contacts.isNotEmpty) ...[
                          TextField(
                            controller: recipientCtrl,
                            focusNode: recipientFocus,
                            onTap: () => setLocal(() => showRecipientList = true),
                            onChanged: (val) => setLocal(() {
                              showRecipientList = true;
                              if (selected != null &&
                                  val != '${selected!.name} (@${selected!.screenName})') {
                                selected = null;
                              }
                            }),
                            decoration: InputDecoration(
                              labelText: ctx.tr(
                                'Empfänger suchen (${contacts.length} Kontakte)',
                                'Search recipient (${contacts.length} contacts)',
                              ),
                              hintText: ctx.tr(
                                'Name oder @Handle eintippen…',
                                'Type name or @handle…',
                              ),
                              prefixIcon: Icon(
                                selected != null
                                    ? Icons.check_circle_rounded
                                    : Icons.person_search_outlined,
                                color: selected != null ? csDialog.primary : null,
                              ),
                              suffixIcon: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  if (recipientCtrl.text.isNotEmpty || selected != null)
                                    IconButton(
                                      tooltip: ctx.tr('Auswahl löschen', 'Clear'),
                                      icon: const Icon(Icons.clear_rounded, size: 18),
                                      onPressed: () => setLocal(() {
                                        selected = null;
                                        recipientCtrl.clear();
                                        showRecipientList = true;
                                      }),
                                    ),
                                  IconButton(
                                    tooltip: showRecipientList
                                        ? ctx.tr('Liste zuklappen', 'Hide list')
                                        : ctx.tr('Alle Kontakte anzeigen', 'Show all contacts'),
                                    icon: Icon(
                                      showRecipientList
                                          ? Icons.keyboard_arrow_up_rounded
                                          : Icons.keyboard_arrow_down_rounded,
                                    ),
                                    onPressed: () => setLocal(
                                      () => showRecipientList = !showRecipientList,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                          if (showRecipientList)
                            Container(
                              margin: const EdgeInsets.only(top: 6),
                              constraints: const BoxConstraints(maxHeight: 200),
                              decoration: BoxDecoration(
                                color: csDialog.surfaceContainerLow,
                                borderRadius: BorderRadius.circular(12),
                                border: Border.all(
                                  color: csDialog.outlineVariant.withValues(alpha: 0.7),
                                ),
                              ),
                              child: matchingContacts.isEmpty
                                  ? Padding(
                                      padding: const EdgeInsets.all(14),
                                      child: Text(
                                        ctx.tr(
                                          'Kein passender Kontakt gefunden.',
                                          'No matching contact found.',
                                        ),
                                        style: TextStyle(
                                          fontSize: 12.5,
                                          color: csDialog.onSurfaceVariant,
                                        ),
                                      ),
                                    )
                                  : ListView.builder(
                                      shrinkWrap: true,
                                      itemCount: matchingContacts.length,
                                      itemBuilder: (_, i) {
                                        final c = matchingContacts[i];
                                        final isSel = selected?.cid == c.cid;
                                        return ListTile(
                                          dense: true,
                                          selected: isSel,
                                          leading: CircleAvatar(
                                            radius: 14,
                                            child: Text(
                                              c.name.isNotEmpty
                                                  ? c.name[0].toUpperCase()
                                                  : '?',
                                              style: const TextStyle(fontSize: 12),
                                            ),
                                          ),
                                          title: Text(
                                            c.name,
                                            overflow: TextOverflow.ellipsis,
                                            style: const TextStyle(
                                              fontSize: 13,
                                              fontWeight: FontWeight.w600,
                                            ),
                                          ),
                                          subtitle: Text(
                                            '@${c.screenName}',
                                            overflow: TextOverflow.ellipsis,
                                            style: const TextStyle(fontSize: 11.5),
                                          ),
                                          trailing: isSel
                                              ? Icon(
                                                  Icons.check_rounded,
                                                  size: 18,
                                                  color: csDialog.primary,
                                                )
                                              : null,
                                          onTap: () => setLocal(() {
                                            selected = c;
                                            recipientCtrl.text =
                                                '${c.name} (@${c.screenName})';
                                            showRecipientList = false;
                                          }),
                                        );
                                      },
                                    ),
                            ),
                        ] else
                          Text(
                            ctx.tr(
                              'Keine Kontakte in deinen Kreisen gefunden.',
                              'No contacts found in your circles.',
                            ),
                          ),
                        const SizedBox(height: 12),
                        TextField(
                          controller: titleCtrl,
                          decoration: InputDecoration(
                            labelText: ctx.tr('Betreff', 'Subject'),
                            prefixIcon: const Icon(Icons.subject_rounded),
                          ),
                        ),
                        const SizedBox(height: 12),
                        Actions(
                          actions: <Type, Action<Intent>>{
                            PasteTextIntent: CallbackAction<PasteTextIntent>(
                              onInvoke: (_) {
                                _handleClipboardPasteForController(
                                  bodyCtrl,
                                  recipientCid: selected?.cid,
                                  peerScreenName: selected?.screenName,
                                  onUploadingChanged: (v) => setDialogUploading?.call(v),
                                );
                                return null;
                              },
                            ),
                          },
                          child: TextField(
                            controller: bodyCtrl,
                            focusNode: dialogBodyFocus,
                            minLines: isDesktop ? 8 : 4,
                            maxLines: isDesktop ? 16 : 8,
                            decoration: InputDecoration(
                              labelText: ctx.tr('Nachricht', 'Message'),
                              alignLabelWithHint: true,
                            ),
                          ),
                        ),
                        const SizedBox(height: 8),
                        Wrap(
                          spacing: 4,
                          children: [
                            TextButton.icon(
                              onPressed: dialogUploading
                                  ? null
                                  : () => _pickAndInsertImageInto(
                                        bodyCtrl,
                                        recipientCid: selected?.cid,
                                        peerScreenName: selected?.screenName,
                                        onUploadingChanged: (v) => setDialogUploading?.call(v),
                                      ),
                              icon: const Icon(Icons.image_outlined, size: 17),
                              label: Text(ctx.tr('Bild anhängen', 'Attach image')),
                            ),
                            TextButton.icon(
                              onPressed: dialogUploading
                                  ? null
                                  : () => _pickAndInsertAlbumPhotosInto(bodyCtrl),
                              icon: const Icon(Icons.photo_library_outlined, size: 17),
                              label: Text(ctx.tr('Aus Fotoalben', 'From albums')),
                            ),
                            TextButton.icon(
                              onPressed: dialogUploading
                                  ? null
                                  : () => _pasteImagesFromClipboardInto(
                                        bodyCtrl,
                                        showEmptyMessage: true,
                                        recipientCid: selected?.cid,
                                        peerScreenName: selected?.screenName,
                                        onUploadingChanged: (v) => setDialogUploading?.call(v),
                                      ),
                              icon: const Icon(Icons.content_paste_go_rounded, size: 17),
                              label: Text(ctx.tr('Aus Zwischenablage', 'From clipboard')),
                            ),
                          ],
                        ),
                        if (dialogUploading) const LinearProgressIndicator(),
                      ],
                    ),
                  ),
                ),
              ),
              actions: [
                TextButton(
                  onPressed: () => Navigator.pop(ctx, false),
                  child: Text(ctx.tr('Abbrechen', 'Cancel')),
                ),
                FilledButton.icon(
                  onPressed: (selected == null || dialogUploading)
                      ? null
                      : () async {
                          if (bodyCtrl.text.trim().isEmpty) return;
                          final client = ref.read(apiClientProvider);
                          if (client == null) return;
                          createdMessage = await client.sendDirectMessage(
                            recipientUserId: selected!.cid,
                            title: titleCtrl.text.trim(),
                            text: bodyCtrl.text.trim(),
                          );
                          if (ctx.mounted) Navigator.pop(ctx, true);
                        },
                  icon: const Icon(Icons.send_rounded, size: 17),
                  label: Text(ctx.tr('Senden', 'Send')),
                ),
              ],
            );
          },
        ),
      );
    } finally {
      setDialogUploading = null;
      if (mounted) setState(() => _newMessageDialogOpen = false);
      recipientCtrl.dispose();
      recipientFocus.dispose();
      dialogBodyFocus.dispose();
      titleCtrl.dispose();
      bodyCtrl.dispose();
    }
    if (sent == true) {
      if (createdMessage != null) {
        ref.read(cachedDirectMessagesProvider.notifier).mergeMessages([createdMessage!]);
        final myUser = ref.read(accountsProvider).activeAccount?.username ?? '';
        final groups = _buildGroups(myUser);
        final createdGroup = groups.where((g) => g.messages.any((m) => m.id == createdMessage!.id));
        if (createdGroup.isNotEmpty && mounted) {
          setState(() {
            _selectedGroupKey = createdGroup.first.key;
            _showingChatInSinglePane = true;
          });
        }
        _notifyMobilePane();
        _scrollToLatest(animate: true);
      } else {
        await _load(forceFull: false);
      }
    }
  }

  List<FriendicaDirectMessage> _messagesForGroup(_DmGroup group) => group.messages;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final activeAccount = ref.watch(accountsProvider).activeAccount;
    final myUser = activeAccount?.username ?? '';
    final accountId = activeAccount?.id ?? '';
    final dmCache = ref.watch(cachedDirectMessagesProvider);
    ref.listen<CachedDirectMessagesState>(cachedDirectMessagesProvider, (prev, next) {
      if (next.highestId > (prev?.highestId ?? 0)) {
        _notifyMobilePane();
        _scrollToLatest(animate: true);
      }
    });
    ref.listen<String?>(
      accountsProvider.select((a) => a.activeAccount?.id),
      (prev, next) {
        if (prev != null && next != null && prev != next) {
          setState(() {
            _selectedGroupKey = null;
            _showingChatInSinglePane = false;
            _searchActive = false;
            _searchResults = const [];
            _hasMore = true;
            _loading = true;
          });
          _initAndSync();
        }
      },
    );
    // Only listen (do NOT watch!) so typing a draft does NOT rebuild the entire
    // chat history / HtmlWidget list on every keystroke.
    ref.listen<Map<String, String>>(conversationDraftsProvider, (prev, next) {
      final key = _activeDraftKey;
      if (key == null || _replyCtrl.text.isNotEmpty) return;
      final loaded = next[key];
      if (loaded != null && loaded.isNotEmpty && (prev?[key] ?? '').isEmpty) {
        _setReplyTextSilently(loaded);
      }
    });
    final sourceMessages = _searchActive ? _searchResults : dmCache.messages;
    final groups = _buildGroups(myUser, sourceMessages);
    final activeGroup = groups.isEmpty
        ? null
        : groups.firstWhere(
            (g) => g.key == _selectedGroupKey,
            orElse: () => groups.first,
          );
    final desiredDraftKey = (activeGroup != null && accountId.isNotEmpty)
        ? ConversationDraftsNotifier.dmKey(accountId, activeGroup.key)
        : null;
    if (desiredDraftKey != _activeDraftKey) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _applyDraftKey(desiredDraftKey);
      });
    }
    final activeMsgs = activeGroup != null
        ? _messagesForGroup(activeGroup)
        : const <FriendicaDirectMessage>[];

    return LayoutBuilder(
      builder: (context, constraints) {
        final availWidth = constraints.maxWidth;
        // Measure the actual available pane width (not full display width), so
        // opening the docked XMPP panel on a tablet cleanly switches to a spacious
        // inline full-width chat instead of crushing the chat column into <200 px.
        final isSplit = availWidth >= 700;
        final isHeaderWide = availWidth >= 660;
        final listWidth = (availWidth * 0.34).clamp(260.0, 340.0);

        // If the user already had a conversation open in split mode and opened
        // XMPP (narrowing this pane), keep that exact conversation open inline!
        final enteredSingleFromSplit = _wasSplitLayout == true && !isSplit;
        if (enteredSingleFromSplit && activeGroup != null && !_showingChatInSinglePane) {
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (mounted && !_showingChatInSinglePane) {
              setState(() => _showingChatInSinglePane = true);
            }
          });
        }
        _wasSplitLayout = isSplit;

        final showInlineChat = !isSplit &&
            activeGroup != null &&
            (_showingChatInSinglePane || enteredSingleFromSplit);

        // If the active conversation is currently visible on screen (split-pane
        // or open inline single-pane chat) and contains unread messages, mark
        // them read automatically so the sidebar badge clears right away.
        final isActiveGroupVisible = activeGroup != null && (isSplit || showInlineChat);
        if (isActiveGroupVisible && activeGroup.unreadCount > 0) {
          final targetGroup = activeGroup;
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (mounted) _markGroupMessagesRead(targetGroup);
          });
        }

        if (showInlineChat) {
          return PopScope(
            canPop: false,
            onPopInvokedWithResult: (didPop, _) {
              if (!didPop && mounted) {
                setState(() => _showingChatInSinglePane = false);
              }
            },
            child: _buildChatPane(
              activeGroup,
              activeMsgs,
              onBack: () => setState(() => _showingChatInSinglePane = false),
            ),
          );
        }

        return Column(
          children: [
            // Unified Full-Width Top Header (aligns with 56 px Sidebar & XMPP bar on desktop)
            Container(
              width: double.infinity,
              constraints: BoxConstraints(minHeight: isHeaderWide ? RarounicTheme.topBarHeight : 0),
              alignment: Alignment.centerLeft,
              padding: EdgeInsets.symmetric(
                horizontal: isHeaderWide ? 18 : 10,
                vertical: isHeaderWide ? 6 : 8,
              ),
              decoration: BoxDecoration(
                color: Theme.of(context).cardTheme.color,
                border: Border(bottom: BorderSide(color: cs.outlineVariant.withValues(alpha: 0.6))),
              ),
              child: isHeaderWide
                  ? Wrap(
                  spacing: 12,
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
                          child: Icon(Icons.forum_rounded, color: cs.primary, size: 20),
                        ),
                        const SizedBox(width: 10),
                        Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              context.tr('Private Nachrichten', 'Private Messages'),
                              style: Theme.of(context)
                                  .textTheme
                                  .titleMedium
                                  ?.copyWith(fontWeight: FontWeight.w800),
                            ),
                            Text(
                              _groupMode == _DmGroupMode.conversation
                                  ? context.tr(
                                      '${groups.length} gruppierte Konversationen',
                                      '${groups.length} grouped conversations',
                                    )
                                  : context.tr(
                                      '${groups.length} gruppierte Kontakte',
                                      '${groups.length} grouped contacts',
                                    ),
                              style: Theme.of(context)
                                  .textTheme
                                  .labelSmall
                                  ?.copyWith(color: cs.onSurfaceVariant),
                            ),
                          ],
                        ),
                      ],
                    ),
                    SegmentedButton<_DmGroupMode>(
                      style: const ButtonStyle(visualDensity: VisualDensity.compact),
                      segments: [
                        ButtonSegment(
                          value: _DmGroupMode.conversation,
                          icon: const Icon(Icons.topic_outlined, size: 16),
                          label: Text(context.tr('Konversationen', 'Conversations')),
                        ),
                        ButtonSegment(
                          value: _DmGroupMode.contact,
                          icon: const Icon(Icons.people_outline_rounded, size: 16),
                          label: Text(context.tr('Kontakte', 'Contacts')),
                        ),
                      ],
                      selected: {_groupMode},
                      onSelectionChanged: (s) {
                        _saveCurrentDraft(immediate: true);
                        final nextMode = s.first;
                        setState(() {
                          _groupMode = nextMode;
                          _selectedGroupKey = null;
                          _showingChatInSinglePane = false;
                        });
                        if (nextMode == _DmGroupMode.conversation) {
                          final gList = _buildGroups(myUser);
                          if (gList.isNotEmpty) {
                            _selectGroup(gList.first);
                          }
                        }
                      },
                    ),
                    SizedBox(
                      width: 240,
                      child: TextField(
                        controller: _searchCtrl,
                        cursorOpacityAnimates: false,
                        decoration: InputDecoration(
                          hintText: context.tr('Nachrichten durchsuchen…', 'Search messages…'),
                          prefixIcon: const Icon(Icons.search_rounded, size: 18),
                          isDense: true,
                          contentPadding: const EdgeInsets.symmetric(vertical: 8, horizontal: 10),
                          suffixIcon: _searchCtrl.text.isNotEmpty
                              ? IconButton(
                                  icon: const Icon(Icons.clear, size: 16),
                                  onPressed: () {
                                    _searchCtrl.clear();
                                    setState(() {
                                      _searchActive = false;
                                      _searchResults = const [];
                                    });
                                    _notifyMobilePane();
                                  },
                                )
                              : null,
                        ),
                        onSubmitted: (_) => _search(),
                      ),
                    ),
                    FilledButton.icon(
                      onPressed: _newMessageDialog,
                      icon: const Icon(Icons.add_comment_outlined, size: 17),
                      label: Text(context.tr('Neu', 'New')),
                    ),
                    IconButton(
                      tooltip: context.tr('Aktualisieren', 'Refresh'),
                      onPressed: _refreshing ? null : () => _load(forceFull: true),
                      icon: _refreshing
                          ? const SizedBox(
                              width: 18,
                              height: 18,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            )
                          : const Icon(Icons.refresh_rounded),
                    ),
                  ],
                )
              : Column(
                  children: [
                    Row(
                      children: [
                        Expanded(
                          child: SegmentedButton<_DmGroupMode>(
                            showSelectedIcon: false,
                            style: const ButtonStyle(visualDensity: VisualDensity.compact),
                            segments: [
                              const ButtonSegment(
                                value: _DmGroupMode.conversation,
                                label: Text('Threads', style: TextStyle(fontSize: 12.5)),
                              ),
                              ButtonSegment(
                                value: _DmGroupMode.contact,
                                label: Text(
                                  context.tr('Kontakte', 'Contacts'),
                                  style: const TextStyle(fontSize: 12.5),
                                ),
                              ),
                            ],
                            selected: {_groupMode},
                            onSelectionChanged: (s) {
                              _saveCurrentDraft(immediate: true);
                              final nextMode = s.first;
                              setState(() {
                                _groupMode = nextMode;
                                _selectedGroupKey = null;
                                _showingChatInSinglePane = false;
                              });
                              if (nextMode == _DmGroupMode.conversation) {
                                final gList = _buildGroups(myUser);
                                if (gList.isNotEmpty) {
                                  _selectGroup(gList.first);
                                }
                              }
                            },
                          ),
                        ),
                        const SizedBox(width: 8),
                        FilledButton.tonalIcon(
                          style: FilledButton.styleFrom(
                            visualDensity: VisualDensity.compact,
                            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                          ),
                          onPressed: _newMessageDialog,
                          icon: const Icon(Icons.add_comment_outlined, size: 16),
                          label: Text(
                            context.tr('Neu', 'New'),
                            style: const TextStyle(fontSize: 12.5),
                          ),
                        ),
                        IconButton(
                          tooltip: context.tr('Aktualisieren', 'Refresh'),
                          visualDensity: VisualDensity.compact,
                          onPressed: _refreshing ? null : () => _load(forceFull: true),
                          icon: _refreshing
                              ? const SizedBox(
                                  width: 16,
                                  height: 16,
                                  child: CircularProgressIndicator(strokeWidth: 2),
                                )
                              : const Icon(Icons.refresh_rounded, size: 20),
                        ),
                      ],
                    ),
                    const SizedBox(height: 6),
                    TextField(
                      controller: _searchCtrl,
                      cursorOpacityAnimates: false,
                      decoration: InputDecoration(
                        hintText: context.tr('Nachrichten durchsuchen…', 'Search messages…'),
                        prefixIcon: const Icon(Icons.search_rounded, size: 18),
                        isDense: true,
                        contentPadding: const EdgeInsets.symmetric(vertical: 8, horizontal: 10),
                        suffixIcon: _searchCtrl.text.isNotEmpty
                            ? IconButton(
                                icon: const Icon(Icons.clear, size: 16),
                                onPressed: () {
                                  _searchCtrl.clear();
                                  setState(() {
                                    _searchActive = false;
                                    _searchResults = const [];
                                  });
                                  _notifyMobilePane();
                                },
                              )
                            : null,
                      ),
                      onSubmitted: (_) => _search(),
                    ),
                  ],
                ),
        ),
        if (_error != null)
          Padding(
            padding: const EdgeInsets.all(10),
            child: Text(_error!, style: TextStyle(color: cs.error)),
          ),
        Expanded(
          child: _loading
              ? const Center(child: CircularProgressIndicator())
              : groups.isEmpty
                  ? Center(
                      child: Text(
                        context.tr(
                          'Keine privaten Nachrichten vorhanden.',
                          'No private messages.',
                        ),
                      ),
                    )
                  : isSplit
                      ? Row(
                          children: [
                            SizedBox(
                              width: listWidth,
                              child: _buildGroupList(
                                groups,
                                activeGroup?.key,
                                accountId: accountId,
                              ),
                            ),
                            const VerticalDivider(width: 1),
                            Expanded(
                              child: activeGroup != null
                                  ? _buildChatPane(activeGroup, activeMsgs)
                                  : const SizedBox.shrink(),
                            ),
                          ],
                        )
                      : _buildGroupList(
                          groups,
                          activeGroup?.key,
                          accountId: accountId,
                          openInlineOnTap: true,
                        ),
        ),
      ],
    );
      },
    );
  }

  Widget _buildGroupList(
    List<_DmGroup> groups,
    String? activeKey, {
    required String accountId,
    bool openInlineOnTap = false,
  }) {
    final cs = Theme.of(context).colorScheme;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final draftAccent = isDark ? const Color(0xFFF59E0B) : const Color(0xFFB45309);
    final showLoadMore = _hasMore && !_searchActive && _searchCtrl.text.trim().isEmpty;
    return ListView.separated(
      padding: const EdgeInsets.all(10),
      itemCount: groups.length + (showLoadMore ? 1 : 0),
      separatorBuilder: (_, _) => const SizedBox(height: 6),
      itemBuilder: (context, idx) {
        if (idx >= groups.length) {
          return Padding(
            padding: const EdgeInsets.symmetric(vertical: 6),
            child: Center(
              child: OutlinedButton.icon(
                onPressed: _loadingMore ? null : _loadMore,
                icon: _loadingMore
                    ? const SizedBox(
                        width: 14,
                        height: 14,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Icon(Icons.expand_more_rounded, size: 18),
                label: Text(
                  context.tr('Ältere Nachrichten laden', 'Load older messages'),
                ),
              ),
            ),
          );
        }
        final g = groups[idx];
        final selected = g.key == activeKey;
        return Material(
          color: selected
              ? cs.primary.withValues(alpha: 0.12)
              : Theme.of(context).cardTheme.color,
          borderRadius: BorderRadius.circular(14),
          child: InkWell(
            borderRadius: BorderRadius.circular(14),
            onTap: () async {
              if (openInlineOnTap && mounted) {
                setState(() => _showingChatInSinglePane = true);
              }
              await _selectGroup(g);
            },
            child: Container(
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(14),
                border: Border.all(
                  color: selected
                      ? cs.primary
                      : cs.outlineVariant.withValues(alpha: 0.55),
                  width: selected ? 1.5 : 1,
                ),
              ),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Stack(
                    children: [
                      CircleAvatar(
                        radius: 22,
                        backgroundImage: g.peerAvatar.isNotEmpty
                            ? CachedNetworkImageProvider(g.peerAvatar)
                            : null,
                        child: g.peerAvatar.isEmpty ? const Icon(Icons.person) : null,
                      ),
                      if (g.unreadCount > 0)
                        Positioned(
                          right: 0,
                          top: 0,
                          child: Container(
                            width: 12,
                            height: 12,
                            decoration: BoxDecoration(
                              color: cs.primary,
                              shape: BoxShape.circle,
                              border: Border.all(color: Colors.white, width: 2),
                            ),
                          ),
                        ),
                    ],
                  ),
                  const SizedBox(width: 11),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            Expanded(
                              child: Text(
                                g.title,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontWeight: g.unreadCount > 0 || selected
                                      ? FontWeight.w800
                                      : FontWeight.w700,
                                  fontSize: 13.5,
                                ),
                              ),
                            ),
                            const SizedBox(width: 6),
                            Text(
                              DateFormat('dd.MM.').format(g.latest.createdAt.toLocal()),
                              style: Theme.of(context)
                                  .textTheme
                                  .labelSmall
                                  ?.copyWith(color: cs.onSurfaceVariant),
                            ),
                          ],
                        ),
                        if (_groupMode == _DmGroupMode.conversation && g.title != g.peerName)
                          Text(
                            g.peerName,
                            style: TextStyle(
                              fontSize: 11.5,
                              color: cs.primary,
                              fontWeight: FontWeight.w600,
                            ),
                            overflow: TextOverflow.ellipsis,
                          ),
                        const SizedBox(height: 3),
                        Row(
                          children: [
                            Expanded(
                              child: Consumer(
                                builder: (context, itemRef, _) {
                                  final draftKey = accountId.isNotEmpty
                                      ? ConversationDraftsNotifier.dmKey(accountId, g.key)
                                      : '';
                                  final rawDraft = draftKey.isNotEmpty
                                      ? itemRef.watch(
                                          conversationDraftsProvider.select(
                                            (map) => map[draftKey] ?? '',
                                          ),
                                        )
                                      : '';
                                  if (rawDraft.trim().isNotEmpty) {
                                    final preview = ConversationDraftsNotifier.previewText(
                                      rawDraft,
                                      isDe: context.isDe,
                                    );
                                    return Text.rich(
                                      TextSpan(
                                        children: [
                                          TextSpan(
                                            text: context.tr('Entwurf: ', 'Draft: '),
                                            style: TextStyle(
                                              color: draftAccent,
                                              fontWeight: FontWeight.w700,
                                            ),
                                          ),
                                          TextSpan(text: preview),
                                        ],
                                      ),
                                      maxLines: 2,
                                      overflow: TextOverflow.ellipsis,
                                      style: Theme.of(context)
                                          .textTheme
                                          .bodySmall
                                          ?.copyWith(color: cs.onSurfaceVariant),
                                    );
                                  }
                                  return Text(
                                    g.latest.previewPlainText,
                                    maxLines: 2,
                                    overflow: TextOverflow.ellipsis,
                                    style: Theme.of(context)
                                        .textTheme
                                        .bodySmall
                                        ?.copyWith(color: cs.onSurfaceVariant),
                                  );
                                },
                              ),
                            ),
                            if (g.unreadCount > 0) ...[
                              const SizedBox(width: 6),
                              Container(
                                padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                                decoration: BoxDecoration(
                                  color: cs.primary,
                                  borderRadius: BorderRadius.circular(10),
                                ),
                                child: Text(
                                  '${g.unreadCount}',
                                  style: TextStyle(
                                    fontSize: 10.5,
                                    fontWeight: FontWeight.bold,
                                    color: cs.onPrimary,
                                  ),
                                ),
                              ),
                            ],
                          ],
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
    );
  }

  Widget _buildChatPane(
    _DmGroup group,
    List<FriendicaDirectMessage> msgs, {
    VoidCallback? onBack,
  }) {
    final cs = Theme.of(context).colorScheme;
    final myUser = ref.read(accountsProvider).activeAccount?.username ?? '';
    _activePeerCid = group.peerCid;
    _activePeerScreenName = group.peerScreenName;
    final cacheState = ref.read(cachedDirectMessagesProvider);
    final hasMoreInThread = !_searchActive &&
        _groupMode == _DmGroupMode.conversation &&
        group.parentUri.isNotEmpty &&
        (cacheState.threadHasMore[group.parentUri] ?? false);
    return FileDropZone(
      enabled: !_uploadingImage && !_sending && !_newMessageDialogOpen,
      overlayText: context.tr(
        'Bilder hier ablegen zum Einfügen in die Antwort',
        'Drop images here to insert into reply',
      ),
      borderRadius: BorderRadius.zero,
      onFilesDropped: (files) => _uploadDroppedImagesInto(
        files,
        _replyCtrl,
        recipientCid: group.peerCid,
        peerScreenName: group.peerScreenName,
      ),
      child: Column(
        children: [
        // Conversation Header
        Container(
          width: double.infinity,
          constraints: const BoxConstraints(minHeight: RarounicTheme.topBarHeight),
          padding: EdgeInsets.symmetric(horizontal: onBack != null ? 8 : 18, vertical: 8),
          decoration: BoxDecoration(
            color: Theme.of(context).cardTheme.color,
            border: Border(bottom: BorderSide(color: cs.outlineVariant.withValues(alpha: 0.6))),
          ),
          child: Row(
            children: [
              if (onBack != null) ...[
                IconButton(
                  tooltip: context.tr('Zurück zur Übersicht', 'Back to conversations'),
                  visualDensity: VisualDensity.compact,
                  onPressed: onBack,
                  icon: const Icon(Icons.arrow_back_rounded, size: 20),
                ),
                const SizedBox(width: 2),
              ],
              CircleAvatar(
                radius: 18,
                backgroundImage: group.peerAvatar.isNotEmpty
                    ? CachedNetworkImageProvider(group.peerAvatar)
                    : null,
                child: group.peerAvatar.isEmpty ? const Icon(Icons.person) : null,
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      group.title,
                      maxLines: 1,
                      style: const TextStyle(fontWeight: FontWeight.w800, fontSize: 15),
                      overflow: TextOverflow.ellipsis,
                    ),
                    Text(
                      context.tr(
                        '${group.peerName} (@${group.peerScreenName}) • ${msgs.length} Nachrichten',
                        '${group.peerName} (@${group.peerScreenName}) • ${msgs.length} messages',
                      ),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: Theme.of(context)
                          .textTheme
                          .bodySmall
                          ?.copyWith(color: cs.onSurfaceVariant),
                    ),
                  ],
                ),
              ),
              if (_loadingThread)
                const SizedBox(
                  width: 18,
                  height: 18,
                  child: CircularProgressIndicator(strokeWidth: 2),
                ),
              IconButton(
                tooltip: context.tr('Zur letzten Nachricht springen', 'Jump to latest message'),
                onPressed: () => _scrollToLatest(animate: true),
                icon: const Icon(Icons.vertical_align_bottom_rounded, size: 20),
              ),
              IconButton(
                tooltip: context.tr('Gesamte Konversation löschen', 'Delete entire conversation'),
                onPressed: _sending ? null : () => _deleteConversation(group, msgs),
                icon: Icon(Icons.delete_outline_rounded, size: 20, color: cs.error),
              ),
            ],
          ),
        ),
        Expanded(
          child: RepaintBoundary(
            child: SelectionArea(
              child: ListView.builder(
                controller: _chatScrollCtrl,
                reverse: true,
                padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 16),
                itemCount: msgs.length + (hasMoreInThread ? 1 : 0),
                itemBuilder: (context, i) {
              if (hasMoreInThread && i == msgs.length) {
                final oldestId = msgs.isNotEmpty ? msgs.first.id : null;
                return Padding(
                  padding: const EdgeInsets.only(bottom: 12, top: 4),
                  child: Center(
                    child: OutlinedButton.icon(
                      onPressed: _loadingOlderInThread
                          ? null
                          : () => _fetchConversationPage(
                                group,
                                loadOlder: true,
                                oldestLoadedId: oldestId,
                              ),
                      icon: _loadingOlderInThread
                          ? const SizedBox(
                              width: 14,
                              height: 14,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            )
                          : const Icon(Icons.history_rounded, size: 17),
                      label: Text(
                        context.tr('Ältere Nachrichten laden', 'Load older messages'),
                      ),
                    ),
                  ),
                );
              }
              final msgIndex = msgs.length - 1 - i;
              final m = msgs[msgIndex];
              final isMe = m.senderScreenName.toLowerCase() == myUser.toLowerCase();
              final prevDay = msgIndex > 0
                  ? DateFormat('yyyy-MM-dd').format(msgs[msgIndex - 1].createdAt.toLocal())
                  : null;
              final curDay = DateFormat('yyyy-MM-dd').format(m.createdAt.toLocal());
              final showDayDivider = prevDay != curDay;

              return Column(
                children: [
                  if (showDayDivider)
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: 10),
                      child: Container(
                        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
                        decoration: BoxDecoration(
                          color: cs.surfaceContainerHighest.withValues(alpha: 0.7),
                          borderRadius: BorderRadius.circular(12),
                        ),
                        child: Text(
                          DateFormat('dd.MM.yyyy').format(m.createdAt.toLocal()),
                          style: Theme.of(context)
                              .textTheme
                              .labelSmall
                              ?.copyWith(fontWeight: FontWeight.w600),
                        ),
                      ),
                    ),
                  Align(
                    alignment: isMe ? Alignment.centerRight : Alignment.centerLeft,
                    child: Container(
                      constraints: const BoxConstraints(maxWidth: 560),
                      margin: const EdgeInsets.symmetric(vertical: 4),
                      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                      decoration: BoxDecoration(
                        color: isMe
                            ? cs.primary
                            : Theme.of(context).cardTheme.color,
                        borderRadius: BorderRadius.only(
                          topLeft: const Radius.circular(16),
                          topRight: const Radius.circular(16),
                          bottomLeft: Radius.circular(isMe ? 16 : 4),
                          bottomRight: Radius.circular(isMe ? 4 : 16),
                        ),
                        border: isMe
                            ? null
                            : Border.all(color: cs.outlineVariant.withValues(alpha: 0.7)),
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          if (_groupMode == _DmGroupMode.contact && m.title.trim().isNotEmpty)
                            Padding(
                              padding: const EdgeInsets.only(bottom: 4),
                              child: Text(
                                m.title,
                                style: TextStyle(
                                  fontWeight: FontWeight.w700,
                                  fontSize: 12,
                                  color: isMe ? cs.onPrimary.withValues(alpha: 0.9) : cs.primary,
                                ),
                              ),
                            ),
                          _buildMessageBody(context, m, isMe: isMe, cs: cs),
                          const SizedBox(height: 4),
                          Row(
                            mainAxisSize: MainAxisSize.min,
                            mainAxisAlignment: MainAxisAlignment.end,
                            children: [
                              Flexible(
                                child: Text(
                                  '${m.senderName} • ${DateFormat('HH:mm').format(m.createdAt.toLocal())}',
                                  style: TextStyle(
                                    fontSize: 10.5,
                                    color: isMe
                                        ? cs.onPrimary.withValues(alpha: 0.75)
                                        : cs.onSurfaceVariant,
                                  ),
                                  overflow: TextOverflow.ellipsis,
                                ),
                              ),
                              const SizedBox(width: 6),
                              Tooltip(
                                message: context.tr('Nachricht kopieren', 'Copy message'),
                                child: InkWell(
                                  borderRadius: BorderRadius.circular(6),
                                  onTap: () => _copyMessageText(m),
                                  child: Padding(
                                    padding: const EdgeInsets.all(2),
                                    child: Icon(
                                      Icons.content_copy_rounded,
                                      size: 13.5,
                                      color: isMe
                                          ? cs.onPrimary.withValues(alpha: 0.72)
                                          : cs.onSurfaceVariant.withValues(alpha: 0.75),
                                    ),
                                  ),
                                ),
                              ),
                              const SizedBox(width: 4),
                              Tooltip(
                                message: context.tr('Nachricht löschen', 'Delete message'),
                                child: InkWell(
                                  borderRadius: BorderRadius.circular(6),
                                  onTap: _sending ? null : () => _deleteSingleMessage(m),
                                  child: Padding(
                                    padding: const EdgeInsets.all(2),
                                    child: Icon(
                                      Icons.delete_outline_rounded,
                                      size: 13.5,
                                      color: isMe
                                          ? cs.onPrimary.withValues(alpha: 0.72)
                                          : cs.onSurfaceVariant.withValues(alpha: 0.75),
                                    ),
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ],
                      ),
                    ),
                  ),
                ],
              );
            },
              ),
            ),
          ),
        ),
        // Full-width Two-Row Reply Composer (TextField on top, Toolbar + Send underneath)
        RepaintBoundary(
          child: Container(
          padding: const EdgeInsets.fromLTRB(10, 8, 10, 10),
          decoration: BoxDecoration(
            color: Theme.of(context).cardTheme.color,
            border: Border(top: BorderSide(color: cs.outlineVariant.withValues(alpha: 0.6))),
          ),
          child: SafeArea(
            top: false,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (_uploadingImage)
                  const Padding(
                    padding: EdgeInsets.only(bottom: 8),
                    child: LinearProgressIndicator(),
                  ),
                ComposerInputCard(
                  textField: TextField(
                    controller: _replyCtrl,
                    focusNode: _replyFocusNode,
                    minLines: 1,
                    maxLines: 5,
                    cursorOpacityAnimates: false,
                    spellCheckConfiguration: RarounicSpellCheck.configuration(
                      context,
                      enabled: ref.watch(spellCheckEnabledProvider),
                    ),
                    contextMenuBuilder: RarounicSpellCheck.contextMenuBuilder,
                    decoration: ComposerInputCard.inputDecoration(
                      hintText: context.tr('Antwort schreiben…', 'Write a reply…'),
                    ),
                  ),
                  leadingActions: [
                    IconButton(
                      tooltip: context.tr('Bild hochladen', 'Upload image'),
                      visualDensity: VisualDensity.compact,
                      onPressed: _uploadingImage
                          ? null
                          : () => _pickAndInsertImageInto(
                                _replyCtrl,
                                recipientCid: group.peerCid,
                                peerScreenName: group.peerScreenName,
                              ),
                      icon: const Icon(Icons.image_outlined, size: 20),
                    ),
                    IconButton(
                      tooltip: context.tr('Aus Fotoalben auswählen', 'Pick from photo albums'),
                      visualDensity: VisualDensity.compact,
                      onPressed:
                          _uploadingImage ? null : () => _pickAndInsertAlbumPhotosInto(_replyCtrl),
                      icon: const Icon(Icons.photo_library_outlined, size: 20),
                    ),
                    IconButton(
                      tooltip: isMobilePlatform
                          ? context.tr(
                              'Bild aus Zwischenablage einfügen',
                              'Insert image from clipboard',
                            )
                          : context.tr(
                              'Bild aus Zwischenablage einfügen (Strg+V)',
                              'Insert image from clipboard (Ctrl+V)',
                            ),
                      visualDensity: VisualDensity.compact,
                      onPressed: _uploadingImage
                          ? null
                          : () => _pasteImagesFromClipboardInto(
                                _replyCtrl,
                                showEmptyMessage: true,
                                recipientCid: group.peerCid,
                                peerScreenName: group.peerScreenName,
                              ),
                      icon: const Icon(Icons.content_paste_go_rounded, size: 20),
                    ),
                    IconButton(
                      tooltip: context.tr('Emoji einfügen', 'Insert emoji'),
                      visualDensity: VisualDensity.compact,
                      onPressed: () async {
                        final picked = await showEmojiPicker(context);
                        if (picked != null && mounted) {
                          insertEmojiAtCursor(_replyCtrl, picked);
                        }
                      },
                      icon: const Icon(Icons.emoji_emotions_outlined, size: 20),
                    ),
                  ],
                  trailingAction: FilledButton.icon(
                    style: FilledButton.styleFrom(
                      visualDensity: VisualDensity.compact,
                      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
                      minimumSize: const Size(0, 34),
                    ),
                    onPressed: (_sending || _uploadingImage)
                        ? null
                        : () => _sendReply(group, msgs),
                    icon: _sending
                        ? const SizedBox(
                            width: 15,
                            height: 15,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : const Icon(Icons.send_rounded, size: 16),
                    label: Text(context.tr('Senden', 'Send')),
                  ),
                ),
              ],
            ),
          ),
        ),
        ),
      ],
    ),
    );
  }

  Future<void> _copyMessageText(FriendicaDirectMessage m) async {
    final plain = m.text
        .replaceAll(RegExp(r'<br\s*/?>', caseSensitive: false), '\n')
        .replaceAll(RegExp(r'</p\s*>', caseSensitive: false), '\n')
        .replaceAll(RegExp(r'<[^>]+>'), '')
        .replaceAll('&nbsp;', ' ')
        .replaceAll('&amp;', '&')
        .replaceAll('&lt;', '<')
        .replaceAll('&gt;', '>')
        .replaceAll('&quot;', '"')
        .replaceAll('&#39;', "'")
        .trim();
    if (plain.isEmpty) return;
    await Clipboard.setData(ClipboardData(text: plain));
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(context.tr('Nachricht kopiert.', 'Message copied.')),
        duration: const Duration(seconds: 2),
      ),
    );
  }

  Widget _buildMessageBody(
    BuildContext context,
    FriendicaDirectMessage m, {
    required bool isMe,
    required ColorScheme cs,
  }) {
    final raw = m.text.trim();
    if (raw.isEmpty) return const SizedBox.shrink();

    final textColor = isMe ? cs.onPrimary : cs.onSurface;
    final hasHtml = RegExp(r'<[a-z][\s\S]*>', caseSensitive: false).hasMatch(raw);
    final hasBbcode = RegExp(r'\[(img|url|b|i|quote|code|spoiler)', caseSensitive: false)
        .hasMatch(raw);

    if (hasHtml || hasBbcode) {
      final html = hasHtml ? raw : FriendicaBbcodePreview.toHtml(raw);
      return FriendicaHtmlBody(
        html: html,
        selectable: false,
        imageHeadersBuilder: _imageHeadersForUrl,
        textStyle: TextStyle(color: textColor, height: 1.4),
        linkColor: isMe ? cs.onPrimary : cs.primary,
      );
    }

    return Text(
      raw,
      style: TextStyle(
        color: textColor,
        height: 1.4,
      ),
    );
  }
}
