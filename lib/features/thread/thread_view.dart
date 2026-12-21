// SPDX-License-Identifier: AGPL-3.0-or-later

import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/theme.dart';
import '../../core/l10n/app_l10n.dart';
import '../../core/models/friendica_models.dart';
import '../../core/spellcheck/rarounic_spell_check.dart';
import '../../core/state/app_providers.dart';
import '../../shared/album_photo_picker.dart';
import '../../shared/composer_input_card.dart';
import '../../shared/emoji_picker_sheet.dart';
import '../../shared/mention_autocomplete.dart';
import '../composer/composer_dialog.dart';
import '../profile/account_profile_dialog.dart';
import '../timeline/widgets/status_card.dart';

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
  bool _loading = true;
  bool _showAll = false;
  bool _sendingReply = false;

  void _openProfile(FriendicaAccount account) {
    showAccountProfile(
      context,
      account,
      onOpenHashtag: widget.onOpenHashtag,
    );
  }
  String? _error;

  FriendicaStatus? _replyTarget;
  final _quickReplyController = TextEditingController();
  final Set<String> _collapsedBranches = {};
  late final ConversationDraftsNotifier _draftsNotifier;
  String? _activeDraftKey;
  bool _suppressDraftListener = false;

  @override
  void initState() {
    super.initState();
    _draftsNotifier = ref.read(conversationDraftsProvider.notifier);
    _quickReplyController.addListener(_onQuickReplyChanged);
    _focal = widget.rootStatus.displayStatus;
    _replyTarget = _focal;
    _applyDraftKey(_threadDraftKeyFor(_focal.id));
    _loadThread();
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
    if (oldWidget.rootStatus.displayStatus.id != widget.rootStatus.displayStatus.id) {
      _focal = widget.rootStatus.displayStatus;
      _replyTarget = _focal;
      _collapsedBranches.clear();
      _applyDraftKey(_threadDraftKeyFor(_focal.id));
      _loadThread();
    }
  }

  @override
  void dispose() {
    _saveCurrentDraft(immediate: true);
    _draftsNotifier.flush();
    _quickReplyController.removeListener(_onQuickReplyChanged);
    _quickReplyController.dispose();
    super.dispose();
  }

  Future<void> _loadThread() async {
    final client = ref.read(apiClientProvider);
    if (client == null) return;

    setState(() {
      _loading = true;
      _error = null;
    });

    try {
      final focalUrl = _focal.url ?? '';
      FriendicaStatus freshStatus;
      if (_focal.id.startsWith('native:') && focalUrl.isNotEmpty) {
        final resolved = await client.resolveStatusByUrl(focalUrl);
        if (resolved == null) {
          throw Exception('Beitrag konnte nicht geladen werden.');
        }
        freshStatus = resolved;
      } else {
        try {
          freshStatus = await client.getStatus(_focal.id);
        } catch (e) {
          if (focalUrl.isNotEmpty) {
            final resolved = await client.resolveStatusByUrl(focalUrl);
            if (resolved != null) {
              freshStatus = resolved;
            } else {
              rethrow;
            }
          } else {
            rethrow;
          }
        }
      }
      final ctx = await client.getStatusContext(freshStatus.id, showAll: _showAll);
      if (mounted) {
        final resolvedKey = _threadDraftKeyFor(freshStatus.id);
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
        setState(() {
          _focal = freshStatus;
          _replyTarget = freshStatus;
          _context = ctx;
        });
        // Sync updated counts (e.g. likes / comments after replying) back to Timeline & Deck columns.
        ref.read(statusSyncProvider.notifier).notifyUpdated(freshStatus);
      }
    } catch (e) {
      if (mounted) setState(() => _error = e.toString());
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _sendQuickReply() async {
    final text = _quickReplyController.text.trim();
    final client = ref.read(apiClientProvider);
    final target = _replyTarget ?? _focal;
    if (text.isEmpty || client == null) return;

    setState(() => _sendingReply = true);
    try {
      await client.publishStatus(
        body: text,
        visibility: target.visibility,
        inReplyToId: target.id,
      );
      final sentKey = _activeDraftKey;
      _setQuickReplySilently('');
      if (sentKey != null) {
        _draftsNotifier.clearDraft(sentKey);
      }
      await _loadThread();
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
              : ListView(
                  padding: const EdgeInsets.symmetric(vertical: 8),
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
                          status: anc,
                          isCompact: true,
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
                    // Focal Post
                    StatusCard(
                      status: _focal,
                      isSelected: true,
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
                    if (tree.isNotEmpty) ...[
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
                      for (final node in tree) _buildTreeNode(context, node),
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
                          _loadThread();
                        }
                      },
                      child: Text(context.tr('Voll-Editor', 'Full editor')),
                    ),
                  ],
                ),
                MentionAutocompleteBar(
                  controller: _quickReplyController,
                  enableBangGroups: ref.watch(serverCapabilitiesProvider).isFriendica,
                ),
                RepaintBoundary(
                  child: ComposerInputCard(
                    textField: TextField(
                      controller: _quickReplyController,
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
                    if (ref.watch(serverCapabilitiesProvider).supportsPhotoAlbums)
                      IconButton(
                        tooltip: context.tr('Foto aus Alben einfügen', 'Insert photo from albums'),
                        visualDensity: VisualDensity.compact,
                        onPressed: () async {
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
                  ],
                  trailingAction: FilledButton.icon(
                    style: FilledButton.styleFrom(
                      visualDensity: VisualDensity.compact,
                      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
                      minimumSize: const Size(0, 34),
                    ),
                    onPressed: _sendingReply ? null : _sendQuickReply,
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
              ],
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildTreeNode(BuildContext context, ThreadNode node) {
    final cs = Theme.of(context).colorScheme;
    final indent = (node.depth.clamp(0, 5)) * 18.0;
    final isCollapsed = _collapsedBranches.contains(node.status.id);

    return Padding(
      padding: EdgeInsets.only(left: indent),
      child: Container(
        decoration: node.depth > 0
            ? BoxDecoration(
                border: Border(
                  left: BorderSide(color: cs.primary.withValues(alpha: 0.35), width: 2),
                ),
              )
            : null,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            StatusCard(
              status: node.status,
              isCompact: true,
              isSelected: _replyTarget?.id == node.status.id,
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
            if (node.children.isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(left: 16),
                child: Align(
                  alignment: Alignment.centerLeft,
                  child: TextButton.icon(
                    style: TextButton.styleFrom(visualDensity: VisualDensity.compact),
                    onPressed: () => setState(() {
                      if (isCollapsed) {
                        _collapsedBranches.remove(node.status.id);
                      } else {
                        _collapsedBranches.add(node.status.id);
                      }
                    }),
                    icon: Icon(isCollapsed ? Icons.unfold_more : Icons.unfold_less, size: 15),
                    label: Text(
                      isCollapsed
                          ? context.tr(
                              '${node.children.length} Antworten ausklappen',
                              'Expand ${node.children.length} replies',
                            )
                          : context.tr('Zweig einklappen', 'Collapse branch'),
                      style: const TextStyle(fontSize: 11.5),
                    ),
                  ),
                ),
              ),
            if (!isCollapsed)
              for (final child in node.children) _buildTreeNode(context, child),
          ],
        ),
      ),
    );
  }
}
