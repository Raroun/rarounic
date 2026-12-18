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
import '../../core/state/app_providers.dart';
import '../../app/theme.dart';
import '../../core/xmpp/xmpp_models.dart';
import '../../core/xmpp/xmpp_omemo.dart';
import '../../core/xmpp/xmpp_provider.dart';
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
    final saved = nextKey != null ? ref.read(conversationDraftsProvider)[nextKey] ?? '' : '';
    _setMsgTextSilently(saved);
  }

  void _onChatScroll() {
    if (!_chatScrollCtrl.hasClients) return;
    final show = _chatScrollCtrl.offset > 220;
    if (show != _showScrollToBottom && mounted) {
      setState(() => _showScrollToBottom = show);
    }
  }

  KeyEventResult _handleMsgKeyEvent(FocusNode node, KeyEvent event) {
    if (event is KeyDownEvent &&
        event.logicalKey == LogicalKeyboardKey.keyV &&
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
                                      'Eigener Identitätsschlüssel (XEP-0384 / Conversations-kompatibel)',
                                      'Own identity key (XEP-0384 / Conversations compatible)',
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
            padding: const EdgeInsets.fromLTRB(14, 0, 8, 0),
            decoration: BoxDecoration(
              color: Theme.of(context).cardTheme.color,
              border: Border(bottom: BorderSide(color: cs.outlineVariant.withValues(alpha: 0.6))),
            ),
            child: Row(
              children: [
                if (connected && xmpp.activeChatJid != null)
                  IconButton(
                    tooltip: context.tr('Zur Kontaktliste', 'Back to contact list'),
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
                const SizedBox(width: 8),
                Expanded(
                  child: Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        connected && xmpp.activeChatJid != null
                            ? (xmpp.contacts[xmpp.activeChatJid]?.displayName ??
                                xmpp.activeChatJid!)
                            : 'XMPP Chat',
                        style: const TextStyle(fontWeight: FontWeight.w800, fontSize: 14),
                        overflow: TextOverflow.ellipsis,
                      ),
                      Row(
                        children: [
                          Container(
                            width: 8,
                            height: 8,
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
                          Expanded(
                            child: Text(
                              connected && xmpp.activeChatJid != null
                                  ? (xmpp.contacts[xmpp.activeChatJid]?.isTyping == true
                                      ? context.tr('schreibt…', 'typing…')
                                      : xmpp.activeChatJid!)
                                  : '${xmpp.status.label}${xmpp.config != null && connected ? " • ${xmpp.config!.bareJid}" : ""}',
                              style: Theme.of(context)
                                  .textTheme
                                  .labelSmall
                                  ?.copyWith(color: cs.onSurfaceVariant),
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
                if (connected) ...[
                  if (xmpp.activeChatJid != null)
                    IconButton(
                      tooltip: context.tr(
                        'Verlauf mit Server synchronisieren (MAM)',
                        'Sync chat history with server (MAM)',
                      ),
                      visualDensity: VisualDensity.compact,
                      icon: xmpp.loadingMamChats.contains(xmpp.activeChatJid)
                          ? const SizedBox(
                              width: 16,
                              height: 16,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            )
                          : const Icon(Icons.sync_rounded, size: 19),
                      onPressed: xmpp.loadingMamChats.contains(xmpp.activeChatJid)
                          ? null
                          : () => ref
                              .read(xmppProvider.notifier)
                              .syncLatestHistory(xmpp.activeChatJid!),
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
                          visualDensity: VisualDensity.compact,
                          icon: Icon(
                            omemoOn ? Icons.lock_rounded : Icons.lock_open_rounded,
                            size: 19,
                            color: omemoOn ? const Color(0xFF22C55E) : cs.onSurfaceVariant,
                          ),
                          onPressed: () => ref
                              .read(xmppProvider.notifier)
                              .toggleOmemoForChat(xmpp.activeChatJid!),
                        );
                      },
                    ),
                  if (xmpp.activeChatJid != null &&
                      xmpp.contacts[xmpp.activeChatJid]?.isMuc == true)
                    IconButton(
                      tooltip: context.tr('Gruppenraum (MUC) verlassen', 'Leave group room (MUC)'),
                      visualDensity: VisualDensity.compact,
                      icon: Icon(Icons.exit_to_app_rounded, size: 19, color: cs.error),
                      onPressed: () {
                        final muc = xmpp.contacts[xmpp.activeChatJid];
                        if (muc != null) _confirmLeaveMuc(muc);
                      },
                    ),
                  PopupMenuButton<XmppPresenceState>(
                    tooltip: context.tr('Status ändern', 'Change status'),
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
                    icon: const Icon(Icons.more_vert_rounded, size: 19),
                    onSelected: (val) {
                      switch (val) {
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
                    itemBuilder: (_) => [
                      PopupMenuItem(
                        value: 'add',
                        child: Text(context.tr('Kontakt hinzufügen', 'Add contact')),
                      ),
                      PopupMenuItem(
                        value: 'muc',
                        child: Text(
                          context.tr('Gruppenraum (MUC) beitreten', 'Join group room (MUC)'),
                        ),
                      ),
                      PopupMenuItem(
                        value: 'sync_bookmarks',
                        child: Text(
                          context.tr(
                            'Gruppenräume (Bookmarks) synchronisieren',
                            'Sync group rooms (Bookmarks)',
                          ),
                        ),
                      ),
                      PopupMenuItem(
                        value: 'omemo_keys',
                        child: Text(
                          context.tr(
                            'OMEMO-Schlüssel & Fingerabdrücke',
                            'OMEMO keys & fingerprints',
                          ),
                        ),
                      ),
                      if (kDebugMode)
                        PopupMenuItem(
                          value: 'diagnostics',
                          child: Text(
                            context.tr(
                              'XMPP-Diagnose (Bookmarks & PEP)',
                              'XMPP diagnostics (Bookmarks & PEP)',
                            ),
                          ),
                        ),
                      const PopupMenuDivider(),
                      PopupMenuItem(
                        value: 'disconnect',
                        child: Text(context.tr('Verbindung trennen', 'Disconnect')),
                      ),
                      PopupMenuItem(
                        value: 'forget',
                        child: Text(context.tr('XMPP-Daten löschen', 'Clear XMPP data')),
                      ),
                    ],
                  ),
                ],
                IconButton(
                  tooltip: isMobilePlatform
                      ? context.tr('Chat schließen', 'Close chat')
                      : context.tr('Chat ausblenden (Strg+M)', 'Hide chat (Ctrl+M)'),
                  visualDensity: VisualDensity.compact,
                  icon: const Icon(Icons.close_rounded, size: 20),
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
                      'Einfach JID & Passwort eingeben – Server & Port werden automatisch per DNS-SRV ermittelt (wie bei Conversations).',
                      'Simply enter your JID & password – server & port are detected automatically via DNS-SRV (just like Conversations).',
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
                                  CircleAvatar(
                                    radius: 19,
                                    backgroundColor: cs.primary.withValues(alpha: 0.15),
                                    child: Icon(
                                      c.isMuc ? Icons.tag_rounded : Icons.person_rounded,
                                      size: 19,
                                      color: cs.primary,
                                    ),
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

    Future<void> sendNow() async {
      final text = _msgCtrl.text.trim();
      if (text.isEmpty) return;
      final messenger = ScaffoldMessenger.of(context);
      final draftKey = _xmppDraftKeyFor(chatJid);
      _setMsgTextSilently('');
      if (draftKey != null) {
        _draftsNotifier.clearDraft(draftKey);
      }
      final err = await ref.read(xmppProvider.notifier).sendMessage(chatJid, text);
      if (err != null && mounted) {
        _setMsgTextSilently(text);
        if (draftKey != null) {
          _draftsNotifier.setDraft(draftKey, text, immediate: true);
        }
        messenger.showSnackBar(SnackBar(content: Text(err)));
      } else {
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

                    return Column(
                      children: [
                        if (showDayDivider)
                          Padding(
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
                        Align(
                          alignment: m.isOutgoing ? Alignment.centerRight : Alignment.centerLeft,
                          child: Container(
                            constraints: const BoxConstraints(maxWidth: 290),
                            margin: const EdgeInsets.symmetric(vertical: 3),
                            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                            decoration: BoxDecoration(
                              color: m.isOutgoing ? cs.primary : Theme.of(context).cardTheme.color,
                              borderRadius: BorderRadius.only(
                                topLeft: const Radius.circular(14),
                                topRight: const Radius.circular(14),
                                bottomLeft: Radius.circular(m.isOutgoing ? 14 : 4),
                                bottomRight: Radius.circular(m.isOutgoing ? 4 : 14),
                              ),
                              border: m.isOutgoing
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
                                        color: cs.primary,
                                      ),
                                    ),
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
                                    if (m.isEncrypted) ...[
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
                                        color: m.isOutgoing
                                            ? cs.onPrimary.withValues(alpha: 0.75)
                                            : cs.onSurfaceVariant,
                                      ),
                                    ),
                                    if (m.edited) ...[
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
                                    if (m.isOutgoing && !m.isGroupchat) ...[
                                      const SizedBox(width: 4),
                                      Icon(
                                        m.delivered ? Icons.done_all_rounded : Icons.done_rounded,
                                        size: 13,
                                        color: m.isOutgoing
                                            ? cs.onPrimary.withValues(alpha: 0.85)
                                            : cs.onSurfaceVariant,
                                      ),
                                    ],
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
          Container(
            padding: const EdgeInsets.fromLTRB(6, 8, 8, 10),
            decoration: BoxDecoration(
              color: Theme.of(context).cardTheme.color,
              border: Border(top: BorderSide(color: cs.outlineVariant.withValues(alpha: 0.6))),
            ),
            child: Row(
              children: [
                IconButton(
                  tooltip: context.tr(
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
                Expanded(
                  child: TextField(
                    controller: _msgCtrl,
                    focusNode: _msgFocusNode,
                    minLines: 1,
                    maxLines: 3,
                    textInputAction: TextInputAction.send,
                    onChanged: (v) {
                      ref.read(xmppProvider.notifier).sendTypingState(chatJid, v.isNotEmpty);
                      _typingTimer?.cancel();
                      _typingTimer = Timer(const Duration(seconds: 4), () {
                        ref.read(xmppProvider.notifier).sendTypingState(chatJid, false);
                      });
                    },
                    onSubmitted: (_) => sendNow(),
                    decoration: InputDecoration(
                      hintText: isOmemoActive
                          ? context.tr('OMEMO-verschlüsselte Nachricht…', 'OMEMO encrypted message…')
                          : context.tr('XMPP-Nachricht…', 'XMPP message…'),
                      prefixIcon: isOmemoActive
                          ? const Icon(Icons.lock_rounded, size: 17, color: Color(0xFF22C55E))
                          : null,
                      isDense: true,
                      contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                    ),
                  ),
                ),
                const SizedBox(width: 6),
                IconButton.filled(
                  tooltip: context.tr('Senden', 'Send'),
                  onPressed: sendNow,
                  icon: const Icon(Icons.send_rounded, size: 18),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildMessageBody(
    BuildContext context,
    XmppChatMessage m, {
    required ColorScheme cs,
    required List<LightboxItem> chatImageItems,
  }) {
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

    final imgUrls = _imageUrlRegex
        .allMatches(m.body)
        .map((e) => e.group(0)!)
        .toList();

    if (imgUrls.isEmpty) {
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
      return SelectableText(m.body, style: textStyle);
    }

    var remainingText = m.body;
    for (final u in imgUrls) {
      remainingText = remainingText.replaceFirst(u, '').trim();
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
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
        if (remainingText.isNotEmpty) SelectableText(remainingText, style: textStyle),
      ],
    );
  }
}
