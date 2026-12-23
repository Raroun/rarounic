// SPDX-License-Identifier: AGPL-3.0-or-later

import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pasteboard/pasteboard.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../../app/theme.dart';
import '../../core/l10n/app_l10n.dart';
import '../../core/media/exif_utils.dart';
import '../../core/models/friendica_models.dart';
import '../../core/spellcheck/rarounic_spell_check.dart';
import '../../core/state/app_providers.dart';
import '../../shared/album_photo_picker.dart';
import '../../shared/composer_input_card.dart';
import '../../shared/emoji_picker_sheet.dart';
import '../../shared/file_drop_zone.dart';
import '../../shared/mention_autocomplete.dart';
import '../composer/composer_dialog.dart';
import '../profile/account_profile_dialog.dart';
import '../timeline/widgets/status_card.dart';

/// Non-cumulative responsive indentation metrics for a comment at [depth]
/// inside a thread pane of [availableWidth] logical pixels.
class ThreadIndentMetrics {
  const ThreadIndentMetrics({
    required this.isNarrow,
    required this.indentStep,
    required this.maxVisualDepth,
    required this.visualDepth,
    required this.leftIndent,
    required this.isDepthCapped,
  });

  final bool isNarrow;
  final double indentStep;
  final int maxVisualDepth;
  final int visualDepth;
  final double leftIndent;
  final bool isDepthCapped;

  static ThreadIndentMetrics compute(double availableWidth, int depth) {
    final isNarrow = availableWidth < 600;
    final indentStep = isNarrow ? 10.0 : 16.0;
    final maxVisualDepth = isNarrow ? 3 : 5;
    final safeDepth = depth < 0 ? 0 : depth;
    final visualDepth = safeDepth > maxVisualDepth ? maxVisualDepth : safeDepth;
    return ThreadIndentMetrics(
      isNarrow: isNarrow,
      indentStep: indentStep,
      maxVisualDepth: maxVisualDepth,
      visualDepth: visualDepth,
      leftIndent: visualDepth * indentStep,
      isDepthCapped: safeDepth >= maxVisualDepth,
    );
  }
}

/// Native Friendica Tree-View Thread Reader with collapsible nested comments,
/// `show_all` option for muted/blocked replies, and quick inline reply bar.
class ThreadView extends ConsumerStatefulWidget {
  const ThreadView({
    super.key,
    required this.rootStatus,
    this.showCloseButton = false,
    this.onClose,
    this.onOpenHashtag,
  });

  final FriendicaStatus rootStatus;
  final bool showCloseButton;
  final VoidCallback? onClose;
  final ValueChanged<String>? onOpenHashtag;

  @override
  ConsumerState<ThreadView> createState() => _ThreadViewState();
}

class _ThreadViewState extends ConsumerState<ThreadView> {
  late FriendicaStatus _focal;
  ThreadContext? _context;
  String? _highlightedStatusId;
  bool _loading = true;
  bool _showAll = false;
  bool _sendingReply = false;
  bool _uploadingImage = false;
  int _loadSeq = 0;

  void _openProfile(FriendicaAccount account) {
    showAccountProfile(
      context,
      account,
      onOpenHashtag: widget.onOpenHashtag,
    );
  }
  String? _error;

  FriendicaStatus? _replyTarget;
  final _scrollController = ScrollController();
  final _statusKeys = <String, GlobalKey>{};
  final _quickReplyController = TextEditingController();
  late final FocusNode _quickReplyFocusNode;
  final List<MediaAttachment> _pendingMedia = [];
  final Set<String> _collapsedBranches = {};
  late final ConversationDraftsNotifier _draftsNotifier;
  String? _activeDraftKey;
  bool _suppressDraftListener = false;

  GlobalKey _keyForStatus(String id) => _statusKeys.putIfAbsent(id, GlobalKey.new);

  void _scrollToStatus(String statusId, {bool animate = true}) {
    if (_context != null) {
      final toExpand = _context!.ancestorChainIds(statusId, rootStatusId: _focal.id);
      if (toExpand.any(_collapsedBranches.contains)) {
        setState(() => _collapsedBranches.removeAll(toExpand));
      }
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final targetCtx = _statusKeys[statusId]?.currentContext;
      if (targetCtx == null) return;
      Scrollable.ensureVisible(
        targetCtx,
        alignment: 0.18,
        duration: animate ? const Duration(milliseconds: 280) : Duration.zero,
        curve: Curves.easeOutCubic,
      );
    });
  }

  @override
  void initState() {
    super.initState();
    _draftsNotifier = ref.read(conversationDraftsProvider.notifier);
    _quickReplyController.addListener(_onQuickReplyChanged);
    _quickReplyFocusNode = FocusNode(onKeyEvent: _handleQuickReplyKeyEvent);
    _focal = widget.rootStatus.displayStatus;
    _replyTarget = _focal;
    _applyDraftKey(_threadDraftKeyFor(_focal.id));
    _loadThread(scrollToHighlight: true);
  }

  KeyEventResult _handleQuickReplyKeyEvent(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent) return KeyEventResult.ignored;
    final ctrlOrMeta =
        HardwareKeyboard.instance.isControlPressed || HardwareKeyboard.instance.isMetaPressed;
    if (ctrlOrMeta &&
        !HardwareKeyboard.instance.isAltPressed &&
        event.logicalKey == LogicalKeyboardKey.keyV) {
      _handleSmartPaste();
      return KeyEventResult.handled;
    }
    if (ctrlOrMeta &&
        !HardwareKeyboard.instance.isAltPressed &&
        event.logicalKey == LogicalKeyboardKey.enter) {
      if (!_sendingReply && !_uploadingImage) _sendQuickReply();
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  void _insertTextAtCursor(String snippet) {
    final text = _quickReplyController.text;
    final sel = _quickReplyController.selection;
    final start = sel.isValid && sel.start >= 0 ? sel.start : text.length;
    final end = sel.isValid && sel.end >= start ? sel.end : start;
    final updated = text.replaceRange(start, end, snippet);
    _quickReplyController.value = TextEditingValue(
      text: updated,
      selection: TextSelection.collapsed(offset: start + snippet.length),
    );
  }

  Future<void> _handleSmartPaste() async {
    if (_uploadingImage) return;
    final handledImage = await _pasteImageFromClipboard(showEmptyMessage: false);
    if (handledImage) return;

    final data = await Clipboard.getData(Clipboard.kTextPlain);
    final plain = data?.text;
    if (plain != null && plain.isNotEmpty) {
      _insertTextAtCursor(plain);
    }
  }

  Future<bool> _pasteImageFromClipboard({bool showEmptyMessage = true}) async {
    if (_uploadingImage) return false;
    final files = <({File file, bool deleteAfter})>[];
    try {
      final clipFiles = await Pasteboard.files();
      for (final path in clipFiles) {
        final ext = p.extension(path).toLowerCase();
        if (FileDropZone.imageExtensions.contains(ext)) {
          final f = File(path);
          if (await f.exists()) {
            files.add((file: f, deleteAfter: false));
          }
        }
      }
      if (files.isEmpty) {
        final bytes = await Pasteboard.image;
        if (bytes != null && bytes.isNotEmpty) {
          final tmpDir = await getTemporaryDirectory();
          final stamp = DateFormat('yyyyMMdd_HHmmss_SSS').format(DateTime.now());
          final tmpFile = File(p.join(tmpDir.path, 'reply_clip_$stamp.png'));
          await tmpFile.writeAsBytes(bytes, flush: true);
          files.add((file: tmpFile, deleteAfter: true));
        }
      }
    } catch (_) {}

    if (files.isEmpty) {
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

    await _uploadImagesAndInsert(files);
    return true;
  }

  Future<void> _pickAndUploadImage() async {
    if (_uploadingImage) return;
    final picked = await FilePicker.pickFiles(type: FileType.image);
    if (picked.isEmpty) return;
    final files = <({File file, bool deleteAfter})>[];
    for (final f in picked) {
      final path = f.path;
      if (path == null || path.isEmpty) continue;
      final file = File(path);
      if (await file.exists()) {
        files.add((file: file, deleteAfter: false));
      }
    }
    if (files.isNotEmpty) {
      await _uploadImagesAndInsert(files);
    }
  }

  Future<void> _uploadImagesAndInsert(List<({File file, bool deleteAfter})> files) async {
    final client = ref.read(apiClientProvider);
    if (client == null || files.isEmpty) return;
    final isFriendica = ref.read(serverCapabilitiesProvider).isFriendica;
    final exifMode = ref.read(exifStripModeProvider);

    setState(() => _uploadingImage = true);
    try {
      for (final entry in files) {
        final prepared = await ExifUtils.prepareFileForUpload(entry.file, mode: exifMode);
        try {
          final media = await client.uploadMedia(prepared.file);
          if (!mounted) return;
          if (isFriendica && media.url.isNotEmpty) {
            final cur = _quickReplyController.text;
            final needsNl = cur.isNotEmpty && !cur.endsWith('\n') && !cur.endsWith(' ');
            _insertTextAtCursor('${needsNl ? '\n' : ''}${media.bbcode}\n');
          } else {
            setState(() => _pendingMedia.add(media));
          }
        } finally {
          if (prepared.isTemp) {
            await ExifUtils.cleanupTempFile(prepared.file);
          }
          if (entry.deleteAfter) {
            try {
              if (await entry.file.exists()) await entry.file.delete();
            } catch (_) {}
          }
        }
      }
      _quickReplyFocusNode.requestFocus();
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('${context.tr('Upload fehlgeschlagen', 'Upload failed')}: $e')),
        );
      }
    } finally {
      if (mounted) setState(() => _uploadingImage = false);
    }
  }

  String? _threadDraftKeyFor(String statusId) {
    if (statusId.isEmpty) return null;
    final accountId = ref.read(accountsProvider).activeAccount?.id ?? '';
    if (accountId.isEmpty) return null;
    return ConversationDraftsNotifier.threadKey(accountId, statusId);
  }

  void _onQuickReplyChanged() {
    if (_suppressDraftListener) return;
    final key = _activeDraftKey;
    if (key == null) return;
    _draftsNotifier.setDraft(key, _quickReplyController.text);
  }

  void _saveCurrentDraft({bool immediate = false}) {
    final key = _activeDraftKey;
    if (key == null) return;
    _draftsNotifier.setDraft(key, _quickReplyController.text, immediate: immediate);
  }

  void _setQuickReplySilently(String text) {
    _suppressDraftListener = true;
    try {
      _quickReplyController.value = TextEditingValue(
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
    _setQuickReplySilently(saved);
  }

  @override
  void didUpdateWidget(covariant ThreadView oldWidget) {
    super.didUpdateWidget(oldWidget);
    final nextStatus = widget.rootStatus.displayStatus;
    if (oldWidget.rootStatus.displayStatus.id != nextStatus.id) {
      final alreadyInCurrentThread = _context != null &&
          (_focal.id == nextStatus.id ||
              _context!.descendants.any((s) => s.id == nextStatus.id));
      if (alreadyInCurrentThread) {
        final existing = _focal.id == nextStatus.id
            ? _focal
            : _context!.descendants.firstWhere((s) => s.id == nextStatus.id);
        setState(() {
          _highlightedStatusId = nextStatus.id != _focal.id ? nextStatus.id : null;
          _replyTarget = existing;
        });
        _scrollToStatus(nextStatus.id);
      } else {
        _focal = nextStatus;
        _context = null;
        _highlightedStatusId = null;
        _replyTarget = _focal;
        _collapsedBranches.clear();
        _statusKeys.clear();
        _applyDraftKey(_threadDraftKeyFor(_focal.id));
      }
      _loadThread(scrollToHighlight: true);
    }
  }

  @override
  void dispose() {
    _saveCurrentDraft(immediate: true);
    _draftsNotifier.flush();
    _quickReplyController.removeListener(_onQuickReplyChanged);
    _quickReplyController.dispose();
    _quickReplyFocusNode.dispose();
    _scrollController.dispose();
    super.dispose();
  }

  Future<void> _loadThread({
    bool scrollToHighlight = false,
    String? scrollToStatusId,
  }) async {
    final client = ref.read(apiClientProvider);
    if (client == null) return;
    final seq = ++_loadSeq;

    setState(() {
      _loading = true;
      _error = null;
    });

    try {
      final requested = widget.rootStatus.displayStatus;
      final requestedUrl = requested.url ?? '';
      FriendicaStatus freshTarget;
      if (requested.id.startsWith('native:') && requestedUrl.isNotEmpty) {
        final resolved = await client.resolveStatusByUrl(requestedUrl);
        if (resolved == null) {
          throw Exception('Beitrag konnte nicht geladen werden.');
        }
        freshTarget = resolved;
      } else {
        try {
          freshTarget = await client.getStatus(requested.id);
        } catch (e) {
          if (requestedUrl.isNotEmpty) {
            final resolved = await client.resolveStatusByUrl(requestedUrl);
            if (resolved != null) {
              freshTarget = resolved;
            } else if (!scrollToHighlight && _focal.id != requested.id) {
              freshTarget = await client.getStatus(_focal.id);
            } else {
              rethrow;
            }
          } else if (!scrollToHighlight && _focal.id != requested.id) {
            freshTarget = await client.getStatus(_focal.id);
          } else {
            rethrow;
          }
        }
      }
      if (!mounted || seq != _loadSeq) return;

      final resolved = await client.getFullThread(freshTarget, showAll: _showAll);
      if (!mounted || seq != _loadSeq) return;

      final resolvedKey = _threadDraftKeyFor(resolved.root.id);
      if (resolvedKey != null && resolvedKey != _activeDraftKey) {
        final currentTyped = _quickReplyController.text;
        final oldKey = _activeDraftKey;
        _activeDraftKey = resolvedKey;
        if (currentTyped.trim().isNotEmpty) {
          if (oldKey != null) _draftsNotifier.clearDraft(oldKey);
          _draftsNotifier.setDraft(resolvedKey, currentTyped, immediate: true);
        } else {
          final saved = ref.read(conversationDraftsProvider)[resolvedKey] ?? '';
          if (saved.isNotEmpty) _setQuickReplySilently(saved);
        }
      }

      FriendicaStatus nextReplyTarget = resolved.target;
      if (!scrollToHighlight && _replyTarget != null) {
        final prevId = _replyTarget!.id;
        if (resolved.root.id == prevId) {
          nextReplyTarget = resolved.root;
        } else {
          for (final d in resolved.context.descendants) {
            if (d.id == prevId) {
              nextReplyTarget = d;
              break;
            }
          }
        }
      }

      final targetToScroll = scrollToStatusId ??
          (scrollToHighlight && resolved.hasDistinctTarget ? resolved.target.id : null);

      setState(() {
        _focal = resolved.root;
        _highlightedStatusId = resolved.hasDistinctTarget ? resolved.target.id : null;
        _replyTarget = nextReplyTarget;
        _context = resolved.context;
        if (targetToScroll != null) {
          _collapsedBranches.removeAll(
            resolved.context.ancestorChainIds(
              targetToScroll,
              rootStatusId: resolved.root.id,
            ),
          );
        }
      });

      // Sync updated counts (e.g. likes / comments after replying) back to Timeline & Deck columns.
      ref.read(statusSyncProvider.notifier).notifyUpdated(resolved.root);
      if (resolved.hasDistinctTarget) {
        ref.read(statusSyncProvider.notifier).notifyUpdated(resolved.target);
      }

      if (targetToScroll != null) {
        _scrollToStatus(targetToScroll);
      }
    } catch (e) {
      if (mounted && seq == _loadSeq) setState(() => _error = e.toString());
    } finally {
      if (mounted && seq == _loadSeq) setState(() => _loading = false);
    }
  }

  Future<void> _sendQuickReply() async {
    final text = _quickReplyController.text.trim();
    final client = ref.read(apiClientProvider);
    final target = _replyTarget ?? _focal;
    if ((text.isEmpty && _pendingMedia.isEmpty) || client == null) return;

    setState(() => _sendingReply = true);
    try {
      final created = await client.publishStatus(
        body: text,
        visibility: target.visibility,
        inReplyToId: target.id,
        mediaIds: _pendingMedia.map((m) => m.id).where((id) => id.isNotEmpty).toList(),
      );
      final sentKey = _activeDraftKey;
      _setQuickReplySilently('');
      if (mounted && _pendingMedia.isNotEmpty) {
        setState(() => _pendingMedia.clear());
      }
      if (sentKey != null) {
        _draftsNotifier.clearDraft(sentKey);
      }
      await _loadThread(scrollToStatusId: created?.id);
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('${context.tr('Fehler', 'Error')}: $e')),
        );
      }
    } finally {
      if (mounted) setState(() => _sendingReply = false);
    }
  }

  Future<void> _toggleFavourite(FriendicaStatus status) async {
    final client = ref.read(apiClientProvider);
    if (client == null) return;
    try {
      final updated = await client.toggleFavourite(status.id, favourite: !status.favourited);
      _replaceStatus(updated);
    } catch (_) {}
  }

  Future<void> _toggleDislike(FriendicaStatus status) async {
    final client = ref.read(apiClientProvider);
    if (client == null) return;
    try {
      final updated =
          await client.toggleDislike(status.id, dislike: !(status.friendica?.disliked ?? false));
      _replaceStatus(updated);
    } catch (_) {}
  }

  Future<void> _toggleReblog(FriendicaStatus status) async {
    final client = ref.read(apiClientProvider);
    if (client == null) return;
    try {
      final updated = await client.toggleReblog(status.id, reblog: !status.reblogged);
      _replaceStatus(updated);
    } catch (_) {}
  }

  Future<void> _toggleBookmark(FriendicaStatus status) async {
    final client = ref.read(apiClientProvider);
    if (client == null) return;
    try {
      final updated = await client.toggleBookmark(status.id, bookmark: !status.bookmarked);
      _replaceStatus(updated);
    } catch (_) {}
  }

  Future<void> _editStatus(FriendicaStatus status) async {
    final edited = await showComposerDialog(context, editStatus: status);
    if (edited != null && mounted) {
      _replaceStatus(edited);
    }
  }

  Future<void> _deleteStatus(FriendicaStatus status) async {
    final client = ref.read(apiClientProvider);
    if (client == null) return;
    final isReply = status.inReplyToId != null && status.inReplyToId!.isNotEmpty;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(
          isReply
              ? ctx.tr('Kommentar löschen?', 'Delete comment?')
              : ctx.tr('Beitrag löschen?', 'Delete post?'),
        ),
        content: Text(
          isReply
              ? ctx.tr(
                  'Möchtest du diesen Kommentar wirklich dauerhaft löschen?',
                  'Do you really want to permanently delete this comment?',
                )
              : ctx.tr(
                  'Möchtest du diesen Beitrag wirklich dauerhaft löschen?',
                  'Do you really want to permanently delete this post?',
                ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: Text(ctx.tr('Abbrechen', 'Cancel')),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(ctx.tr('Löschen', 'Delete')),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    try {
      await client.deleteStatus(status.id);
      if (!mounted) return;
      ref.read(statusSyncProvider.notifier).notifyDeleted(status.id);
      if (status.id == _focal.id) {
        widget.onClose?.call();
      } else if (_context != null) {
        setState(() {
          if (_replyTarget?.id == status.id) _replyTarget = _focal;
          if (_highlightedStatusId == status.id) _highlightedStatusId = null;
          _context = ThreadContext(
            ancestors: _context!.ancestors.where((s) => s.id != status.id).toList(),
            descendants: _context!.descendants.where((s) => s.id != status.id).toList(),
            nextCursor: _context!.nextCursor,
          );
        });
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('${context.tr('Fehler', 'Error')}: $e')),
        );
      }
    }
  }

  bool _isOwnStatus(FriendicaStatus status) {
    final activeAcc = ref.read(accountsProvider).activeAccount;
    if (activeAcc == null) return false;
    return status.isAuthoredBy(accountId: activeAcc.accountId, acct: activeAcc.acct);
  }

  void _applyStatusUpdateLocally(FriendicaStatus updated) {
    final matchesFocal = _focal.id == updated.id;
    final matchesContext = _context != null &&
        (_context!.ancestors.any((s) => s.id == updated.id) ||
            _context!.descendants.any((s) => s.id == updated.id));
    if (!matchesFocal && !matchesContext) return;
    setState(() {
      if (matchesFocal) _focal = updated;
      if (_context != null) {
        _context = ThreadContext(
          ancestors: _context!.ancestors.map((s) => s.id == updated.id ? updated : s).toList(),
          descendants: _context!.descendants.map((s) => s.id == updated.id ? updated : s).toList(),
          nextCursor: _context!.nextCursor,
        );
      }
    });
  }

  void _replaceStatus(FriendicaStatus updated) {
    _applyStatusUpdateLocally(updated);
    ref.read(statusSyncProvider.notifier).notifyUpdated(updated);
  }

  @override
  Widget build(BuildContext context) {
    ref.listen<Map<String, String>>(conversationDraftsProvider, (prev, next) {
      final key = _activeDraftKey;
      if (key == null || _quickReplyController.text.isNotEmpty) return;
      final loaded = next[key];
      if (loaded != null && loaded.isNotEmpty && (prev?[key] ?? '').isEmpty) {
        _setQuickReplySilently(loaded);
      }
    });
    ref.listen<StatusSyncEvent?>(statusSyncProvider, (_, event) {
      if (event == null || !mounted) return;
      if (event.updatedStatus != null) {
        _applyStatusUpdateLocally(event.updatedStatus!);
      } else if (event.deletedStatusId != null && _context != null) {
        final delId = event.deletedStatusId!;
        final hadMatch = _context!.ancestors.any((s) => s.id == delId) ||
            _context!.descendants.any((s) => s.id == delId);
        if (hadMatch) {
          setState(() {
            _context = ThreadContext(
              ancestors: _context!.ancestors.where((s) => s.id != delId).toList(),
              descendants: _context!.descendants.where((s) => s.id != delId).toList(),
              nextCursor: _context!.nextCursor,
            );
          });
        }
      } else if (event.hiddenAccountId != null && _context != null) {
        final accId = event.hiddenAccountId!;
        final hadMatch = _context!.ancestors.any((s) => s.account.id == accId) ||
            _context!.descendants.any((s) => s.account.id == accId);
        if (hadMatch) {
          setState(() {
            _context = ThreadContext(
              ancestors: _context!.ancestors.where((s) => s.account.id != accId).toList(),
              descendants: _context!.descendants.where((s) => s.account.id != accId).toList(),
              nextCursor: _context!.nextCursor,
            );
          });
        }
      } else if (event.blockedDomain != null && _context != null) {
        final dom = event.blockedDomain!;
        bool isDom(FriendicaStatus s) {
          final acct = s.account.acct.toLowerCase();
          if (acct.contains('@') && acct.split('@').last == dom) return true;
          return Uri.tryParse(s.account.url)?.host.toLowerCase() == dom;
        }

        final hadMatch = _context!.ancestors.any(isDom) || _context!.descendants.any(isDom);
        if (hadMatch) {
          setState(() {
            _context = ThreadContext(
              ancestors: _context!.ancestors.where((s) => !isDom(s)).toList(),
              descendants: _context!.descendants.where((s) => !isDom(s)).toList(),
              nextCursor: _context!.nextCursor,
            );
          });
        }
      }
    });
    final cs = Theme.of(context).colorScheme;
    final tree = _context?.buildDescendantTree(_focal.id) ?? const <ThreadNode>[];

    return Column(
      children: [
        // Thread Header Bar (unified 56 px height & background)
        Container(
          height: RarounicTheme.topBarHeight,
          padding: const EdgeInsets.symmetric(horizontal: 14),
          decoration: BoxDecoration(
            color: Theme.of(context).cardTheme.color,
            border: Border(bottom: BorderSide(color: cs.outlineVariant.withValues(alpha: 0.6))),
          ),
          child: Row(
            children: [
              const Icon(Icons.account_tree_outlined, size: 19),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  context.tr(
                    'Thread (${_context?.descendants.length ?? _focal.repliesCount} Kommentare)',
                    'Thread (${_context?.descendants.length ?? _focal.repliesCount} comments)',
                  ),
                  style: Theme.of(context)
                      .textTheme
                      .titleSmall
                      ?.copyWith(fontWeight: FontWeight.bold),
                ),
              ),
              FilterChip(
                label: Text(
                  context.tr('Alle zeigen', 'Show all'),
                  style: const TextStyle(fontSize: 11),
                ),
                tooltip: context.tr(
                  'Auch stummgeschaltete/blockierte Kommentare (show_all=true)',
                  'Include muted/blocked comments (show_all=true)',
                ),
                selected: _showAll,
                visualDensity: VisualDensity.compact,
                onSelected: (v) {
                  setState(() => _showAll = v);
                  _loadThread();
                },
              ),
              if (_highlightedStatusId != null)
                IconButton(
                  tooltip: context.tr(
                    'Zum verlinkten Kommentar springen',
                    'Jump to linked comment',
                  ),
                  icon: Icon(Icons.my_location_rounded, size: 19, color: cs.primary),
                  onPressed: () => _scrollToStatus(_highlightedStatusId!),
                ),
              IconButton(
                tooltip: context.tr('Thread aktualisieren', 'Refresh thread'),
                icon: const Icon(Icons.refresh_rounded, size: 19),
                onPressed: _loadThread,
              ),
              if (widget.showCloseButton)
                IconButton(
                  tooltip: context.tr('Schließen', 'Close'),
                  icon: const Icon(Icons.close_rounded, size: 19),
                  onPressed: widget.onClose,
                ),
            ],
          ),
        ),

        Expanded(
          child: _loading && _context == null
              ? const Center(child: CircularProgressIndicator())
              : LayoutBuilder(
                  builder: (context, constraints) {
                    final paneWidth = constraints.maxWidth;
                    final visibleItems = _flattenVisibleTree(tree);
                    return SingleChildScrollView(
                      controller: _scrollController,
                      padding: const EdgeInsets.symmetric(vertical: 8),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          if (_error != null)
                            Padding(
                              padding: const EdgeInsets.all(12),
                              child: Text(
                                '${context.tr('Fehler', 'Error')}: $_error',
                                style: TextStyle(color: cs.error),
                              ),
                            ),
                          if (_context != null && _context!.ancestors.isNotEmpty) ...[
                            Padding(
                              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 4),
                              child: Text(
                                context.tr('Vorherige Beiträge', 'Previous posts'),
                                style: Theme.of(context)
                                    .textTheme
                                    .labelMedium
                                    ?.copyWith(color: cs.onSurfaceVariant),
                              ),
                            ),
                            for (final anc in _context!.ancestors)
                              StatusCard(
                                key: _keyForStatus(anc.id),
                                status: anc,
                                isCompact: true,
                                isSelected: _replyTarget?.id == anc.id,
                                onTap: () => setState(() => _replyTarget = anc),
                                onReply: () => setState(() => _replyTarget = anc),
                                onToggleFavourite: () => _toggleFavourite(anc),
                                onToggleDislike: () => _toggleDislike(anc),
                                onToggleReblog: () => _toggleReblog(anc),
                                onToggleBookmark: () => _toggleBookmark(anc),
                                onEdit: _isOwnStatus(anc) ? () => _editStatus(anc) : null,
                                onDelete: _isOwnStatus(anc) ? () => _deleteStatus(anc) : null,
                                onHashtagTap: widget.onOpenHashtag,
                                onAccountTap: _openProfile,
                              ),
                          ],
                          // Root / Focal Post
                          StatusCard(
                            key: _keyForStatus(_focal.id),
                            status: _focal,
                            isSelected: (_replyTarget ?? _focal).id == _focal.id,
                            onTap: () => setState(() => _replyTarget = _focal),
                            onReply: () => setState(() => _replyTarget = _focal),
                            onQuote: () async {
                              final res = await showComposerDialog(context, quoteStatus: _focal);
                              if (res != null) _loadThread();
                            },
                            onToggleFavourite: () => _toggleFavourite(_focal),
                            onToggleDislike: () => _toggleDislike(_focal),
                            onToggleReblog: () => _toggleReblog(_focal),
                            onToggleBookmark: () => _toggleBookmark(_focal),
                            onEdit: _isOwnStatus(_focal) ? () => _editStatus(_focal) : null,
                            onDelete: _isOwnStatus(_focal) ? () => _deleteStatus(_focal) : null,
                            onHashtagTap: widget.onOpenHashtag,
                            onAccountTap: _openProfile,
                          ),
                          if (visibleItems.isNotEmpty) ...[
                            Padding(
                              padding: const EdgeInsets.fromLTRB(14, 10, 14, 4),
                              child: Text(
                                context.tr('Kommentarbaum', 'Comment tree'),
                                style: Theme.of(context)
                                    .textTheme
                                    .labelMedium
                                    ?.copyWith(color: cs.primary, fontWeight: FontWeight.bold),
                              ),
                            ),
                            for (var i = 0; i < visibleItems.length; i++)
                              _buildVisibleItem(
                                context,
                                visibleItems[i],
                                paneWidth: paneWidth,
                                previousStatusId:
                                    i > 0 ? visibleItems[i - 1].node.status.id : null,
                              ),
                          ] else if (!_loading) ...[
                            Padding(
                              padding: const EdgeInsets.all(24),
                              child: Center(
                                child: Text(
                                  context.tr(
                                    'Noch keine Kommentare — starte die Diskussion!',
                                    'No comments yet — start the discussion!',
                                  ),
                                  style: TextStyle(color: cs.onSurfaceVariant),
                                ),
                              ),
                            ),
                          ],
                        ],
                      ),
                    );
                  },
                ),
        ),

        // Full-width Two-Row Inline Reply Composer
        Container(
          padding: const EdgeInsets.fromLTRB(10, 6, 10, 10),
          decoration: BoxDecoration(
            color: cs.surfaceContainerLow,
            border: Border(top: BorderSide(color: cs.outlineVariant.withValues(alpha: 0.7))),
          ),
          child: SafeArea(
            top: false,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Row(
                  children: [
                    Icon(Icons.reply_rounded, size: 14, color: cs.primary),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text(
                        context.tr(
                          'Antwort an ${(_replyTarget ?? _focal).account.effectiveName}',
                          'Reply to ${(_replyTarget ?? _focal).account.effectiveName}',
                        ),
                        style: Theme.of(context)
                            .textTheme
                            .labelSmall
                            ?.copyWith(color: cs.primary, fontWeight: FontWeight.w600),
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    TextButton(
                      style: TextButton.styleFrom(visualDensity: VisualDensity.compact),
                      onPressed: () async {
                        final res = await showComposerDialog(
                          context,
                          replyTo: _replyTarget ?? _focal,
                          initialText: _quickReplyController.text,
                        );
                        if (res != null) {
                          _quickReplyController.clear();
                          _loadThread(scrollToStatusId: res.id);
                        }
                      },
                      child: Text(context.tr('Voll-Editor', 'Full editor')),
                    ),
                  ],
                ),
                MentionAutocompleteBar(
                  controller: _quickReplyController,
                  focusNode: _quickReplyFocusNode,
                  enableBangGroups: ref.watch(serverCapabilitiesProvider).isFriendica,
                  priorityAccounts: [
                    if (_replyTarget != null) _replyTarget!.account,
                    _focal.account,
                    if (_context != null) ..._context!.ancestors.map((s) => s.account),
                    if (_context != null) ..._context!.descendants.map((s) => s.account),
                  ],
                ),
                if (_uploadingImage)
                  const Padding(
                    padding: EdgeInsets.only(bottom: 6),
                    child: LinearProgressIndicator(minHeight: 2),
                  ),
                if (_pendingMedia.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 6),
                    child: Wrap(
                      spacing: 6,
                      runSpacing: 4,
                      children: [
                        for (final m in _pendingMedia)
                          InputChip(
                            label: Text(
                              m.description?.isNotEmpty == true
                                  ? m.description!
                                  : context.tr('Bildanhang', 'Image attachment'),
                              style: const TextStyle(fontSize: 11.5),
                            ),
                            visualDensity: VisualDensity.compact,
                            onDeleted: () => setState(() => _pendingMedia.remove(m)),
                          ),
                      ],
                    ),
                  ),
                FileDropZone(
                  enabled: !_uploadingImage && !_sendingReply,
                  overlayText: context.tr(
                    'Bilder hier ablegen zum Einfügen in den Kommentar',
                    'Drop images here to insert into comment',
                  ),
                  onFilesDropped: (files) => _uploadImagesAndInsert(
                    files.map((f) => (file: f, deleteAfter: false)).toList(),
                  ),
                  child: RepaintBoundary(
                    child: ComposerInputCard(
                      textField: TextField(
                        controller: _quickReplyController,
                        focusNode: _quickReplyFocusNode,
                        minLines: 1,
                        maxLines: 5,
                        cursorOpacityAnimates: false,
                        spellCheckConfiguration: RarounicSpellCheck.configuration(
                          context,
                          enabled: ref.watch(spellCheckEnabledProvider),
                        ),
                        contextMenuBuilder: RarounicSpellCheck.contextMenuBuilder,
                        decoration: ComposerInputCard.inputDecoration(
                          hintText: context.tr(
                            'Kommentar schreiben…',
                            'Write a comment…',
                          ),
                        ),
                      ),
                      leadingActions: [
                        IconButton(
                          tooltip: context.tr('Bild hochladen', 'Upload image'),
                          visualDensity: VisualDensity.compact,
                          onPressed: _uploadingImage ? null : _pickAndUploadImage,
                          icon: const Icon(Icons.image_outlined, size: 20),
                        ),
                        if (ref.watch(serverCapabilitiesProvider).supportsPhotoAlbums)
                          IconButton(
                            tooltip:
                                context.tr('Foto aus Alben einfügen', 'Insert photo from albums'),
                            visualDensity: VisualDensity.compact,
                            onPressed: _uploadingImage
                                ? null
                                : () async {
                                    final photos = await showAlbumPhotoPicker(context);
                                    if (photos == null || photos.isEmpty || !mounted) return;
                                    final cur = _quickReplyController.text;
                                    final needsNl =
                                        cur.isNotEmpty && !cur.endsWith('\n') && !cur.endsWith(' ');
                                    final snippet = photos.map((p) => p.bbcode).join('\n');
                                    insertEmojiAtCursor(
                                      _quickReplyController,
                                      '${needsNl ? '\n' : ''}$snippet\n',
                                    );
                                  },
                            icon: const Icon(Icons.photo_library_outlined, size: 20),
                          ),
                        IconButton(
                          tooltip: context.tr(
                            'Bild aus Zwischenablage einfügen (Strg+V)',
                            'Paste image from clipboard (Ctrl+V)',
                          ),
                          visualDensity: VisualDensity.compact,
                          onPressed: _uploadingImage ? null : () => _pasteImageFromClipboard(),
                          icon: const Icon(Icons.content_paste_go_rounded, size: 20),
                        ),
                        IconButton(
                          tooltip: context.tr('Emoji einfügen', 'Insert emoji'),
                          visualDensity: VisualDensity.compact,
                          onPressed: () async {
                            final picked = await showEmojiPicker(context);
                            if (picked != null && mounted) {
                              insertEmojiAtCursor(_quickReplyController, picked);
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
                        onPressed: (_sendingReply || _uploadingImage) ? null : _sendQuickReply,
                        icon: _sendingReply
                            ? const SizedBox(
                                width: 15,
                                height: 15,
                                child: CircularProgressIndicator(strokeWidth: 2),
                              )
                            : const Icon(Icons.send_rounded, size: 16),
                        label: Text(context.tr('Senden', 'Send')),
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ],
    );
  }

  static int _countDescendants(ThreadNode node) {
    var count = 0;
    for (final child in node.children) {
      count += 1 + _countDescendants(child);
    }
    return count;
  }

  List<_VisibleThreadItem> _flattenVisibleTree(List<ThreadNode> roots) {
    final items = <_VisibleThreadItem>[];
    void visit(ThreadNode node, FriendicaStatus? parent) {
      final isCollapsed = _collapsedBranches.contains(node.status.id);
      items.add(_VisibleThreadItem(
        node: node,
        parent: parent,
        totalDescendants: _countDescendants(node),
        isCollapsed: isCollapsed,
      ));
      if (!isCollapsed) {
        for (final child in node.children) {
          visit(child, node.status);
        }
      }
    }

    for (final root in roots) {
      visit(root, null);
    }
    return items;
  }

  static List<Color> _depthPalette(ColorScheme cs) => [
        cs.primary,
        const Color(0xFF14B8A6),
        const Color(0xFFF59E0B),
        const Color(0xFFA855F7),
        const Color(0xFFEC4899),
      ];

  Widget _buildVisibleItem(
    BuildContext context,
    _VisibleThreadItem item, {
    required double paneWidth,
    required String? previousStatusId,
  }) {
    final cs = Theme.of(context).colorScheme;
    final node = item.node;
    final metrics = ThreadIndentMetrics.compute(paneWidth, node.depth);
    final isHighlighted = _highlightedStatusId == node.status.id;
    final showParentRef = item.parent != null &&
        (metrics.isDepthCapped || previousStatusId != item.parent!.id);
    final showCollapseControl = item.isCollapsed || item.totalDescendants >= 2;

    final content = Padding(
      padding: EdgeInsets.only(left: metrics.leftIndent),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Container(
            key: _keyForStatus(node.status.id),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (isHighlighted || showParentRef)
                  Padding(
                    padding: const EdgeInsets.fromLTRB(10, 4, 10, 0),
                    child: Wrap(
                      spacing: 8,
                      runSpacing: 2,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        if (isHighlighted)
                          Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(
                                Icons.notifications_active_outlined,
                                size: 13,
                                color: cs.primary,
                              ),
                              const SizedBox(width: 4),
                              Text(
                                context.tr('Verlinkter Kommentar', 'Linked comment'),
                                style: Theme.of(context).textTheme.labelSmall?.copyWith(
                                      color: cs.primary,
                                      fontWeight: FontWeight.w700,
                                    ),
                              ),
                            ],
                          ),
                        if (showParentRef)
                          InkWell(
                            borderRadius: BorderRadius.circular(6),
                            onTap: () => _scrollToStatus(item.parent!.id),
                            child: Padding(
                              padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 1),
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Icon(
                                    Icons.subdirectory_arrow_right_rounded,
                                    size: 13,
                                    color: cs.onSurfaceVariant,
                                  ),
                                  const SizedBox(width: 3),
                                  Flexible(
                                    child: Text(
                                      context.tr(
                                        'Antwort an ${item.parent!.account.effectiveName}',
                                        'Reply to ${item.parent!.account.effectiveName}',
                                      ),
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: Theme.of(context).textTheme.labelSmall?.copyWith(
                                            color: cs.onSurfaceVariant,
                                            fontWeight: FontWeight.w600,
                                          ),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                      ],
                    ),
                  ),
                StatusCard(
                  status: node.status,
                  isCompact: true,
                  isSelected: _replyTarget?.id == node.status.id || isHighlighted,
                  onTap: () => setState(() => _replyTarget = node.status),
                  onReply: () => setState(() => _replyTarget = node.status),
                  onQuote: () async {
                    final res = await showComposerDialog(context, quoteStatus: node.status);
                    if (res != null) _loadThread();
                  },
                  onToggleFavourite: () => _toggleFavourite(node.status),
                  onToggleDislike: () => _toggleDislike(node.status),
                  onToggleReblog: () => _toggleReblog(node.status),
                  onToggleBookmark: () => _toggleBookmark(node.status),
                  onEdit: _isOwnStatus(node.status) ? () => _editStatus(node.status) : null,
                  onDelete: _isOwnStatus(node.status) ? () => _deleteStatus(node.status) : null,
                  onHashtagTap: widget.onOpenHashtag,
                  onAccountTap: _openProfile,
                ),
              ],
            ),
          ),
          if (showCollapseControl)
            Padding(
              padding: const EdgeInsets.fromLTRB(10, 0, 10, 4),
              child: Align(
                alignment: Alignment.centerLeft,
                child: InkWell(
                  borderRadius: BorderRadius.circular(999),
                  onTap: () => setState(() {
                    if (item.isCollapsed) {
                      _collapsedBranches.remove(node.status.id);
                    } else {
                      _collapsedBranches.add(node.status.id);
                    }
                  }),
                  child: Container(
                    padding: EdgeInsets.symmetric(
                      horizontal: item.isCollapsed ? 9 : 6,
                      vertical: item.isCollapsed ? 3 : 2,
                    ),
                    decoration: item.isCollapsed
                        ? BoxDecoration(
                            color: cs.primary.withValues(alpha: 0.12),
                            borderRadius: BorderRadius.circular(999),
                            border: Border.all(color: cs.primary.withValues(alpha: 0.35)),
                          )
                        : null,
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          item.isCollapsed
                              ? Icons.unfold_more_rounded
                              : Icons.unfold_less_rounded,
                          size: 13,
                          color: item.isCollapsed ? cs.primary : cs.onSurfaceVariant,
                        ),
                        const SizedBox(width: 4),
                        Text(
                          item.isCollapsed
                              ? (item.totalDescendants == 1
                                  ? context.tr('1 Antwort anzeigen', 'Show 1 reply')
                                  : context.tr(
                                      '${item.totalDescendants} Antworten anzeigen',
                                      'Show ${item.totalDescendants} replies',
                                    ))
                              : context.tr(
                                  '${item.totalDescendants} Antworten einklappen',
                                  'Collapse ${item.totalDescendants} replies',
                                ),
                          style: TextStyle(
                            fontSize: 11,
                            fontWeight: item.isCollapsed ? FontWeight.w700 : FontWeight.w500,
                            color: item.isCollapsed ? cs.primary : cs.onSurfaceVariant,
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
    );

    if (metrics.visualDepth == 0) return content;

    return CustomPaint(
      painter: _ThreadGuidePainter(
        visualDepth: metrics.visualDepth,
        indentStep: metrics.indentStep,
        palette: _depthPalette(cs),
      ),
      child: content,
    );
  }
}

class _VisibleThreadItem {
  const _VisibleThreadItem({
    required this.node,
    required this.parent,
    required this.totalDescendants,
    required this.isCollapsed,
  });

  final ThreadNode node;
  final FriendicaStatus? parent;
  final int totalDescendants;
  final bool isCollapsed;
}

class _ThreadGuidePainter extends CustomPainter {
  const _ThreadGuidePainter({
    required this.visualDepth,
    required this.indentStep,
    required this.palette,
  });

  final int visualDepth;
  final double indentStep;
  final List<Color> palette;

  @override
  void paint(Canvas canvas, Size size) {
    for (var level = 1; level <= visualDepth; level++) {
      final isInnermost = level == visualDepth;
      final colorIndex = (level - 1) % palette.length;
      final paint = Paint()
        ..color = palette[colorIndex].withValues(alpha: isInnermost ? 0.65 : 0.24)
        ..strokeWidth = isInnermost ? 2.0 : 1.5
        ..strokeCap = StrokeCap.round;
      final x = (level - 1) * indentStep + indentStep * 0.5;
      canvas.drawLine(Offset(x, 0), Offset(x, size.height), paint);
    }
  }

  @override
  bool shouldRepaint(covariant _ThreadGuidePainter oldDelegate) =>
      oldDelegate.visualDepth != visualDepth ||
      oldDelegate.indentStep != indentStep ||
      oldDelegate.palette != palette;
}
