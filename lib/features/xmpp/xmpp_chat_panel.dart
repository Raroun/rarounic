// SPDX-License-Identifier: AGPL-3.0-or-later

import 'dart:async';
import 'dart:io';

import 'package:cached_network_image/cached_network_image.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart' show kDebugMode;
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pasteboard/pasteboard.dart';
import 'package:path_provider/path_provider.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../core/l10n/app_l10n.dart';
import '../../core/spellcheck/rarounic_spell_check.dart';
import '../../core/state/app_providers.dart';
import '../../app/theme.dart';
import '../../core/xmpp/xmpp_aesgcm_media.dart';
import '../../core/xmpp/xmpp_models.dart';
import '../../core/xmpp/xmpp_omemo.dart';
import '../../core/xmpp/xmpp_provider.dart';
import '../../core/xmpp/xmpp_styling.dart';
import '../../shared/composer_input_card.dart';
import '../../shared/emoji_picker_sheet.dart';
import '../../shared/file_drop_zone.dart';
import '../../shared/photo_lightbox.dart';
import '../../shared/responsive_dialog.dart';

/// Toggleable XMPP Chat Panel that docks beside the Friendica timeline on Desktop
/// (or opens as a sheet on Mobile). Supports STARTTLS/TLS, SCRAM-SHA-256/1/PLAIN,
/// Roster, Presence, 1:1 Chat, MUC Groupchat, Typing Indicators & Delivery Receipts.
class XmppChatPanel extends ConsumerStatefulWidget {
  const XmppChatPanel({super.key, required this.onClose});
  final VoidCallback onClose;

  @override
  ConsumerState<XmppChatPanel> createState() => _XmppChatPanelState();
}

class _XmppChatPanelState extends ConsumerState<XmppChatPanel> {
  final _jidCtrl = TextEditingController();
  final _passCtrl = TextEditingController();
  final _hostCtrl = TextEditingController();
  final _portCtrl = TextEditingController(text: '5222');
  final _msgCtrl = TextEditingController();
  late final FocusNode _msgFocusNode;
  final _chatScrollCtrl = ScrollController();

  bool _showAdvanced = false;
  bool _useDirectTls = false;
  bool _allowSelfSigned = false;
  bool _obscurePass = true;
  bool _prefilled = false;
  bool _uploadingFile = false;
  bool _showScrollToBottom = false;
  Timer? _typingTimer;
  late final XmppNotifier _xmppNotifier;
  late final ConversationDraftsNotifier _draftsNotifier;
  String? _activeDraftKey;
  bool _suppressDraftListener = false;
  XmppChatMessage? _replyingTo;
  XmppChatMessage? _editingMessage;

  static const _quickReactions = ['👍', '❤️', '😂', '😮', '😢', '🎉'];
  static const _readerBadgePalette = <Color>[
    Color(0xFF0EA5E9),
    Color(0xFF10B981),
    Color(0xFFF59E0B),
    Color(0xFFEC4899),
    Color(0xFF8B5CF6),
    Color(0xFF14B8A6),
    Color(0xFFF97316),
    Color(0xFF6366F1),
  ];

  static Color _colorForReader(String key) {
    var hash = 0;
    for (final code in key.toLowerCase().codeUnits) {
      hash = (hash * 31 + code) & 0x7FFFFFFF;
    }
    return _readerBadgePalette[hash % _readerBadgePalette.length];
  }

  static final _imageUrlRegex = RegExp(
    r'https?://[^\s<>"]+\.(?:jpg|jpeg|png|gif|webp|avif)(?:\?[^\s<>"]*)?',
    caseSensitive: false,
  );
  static final _anyUrlRegex = RegExp(
    r'https?://[^\s<>"]+',
    caseSensitive: false,
  );

  @override
  void initState() {
    super.initState();
    _msgFocusNode = FocusNode(onKeyEvent: _handleMsgKeyEvent);
    _chatScrollCtrl.addListener(_onChatScroll);
    _xmppNotifier = ref.read(xmppProvider.notifier);
    _draftsNotifier = ref.read(conversationDraftsProvider.notifier);
    _msgCtrl.addListener(_onMsgTextChanged);
    final initialXmpp = ref.read(xmppProvider);
    final initialKey = _xmppDraftKeyFor(
      initialXmpp.activeChatJid,
      ownBareJid: initialXmpp.config?.bareJid,
    );
    if (initialKey != null) {
      _activeDraftKey = initialKey;
      final saved = ref.read(conversationDraftsProvider)[initialKey] ?? '';
      if (saved.isNotEmpty) {
        _setMsgTextSilently(saved);
      }
    }
    Future.microtask(() {
      _xmppNotifier.setSurfaceVisible(true);
      _prefillSaved();
    });
  }

  String? _xmppDraftKeyFor(String? chatJid, {String? ownBareJid}) {
    if (chatJid == null || chatJid.isEmpty) return null;
    final own = ownBareJid ?? ref.read(xmppProvider).config?.bareJid ?? '';
    if (own.isEmpty) return null;
    return ConversationDraftsNotifier.xmppKey(own, chatJid);
  }

  void _onMsgTextChanged() {
    if (_suppressDraftListener) return;
    final key = _activeDraftKey;
    if (key == null) return;
    _draftsNotifier.setDraft(key, _msgCtrl.text);
  }

  void _saveCurrentDraft({bool immediate = false}) {
    final key = _activeDraftKey;
    if (key == null) return;
    _draftsNotifier.setDraft(key, _msgCtrl.text, immediate: immediate);
  }

  void _setMsgTextSilently(String text) {
    _suppressDraftListener = true;
    try {
      _msgCtrl.value = TextEditingValue(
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
    if (_replyingTo != null || _editingMessage != null) {
      _replyingTo = null;
      _editingMessage = null;
    }
    final saved = nextKey != null ? ref.read(conversationDraftsProvider)[nextKey] ?? '' : '';
    _setMsgTextSilently(saved);
  }

  void _startEditingMessage(XmppChatMessage m) {
    setState(() {
      _replyingTo = null;
      _editingMessage = m;
    });
    _setMsgTextSilently(m.body);
    _msgFocusNode.requestFocus();
  }

  void _cancelReplyOrEdit() {
    final wasEditing = _editingMessage != null;
    setState(() {
      _replyingTo = null;
      _editingMessage = null;
    });
    if (wasEditing) {
      final restored = _activeDraftKey != null
          ? (ref.read(conversationDraftsProvider)[_activeDraftKey!] ?? '')
          : '';
      _setMsgTextSilently(restored);
    }
  }

  void _onChatScroll() {
    if (!_chatScrollCtrl.hasClients) return;
    final show = _chatScrollCtrl.offset > 220;
    if (show != _showScrollToBottom && mounted) {
      setState(() => _showScrollToBottom = show);
    }
  }

  KeyEventResult _handleMsgKeyEvent(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent) return KeyEventResult.ignored;

    // Escape cancels active XEP-0308 edit or XEP-0461 reply banner
    if (event.logicalKey == LogicalKeyboardKey.escape &&
        (_editingMessage != null || _replyingTo != null)) {
      _cancelReplyOrEdit();
      return KeyEventResult.handled;
    }

    // ArrowUp on empty input edits our last own message (XEP-0308, just like Conversations/Element)
    if (event.logicalKey == LogicalKeyboardKey.arrowUp &&
        _msgCtrl.text.isEmpty &&
        _editingMessage == null) {
      final xmpp = ref.read(xmppProvider);
      final activeJid = xmpp.activeChatJid;
      if (activeJid != null) {
        final msgs = xmpp.messagesByChat[activeJid] ?? const <XmppChatMessage>[];
        for (int i = msgs.length - 1; i >= 0; i--) {
          final m = msgs[i];
          if (m.isOutgoing && !m.retracted && !m.isOmemoUndecryptable) {
            _startEditingMessage(m);
            return KeyEventResult.handled;
          }
        }
      }
    }

    if (event.logicalKey == LogicalKeyboardKey.keyV &&
        (HardwareKeyboard.instance.isControlPressed ||
            HardwareKeyboard.instance.isMetaPressed)) {
      final activeJid = ref.read(xmppProvider).activeChatJid;
      if (activeJid != null && !_uploadingFile) {
        _tryPasteClipboardImage(activeJid);
      }
      // Return ignored so normal text Ctrl+V continues to work when clipboard has text
      return KeyEventResult.ignored;
    }
    return KeyEventResult.ignored;
  }

  Future<void> _tryPasteClipboardImage(String chatJid) async {
    try {
      final bytes = await Pasteboard.image;
      if (bytes == null || bytes.isEmpty || !mounted) return;
      final tmpDir = await getTemporaryDirectory();
      final ts = DateTime.now().millisecondsSinceEpoch;
      final file = File('${tmpDir.path}${Platform.pathSeparator}xmpp_paste_$ts.png');
      await file.writeAsBytes(bytes, flush: true);
      try {
        await _uploadAndSendFiles(chatJid, [file]);
      } finally {
        if (await file.exists()) await file.delete();
      }
    } catch (_) {}
  }

  Future<void> _pickAndUploadFile(String chatJid) async {
    if (_uploadingFile) return;
    final picked = await FilePicker.pickFiles(
      dialogTitle: context.tr('Bilder oder Dateien per XMPP senden', 'Send images or files via XMPP'),
    );
    final files = picked.where((f) => f.path != null).map((f) => File(f.path!)).toList();
    if (files.isEmpty || !mounted) return;
    await _uploadAndSendFiles(chatJid, files);
  }

  Future<void> _uploadAndSendFiles(String chatJid, List<File> files) async {
    if (files.isEmpty || _uploadingFile) return;
    setState(() => _uploadingFile = true);
    final messenger = ScaffoldMessenger.of(context);
    try {
      for (final file in files) {
        final err = await ref.read(xmppProvider.notifier).uploadAndSendFile(chatJid, file);
        if (err != null && mounted) {
          messenger.showSnackBar(SnackBar(content: Text(err)));
          break;
        }
      }
      _scrollToBottom();
    } finally {
      if (mounted) setState(() => _uploadingFile = false);
    }
  }

  Future<void> _prefillSaved() async {
    if (_prefilled) return;
    _prefilled = true;
    final xmpp = ref.read(xmppProvider);
    final acc = ref.read(accountsProvider).activeAccount;
    if (xmpp.config != null && xmpp.config!.jid.isNotEmpty) {
      _jidCtrl.text = xmpp.config!.jid;
      _hostCtrl.text = xmpp.config!.host;
      _portCtrl.text = xmpp.config!.port.toString();
      _useDirectTls = xmpp.config!.useDirectTls;
      _allowSelfSigned = xmpp.config!.allowSelfSigned;
      final savedPass = await ref.read(xmppProvider.notifier).loadSavedPassword();
      if (savedPass != null && mounted) {
        _passCtrl.text = savedPass;
      }
    } else if (acc != null) {
      final host = Uri.tryParse(acc.instanceUrl)?.host ?? '';
      if (host.isNotEmpty) {
        _jidCtrl.text = '${acc.username}@$host';
      }
    }
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    _saveCurrentDraft(immediate: true);
    _draftsNotifier.flush();
    _msgCtrl.removeListener(_onMsgTextChanged);
    Future.microtask(() => _xmppNotifier.setSurfaceVisible(false));
    _typingTimer?.cancel();
    _jidCtrl.dispose();
    _passCtrl.dispose();
    _hostCtrl.dispose();
    _portCtrl.dispose();
    _msgCtrl.dispose();
    _msgFocusNode.dispose();
    _chatScrollCtrl.removeListener(_onChatScroll);
    _chatScrollCtrl.dispose();
    super.dispose();
  }

  void _scrollToBottom({bool animate = false}) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!_chatScrollCtrl.hasClients) return;
      // Chat ListView uses `reverse: true`, so 0.0 is always the newest message at the bottom.
      if (animate) {
        _chatScrollCtrl.animateTo(
          0.0,
          duration: const Duration(milliseconds: 240),
          curve: Curves.easeOutCubic,
        );
      } else {
        _chatScrollCtrl.jumpTo(0.0);
      }
    });
  }

  Future<void> _connect() async {
    final jid = _jidCtrl.text.trim();
    final pass = _passCtrl.text;
    if (jid.isEmpty || !jid.contains('@') || pass.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            context.tr(
              'Bitte gültige JID (user@server.tld) und Passwort eingeben.',
              'Please enter a valid JID (user@server.tld) and password.',
            ),
          ),
        ),
      );
      return;
    }
    final cfg = XmppConfig(
      jid: jid,
      host: _hostCtrl.text.trim(),
      port: int.tryParse(_portCtrl.text.trim()) ?? (_useDirectTls ? 5223 : 5222),
      useDirectTls: _useDirectTls,
      allowSelfSigned: _allowSelfSigned,
    );
    await ref.read(xmppProvider.notifier).connect(cfg, pass);
  }

  Future<void> _addContactDialog() async {
    final jidCtrl = TextEditingController();
    final nameCtrl = TextEditingController();
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        insetPadding: responsiveDialogInsetPadding(ctx),
        title: Text(ctx.tr('XMPP-Kontakt hinzufügen', 'Add XMPP contact')),
        content: ResponsiveDialogContent(
          size: DialogSize.compact,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              TextField(
                controller: jidCtrl,
                autofocus: true,
                decoration: InputDecoration(
                  labelText: ctx.tr('Jabber / XMPP-ID *', 'Jabber / XMPP ID *'),
                  hintText: ctx.tr('freund@jabber.de', 'friend@jabber.org'),
                ),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: nameCtrl,
                decoration: InputDecoration(
                  labelText: ctx.tr('Anzeigename (optional)', 'Display name (optional)'),
                ),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: Text(ctx.tr('Abbrechen', 'Cancel')),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(ctx.tr('Hinzufügen', 'Add')),
          ),
        ],
      ),
    );
    if (ok == true && jidCtrl.text.trim().isNotEmpty) {
      ref.read(xmppProvider.notifier).addContact(jidCtrl.text.trim(), name: nameCtrl.text.trim());
    }
  }

  Future<void> _joinMucDialog() async {
    final roomCtrl = TextEditingController();
    final nickCtrl = TextEditingController(
      text: ref.read(xmppProvider).config?.localPart ?? '',
    );
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        insetPadding: responsiveDialogInsetPadding(ctx),
        title: Text(ctx.tr('XMPP-Gruppenraum (MUC) beitreten', 'Join XMPP group room (MUC)')),
        content: ResponsiveDialogContent(
          size: DialogSize.compact,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              TextField(
                controller: roomCtrl,
                autofocus: true,
                decoration: InputDecoration(
                  labelText: ctx.tr('Raum-JID *', 'Room JID *'),
                  hintText: 'friendica@conference.jabber.de',
                ),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: nickCtrl,
                decoration: InputDecoration(
                  labelText: ctx.tr('Nickname im Raum', 'Nickname in room'),
                ),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: Text(ctx.tr('Abbrechen', 'Cancel')),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(ctx.tr('Beitreten', 'Join')),
          ),
        ],
      ),
    );
    if (ok == true && roomCtrl.text.trim().isNotEmpty) {
      ref.read(xmppProvider.notifier).joinMucRoom(
            roomCtrl.text.trim(),
            nickname: nickCtrl.text.trim(),
          );
    }
  }

  void _showOmemoKeysDialog(String? activeChatJid) {
    showDialog<void>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDialogState) {
          final cs = Theme.of(ctx).colorScheme;
          return AlertDialog(
            insetPadding: responsiveDialogInsetPadding(ctx),
            title: Row(
              children: [
                Icon(Icons.verified_user_rounded, color: cs.primary, size: 22),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    ctx.tr('OMEMO-Schlüssel & Fingerabdrücke', 'OMEMO keys & fingerprints'),
                  ),
                ),
              ],
            ),
            content: ResponsiveDialogContent(
              size: DialogSize.large,
              desktopHeight: 480,
              mobileHeight: 360,
              child: FutureBuilder<List<OmemoDeviceFingerprint>>(
                future: ref.read(xmppProvider.notifier).getFingerprintsForChat(activeChatJid),
                builder: (ctx, snap) {
                  if (!snap.hasData) {
                    return const Center(child: CircularProgressIndicator());
                  }
                  final items = snap.data!;
                  if (items.isEmpty) {
                    return Center(
                      child: Text(
                        ctx.tr(
                          'OMEMO wird initialisiert… Bitte kurz warten.',
                          'Initializing OMEMO… Please wait.',
                        ),
                      ),
                    );
                  }
                  return ListView.separated(
                    itemCount: items.length,
                    separatorBuilder: (_, _) => const SizedBox(height: 8),
                    itemBuilder: (ctx, idx) {
                      final fp = items[idx];
                      final isThisApp = fp.deviceId == ref.read(xmppProvider).omemoDeviceId &&
                          fp.isOwnDevice;
                      return Container(
                        padding: const EdgeInsets.all(10),
                        decoration: BoxDecoration(
                          color: isThisApp
                              ? cs.primary.withValues(alpha: 0.1)
                              : cs.surfaceContainerHighest.withValues(alpha: 0.45),
                          borderRadius: BorderRadius.circular(10),
                          border: Border.all(
                            color: isThisApp
                                ? cs.primary.withValues(alpha: 0.45)
                                : cs.outlineVariant.withValues(alpha: 0.5),
                          ),
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Row(
                              children: [
                                Icon(
                                  isThisApp
                                      ? Icons.devices_rounded
                                      : (fp.hasSession
                                          ? Icons.lock_rounded
                                          : Icons.lock_clock_rounded),
                                  size: 15,
                                  color: fp.hasSession ? const Color(0xFF22C55E) : cs.onSurfaceVariant,
                                ),
                                const SizedBox(width: 6),
                                Expanded(
                                  child: Text(
                                    isThisApp
                                        ? ctx.tr(
                                            'Dieses Gerät (Rarounic) • ID ${fp.deviceId}',
                                            'This device (Rarounic) • ID ${fp.deviceId}',
                                          )
                                        : '${fp.bareJid} • ID ${fp.deviceId}',
                                    style: const TextStyle(
                                      fontWeight: FontWeight.w700,
                                      fontSize: 12.5,
                                    ),
                                    overflow: TextOverflow.ellipsis,
                                  ),
                                ),
                                IconButton(
                                  tooltip: ctx.tr('Fingerabdruck kopieren', 'Copy fingerprint'),
                                  visualDensity: VisualDensity.compact,
                                  icon: const Icon(Icons.copy_rounded, size: 15),
                                  onPressed: () {
                                    Clipboard.setData(ClipboardData(text: fp.fingerprint));
                                    ScaffoldMessenger.of(context).showSnackBar(
                                      SnackBar(
                                        content: Text(
                                          context.tr(
                                            'OMEMO-Fingerabdruck kopiert',
                                            'OMEMO fingerprint copied',
                                          ),
                                        ),
                                        duration: const Duration(seconds: 2),
                                      ),
                                    );
                                  },
                                ),
                              ],
                            ),
                            const SizedBox(height: 4),
                            SelectableText(
                              fp.fingerprint,
                              style: TextStyle(
                                fontFamily: 'monospace',
                                fontSize: 11.5,
                                color: cs.onSurface,
                                letterSpacing: 0.4,
                              ),
                            ),
                            const SizedBox(height: 2),
                            Text(
                              isThisApp
                                  ? ctx.tr(
                                      'Eigener Identitätsschlüssel (XEP-0384 / OMEMO)',
                                      'Own identity key (XEP-0384 / OMEMO)',
                                    )
                                  : (fp.hasSession
                                      ? ctx.tr(
                                          'Aktive Signal-Sitzung (vertraut via BTBV)',
                                          'Active Signal session (trusted via BTBV)',
                                        )
                                      : ctx.tr(
                                          'Gerät bekannt – Schlüsselbund wird bei Bedarf geladen',
                                          'Device known – key bundle will be loaded when needed',
                                        )),
                              style: TextStyle(fontSize: 10.5, color: cs.onSurfaceVariant),
                            ),
                          ],
                        ),
                      );
                    },
                  );
                },
              ),
            ),
            actions: [
              TextButton.icon(
                onPressed: () async {
                  await ref.read(xmppProvider.notifier).refreshOmemoKeysForChat(activeChatJid);
                  await Future<void>.delayed(const Duration(milliseconds: 600));
                  setDialogState(() {});
                },
                icon: const Icon(Icons.refresh_rounded, size: 16),
                label: Text(ctx.tr('Schlüssel aktualisieren', 'Refresh keys')),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(ctx),
                child: Text(ctx.tr('Schließen', 'Close')),
              ),
            ],
          );
        },
      ),
    );
  }

  void _showPresencePickerDialog() {
    final current = ref.read(xmppProvider).ownPresence;
    showDialog<void>(
      context: context,
      builder: (ctx) => SimpleDialog(
        title: Text(ctx.tr('Status ändern', 'Change status')),
        children: XmppPresenceState.values
            .map(
              (p) => SimpleDialogOption(
                onPressed: () {
                  ref.read(xmppProvider.notifier).setOwnPresence(p);
                  Navigator.pop(ctx);
                },
                child: Row(
                  children: [
                    Icon(Icons.circle, size: 11, color: p.color),
                    const SizedBox(width: 10),
                    Expanded(child: Text(p.label)),
                    if (p == current)
                      Icon(Icons.check_rounded, size: 18, color: Theme.of(ctx).colorScheme.primary),
                  ],
                ),
              ),
            )
            .toList(),
      ),
    );
  }

  void _showMucMembersDialog(String roomJid) {
    final clean = roomJid.trim().toLowerCase();
    ref.read(xmppProvider.notifier).refreshMucMembers(clean);
    var query = '';

    showDialog<void>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDialogState) => Consumer(
          builder: (ctx, ref, _) {
            final xmpp = ref.watch(xmppProvider);
            final cs = Theme.of(ctx).colorScheme;
            final isDe = ctx.isDe;
            final roomContact = xmpp.contacts[clean];
            final roomTitle = roomContact?.displayName ?? clean;
            final ownBareJid = xmpp.config?.bareJid.toLowerCase() ?? '';
            final ownNick = (roomContact?.mucNick.isNotEmpty == true
                    ? roomContact!.mucNick
                    : (xmpp.config?.localPart ?? ''))
                .toLowerCase();

            final allMembers = (xmpp.mucMembersByRoom[clean]?.values.toList() ?? <XmppMucMember>[])
              ..sort((a, b) {
                if (a.isOnline != b.isOnline) return a.isOnline ? -1 : 1;
                if (a.rankWeight != b.rankWeight) return a.rankWeight.compareTo(b.rankWeight);
                return a.displayName.toLowerCase().compareTo(b.displayName.toLowerCase());
              });

            final onlineCount = allMembers.where((m) => m.isOnline).length;
            final q = query.trim().toLowerCase();
            final filtered = q.isEmpty
                ? allMembers
                : allMembers
                    .where(
                      (m) =>
                          m.displayName.toLowerCase().contains(q) ||
                          m.bareJid.toLowerCase().contains(q) ||
                          m.nick.toLowerCase().contains(q) ||
                          m.affiliation.toLowerCase().contains(q) ||
                          m.role.toLowerCase().contains(q),
                    )
                    .toList();

            return AlertDialog(
              insetPadding: responsiveDialogInsetPadding(ctx),
              title: Row(
                children: [
                  Icon(Icons.group_outlined, color: cs.primary, size: 20),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          roomTitle,
                          style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w700),
                          overflow: TextOverflow.ellipsis,
                        ),
                        Text(
                          allMembers.isEmpty
                              ? ctx.tr('Mitgliederliste', 'Member list')
                              : '$onlineCount online • ${allMembers.length} ${ctx.tr('Mitglieder', 'members')}',
                          style: TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.w400,
                            color: cs.onSurfaceVariant,
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
              content: ResponsiveDialogContent(
                size: DialogSize.medium,
                desktopHeight: 440,
                mobileHeight: 340,
                child: Column(
                  children: [
                    if (allMembers.length > 6) ...[
                      TextField(
                        decoration: InputDecoration(
                          isDense: true,
                          prefixIcon: const Icon(Icons.search_rounded, size: 18),
                          hintText: ctx.tr('Mitglied suchen…', 'Search member…'),
                          border: OutlineInputBorder(
                            borderRadius: BorderRadius.circular(10),
                          ),
                          contentPadding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                        ),
                        onChanged: (v) => setDialogState(() => query = v),
                      ),
                      const SizedBox(height: 10),
                    ],
                    Expanded(
                      child: filtered.isEmpty
                          ? Center(
                              child: Text(
                                allMembers.isEmpty
                                    ? ctx.tr(
                                        'Noch keine Teilnehmerdaten vom Server empfangen.',
                                        'No participant data received from server yet.',
                                      )
                                    : ctx.tr(
                                        'Keine Mitglieder für „$query“ gefunden.',
                                        'No members matching “$query”.',
                                      ),
                                style: TextStyle(color: cs.onSurfaceVariant),
                                textAlign: TextAlign.center,
                              ),
                            )
                          : ListView.separated(
                              itemCount: filtered.length,
                              separatorBuilder: (_, _) => Divider(
                                height: 1,
                                color: cs.outlineVariant.withValues(alpha: 0.35),
                              ),
                              itemBuilder: (_, i) {
                                final m = filtered[i];
                                final isSelf = (ownBareJid.isNotEmpty &&
                                        m.bareJid.toLowerCase() == ownBareJid) ||
                                    (ownNick.isNotEmpty && m.nick.toLowerCase() == ownNick);
                                final badge = m.badgeLabel(isDe);
                                final avPath = m.bareJid.isNotEmpty
                                    ? xmpp.avatarPathsByJid[m.bareJid.toLowerCase()]
                                    : null;
                                final hasAv = avPath != null && File(avPath).existsSync();
                                final initial = m.displayName.isNotEmpty
                                    ? m.displayName.characters.first.toUpperCase()
                                    : '?';

                                final subtitleParts = <String>[];
                                if (m.bareJid.isNotEmpty) subtitleParts.add(m.bareJid);
                                if (m.statusText.trim().isNotEmpty) {
                                  subtitleParts.add(m.statusText.trim());
                                }

                                return ListTile(
                                  dense: true,
                                  contentPadding: const EdgeInsets.symmetric(
                                    horizontal: 4,
                                    vertical: 2,
                                  ),
                                  leading: Stack(
                                    clipBehavior: Clip.none,
                                    children: [
                                      CircleAvatar(
                                        radius: 17,
                                        backgroundColor: hasAv
                                            ? cs.surfaceContainerHighest
                                            : _colorForReader(m.displayName),
                                        backgroundImage: hasAv ? FileImage(File(avPath)) : null,
                                        child: hasAv
                                            ? null
                                            : Text(
                                                initial,
                                                style: const TextStyle(
                                                  color: Colors.white,
                                                  fontWeight: FontWeight.w700,
                                                  fontSize: 13,
                                                ),
                                              ),
                                      ),
                                      Positioned(
                                        right: -1,
                                        bottom: -1,
                                        child: Container(
                                          width: 10,
                                          height: 10,
                                          decoration: BoxDecoration(
                                            shape: BoxShape.circle,
                                            color: m.presence.color,
                                            border: Border.all(
                                              color: cs.surface,
                                              width: 1.6,
                                            ),
                                          ),
                                        ),
                                      ),
                                    ],
                                  ),
                                  title: Row(
                                    children: [
                                      Flexible(
                                        child: Text(
                                          m.displayName,
                                          style: TextStyle(
                                            fontWeight:
                                                m.isOnline ? FontWeight.w600 : FontWeight.w400,
                                            fontSize: 13.5,
                                            color: m.isOnline
                                                ? cs.onSurface
                                                : cs.onSurfaceVariant,
                                          ),
                                          overflow: TextOverflow.ellipsis,
                                        ),
                                      ),
                                      if (isSelf) ...[
                                        const SizedBox(width: 5),
                                        Text(
                                          ctx.tr('(Du)', '(You)'),
                                          style: TextStyle(
                                            fontSize: 11,
                                            color: cs.primary,
                                            fontWeight: FontWeight.w600,
                                          ),
                                        ),
                                      ],
                                      if (badge.isNotEmpty) ...[
                                        const SizedBox(width: 6),
                                        Container(
                                          padding: const EdgeInsets.symmetric(
                                            horizontal: 6,
                                            vertical: 1,
                                          ),
                                          decoration: BoxDecoration(
                                            color: cs.primaryContainer.withValues(alpha: 0.7),
                                            borderRadius: BorderRadius.circular(99),
                                          ),
                                          child: Text(
                                            badge,
                                            style: TextStyle(
                                              fontSize: 10,
                                              fontWeight: FontWeight.w700,
                                              color: cs.onPrimaryContainer,
                                            ),
                                          ),
                                        ),
                                      ],
                                    ],
                                  ),
                                  subtitle: subtitleParts.isEmpty
                                      ? null
                                      : Text(
                                          subtitleParts.join(' • '),
                                          style: TextStyle(
                                            fontSize: 11.5,
                                            color: cs.onSurfaceVariant,
                                          ),
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                        ),
                                  trailing: isSelf
                                      ? null
                                      : Row(
                                          mainAxisSize: MainAxisSize.min,
                                          children: [
                                            IconButton(
                                              tooltip: ctx.tr(
                                                'Im Chat erwähnen',
                                                'Mention in chat',
                                              ),
                                              visualDensity: VisualDensity.compact,
                                              icon: const Icon(
                                                Icons.alternate_email_rounded,
                                                size: 17,
                                              ),
                                              onPressed: () {
                                                final current = _msgCtrl.text;
                                                final addition = current.trim().isEmpty
                                                    ? '${m.displayName}: '
                                                    : '${current.endsWith(' ') ? '' : ' '}@${m.displayName} ';
                                                final next = '$current$addition';
                                                _msgCtrl.value = TextEditingValue(
                                                  text: next,
                                                  selection: TextSelection.collapsed(
                                                    offset: next.length,
                                                  ),
                                                );
                                                Navigator.pop(ctx);
                                                _msgFocusNode.requestFocus();
                                              },
                                            ),
                                            if (m.bareJid.isNotEmpty)
                                              IconButton(
                                                tooltip: ctx.tr(
                                                  'Direktnachricht starten',
                                                  'Start direct chat',
                                                ),
                                                visualDensity: VisualDensity.compact,
                                                icon: const Icon(
                                                  Icons.chat_bubble_outline_rounded,
                                                  size: 17,
                                                ),
                                                onPressed: () {
                                                  Navigator.pop(ctx);
                                                  ref
                                                      .read(xmppProvider.notifier)
                                                      .selectChat(m.bareJid);
                                                },
                                              ),
                                          ],
                                        ),
                                );
                              },
                            ),
                    ),
                  ],
                ),
              ),
              actions: [
                TextButton.icon(
                  onPressed: () => ref.read(xmppProvider.notifier).refreshMucMembers(clean),
                  icon: const Icon(Icons.refresh_rounded, size: 16),
                  label: Text(ctx.tr('Aktualisieren', 'Refresh')),
                ),
                FilledButton(
                  onPressed: () => Navigator.pop(ctx),
                  child: Text(ctx.tr('Schließen', 'Close')),
                ),
              ],
            );
          },
        ),
      ),
    );
  }

  void _showDiagnosticsDialog() {
    ref.read(xmppProvider.notifier).syncBookmarks();
    showDialog<void>(
      context: context,
      builder: (ctx) => Consumer(
        builder: (ctx, ref, _) {
          final logs = ref.watch(xmppProvider).diagnosticLogs;
          return AlertDialog(
            insetPadding: responsiveDialogInsetPadding(ctx),
            title: Text(
              ctx.tr('XMPP-Diagnose (Bookmarks & PEP)', 'XMPP diagnostics (Bookmarks & PEP)'),
            ),
            content: ResponsiveDialogContent(
              size: DialogSize.large,
              desktopHeight: 460,
              mobileHeight: 320,
              child: logs.isEmpty
                  ? Center(
                      child: Text(
                        ctx.tr('Warte auf Server-Antworten…', 'Waiting for server responses…'),
                      ),
                    )
                  : SingleChildScrollView(
                      child: SelectableText(
                        logs.join('\n\n'),
                        style: const TextStyle(fontFamily: 'monospace', fontSize: 11.5),
                      ),
                    ),
            ),
            actions: [
              TextButton(
                onPressed: () => ref.read(xmppProvider.notifier).syncBookmarks(),
                child: Text(ctx.tr('Neu abfragen', 'Refresh')),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(ctx),
                child: Text(ctx.tr('Schließen', 'Close')),
              ),
            ],
          );
        },
      ),
    );
  }

  Future<void> _confirmLeaveMuc(XmppContact muc) async {
    bool deleteHistory = true;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDialogState) => AlertDialog(
          title: Text(
            ctx.tr(
              'Raum „${muc.displayName}“ verlassen?',
              'Leave room “${muc.displayName}”?',
            ),
          ),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                ctx.tr(
                  'Du verlässt den Gruppenraum ${muc.bareJid} (XEP-0045).',
                  'You are leaving the group room ${muc.bareJid} (XEP-0045).',
                ),
                style: Theme.of(ctx).textTheme.bodyMedium,
              ),
              const SizedBox(height: 8),
              CheckboxListTile(
                contentPadding: EdgeInsets.zero,
                dense: true,
                title: Text(
                  ctx.tr(
                    'Lokalen Chatverlauf ebenfalls löschen',
                    'Also delete local chat history',
                  ),
                ),
                value: deleteHistory,
                onChanged: (v) => setDialogState(() => deleteHistory = v ?? true),
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: Text(ctx.tr('Abbrechen', 'Cancel')),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: Text(ctx.tr('Verlassen', 'Leave')),
            ),
          ],
        ),
      ),
    );
    if (ok == true) {
      final key = _xmppDraftKeyFor(muc.bareJid);
      if (key != null) {
        _draftsNotifier.clearDraft(key);
        if (_activeDraftKey == key) {
          _activeDraftKey = null;
          _setMsgTextSilently('');
        }
      }
      await ref
          .read(xmppProvider.notifier)
          .leaveMucRoom(muc.bareJid, deleteHistory: deleteHistory);
    }
  }

  Future<void> _confirmRemoveContact(XmppContact contact) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(
          ctx.tr(
            'Kontakt „${contact.displayName}“ entfernen?',
            'Remove contact “${contact.displayName}”?',
          ),
        ),
        content: Text(
          ctx.tr(
            '${contact.bareJid} wird aus deiner XMPP-Kontaktliste (Roster) entfernt.',
            '${contact.bareJid} will be removed from your XMPP contact list (roster).',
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
            child: Text(ctx.tr('Entfernen', 'Remove')),
          ),
        ],
      ),
    );
    if (ok == true) {
      final key = _xmppDraftKeyFor(contact.bareJid);
      if (key != null) {
        _draftsNotifier.clearDraft(key);
        if (_activeDraftKey == key) {
          _activeDraftKey = null;
          _setMsgTextSilently('');
        }
      }
      await ref.read(xmppProvider.notifier).removeContact(contact.bareJid, deleteHistory: true);
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final xmpp = ref.watch(xmppProvider);
    final connected = xmpp.status == XmppConnectionStatus.connected;

    // Auto-scroll when messages arrive & swap persisted drafts when active chat changes
    ref.listen<XmppState>(xmppProvider, (prev, next) {
      final nextConnected = next.status == XmppConnectionStatus.connected;
      final nextKey = nextConnected
          ? _xmppDraftKeyFor(next.activeChatJid, ownBareJid: next.config?.bareJid)
          : null;
      if (nextKey != _activeDraftKey) {
        _applyDraftKey(nextKey);
      }
      final prevCount = prev?.messagesByChat[next.activeChatJid]?.length ?? 0;
      final nextCount = next.messagesByChat[next.activeChatJid]?.length ?? 0;
      if (next.activeChatJid != null &&
          (prev?.activeChatJid != next.activeChatJid || nextCount > prevCount)) {
        _scrollToBottom();
      }
    });

    ref.listen<Map<String, String>>(conversationDraftsProvider, (prev, next) {
      final key = _activeDraftKey;
      if (key == null || _msgCtrl.text.isNotEmpty) return;
      final loaded = next[key];
      if (loaded != null && loaded.isNotEmpty && (prev?[key] ?? '').isEmpty) {
        _setMsgTextSilently(loaded);
      }
    });

    return Container(
      color: Theme.of(context).scaffoldBackgroundColor,
      child: Column(
        children: [
          // Top Panel Header (unified 56 px height to align with Sidebar, Stream & Thread)
          Container(
            height: RarounicTheme.topBarHeight,
            padding: connected && xmpp.activeChatJid != null
                ? const EdgeInsets.fromLTRB(6, 0, 6, 0)
                : const EdgeInsets.fromLTRB(14, 0, 8, 0),
            decoration: BoxDecoration(
              color: Theme.of(context).cardTheme.color,
              border: Border(bottom: BorderSide(color: cs.outlineVariant.withValues(alpha: 0.6))),
            ),
            child: Row(
              children: [
                if (connected && xmpp.activeChatJid != null)
                  IconButton(
                    tooltip: context.tr('Zur Kontaktliste', 'Back to contact list'),
                    padding: EdgeInsets.zero,
                    constraints: const BoxConstraints.tightFor(width: 34, height: 34),
                    visualDensity: VisualDensity.compact,
                    icon: Badge(
                      isLabelVisible: xmpp.totalUnread > 0,
                      label: Text('${xmpp.totalUnread}'),
                      child: const Icon(Icons.arrow_back_rounded, size: 20),
                    ),
                    onPressed: () => ref.read(xmppProvider.notifier).selectChat(null),
                  )
                else
                  Container(
                    padding: const EdgeInsets.all(6),
                    decoration: BoxDecoration(
                      color: cs.primary.withValues(alpha: 0.14),
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: Icon(Icons.chat_rounded, color: cs.primary, size: 18),
                  ),
                SizedBox(width: connected && xmpp.activeChatJid != null ? 4 : 8),
                Expanded(
                  child: Builder(
                    builder: (context) {
                      final activeJid = xmpp.activeChatJid;
                      final activeContact = activeJid != null ? xmpp.contacts[activeJid] : null;
                      final isMucChat = connected && activeJid != null && activeContact?.isMuc == true;
                      final roomMembers = isMucChat
                          ? (xmpp.mucMembersByRoom[activeJid.toLowerCase()] ?? const {})
                          : const <String, XmppMucMember>{};
                      final onlineMembers = roomMembers.values.where((m) => m.isOnline).length;
                      final subtitleText = connected && activeJid != null
                          ? (activeContact?.isTyping == true
                              ? context.tr('schreibt…', 'typing…')
                              : (isMucChat && roomMembers.isNotEmpty
                                  ? '$onlineMembers online • ${roomMembers.length} ${context.tr('Mitglieder', 'members')}'
                                  : activeJid))
                          : '${xmpp.status.label}${xmpp.config != null && connected ? " • ${xmpp.config!.bareJid}" : ""}';

                      final headerTitleColumn = Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 2, vertical: 4),
                        child: Column(
                          mainAxisAlignment: MainAxisAlignment.center,
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              connected && activeJid != null
                                  ? (activeContact?.displayName ?? activeJid)
                                  : 'XMPP Chat',
                              style: const TextStyle(fontWeight: FontWeight.w800, fontSize: 14),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                            Row(
                              children: [
                                Container(
                                  width: 7,
                                  height: 7,
                                  decoration: BoxDecoration(
                                    shape: BoxShape.circle,
                                    color: connected
                                        ? xmpp.ownPresence.color
                                        : xmpp.status == XmppConnectionStatus.error
                                            ? cs.error
                                            : Colors.grey,
                                  ),
                                ),
                                const SizedBox(width: 5),
                                Flexible(
                                  child: Text(
                                    subtitleText,
                                    style: Theme.of(context)
                                        .textTheme
                                        .labelSmall
                                        ?.copyWith(color: cs.onSurfaceVariant),
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                  ),
                                ),
                                if (isMucChat) ...[
                                  const SizedBox(width: 2),
                                  Icon(
                                    Icons.chevron_right_rounded,
                                    size: 14,
                                    color: cs.onSurfaceVariant,
                                  ),
                                ],
                              ],
                            ),
                          ],
                        ),
                      );

                      if (!isMucChat) return headerTitleColumn;
                      return Tooltip(
                        message: context.tr('Mitgliederliste anzeigen', 'Show member list'),
                        child: InkWell(
                          borderRadius: BorderRadius.circular(6),
                          onTap: () => _showMucMembersDialog(activeJid),
                          child: headerTitleColumn,
                        ),
                      );
                    },
                  ),
                ),
                if (connected) ...[
                  if (xmpp.activeChatJid != null &&
                      xmpp.loadingMamChats.contains(xmpp.activeChatJid))
                    const Padding(
                      padding: EdgeInsets.symmetric(horizontal: 6),
                      child: SizedBox(
                        width: 14,
                        height: 14,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      ),
                    ),
                  if (xmpp.activeChatJid != null && xmpp.omemoReady)
                    Builder(
                      builder: (context) {
                        final omemoOn = xmpp.omemoEnabledChats.contains(xmpp.activeChatJid);
                        return IconButton(
                          tooltip: omemoOn
                              ? context.tr(
                                  'OMEMO Ende-zu-Ende-Verschlüsselung aktiv (klicken zum Deaktivieren)',
                                  'OMEMO end-to-end encryption active (click to disable)',
                                )
                              : context.tr(
                                  'OMEMO Ende-zu-Ende-Verschlüsselung aktivieren',
                                  'Enable OMEMO end-to-end encryption',
                                ),
                          padding: EdgeInsets.zero,
                          constraints: const BoxConstraints.tightFor(width: 32, height: 32),
                          visualDensity: VisualDensity.compact,
                          icon: Icon(
                            omemoOn ? Icons.lock_rounded : Icons.lock_open_rounded,
                            size: 18,
                            color: omemoOn ? const Color(0xFF22C55E) : cs.onSurfaceVariant,
                          ),
                          onPressed: () => ref
                              .read(xmppProvider.notifier)
                              .toggleOmemoForChat(xmpp.activeChatJid!),
                        );
                      },
                    ),
                  if (xmpp.activeChatJid == null)
                    PopupMenuButton<XmppPresenceState>(
                      tooltip: context.tr('Status ändern', 'Change status'),
                      padding: EdgeInsets.zero,
                      style: IconButton.styleFrom(
                        minimumSize: const Size(32, 32),
                        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        padding: EdgeInsets.zero,
                      ),
                      icon: Icon(Icons.circle, size: 13, color: xmpp.ownPresence.color),
                      onSelected: (p) => ref.read(xmppProvider.notifier).setOwnPresence(p),
                      itemBuilder: (_) => XmppPresenceState.values
                          .map(
                            (p) => PopupMenuItem(
                              value: p,
                              child: Row(
                                children: [
                                  Icon(Icons.circle, size: 10, color: p.color),
                                  const SizedBox(width: 8),
                                  Text(p.label),
                                ],
                              ),
                            ),
                          )
                          .toList(),
                    ),
                  PopupMenuButton<String>(
                    tooltip: context.tr('XMPP Aktionen', 'XMPP actions'),
                    padding: EdgeInsets.zero,
                    style: IconButton.styleFrom(
                      minimumSize: const Size(32, 32),
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      padding: EdgeInsets.zero,
                    ),
                    icon: const Icon(Icons.more_vert_rounded, size: 19),
                    onSelected: (val) {
                      switch (val) {
                        case 'muc_members':
                          if (xmpp.activeChatJid != null) {
                            _showMucMembersDialog(xmpp.activeChatJid!);
                          }
                          break;
                        case 'sync_mam':
                          if (xmpp.activeChatJid != null &&
                              !xmpp.loadingMamChats.contains(xmpp.activeChatJid)) {
                            ref
                                .read(xmppProvider.notifier)
                                .syncLatestHistory(xmpp.activeChatJid!);
                          }
                          break;
                        case 'change_presence':
                          _showPresencePickerDialog();
                          break;
                        case 'leave_muc':
                          final muc = xmpp.contacts[xmpp.activeChatJid];
                          if (muc != null) _confirmLeaveMuc(muc);
                          break;
                        case 'add':
                          _addContactDialog();
                          break;
                        case 'muc':
                          _joinMucDialog();
                          break;
                        case 'sync_bookmarks':
                          ref.read(xmppProvider.notifier).syncBookmarks();
                          ScaffoldMessenger.of(context).showSnackBar(
                            SnackBar(
                              content: Text(
                                context.tr(
                                  'Synchronisiere gespeicherte Gruppenräume (Bookmarks)…',
                                  'Syncing saved group rooms (Bookmarks)…',
                                ),
                              ),
                            ),
                          );
                          break;
                        case 'omemo_keys':
                          _showOmemoKeysDialog(xmpp.activeChatJid);
                          break;
                        case 'toggle_read_receipts':
                          ref
                              .read(xmppProvider.notifier)
                              .setSendReadReceipts(!xmpp.sendReadReceipts);
                          break;
                        case 'diagnostics':
                          _showDiagnosticsDialog();
                          break;
                        case 'disconnect':
                          ref.read(xmppProvider.notifier).disconnect();
                          break;
                        case 'forget':
                          ref.read(xmppProvider.notifier).clearSavedCredentials();
                          break;
                      }
                    },
                    itemBuilder: (_) {
                      PopupMenuItem<String> menuEntry({
                        required String value,
                        required IconData icon,
                        required String label,
                        Color? iconColor,
                        Color? textColor,
                        double iconSize = 18,
                      }) =>
                          PopupMenuItem<String>(
                            value: value,
                            height: 40,
                            child: Row(
                              children: [
                                SizedBox(
                                  width: 22,
                                  child: Center(
                                    child: Icon(
                                      icon,
                                      size: iconSize,
                                      color: iconColor ?? cs.onSurfaceVariant,
                                    ),
                                  ),
                                ),
                                const SizedBox(width: 10),
                                Expanded(
                                  child: Text(
                                    label,
                                    style: TextStyle(
                                      fontSize: 13.5,
                                      color: textColor,
                                    ),
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                  ),
                                ),
                              ],
                            ),
                          );

                      final activeJid = xmpp.activeChatJid;
                      final isMucChat =
                          activeJid != null && xmpp.contacts[activeJid]?.isMuc == true;

                      // Inside an active chat: show focused chat-relevant actions only
                      if (activeJid != null) {
                        return [
                          if (isMucChat)
                            menuEntry(
                              value: 'muc_members',
                              icon: Icons.group_outlined,
                              label: context.tr('Mitgliederliste', 'Member list'),
                            ),
                          menuEntry(
                            value: 'omemo_keys',
                            icon: Icons.vpn_key_outlined,
                            label: context.tr('OMEMO-Schlüssel', 'OMEMO keys'),
                          ),
                          menuEntry(
                            value: 'sync_mam',
                            icon: Icons.sync_rounded,
                            label: context.tr('Verlauf synchronisieren', 'Sync history'),
                          ),
                          const PopupMenuDivider(height: 8),
                          menuEntry(
                            value: 'change_presence',
                            icon: Icons.circle,
                            iconSize: 11,
                            iconColor: xmpp.ownPresence.color,
                            label: '${context.tr('Status', 'Status')}: ${xmpp.ownPresence.label}',
                          ),
                          menuEntry(
                            value: 'toggle_read_receipts',
                            icon: xmpp.sendReadReceipts
                                ? Icons.check_box_rounded
                                : Icons.check_box_outline_blank_rounded,
                            iconColor: xmpp.sendReadReceipts ? cs.primary : cs.onSurfaceVariant,
                            label: context.tr(
                              'Lesebestätigungen senden',
                              'Send read receipts',
                            ),
                          ),
                          if (isMucChat) ...[
                            const PopupMenuDivider(height: 8),
                            menuEntry(
                              value: 'leave_muc',
                              icon: Icons.exit_to_app_rounded,
                              iconColor: cs.error,
                              textColor: cs.error,
                              label: context.tr('Gruppenraum verlassen', 'Leave group room'),
                            ),
                          ],
                        ];
                      }

                      // Contact list overview: contacts, rooms, privacy & account actions
                      return [
                        menuEntry(
                          value: 'add',
                          icon: Icons.person_add_alt_1_outlined,
                          label: context.tr('Kontakt hinzufügen', 'Add contact'),
                        ),
                        menuEntry(
                          value: 'muc',
                          icon: Icons.group_add_outlined,
                          label: context.tr('Gruppenraum beitreten', 'Join group room'),
                        ),
                        menuEntry(
                          value: 'sync_bookmarks',
                          icon: Icons.bookmarks_outlined,
                          label: context.tr('Bookmarks synchronisieren', 'Sync bookmarks'),
                        ),
                        const PopupMenuDivider(height: 8),
                        menuEntry(
                          value: 'omemo_keys',
                          icon: Icons.vpn_key_outlined,
                          label: context.tr('OMEMO-Schlüssel', 'OMEMO keys'),
                        ),
                        menuEntry(
                          value: 'toggle_read_receipts',
                          icon: xmpp.sendReadReceipts
                              ? Icons.check_box_rounded
                              : Icons.check_box_outline_blank_rounded,
                          iconColor: xmpp.sendReadReceipts ? cs.primary : cs.onSurfaceVariant,
                          label: context.tr(
                            'Lesebestätigungen senden',
                            'Send read receipts',
                          ),
                        ),
                        if (kDebugMode)
                          menuEntry(
                            value: 'diagnostics',
                            icon: Icons.bug_report_outlined,
                            label: context.tr('XMPP-Diagnose', 'XMPP diagnostics'),
                          ),
                        const PopupMenuDivider(height: 8),
                        menuEntry(
                          value: 'disconnect',
                          icon: Icons.link_off_rounded,
                          label: context.tr('Verbindung trennen', 'Disconnect'),
                        ),
                        menuEntry(
                          value: 'forget',
                          icon: Icons.delete_outline_rounded,
                          iconColor: cs.error,
                          textColor: cs.error,
                          label: context.tr('XMPP-Daten löschen', 'Clear XMPP data'),
                        ),
                      ];
                    },
                  ),
                ],
                IconButton(
                  tooltip: isMobilePlatform
                      ? context.tr('Chat schließen', 'Close chat')
                      : context.tr('Chat ausblenden (Strg+M)', 'Hide chat (Ctrl+M)'),
                  padding: EdgeInsets.zero,
                  constraints: const BoxConstraints.tightFor(width: 32, height: 32),
                  visualDensity: VisualDensity.compact,
                  icon: const Icon(Icons.close_rounded, size: 19),
                  onPressed: widget.onClose,
                ),
              ],
            ),
          ),

          // Body
          Expanded(
            child: !connected
                ? _buildLoginForm(context, xmpp)
                : xmpp.activeChatJid == null
                    ? _buildRosterView(context, xmpp)
                    : _buildChatView(context, xmpp, xmpp.activeChatJid!),
          ),
        ],
      ),
    );
  }

  Widget _buildLoginForm(BuildContext context, XmppState xmpp) {
    final cs = Theme.of(context).colorScheme;
    final busy = xmpp.status == XmppConnectionStatus.connecting ||
        xmpp.status == XmppConnectionStatus.authenticating;

    return SingleChildScrollView(
      padding: const EdgeInsets.all(18),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Container(
            padding: const EdgeInsets.all(14),
            decoration: BoxDecoration(
              color: cs.primary.withValues(alpha: 0.08),
              borderRadius: BorderRadius.circular(14),
              border: Border.all(color: cs.primary.withValues(alpha: 0.25)),
            ),
            child: Row(
              children: [
                Icon(Icons.bolt_rounded, color: cs.primary),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    context.tr(
                      'Einfach JID & Passwort eingeben – Server & Port werden automatisch per DNS-SRV ermittelt.',
                      'Simply enter your JID & password – server & port are detected automatically via DNS-SRV.',
                    ),
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 16),
          TextField(
            controller: _jidCtrl,
            decoration: InputDecoration(
              labelText: context.tr('XMPP-Adresse (JID)', 'XMPP address (JID)'),
              hintText: 'name@server.tld',
              prefixIcon: const Icon(Icons.alternate_email_rounded),
              isDense: true,
            ),
          ),
          const SizedBox(height: 12),
          TextField(
            controller: _passCtrl,
            obscureText: _obscurePass,
            decoration: InputDecoration(
              labelText: context.tr('Passwort', 'Password'),
              prefixIcon: const Icon(Icons.lock_outline_rounded),
              isDense: true,
              suffixIcon: IconButton(
                icon: Icon(_obscurePass ? Icons.visibility_outlined : Icons.visibility_off_outlined),
                onPressed: () => setState(() => _obscurePass = !_obscurePass),
              ),
            ),
            onSubmitted: (_) => _connect(),
          ),
          const SizedBox(height: 8),
          TextButton.icon(
            style: TextButton.styleFrom(alignment: Alignment.centerLeft),
            onPressed: () => setState(() => _showAdvanced = !_showAdvanced),
            icon: Icon(_showAdvanced ? Icons.expand_less : Icons.expand_more, size: 18),
            label: Text(
              context.tr(
                'Erweiterte Server-Einstellungen (optional)',
                'Advanced server settings (optional)',
              ),
            ),
          ),
          if (_showAdvanced) ...[
            const SizedBox(height: 6),
            Row(
              children: [
                Expanded(
                  flex: 2,
                  child: TextField(
                    controller: _hostCtrl,
                    decoration: const InputDecoration(
                      labelText: 'Host (optional)',
                      hintText: 'Auto / DNS-SRV',
                      isDense: true,
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: TextField(
                    controller: _portCtrl,
                    keyboardType: TextInputType.number,
                    decoration: const InputDecoration(
                      labelText: 'Port',
                      isDense: true,
                    ),
                  ),
                ),
              ],
            ),
            CheckboxListTile(
              contentPadding: EdgeInsets.zero,
              dense: true,
              value: _useDirectTls,
              title: Text(
                context.tr(
                  'Direktes TLS (Port 5223 statt STARTTLS)',
                  'Direct TLS (port 5223 instead of STARTTLS)',
                ),
              ),
              onChanged: (v) {
                setState(() {
                  _useDirectTls = v ?? false;
                  if (_useDirectTls && _portCtrl.text == '5222') {
                    _portCtrl.text = '5223';
                  } else if (!_useDirectTls && _portCtrl.text == '5223') {
                    _portCtrl.text = '5222';
                  }
                });
              },
            ),
            CheckboxListTile(
              contentPadding: EdgeInsets.zero,
              dense: true,
              value: _allowSelfSigned,
              title: Text(
                context.tr(
                  'Selbstsigniertes Zertifikat akzeptieren',
                  'Accept self-signed certificate',
                ),
              ),
              onChanged: (v) => setState(() => _allowSelfSigned = v ?? false),
            ),
          ],
          const SizedBox(height: 14),
          FilledButton.icon(
            onPressed: busy ? null : _connect,
            icon: busy
                ? const SizedBox(
                    width: 16,
                    height: 16,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : const Icon(Icons.login_rounded, size: 18),
            label: Text(
              busy ? xmpp.status.label : context.tr('Mit XMPP verbinden', 'Connect to XMPP'),
            ),
          ),
          if (xmpp.error != null) ...[
            const SizedBox(height: 12),
            Container(
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: cs.errorContainer,
                borderRadius: BorderRadius.circular(10),
              ),
              child: Text(
                xmpp.error!,
                style: TextStyle(color: cs.onErrorContainer, fontSize: 12.5),
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildRosterView(BuildContext context, XmppState xmpp) {
    final cs = Theme.of(context).colorScheme;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final draftAccent = isDark ? const Color(0xFFF59E0B) : const Color(0xFFB45309);
    final ownBareJid = xmpp.config?.bareJid ?? '';
    final contacts = xmpp.sortedContacts;

    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 10, 12, 6),
          child: Row(
            children: [
              Expanded(
                child: OutlinedButton.icon(
                  onPressed: _addContactDialog,
                  icon: const Icon(Icons.person_add_alt_1_outlined, size: 16),
                  label: Text(context.tr('Kontakt', 'Contact')),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: OutlinedButton.icon(
                  onPressed: _joinMucDialog,
                  icon: const Icon(Icons.groups_outlined, size: 16),
                  label: Text(context.tr('Raum (MUC)', 'Room (MUC)')),
                ),
              ),
            ],
          ),
        ),
        if (xmpp.pendingSubscriptions.isNotEmpty)
          for (final sub in xmpp.pendingSubscriptions)
            Container(
              margin: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: cs.primary.withValues(alpha: 0.1),
                borderRadius: BorderRadius.circular(10),
              ),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      context.tr('$sub möchte chatten', '$sub wants to chat'),
                      style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600),
                    ),
                  ),
                  TextButton(
                    onPressed: () => ref.read(xmppProvider.notifier).acceptSubscription(sub),
                    child: const Text('OK'),
                  ),
                  IconButton(
                    icon: const Icon(Icons.close, size: 16),
                    onPressed: () => ref.read(xmppProvider.notifier).dismissSubscription(sub),
                  ),
                ],
              ),
            ),
        Expanded(
          child: contacts.isEmpty
              ? Center(
                  child: Padding(
                    padding: const EdgeInsets.all(24),
                    child: Text(
                      context.tr(
                        'Noch keine XMPP-Kontakte im Roster.\nFüge oben einen Kontakt hinzu oder tritt einem Gruppenraum bei.',
                        'No XMPP contacts in roster yet.\nAdd a contact above or join a group room.',
                      ),
                      textAlign: TextAlign.center,
                      style: TextStyle(color: cs.onSurfaceVariant, fontSize: 13),
                    ),
                  ),
                )
              : ListView.separated(
                  padding: const EdgeInsets.all(10),
                  itemCount: contacts.length,
                  separatorBuilder: (_, _) => const SizedBox(height: 6),
                  itemBuilder: (context, idx) {
                    final c = contacts[idx];
                    return Material(
                      color: Theme.of(context).cardTheme.color,
                      borderRadius: BorderRadius.circular(12),
                      child: InkWell(
                        borderRadius: BorderRadius.circular(12),
                        onTap: () => ref.read(xmppProvider.notifier).selectChat(c.bareJid),
                        child: Container(
                          padding: const EdgeInsets.all(10),
                          decoration: BoxDecoration(
                            borderRadius: BorderRadius.circular(12),
                            border: Border.all(
                              color: cs.outlineVariant.withValues(alpha: 0.55),
                            ),
                          ),
                          child: Row(
                            children: [
                              Stack(
                                children: [
                                  Builder(
                                    builder: (_) {
                                      final avatarPath = xmpp.avatarPathsByJid[c.bareJid];
                                      final hasFile = avatarPath != null &&
                                          avatarPath.isNotEmpty &&
                                          File(avatarPath).existsSync();
                                      return CircleAvatar(
                                        radius: 19,
                                        backgroundColor: cs.primary.withValues(alpha: 0.15),
                                        backgroundImage:
                                            hasFile ? FileImage(File(avatarPath)) : null,
                                        child: hasFile
                                            ? null
                                            : Icon(
                                                c.isMuc ? Icons.tag_rounded : Icons.person_rounded,
                                                size: 19,
                                                color: cs.primary,
                                              ),
                                      );
                                    },
                                  ),
                                  Positioned(
                                    right: 0,
                                    bottom: 0,
                                    child: Container(
                                      width: 11,
                                      height: 11,
                                      decoration: BoxDecoration(
                                        shape: BoxShape.circle,
                                        color: c.presence.color,
                                        border: Border.all(
                                          color: Theme.of(context).cardTheme.color ?? cs.surface,
                                          width: 2,
                                        ),
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                              const SizedBox(width: 10),
                              Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Text(
                                      c.displayName,
                                      style: const TextStyle(
                                        fontWeight: FontWeight.w700,
                                        fontSize: 13.5,
                                      ),
                                      overflow: TextOverflow.ellipsis,
                                    ),
                                    Consumer(
                                      builder: (context, itemRef, _) {
                                        final draftKey = ownBareJid.isNotEmpty
                                            ? ConversationDraftsNotifier.xmppKey(
                                                ownBareJid,
                                                c.bareJid,
                                              )
                                            : '';
                                        final rawDraft = draftKey.isNotEmpty
                                            ? itemRef.watch(
                                                conversationDraftsProvider.select(
                                                  (map) => map[draftKey] ?? '',
                                                ),
                                              )
                                            : '';
                                        if (!c.isTyping && rawDraft.trim().isNotEmpty) {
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
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: TextStyle(
                                              fontSize: 11.5,
                                              color: cs.onSurfaceVariant,
                                            ),
                                          );
                                        }
                                        return Text(
                                          c.isTyping
                                              ? context.tr('schreibt…', 'typing…')
                                              : (c.lastMessage.isNotEmpty
                                                  ? c.lastMessage
                                                  : (c.statusText.isNotEmpty
                                                      ? c.statusText
                                                      : c.bareJid)),
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: TextStyle(
                                            fontSize: 11.5,
                                            color: c.isTyping ? cs.primary : cs.onSurfaceVariant,
                                          ),
                                        );
                                      },
                                    ),
                                  ],
                                ),
                              ),
                              if (c.unreadCount > 0)
                                Container(
                                  padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                                  decoration: BoxDecoration(
                                    color: cs.primary,
                                    borderRadius: BorderRadius.circular(10),
                                  ),
                                  child: Text(
                                    '${c.unreadCount}',
                                    style: TextStyle(
                                      color: cs.onPrimary,
                                      fontSize: 10.5,
                                      fontWeight: FontWeight.bold,
                                    ),
                                  ),
                                ),
                              PopupMenuButton<String>(
                                tooltip: c.isMuc
                                    ? context.tr('Raum-Optionen', 'Room options')
                                    : context.tr('Kontakt-Optionen', 'Contact options'),
                                padding: EdgeInsets.zero,
                                iconSize: 18,
                                icon: Icon(Icons.more_vert_rounded,
                                    size: 18, color: cs.onSurfaceVariant),
                                onSelected: (val) {
                                  if (val == 'leave') _confirmLeaveMuc(c);
                                  if (val == 'clear') {
                                    ref.read(xmppProvider.notifier).clearChatHistory(c.bareJid);
                                  }
                                  if (val == 'remove') _confirmRemoveContact(c);
                                },
                                itemBuilder: (_) => [
                                  if (c.isMuc)
                                    PopupMenuItem(
                                      value: 'leave',
                                      child: Row(
                                        children: [
                                          Icon(Icons.exit_to_app_rounded,
                                              size: 17, color: cs.error),
                                          const SizedBox(width: 8),
                                          Text(
                                            context.tr('Raum verlassen', 'Leave room'),
                                            style: TextStyle(color: cs.error),
                                          ),
                                        ],
                                      ),
                                    ),
                                  PopupMenuItem(
                                    value: 'clear',
                                    child: Row(
                                      children: [
                                        const Icon(Icons.cleaning_services_outlined, size: 17),
                                        const SizedBox(width: 8),
                                        Text(context.tr('Verlauf leeren', 'Clear history')),
                                      ],
                                    ),
                                  ),
                                  if (!c.isMuc)
                                    PopupMenuItem(
                                      value: 'remove',
                                      child: Row(
                                        children: [
                                          Icon(Icons.person_remove_outlined,
                                              size: 17, color: cs.error),
                                          const SizedBox(width: 8),
                                          Text(
                                            context.tr('Kontakt entfernen', 'Remove contact'),
                                            style: TextStyle(color: cs.error),
                                          ),
                                        ],
                                      ),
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
      ],
    );
  }

  Widget _buildChatView(BuildContext context, XmppState xmpp, String chatJid) {
    final cs = Theme.of(context).colorScheme;
    final msgs = xmpp.messagesByChat[chatJid] ?? const <XmppChatMessage>[];
    final isLoadingMam = xmpp.loadingMamChats.contains(chatJid);
    final mamComplete = xmpp.mamCompleteChats.contains(chatJid);
    final showTopLoaderRow = xmpp.status == XmppConnectionStatus.connected &&
        (isLoadingMam || !mamComplete);

    final isOmemoActive = xmpp.omemoEnabledChats.contains(chatJid);
    final isGroupchat = xmpp.contacts[chatJid]?.isMuc ?? false;

    // Precompute XEP-0333 read markers mapped to each reader's LATEST reached message index
    final chatReadMarkers = xmpp.readMarkersByChat[chatJid] ?? const <String, XmppReadMarker>{};
    final readersByMsgIdx = <int, List<XmppReadMarker>>{};
    int peerLastReadIdx = -1;
    DateTime? peerLastReadAt;
    for (final marker in chatReadMarkers.values) {
      final targetIdx = msgs.lastIndexWhere((m) => m.matchesId(marker.messageId));
      if (targetIdx < 0) continue;
      if (isGroupchat) {
        (readersByMsgIdx[targetIdx] ??= []).add(marker);
      } else if (targetIdx >= peerLastReadIdx) {
        peerLastReadIdx = targetIdx;
        peerLastReadAt = marker.timestamp;
      }
    }
    for (final list in readersByMsgIdx.values) {
      list.sort((a, b) => a.readerName.toLowerCase().compareTo(b.readerName.toLowerCase()));
    }

    final chatReactions =
        xmpp.reactionsByChat[chatJid] ?? const <String, Map<String, XmppReactionEntry>>{};
    final ownActorId = (xmpp.config?.bareJid.toLowerCase().isNotEmpty == true)
        ? xmpp.config!.bareJid.toLowerCase()
        : (xmpp.contacts[chatJid]?.mucNick.toLowerCase() ?? '');

    Future<void> sendNow() async {
      final text = _msgCtrl.text.trim();
      if (text.isEmpty) return;
      final messenger = ScaffoldMessenger.of(context);
      final draftKey = _xmppDraftKeyFor(chatJid);
      final editTarget = _editingMessage;
      final replyTarget = _replyingTo;
      setState(() {
        _editingMessage = null;
        _replyingTo = null;
      });
      _setMsgTextSilently('');
      if (editTarget == null && draftKey != null) {
        _draftsNotifier.clearDraft(draftKey);
      }
      final err = await ref.read(xmppProvider.notifier).sendMessage(
            chatJid,
            text,
            replyTo: replyTarget,
            editMessageId: editTarget?.id,
          );
      if (err != null && mounted) {
        setState(() {
          _editingMessage = editTarget;
          _replyingTo = replyTarget;
        });
        _setMsgTextSilently(text);
        if (editTarget == null && draftKey != null) {
          _draftsNotifier.setDraft(draftKey, text, immediate: true);
        }
        messenger.showSnackBar(SnackBar(content: Text(err)));
      } else {
        if (editTarget != null && draftKey != null) {
          final restored = ref.read(conversationDraftsProvider)[draftKey] ?? '';
          if (restored.isNotEmpty) _setMsgTextSilently(restored);
        }
        _scrollToBottom();
      }
    }

    String dayLabel(DateTime dt) {
      final local = dt.toLocal();
      final now = DateTime.now();
      final today = DateTime(now.year, now.month, now.day);
      final msgDay = DateTime(local.year, local.month, local.day);
      final diff = today.difference(msgDay).inDays;
      if (diff == 0) return context.tr('Heute', 'Today');
      if (diff == 1) return context.tr('Gestern', 'Yesterday');
      return DateFormat('dd.MM.yyyy').format(local);
    }

    // Collect all inline image URLs in this chat so tapping any thumbnail opens
    // a swipeable Lightbox across all shared images in the conversation.
    final chatImageItems = <LightboxItem>[];
    for (final msg in msgs) {
      if (msg.isOmemoUndecryptable) continue;
      for (final match in _imageUrlRegex.allMatches(msg.body)) {
        final u = match.group(0);
        if (u != null && u.isNotEmpty) {
          chatImageItems.add(
            LightboxItem(
              url: u,
              thumbUrl: u,
              title: msg.isOutgoing
                  ? context.tr('Ich', 'Me')
                  : (msg.senderName.isNotEmpty ? msg.senderName : chatJid),
              openExternalUrl: u,
            ),
          );
        }
      }
    }

    return FileDropZone(
      enabled: xmpp.status == XmppConnectionStatus.connected && !_uploadingFile,
      overlayText: context.tr(
        'Bild oder Datei hier ablegen zum Senden (XEP-0363)',
        'Drop image or file here to send (XEP-0363)',
      ),
      onFilesDropped: (files) => _uploadAndSendFiles(chatJid, files),
      child: Column(
        children: [
          Expanded(
            child: Stack(
              children: [
                msgs.isEmpty
                    ? Center(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      if (isLoadingMam) ...[
                        const SizedBox(
                          width: 22,
                          height: 22,
                          child: CircularProgressIndicator(strokeWidth: 2.2),
                        ),
                        const SizedBox(height: 10),
                        Text(
                          context.tr(
                            'Lade Verlauf vom XMPP-Server (MAM)…',
                            'Loading history from XMPP server (MAM)…',
                          ),
                          style: TextStyle(color: cs.onSurfaceVariant, fontSize: 12.5),
                        ),
                      ] else ...[
                        Text(
                          context.tr(
                            'Noch keine Nachrichten mit $chatJid.',
                            'No messages with $chatJid yet.',
                          ),
                          style: TextStyle(color: cs.onSurfaceVariant, fontSize: 12.5),
                          textAlign: TextAlign.center,
                        ),
                        if (xmpp.status == XmppConnectionStatus.connected && !mamComplete) ...[
                          const SizedBox(height: 10),
                          OutlinedButton.icon(
                            onPressed: () =>
                                ref.read(xmppProvider.notifier).loadOlderHistory(chatJid),
                            icon: const Icon(Icons.history_rounded, size: 16),
                            label: Text(
                              context.tr('Verlauf vom Server laden', 'Load history from server'),
                            ),
                          ),
                        ],
                      ],
                    ],
                  ),
                )
              : ListView.builder(
                  key: ValueKey('xmpp_chat_$chatJid'),
                  controller: _chatScrollCtrl,
                  reverse: true,
                  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                  itemCount: msgs.length + (showTopLoaderRow ? 1 : 0),
                  itemBuilder: (context, rawIdx) {
                    if (showTopLoaderRow && rawIdx == msgs.length) {
                      return Padding(
                        padding: const EdgeInsets.only(bottom: 10),
                        child: Center(
                          child: isLoadingMam
                              ? Container(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 12,
                                    vertical: 6,
                                  ),
                                  decoration: BoxDecoration(
                                    color: cs.surfaceContainerHighest.withValues(alpha: 0.7),
                                    borderRadius: BorderRadius.circular(14),
                                  ),
                                  child: Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      const SizedBox(
                                        width: 13,
                                        height: 13,
                                        child: CircularProgressIndicator(strokeWidth: 2),
                                      ),
                                      const SizedBox(width: 8),
                                      Text(
                                        context.tr(
                                          'Lade ältere Nachrichten…',
                                          'Loading older messages…',
                                        ),
                                        style: TextStyle(
                                          fontSize: 11.5,
                                          color: cs.onSurfaceVariant,
                                        ),
                                      ),
                                    ],
                                  ),
                                )
                              : TextButton.icon(
                                  style: TextButton.styleFrom(
                                    visualDensity: VisualDensity.compact,
                                  ),
                                  onPressed: () =>
                                      ref.read(xmppProvider.notifier).loadOlderHistory(chatJid),
                                  icon: const Icon(Icons.history_rounded, size: 15),
                                  label: Text(
                                    context.tr(
                                      'Ältere Nachrichten laden',
                                      'Load older messages',
                                    ),
                                    style: const TextStyle(fontSize: 12),
                                  ),
                                ),
                        ),
                      );
                    }

                    final idx = msgs.length - 1 - rawIdx;
                    final m = msgs[idx];
                    final prevDay = idx > 0
                        ? DateFormat('yyyy-MM-dd').format(msgs[idx - 1].timestamp.toLocal())
                        : null;
                    final curDay = DateFormat('yyyy-MM-dd').format(m.timestamp.toLocal());
                    final showDayDivider = prevDay != curDay;
                    final mucReaders = isGroupchat ? (readersByMsgIdx[idx] ?? const <XmppReadMarker>[]) : const <XmppReadMarker>[];
                    final isReadByPeer = !isGroupchat && m.isOutgoing && peerLastReadIdx >= idx;

                    // Resolve XEP-0461 reply target message (if present in loaded window)
                    XmppChatMessage? quotedTarget;
                    if (m.replyToId != null && m.replyToId!.isNotEmpty) {
                      for (final cand in msgs) {
                        if (cand.matchesId(m.replyToId!)) {
                          quotedTarget = cand;
                          break;
                        }
                      }
                    }

                    // Aggregate XEP-0444 reactions across both id and stanzaId
                    final reactionReactors = <String, List<({String id, String name})>>{};
                    final myReactedEmojis = <String>{};
                    final seenSenderKeys = <String>{};
                    for (final key in {m.id, ?m.stanzaId}) {
                      final bySender = chatReactions[key];
                      if (bySender == null) continue;
                      for (final entry in bySender.entries) {
                        if (!seenSenderKeys.add(entry.key)) continue;
                        final isMine = entry.key == ownActorId;
                        for (final emoji in entry.value.emojis) {
                          (reactionReactors[emoji] ??= []).add(
                            (id: entry.value.senderId, name: entry.value.senderName),
                          );
                          if (isMine) myReactedEmojis.add(emoji);
                        }
                      }
                    }

                    final canInteract = !m.retracted && !m.isOmemoUndecryptable;

                    return Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        if (showDayDivider)
                          Center(
                            child: Padding(
                              padding: const EdgeInsets.symmetric(vertical: 8),
                              child: Container(
                                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 3),
                                decoration: BoxDecoration(
                                  color: cs.surfaceContainerHighest.withValues(alpha: 0.75),
                                  borderRadius: BorderRadius.circular(10),
                                ),
                                child: Text(
                                  dayLabel(m.timestamp),
                                  style: TextStyle(
                                    fontSize: 10.5,
                                    fontWeight: FontWeight.w600,
                                    color: cs.onSurfaceVariant,
                                  ),
                                ),
                              ),
                            ),
                          ),
                        Align(
                          alignment: m.isOutgoing ? Alignment.centerRight : Alignment.centerLeft,
                          child: GestureDetector(
                            onLongPress: canInteract ? () => _showMessageActions(chatJid, m) : null,
                            onSecondaryTapUp:
                                canInteract ? (_) => _showMessageActions(chatJid, m) : null,
                            child: Container(
                              constraints: const BoxConstraints(maxWidth: 292),
                              margin: const EdgeInsets.symmetric(vertical: 3),
                              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                              decoration: BoxDecoration(
                                color: m.retracted
                                    ? cs.surfaceContainerHighest.withValues(alpha: 0.45)
                                    : (m.isOutgoing
                                        ? cs.primary
                                        : Theme.of(context).cardTheme.color),
                                borderRadius: BorderRadius.only(
                                  topLeft: const Radius.circular(14),
                                  topRight: const Radius.circular(14),
                                  bottomLeft: Radius.circular(m.isOutgoing ? 14 : 4),
                                  bottomRight: Radius.circular(m.isOutgoing ? 4 : 14),
                                ),
                                border: (m.isOutgoing && !m.retracted)
                                    ? null
                                    : Border.all(color: cs.outlineVariant.withValues(alpha: 0.7)),
                              ),
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  if (m.isGroupchat && !m.isOutgoing)
                                    Padding(
                                      padding: const EdgeInsets.only(bottom: 2),
                                      child: Text(
                                        m.senderName,
                                        style: TextStyle(
                                          fontSize: 11,
                                          fontWeight: FontWeight.w700,
                                          color: _colorForReader(m.senderName),
                                        ),
                                      ),
                                    ),
                                  if (m.replyToId != null && !m.retracted)
                                    _buildReplyQuoteBox(
                                      context,
                                      quotedTarget: quotedTarget,
                                      fallbackJid: m.replyToJid,
                                      isOutgoing: m.isOutgoing,
                                      cs: cs,
                                    ),
                                  _buildMessageBody(
                                    context,
                                    m,
                                    cs: cs,
                                    chatImageItems: chatImageItems,
                                  ),
                                  const SizedBox(height: 3),
                                  Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      if (m.isEncrypted && !m.retracted) ...[
                                        Icon(
                                          m.isOmemoUndecryptable
                                              ? Icons.lock_outline_rounded
                                              : Icons.lock_rounded,
                                          size: 11,
                                          color: m.isOutgoing
                                              ? cs.onPrimary.withValues(alpha: 0.85)
                                              : (m.isOmemoUndecryptable
                                                  ? cs.onSurfaceVariant
                                                  : const Color(0xFF22C55E)),
                                        ),
                                        const SizedBox(width: 4),
                                      ],
                                      Text(
                                        DateFormat('HH:mm').format(m.timestamp.toLocal()),
                                        style: TextStyle(
                                          fontSize: 10,
                                          color: (m.isOutgoing && !m.retracted)
                                              ? cs.onPrimary.withValues(alpha: 0.75)
                                              : cs.onSurfaceVariant,
                                        ),
                                      ),
                                      if (m.edited && !m.retracted) ...[
                                        const SizedBox(width: 4),
                                        Text(
                                          context.tr('• bearbeitet', '• edited'),
                                          style: TextStyle(
                                            fontSize: 9.5,
                                            fontStyle: FontStyle.italic,
                                            color: m.isOutgoing
                                                ? cs.onPrimary.withValues(alpha: 0.75)
                                                : cs.onSurfaceVariant,
                                          ),
                                        ),
                                      ],
                                      if (m.isOutgoing && !m.isGroupchat && !m.retracted) ...[
                                        const SizedBox(width: 4),
                                        Tooltip(
                                          message: isReadByPeer
                                              ? (peerLastReadAt != null
                                                  ? context.tr(
                                                      'Gelesen (${DateFormat('HH:mm').format(peerLastReadAt.toLocal())})',
                                                      'Read (${DateFormat('HH:mm').format(peerLastReadAt.toLocal())})',
                                                    )
                                                  : context.tr('Gelesen', 'Read'))
                                              : (m.delivered
                                                  ? context.tr('Zugestellt', 'Delivered')
                                                  : context.tr('Gesendet', 'Sent')),
                                          child: Icon(
                                            (isReadByPeer || m.delivered)
                                                ? Icons.done_all_rounded
                                                : Icons.done_rounded,
                                            size: 13.5,
                                            color: isReadByPeer
                                                ? const Color(0xFF22C55E)
                                                : cs.onPrimary.withValues(alpha: 0.82),
                                          ),
                                        ),
                                      ],
                                      if (canInteract) ...[
                                        const SizedBox(width: 6),
                                        InkWell(
                                          borderRadius: BorderRadius.circular(6),
                                          onTap: () => _showMessageActions(chatJid, m),
                                          child: Padding(
                                            padding: const EdgeInsets.symmetric(horizontal: 2),
                                            child: Icon(
                                              Icons.more_horiz_rounded,
                                              size: 14,
                                              color: m.isOutgoing
                                                  ? cs.onPrimary.withValues(alpha: 0.72)
                                                  : cs.onSurfaceVariant.withValues(alpha: 0.72),
                                            ),
                                          ),
                                        ),
                                      ],
                                    ],
                                  ),
                                ],
                              ),
                            ),
                          ),
                        ),
                        if (reactionReactors.isNotEmpty && !m.retracted)
                          Align(
                            alignment: m.isOutgoing ? Alignment.centerRight : Alignment.centerLeft,
                            child: Padding(
                              padding: const EdgeInsets.only(bottom: 3),
                              child: _buildReactionChips(
                                context,
                                chatJid: chatJid,
                                message: m,
                                reactionReactors: reactionReactors,
                                myReactedEmojis: myReactedEmojis,
                                avatarPathsByJid: xmpp.avatarPathsByJid,
                                roomMembers: xmpp.mucMembersByRoom[chatJid] ?? const {},
                                cs: cs,
                              ),
                            ),
                          ),
                        if (mucReaders.isNotEmpty)
                          Align(
                            alignment: Alignment.centerRight,
                            child: Padding(
                              padding: const EdgeInsets.only(top: 1, bottom: 4),
                              child: _buildMucReadMarkersRow(
                                context,
                                readers: mucReaders,
                                avatarPathsByJid: xmpp.avatarPathsByJid,
                                roomMembers: xmpp.mucMembersByRoom[chatJid] ?? const {},
                                cs: cs,
                              ),
                            ),
                          ),
                      ],
                    );
                  },
                ),
                if (_showScrollToBottom && msgs.isNotEmpty)
                  Positioned(
                    right: 12,
                    bottom: 10,
                    child: Material(
                      elevation: 4,
                      shadowColor: Colors.black.withValues(alpha: 0.35),
                      color: cs.primary,
                      borderRadius: BorderRadius.circular(20),
                      child: InkWell(
                        borderRadius: BorderRadius.circular(20),
                        onTap: () => _scrollToBottom(animate: true),
                        child: Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(
                                Icons.keyboard_arrow_down_rounded,
                                size: 17,
                                color: cs.onPrimary,
                              ),
                              const SizedBox(width: 2),
                              Text(
                                context.tr('Neueste', 'Latest'),
                                style: TextStyle(
                                  color: cs.onPrimary,
                                  fontSize: 11.5,
                                  fontWeight: FontWeight.w700,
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
          if (_editingMessage != null || _replyingTo != null)
            Container(
              padding: const EdgeInsets.fromLTRB(10, 6, 6, 6),
              decoration: BoxDecoration(
                color: cs.surfaceContainerHighest.withValues(alpha: 0.55),
                border: Border(
                  top: BorderSide(color: cs.outlineVariant.withValues(alpha: 0.6)),
                  left: BorderSide(color: cs.primary, width: 3),
                ),
              ),
              child: Row(
                children: [
                  Icon(
                    _editingMessage != null ? Icons.edit_rounded : Icons.reply_rounded,
                    size: 15,
                    color: cs.primary,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          _editingMessage != null
                              ? context.tr('Nachricht bearbeiten', 'Edit message')
                              : context.tr(
                                  'Antwort an ${_replyingTo!.isOutgoing ? "dich" : _replyingTo!.senderName}',
                                  'Replying to ${_replyingTo!.isOutgoing ? "you" : _replyingTo!.senderName}',
                                ),
                          style: TextStyle(
                            fontSize: 11,
                            fontWeight: FontWeight.w700,
                            color: cs.primary,
                          ),
                        ),
                        Text(
                          (_editingMessage ?? _replyingTo)!.body.replaceAll('\n', ' '),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(fontSize: 11.5, color: cs.onSurfaceVariant),
                        ),
                      ],
                    ),
                  ),
                  IconButton(
                    tooltip: context.tr('Abbrechen (Esc)', 'Cancel (Esc)'),
                    visualDensity: VisualDensity.compact,
                    icon: const Icon(Icons.close_rounded, size: 17),
                    onPressed: _cancelReplyOrEdit,
                  ),
                ],
              ),
            ),
          Container(
            padding: const EdgeInsets.fromLTRB(8, 8, 8, 10),
            decoration: BoxDecoration(
              color: Theme.of(context).cardTheme.color,
              border: Border(top: BorderSide(color: cs.outlineVariant.withValues(alpha: 0.6))),
            ),
            child: SafeArea(
              top: false,
              child: RepaintBoundary(
                child: ComposerInputCard(
                  textField: TextField(
                    controller: _msgCtrl,
                    focusNode: _msgFocusNode,
                    minLines: 1,
                    maxLines: 4,
                    cursorOpacityAnimates: false,
                    textInputAction: TextInputAction.send,
                    spellCheckConfiguration: RarounicSpellCheck.configuration(
                    context,
                    enabled: ref.watch(spellCheckEnabledProvider),
                  ),
                  contextMenuBuilder: RarounicSpellCheck.contextMenuBuilder,
                  onChanged: (v) {
                    ref.read(xmppProvider.notifier).sendTypingState(chatJid, v.isNotEmpty);
                    _typingTimer?.cancel();
                    _typingTimer = Timer(const Duration(seconds: 4), () {
                      ref.read(xmppProvider.notifier).sendTypingState(chatJid, false);
                    });
                  },
                  onSubmitted: (_) => sendNow(),
                  decoration: ComposerInputCard.inputDecoration(
                    hintText: _editingMessage != null
                        ? context.tr('Korrigierten Text eingeben…', 'Enter edited message…')
                        : (isOmemoActive
                            ? context.tr(
                                'OMEMO-verschlüsselte Nachricht…',
                                'OMEMO encrypted message…',
                              )
                            : context.tr('XMPP-Nachricht…', 'XMPP message…')),
                    prefixIcon: isOmemoActive
                        ? const Icon(Icons.lock_rounded, size: 16, color: Color(0xFF22C55E))
                        : null,
                  ),
                ),
                leadingActions: [
                  IconButton(
                    tooltip: isOmemoActive
                        ? context.tr(
                            'Verschlüsseltes Bild oder Datei senden (XEP-0454)',
                            'Send encrypted image or file (XEP-0454)',
                          )
                        : context.tr(
                            'Bild oder Datei senden (XEP-0363)',
                            'Send image or file (XEP-0363)',
                          ),
                    visualDensity: VisualDensity.compact,
                    onPressed: (_uploadingFile || xmpp.status != XmppConnectionStatus.connected)
                        ? null
                        : () => _pickAndUploadFile(chatJid),
                    icon: _uploadingFile
                        ? const SizedBox(
                            width: 17,
                            height: 17,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : const Icon(Icons.attach_file_rounded, size: 20),
                  ),
                  IconButton(
                    tooltip: context.tr('Emoji einfügen', 'Insert emoji'),
                    visualDensity: VisualDensity.compact,
                    onPressed: () async {
                      final picked = await showEmojiPicker(
                        context,
                        includeCustomServerEmojis: false,
                      );
                      if (picked != null && mounted) {
                        insertEmojiAtCursor(_msgCtrl, picked);
                      }
                    },
                    icon: const Icon(Icons.emoji_emotions_outlined, size: 20),
                  ),
                ],
                trailingAction: IconButton.filled(
                  style: IconButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                    minimumSize: const Size(34, 34),
                    padding: EdgeInsets.zero,
                  ),
                  tooltip: _editingMessage != null
                      ? context.tr('Änderung senden', 'Save edit')
                      : context.tr('Senden', 'Send'),
                  onPressed: sendNow,
                  icon: Icon(
                    _editingMessage != null ? Icons.check_rounded : Icons.send_rounded,
                    size: 17,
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

  Future<void> _showMessageActions(String chatJid, XmppChatMessage m) async {
    final cs = Theme.of(context).colorScheme;
    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        insetPadding: responsiveDialogInsetPadding(ctx),
        contentPadding: const EdgeInsets.fromLTRB(14, 14, 14, 10),
        content: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 320),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              // XEP-0444 quick-react strip + full emoji picker button
              Wrap(
                alignment: WrapAlignment.spaceEvenly,
                spacing: 4,
                children: [
                  for (final emoji in _quickReactions)
                    InkWell(
                      borderRadius: BorderRadius.circular(18),
                      onTap: () {
                        Navigator.pop(ctx);
                        ref.read(xmppProvider.notifier).toggleReaction(chatJid, m, emoji);
                      },
                      child: Padding(
                        padding: const EdgeInsets.all(6),
                        child: Text(emoji, style: const TextStyle(fontSize: 20)),
                      ),
                    ),
                  IconButton(
                    tooltip: ctx.tr('Weitere Emojis…', 'More emojis…'),
                    visualDensity: VisualDensity.compact,
                    icon: const Icon(Icons.add_reaction_outlined, size: 20),
                    onPressed: () async {
                      Navigator.pop(ctx);
                      final picked = await showEmojiPicker(
                        context,
                        includeCustomServerEmojis: false,
                      );
                      if (picked != null && mounted) {
                        ref.read(xmppProvider.notifier).toggleReaction(chatJid, m, picked);
                      }
                    },
                  ),
                ],
              ),
              const Divider(height: 16),
              ListTile(
                dense: true,
                leading: const Icon(Icons.reply_rounded, size: 19),
                title: Text(ctx.tr('Antworten', 'Reply')),
                onTap: () {
                  Navigator.pop(ctx);
                  setState(() {
                    _editingMessage = null;
                    _replyingTo = m;
                  });
                  _msgFocusNode.requestFocus();
                },
              ),
              ListTile(
                dense: true,
                leading: const Icon(Icons.copy_rounded, size: 18),
                title: Text(ctx.tr('Text kopieren', 'Copy text')),
                onTap: () {
                  Navigator.pop(ctx);
                  Clipboard.setData(ClipboardData(text: m.body));
                  ScaffoldMessenger.of(context).showSnackBar(
                    SnackBar(
                      content: Text(context.tr('Text kopiert.', 'Text copied.')),
                    ),
                  );
                },
              ),
              if (m.isOutgoing) ...[
                ListTile(
                  dense: true,
                  leading: const Icon(Icons.edit_outlined, size: 19),
                  title: Text(ctx.tr('Bearbeiten (XEP-0308)', 'Edit (XEP-0308)')),
                  onTap: () {
                    Navigator.pop(ctx);
                    _startEditingMessage(m);
                  },
                ),
                ListTile(
                  dense: true,
                  leading: Icon(Icons.delete_outline_rounded, size: 19, color: cs.error),
                  title: Text(
                    ctx.tr('Nachricht zurückziehen', 'Retract message'),
                    style: TextStyle(color: cs.error),
                  ),
                  onTap: () async {
                    Navigator.pop(ctx);
                    final ok = await showDialog<bool>(
                      context: context,
                      builder: (c2) => AlertDialog(
                        title: Text(c2.tr('Nachricht zurückziehen?', 'Retract message?')),
                        content: Text(
                          c2.tr(
                            'Die Nachricht wird bei unterstützten XMPP-Clients entfernt.',
                            'The message will be retracted on supporting XMPP clients.',
                          ),
                        ),
                        actions: [
                          TextButton(
                            onPressed: () => Navigator.pop(c2, false),
                            child: Text(c2.tr('Abbrechen', 'Cancel')),
                          ),
                          FilledButton(
                            style: FilledButton.styleFrom(backgroundColor: cs.error),
                            onPressed: () => Navigator.pop(c2, true),
                            child: Text(c2.tr('Zurückziehen', 'Retract')),
                          ),
                        ],
                      ),
                    );
                    if (ok == true && mounted) {
                      await ref.read(xmppProvider.notifier).retractMessage(chatJid, m);
                    }
                  },
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildReplyQuoteBox(
    BuildContext context, {
    required XmppChatMessage? quotedTarget,
    required String? fallbackJid,
    required bool isOutgoing,
    required ColorScheme cs,
  }) {
    final senderLabel = quotedTarget != null
        ? (quotedTarget.isOutgoing ? context.tr('Ich', 'Me') : quotedTarget.senderName)
        : (fallbackJid?.split('/').last ?? context.tr('Antwort', 'Reply'));
    final preview = quotedTarget == null
        ? context.tr('Ältere Nachricht', 'Earlier message')
        : (quotedTarget.retracted
            ? context.tr('Nachricht zurückgezogen', 'Message retracted')
            : quotedTarget.body.replaceAll('\n', ' '));
    return Container(
      width: double.infinity,
      margin: const EdgeInsets.only(bottom: 5),
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
      decoration: BoxDecoration(
        color: isOutgoing
            ? cs.onPrimary.withValues(alpha: 0.14)
            : cs.surfaceContainerHighest.withValues(alpha: 0.55),
        borderRadius: BorderRadius.circular(7),
        border: Border(
          left: BorderSide(
            color: isOutgoing ? cs.onPrimary.withValues(alpha: 0.8) : cs.primary,
            width: 2.5,
          ),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            senderLabel,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: 10.5,
              fontWeight: FontWeight.w700,
              color: isOutgoing ? cs.onPrimary : cs.primary,
            ),
          ),
          Text(
            preview,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: 11,
              color: isOutgoing
                  ? cs.onPrimary.withValues(alpha: 0.82)
                  : cs.onSurfaceVariant,
            ),
          ),
        ],
      ),
    );
  }

  static String? _resolveXmppAvatarPath(
    String id,
    String name,
    Map<String, String> avatarPathsByJid,
    Map<String, XmppMucMember> roomMembers,
  ) {
    final lowerId = id.trim().toLowerCase();
    if (lowerId.isNotEmpty) {
      final direct = avatarPathsByJid[lowerId];
      if (direct != null && direct.isNotEmpty && File(direct).existsSync()) return direct;
    }
    final lowerName = name.trim().toLowerCase();
    if (lowerName.isNotEmpty) {
      for (final m in roomMembers.values) {
        if (m.nick.toLowerCase() == lowerName ||
            m.displayName.toLowerCase() == lowerName ||
            (lowerId.isNotEmpty && m.bareJid.toLowerCase() == lowerId)) {
          if (m.bareJid.isNotEmpty) {
            final av = avatarPathsByJid[m.bareJid.toLowerCase()];
            if (av != null && av.isNotEmpty && File(av).existsSync()) return av;
          }
        }
      }
    }
    return null;
  }

  void _showReactorsDialog(
    BuildContext context, {
    required String emoji,
    required List<_XmppPopupPerson> people,
  }) {
    showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Row(
          children: [
            Text(emoji, style: const TextStyle(fontSize: 20)),
            const SizedBox(width: 8),
            Text(ctx.tr('Reaktionen (${people.length})', 'Reactions (${people.length})')),
          ],
        ),
        content: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 300, maxHeight: 280),
          child: ListView.separated(
            shrinkWrap: true,
            itemCount: people.length,
            separatorBuilder: (_, _) => const SizedBox(height: 6),
            itemBuilder: (_, i) {
              final p = people[i];
              final hasAv = p.avatarPath != null && p.avatarPath!.isNotEmpty;
              return Row(
                children: [
                  CircleAvatar(
                    radius: 12,
                    backgroundColor: _colorForReader(p.name),
                    backgroundImage: hasAv ? FileImage(File(p.avatarPath!)) : null,
                    child: hasAv
                        ? null
                        : Text(
                            p.name.isNotEmpty ? p.name.characters.first.toUpperCase() : '?',
                            style: const TextStyle(
                              color: Colors.white,
                              fontSize: 11,
                              fontWeight: FontWeight.w800,
                            ),
                          ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      p.name,
                      style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                ],
              );
            },
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: Text(ctx.tr('Schließen', 'Close')),
          ),
        ],
      ),
    );
  }

  Widget _buildReactionChips(
    BuildContext context, {
    required String chatJid,
    required XmppChatMessage message,
    required Map<String, List<({String id, String name})>> reactionReactors,
    required Set<String> myReactedEmojis,
    required Map<String, String> avatarPathsByJid,
    required Map<String, XmppMucMember> roomMembers,
    required ColorScheme cs,
  }) {
    return Wrap(
      spacing: 4,
      runSpacing: 4,
      children: [
        for (final entry in reactionReactors.entries)
          Builder(
            builder: (context) {
              final people = [
                for (final r in entry.value)
                  _XmppPopupPerson(
                    name: r.name,
                    avatarPath: _resolveXmppAvatarPath(
                      r.id,
                      r.name,
                      avatarPathsByJid,
                      roomMembers,
                    ),
                    fallbackColor: _colorForReader(r.name),
                  ),
              ];
              return _XmppHoverListPopup(
                headerEmoji: entry.key,
                headerTitle: context.tr(
                  'Reaktion (${people.length})',
                  'Reaction (${people.length})',
                ),
                people: people,
                onOpenAll: () => _showReactorsDialog(
                  context,
                  emoji: entry.key,
                  people: people,
                ),
                child: InkWell(
                  borderRadius: BorderRadius.circular(12),
                  onTap: () => ref.read(xmppProvider.notifier).toggleReaction(
                        chatJid,
                        message,
                        entry.key,
                      ),
                  onLongPress: () => _showReactorsDialog(
                    context,
                    emoji: entry.key,
                    people: people,
                  ),
                  child: Container(
                    padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                    decoration: BoxDecoration(
                      color: myReactedEmojis.contains(entry.key)
                          ? cs.primary.withValues(alpha: 0.18)
                          : cs.surfaceContainerHighest.withValues(alpha: 0.72),
                      borderRadius: BorderRadius.circular(12),
                      border: Border.all(
                        color: myReactedEmojis.contains(entry.key)
                            ? cs.primary.withValues(alpha: 0.7)
                            : cs.outlineVariant.withValues(alpha: 0.55),
                      ),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(entry.key, style: const TextStyle(fontSize: 12)),
                        if (entry.value.length > 1) ...[
                          const SizedBox(width: 3),
                          Text(
                            '${entry.value.length}',
                            style: TextStyle(
                              fontSize: 10.5,
                              fontWeight: FontWeight.w700,
                              color: myReactedEmojis.contains(entry.key)
                                  ? cs.primary
                                  : cs.onSurfaceVariant,
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                ),
              );
            },
          ),
      ],
    );
  }

  Widget _buildMucReadMarkersRow(
    BuildContext context, {
    required List<XmppReadMarker> readers,
    required Map<String, String> avatarPathsByJid,
    required Map<String, XmppMucMember> roomMembers,
    required ColorScheme cs,
  }) {
    const maxVisible = 5;
    final visible = readers.take(maxVisible).toList();
    final overflow = readers.length - visible.length;

    final popupPeople = [
      for (final r in readers)
        _XmppPopupPerson(
          name: r.readerName,
          trailing: DateFormat('HH:mm').format(r.timestamp.toLocal()),
          avatarPath: _resolveXmppAvatarPath(
            r.readerId,
            r.readerName,
            avatarPathsByJid,
            roomMembers,
          ),
          fallbackColor: _colorForReader(r.readerName),
        ),
    ];

    void openReadersDialog() => showDialog<void>(
          context: context,
          builder: (ctx) => AlertDialog(
            title: Text(
              ctx.tr(
                'Gelesen bis hier (${readers.length})',
                'Read up to here (${readers.length})',
              ),
            ),
            content: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 300, maxHeight: 280),
              child: ListView.separated(
                shrinkWrap: true,
                itemCount: readers.length,
                separatorBuilder: (_, _) => const SizedBox(height: 6),
                itemBuilder: (_, i) {
                  final r = readers[i];
                  final av = _resolveXmppAvatarPath(
                    r.readerId,
                    r.readerName,
                    avatarPathsByJid,
                    roomMembers,
                  );
                  final hasAv = av != null && av.isNotEmpty;
                  return Row(
                    children: [
                      CircleAvatar(
                        radius: 12,
                        backgroundColor: _colorForReader(r.readerName),
                        backgroundImage: hasAv ? FileImage(File(av)) : null,
                        child: hasAv
                            ? null
                            : Text(
                                r.readerName.isNotEmpty ? r.readerName[0].toUpperCase() : '?',
                                style: const TextStyle(
                                  color: Colors.white,
                                  fontSize: 11,
                                  fontWeight: FontWeight.w800,
                                ),
                              ),
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          r.readerName,
                          style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      Text(
                        DateFormat('dd.MM. HH:mm').format(r.timestamp.toLocal()),
                        style: TextStyle(fontSize: 11, color: cs.onSurfaceVariant),
                      ),
                    ],
                  );
                },
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(ctx),
                child: Text(ctx.tr('Schließen', 'Close')),
              ),
            ],
          ),
        );

    return _XmppHoverListPopup(
      headerIcon: Icons.done_all_rounded,
      headerTitle: context.tr(
        'Gelesen bis hier (${readers.length})',
        'Read up to here (${readers.length})',
      ),
      people: popupPeople,
      onOpenAll: openReadersDialog,
      child: InkWell(
        borderRadius: BorderRadius.circular(10),
        onTap: openReadersDialog,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 2, vertical: 1),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              SizedBox(
                height: 17,
                width: visible.length * 13.0 + 4.0,
                child: Stack(
                  clipBehavior: Clip.none,
                  children: [
                    for (int i = 0; i < visible.length; i++)
                      Positioned(
                        left: i * 13.0,
                        child: Builder(
                          builder: (_) {
                            final r = visible[i];
                            final av = _resolveXmppAvatarPath(
                              r.readerId,
                              r.readerName,
                              avatarPathsByJid,
                              roomMembers,
                            );
                            final hasAv = av != null && av.isNotEmpty;
                            return Container(
                              width: 17,
                              height: 17,
                              decoration: BoxDecoration(
                                shape: BoxShape.circle,
                                color: _colorForReader(r.readerName),
                                border: Border.all(
                                  color: Theme.of(context).scaffoldBackgroundColor,
                                  width: 1.3,
                                ),
                                image: hasAv
                                    ? DecorationImage(
                                        image: FileImage(File(av)),
                                        fit: BoxFit.cover,
                                      )
                                    : null,
                              ),
                              alignment: Alignment.center,
                              child: hasAv
                                  ? null
                                  : Text(
                                      r.readerName.isNotEmpty
                                          ? r.readerName[0].toUpperCase()
                                          : '?',
                                      style: const TextStyle(
                                        color: Colors.white,
                                        fontSize: 9,
                                        fontWeight: FontWeight.w800,
                                        height: 1.0,
                                      ),
                                    ),
                            );
                          },
                        ),
                      ),
                  ],
                ),
              ),
              if (overflow > 0) ...[
                const SizedBox(width: 2),
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 1),
                  decoration: BoxDecoration(
                    color: cs.surfaceContainerHighest,
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: Text(
                    '+$overflow',
                    style: TextStyle(
                      fontSize: 9.5,
                      fontWeight: FontWeight.w700,
                      color: cs.onSurfaceVariant,
                    ),
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildMessageBody(
    BuildContext context,
    XmppChatMessage m, {
    required ColorScheme cs,
    required List<LightboxItem> chatImageItems,
  }) {
    if (m.retracted) {
      return Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(Icons.block_rounded, size: 13.5, color: cs.onSurfaceVariant),
          const SizedBox(width: 5),
          Flexible(
            child: Text(
              context.tr('Diese Nachricht wurde zurückgezogen', 'This message was retracted'),
              style: TextStyle(
                fontSize: 12,
                fontStyle: FontStyle.italic,
                color: cs.onSurfaceVariant,
              ),
            ),
          ),
        ],
      );
    }

    final textStyle = TextStyle(
      fontSize: m.isOmemoUndecryptable ? 12 : 13,
      fontStyle: m.isOmemoUndecryptable ? FontStyle.italic : FontStyle.normal,
      color: m.isOutgoing
          ? cs.onPrimary.withValues(alpha: m.isOmemoUndecryptable ? 0.8 : 1.0)
          : (m.isOmemoUndecryptable ? cs.onSurfaceVariant : cs.onSurface),
      height: 1.35,
    );

    if (m.isOmemoUndecryptable) {
      return SelectableText(m.body, style: textStyle);
    }

    // XEP-0454 OMEMO encrypted media (`aesgcm://host/path#HEX_IV_KEY`)
    final aesGcmUrls = XmppAesGcmMedia.extractUrls(m.body);
    final imgUrls = _imageUrlRegex
        .allMatches(m.body)
        .map((e) => e.group(0)!)
        .toList();

    if (aesGcmUrls.isEmpty && imgUrls.isEmpty) {
      final urls = _anyUrlRegex.allMatches(m.body).map((e) => e.group(0)!).toList();
      if (urls.length == 1 && m.body.trim() == urls.first) {
        return InkWell(
          onTap: () {
            final uri = Uri.tryParse(urls.first);
            if (uri != null) launchUrl(uri, mode: LaunchMode.externalApplication);
          },
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                Icons.open_in_new_rounded,
                size: 14,
                color: m.isOutgoing ? cs.onPrimary : cs.primary,
              ),
              const SizedBox(width: 6),
              Flexible(
                child: Text(
                  urls.first,
                  style: textStyle.copyWith(
                    decoration: TextDecoration.underline,
                    decorationColor: m.isOutgoing ? cs.onPrimary : cs.primary,
                  ),
                ),
              ),
            ],
          ),
        );
      }
      return XmppMessageStyling.buildWidget(
        context,
        m.body,
        baseStyle: textStyle,
        isOutgoing: m.isOutgoing,
      );
    }

    var remainingText = m.body;
    for (final u in aesGcmUrls) {
      remainingText = remainingText.replaceFirst(u, '').trim();
    }
    for (final u in imgUrls) {
      remainingText = remainingText.replaceFirst(u, '').trim();
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        for (final encUrl in aesGcmUrls)
          Padding(
            padding: const EdgeInsets.only(bottom: 4),
            child: _AesGcmMediaTile(
              aesgcmUrl: encUrl,
              senderName: m.isOutgoing ? context.tr('Ich', 'Me') : m.senderName,
              isOutgoing: m.isOutgoing,
              textStyle: textStyle,
            ),
          ),
        for (final url in imgUrls)
          Padding(
            padding: const EdgeInsets.only(bottom: 4),
            child: MouseRegion(
              cursor: SystemMouseCursors.click,
              child: GestureDetector(
                onTap: () {
                  final idx = chatImageItems.indexWhere((it) => it.url == url);
                  showPhotoLightbox(
                    context,
                    items: chatImageItems.isNotEmpty
                        ? chatImageItems
                        : [LightboxItem(url: url, thumbUrl: url, title: m.senderName)],
                    initialIndex: idx >= 0 ? idx : 0,
                  );
                },
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(10),
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxHeight: 210, maxWidth: 256),
                    child: CachedNetworkImage(
                      imageUrl: url,
                      fit: BoxFit.cover,
                      placeholder: (_, _) => Container(
                        width: 180,
                        height: 120,
                        color: Colors.black26,
                        child: const Center(
                          child: SizedBox(
                            width: 18,
                            height: 18,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          ),
                        ),
                      ),
                      errorWidget: (_, _, _) => Container(
                        padding: const EdgeInsets.all(8),
                        color: Colors.black26,
                        child: Text(url, style: textStyle),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        if (remainingText.isNotEmpty)
          XmppMessageStyling.buildWidget(
            context,
            remainingText,
            baseStyle: textStyle,
            isOutgoing: m.isOutgoing,
          ),
      ],
    );
  }
}

/// Downloads, decrypts (AES-256-GCM), and renders an XEP-0454 (`aesgcm://`)
/// OMEMO-encrypted image or file attachment with fullscreen Lightbox support.
class _AesGcmMediaTile extends StatefulWidget {
  const _AesGcmMediaTile({
    required this.aesgcmUrl,
    required this.senderName,
    required this.isOutgoing,
    required this.textStyle,
  });

  final String aesgcmUrl;
  final String senderName;
  final bool isOutgoing;
  final TextStyle textStyle;

  @override
  State<_AesGcmMediaTile> createState() => _AesGcmMediaTileState();
}

class _AesGcmMediaTileState extends State<_AesGcmMediaTile> {
  late final Future<File?> _future;

  @override
  void initState() {
    super.initState();
    _future = XmppAesGcmMedia.downloadAndDecrypt(widget.aesgcmUrl);
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final parsed = XmppAesGcmMedia.parseUrl(widget.aesgcmUrl);
    final isImage = parsed?.isImage ?? false;
    final filename = parsed?.filename ?? 'encrypted.bin';

    return FutureBuilder<File?>(
      future: _future,
      builder: (context, snap) {
        if (snap.connectionState == ConnectionState.waiting) {
          return Container(
            width: isImage ? 180 : 210,
            height: isImage ? 110 : 44,
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
            decoration: BoxDecoration(
              color: Colors.black26,
              borderRadius: BorderRadius.circular(10),
            ),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                const SizedBox(
                  width: 15,
                  height: 15,
                  child: CircularProgressIndicator(strokeWidth: 2),
                ),
                const SizedBox(width: 8),
                Flexible(
                  child: Text(
                    context.tr('Entschlüssele…', 'Decrypting…'),
                    style: widget.textStyle.copyWith(fontSize: 11.5),
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
              ],
            ),
          );
        }

        final file = snap.data;
        if (file == null) {
          return Container(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
            decoration: BoxDecoration(
              color: Colors.black26,
              borderRadius: BorderRadius.circular(8),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                const Icon(Icons.lock_outline_rounded, size: 14),
                const SizedBox(width: 6),
                Flexible(
                  child: Text(
                    context.tr(
                      'Verschlüsselte Datei konnte nicht geladen werden ($filename)',
                      'Encrypted file could not be loaded ($filename)',
                    ),
                    style: widget.textStyle.copyWith(fontSize: 11.5),
                  ),
                ),
              ],
            ),
          );
        }

        if (isImage) {
          return MouseRegion(
            cursor: SystemMouseCursors.click,
            child: GestureDetector(
              onTap: () => showPhotoLightbox(
                context,
                items: [
                  LightboxItem(
                    url: widget.aesgcmUrl,
                    localFile: file,
                    title: '${widget.senderName} • $filename',
                  ),
                ],
              ),
              child: Stack(
                children: [
                  ClipRRect(
                    borderRadius: BorderRadius.circular(10),
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(maxHeight: 210, maxWidth: 256),
                      child: Image.file(file, fit: BoxFit.cover),
                    ),
                  ),
                  Positioned(
                    left: 6,
                    bottom: 6,
                    child: Container(
                      padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 2),
                      decoration: BoxDecoration(
                        color: Colors.black.withValues(alpha: 0.72),
                        borderRadius: BorderRadius.circular(6),
                      ),
                      child: const Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(Icons.lock_rounded, size: 10, color: Color(0xFF22C55E)),
                          SizedBox(width: 3),
                          Text(
                            'OMEMO',
                            style: TextStyle(
                              color: Colors.white,
                              fontSize: 8.5,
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
          );
        }

        return InkWell(
          borderRadius: BorderRadius.circular(8),
          onTap: () async {
            final dialogTitle = context.tr(
              'Entschlüsselte Datei speichern',
              'Save decrypted file',
            );
            final bytes = await file.readAsBytes();
            await FilePicker.saveFile(
              dialogTitle: dialogTitle,
              fileName: filename,
              bytes: bytes,
            );
          },
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
            decoration: BoxDecoration(
              color: widget.isOutgoing
                  ? cs.onPrimary.withValues(alpha: 0.16)
                  : cs.surfaceContainerHighest.withValues(alpha: 0.8),
              borderRadius: BorderRadius.circular(8),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                const Icon(Icons.lock_rounded, size: 14, color: Color(0xFF22C55E)),
                const SizedBox(width: 6),
                Flexible(
                  child: Text(
                    filename,
                    style: widget.textStyle.copyWith(fontWeight: FontWeight.w600),
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                const SizedBox(width: 6),
                Icon(
                  Icons.download_rounded,
                  size: 15,
                  color: widget.isOutgoing ? cs.onPrimary : cs.primary,
                ),
              ],
            ),
          ),
        );
      },
    );
  }
}

class _XmppPopupPerson {
  const _XmppPopupPerson({
    required this.name,
    required this.fallbackColor,
    this.avatarPath,
    this.trailing,
  });

  final String name;
  final Color fallbackColor;
  final String? avatarPath;
  final String? trailing;
}

/// Themed hover pop-up card (matching the Friendica post reactions pop-up)
/// showing XMPP avatars and names for emoji reactions and read markers.
class _XmppHoverListPopup extends StatefulWidget {
  const _XmppHoverListPopup({
    required this.headerTitle,
    required this.people,
    required this.child,
    this.headerEmoji,
    this.headerIcon,
    this.onOpenAll,
  });

  final String? headerEmoji;
  final IconData? headerIcon;
  final String headerTitle;
  final List<_XmppPopupPerson> people;
  final VoidCallback? onOpenAll;
  final Widget child;

  @override
  State<_XmppHoverListPopup> createState() => _XmppHoverListPopupState();
}

class _XmppHoverListPopupState extends State<_XmppHoverListPopup> {
  static const int _maxShown = 8;

  Timer? _openTimer;
  Timer? _closeTimer;
  OverlayEntry? _entry;
  ScrollPosition? _scrollPosition;
  bool _onAnchor = false;
  bool _onPopup = false;

  @override
  void dispose() {
    _openTimer?.cancel();
    _closeTimer?.cancel();
    _removeOverlay();
    super.dispose();
  }

  void _onParentScroll() {
    _openTimer?.cancel();
    _removeOverlay();
  }

  void _removeOverlay() {
    _scrollPosition?.removeListener(_onParentScroll);
    _scrollPosition = null;
    _entry?.remove();
    _entry = null;
  }

  void _scheduleClose() {
    _closeTimer?.cancel();
    _closeTimer = Timer(const Duration(milliseconds: 160), () {
      if (!_onAnchor && !_onPopup) {
        _removeOverlay();
      }
    });
  }

  void _showOverlay() {
    if (_entry != null || widget.people.isEmpty) return;
    final overlay = Overlay.maybeOf(context);
    final box = context.findRenderObject() as RenderBox?;
    if (overlay == null || box == null || !box.hasSize) return;

    final pos = box.localToGlobal(Offset.zero);
    final size = box.size;
    final screen = MediaQuery.sizeOf(context);

    const popupWidth = 224.0;
    final shownCount = widget.people.length.clamp(1, _maxShown);
    final estHeight = shownCount * 28.0 + 56.0;

    var left = pos.dx + (size.width / 2) - (popupWidth / 2);
    left = left.clamp(10.0, (screen.width - popupWidth - 10.0).clamp(10.0, double.infinity));

    final showAbove = pos.dy > estHeight + 16 ||
        (screen.height - (pos.dy + size.height)) < estHeight + 16;
    final top = showAbove ? null : (pos.dy + size.height + 6);
    final bottom = showAbove ? (screen.height - pos.dy + 6) : null;

    _entry = OverlayEntry(
      builder: (ctx) {
        final cs = Theme.of(ctx).colorScheme;
        final shown = widget.people.take(_maxShown).toList();
        final remaining = widget.people.length - shown.length;

        return Positioned(
          left: left,
          top: top,
          bottom: bottom,
          width: popupWidth,
          child: MouseRegion(
            onEnter: (_) {
              _onPopup = true;
              _closeTimer?.cancel();
            },
            onExit: (_) {
              _onPopup = false;
              _scheduleClose();
            },
            child: Material(
              elevation: 8,
              shadowColor: Colors.black.withValues(alpha: 0.35),
              borderRadius: BorderRadius.circular(12),
              color: cs.surfaceContainerHigh,
              surfaceTintColor: Colors.transparent,
              child: Container(
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(
                    color: cs.outlineVariant.withValues(alpha: 0.7),
                  ),
                ),
                padding: const EdgeInsets.fromLTRB(10, 8, 10, 8),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        if (widget.headerEmoji != null)
                          Text(widget.headerEmoji!, style: const TextStyle(fontSize: 13))
                        else if (widget.headerIcon != null)
                          Icon(widget.headerIcon!, size: 14, color: cs.primary),
                        if (widget.headerEmoji != null || widget.headerIcon != null)
                          const SizedBox(width: 6),
                        Expanded(
                          child: Text(
                            widget.headerTitle,
                            style: TextStyle(
                              fontSize: 12,
                              fontWeight: FontWeight.w700,
                              color: cs.onSurface,
                            ),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 6),
                    for (final p in shown)
                      Padding(
                        padding: const EdgeInsets.symmetric(vertical: 3, horizontal: 2),
                        child: Row(
                          children: [
                            CircleAvatar(
                              radius: 10,
                              backgroundColor: p.fallbackColor,
                              backgroundImage: (p.avatarPath != null && p.avatarPath!.isNotEmpty)
                                  ? FileImage(File(p.avatarPath!))
                                  : null,
                              child: (p.avatarPath != null && p.avatarPath!.isNotEmpty)
                                  ? null
                                  : Text(
                                      p.name.isNotEmpty
                                          ? p.name.characters.first.toUpperCase()
                                          : '?',
                                      style: const TextStyle(
                                        color: Colors.white,
                                        fontSize: 9.5,
                                        fontWeight: FontWeight.w800,
                                      ),
                                    ),
                            ),
                            const SizedBox(width: 7),
                            Expanded(
                              child: Text(
                                p.name,
                                style: TextStyle(
                                  fontSize: 12.5,
                                  color: cs.onSurface,
                                  fontWeight: FontWeight.w500,
                                ),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              ),
                            ),
                            if (p.trailing != null && p.trailing!.isNotEmpty) ...[
                              const SizedBox(width: 6),
                              Text(
                                p.trailing!,
                                style: TextStyle(
                                  fontSize: 10.5,
                                  color: cs.onSurfaceVariant,
                                ),
                              ),
                            ],
                          ],
                        ),
                      ),
                    if (remaining > 0 && widget.onOpenAll != null) ...[
                      const SizedBox(height: 4),
                      InkWell(
                        borderRadius: BorderRadius.circular(6),
                        onTap: () {
                          _removeOverlay();
                          widget.onOpenAll!();
                        },
                        child: Padding(
                          padding: const EdgeInsets.symmetric(vertical: 3, horizontal: 2),
                          child: Row(
                            children: [
                              Expanded(
                                child: Text(
                                  ctx.tr(
                                    'und $remaining weitere anzeigen…',
                                    'and $remaining more…',
                                  ),
                                  style: TextStyle(
                                    fontSize: 11.5,
                                    color: cs.primary,
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                              ),
                              Icon(Icons.chevron_right_rounded, size: 14, color: cs.primary),
                            ],
                          ),
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ),
        );
      },
    );

    overlay.insert(_entry!);
    _scrollPosition = Scrollable.maybeOf(context)?.position;
    _scrollPosition?.addListener(_onParentScroll);
  }

  @override
  Widget build(BuildContext context) {
    return MouseRegion(
      onEnter: (_) {
        _onAnchor = true;
        _closeTimer?.cancel();
        if (_entry != null) return;
        _openTimer?.cancel();
        _openTimer = Timer(const Duration(milliseconds: 220), () {
          if (!mounted || !_onAnchor) return;
          _showOverlay();
        });
      },
      onExit: (_) {
        _onAnchor = false;
        _openTimer?.cancel();
        _scheduleClose();
      },
      child: widget.child,
    );
  }
}
