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

import '../../core/api/friendica_api_client.dart';
import '../../core/l10n/app_l10n.dart';
import '../../core/media/exif_utils.dart';
import '../../core/models/friendica_models.dart';
import '../../core/spellcheck/rarounic_spell_check.dart';
import '../../core/state/app_providers.dart';
import '../../shared/album_photo_picker.dart';
import '../../shared/emoji_picker_sheet.dart';
import '../../shared/file_drop_zone.dart';
import '../../shared/mention_autocomplete.dart';
import '../../shared/responsive_dialog.dart';
import '../timeline/widgets/friendica_html_body.dart';
import 'bbcode_preview.dart';

enum _ComposerViewMode { write, split, preview }

Future<FriendicaStatus?> showComposerDialog(
  BuildContext context, {
  FriendicaStatus? replyTo,
  FriendicaStatus? quoteStatus,
  FriendicaStatus? editStatus,
  String initialText = '',
  PostDraft? draft,
}) {
  final size = MediaQuery.sizeOf(context);
  // On Android & iOS (including tablets in landscape), always use a full-screen
  // Scaffold with resizeToAvoidBottomInset: true so the virtual keyboard never
  // collides/bounces against a fixed-height modal Dialog.
  final useDesktopDialog = !isMobilePlatform && size.width >= 760;
  if (useDesktopDialog) {
    return showDialog<FriendicaStatus?>(
      context: context,
      builder: (_) => Dialog(
        insetPadding: const EdgeInsets.symmetric(horizontal: 28, vertical: 20),
        clipBehavior: Clip.antiAlias,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(18)),
        child: SizedBox(
          width: (size.width * 0.86).clamp(760.0, 1100.0),
          height: (size.height * 0.86).clamp(560.0, 840.0),
          child: ComposerSheet(
            replyTo: replyTo,
            quoteStatus: quoteStatus,
            editStatus: editStatus,
            initialText: initialText,
            draft: draft,
          ),
        ),
      ),
    );
  }
  return Navigator.of(context).push<FriendicaStatus?>(
    MaterialPageRoute(
      fullscreenDialog: true,
      builder: (_) => Scaffold(
        resizeToAvoidBottomInset: true,
        body: SafeArea(
          child: ComposerSheet(
            replyTo: replyTo,
            quoteStatus: quoteStatus,
            editStatus: editStatus,
            initialText: initialText,
            draft: draft,
          ),
        ),
      ),
    ),
  );
}

class ComposerSheet extends ConsumerStatefulWidget {
  const ComposerSheet({
    super.key,
    this.replyTo,
    this.quoteStatus,
    this.editStatus,
    this.initialText = '',
    this.draft,
  });

  final FriendicaStatus? replyTo;
  final FriendicaStatus? quoteStatus;
  final FriendicaStatus? editStatus;
  final String initialText;
  final PostDraft? draft;

  @override
  ConsumerState<ComposerSheet> createState() => _ComposerSheetState();
}

class _ComposerSheetState extends ConsumerState<ComposerSheet> {
  late final TextEditingController _titleCtrl;
  late final TextEditingController _cwCtrl;
  late final TextEditingController _bodyCtrl;
  late final FocusNode _bodyFocusNode;

  String _visibility = 'public';
  bool _sensitive = false;
  bool _showCw = false;
  bool _showAcl = false;
  bool _posting = false;
  bool _uploading = false;
  String? _uploadStatusText;
  DateTime? _scheduledAt;
  _ComposerViewMode _viewMode = _ComposerViewMode.write;
  bool _previewCwExpanded = true;
  String? _legacyOAuthAppName;
  bool _reauthorizingApp = false;
  late String _initialBody;
  late String _initialTitle;
  bool _allowPop = false;
  bool _confirmingClose = false;

  // Memoized auth header map for private inline image previews
  String? _cachedAuthHeader;
  Map<String, String>? _cachedImageHeaders;

  final List<MediaAttachment> _uploadedMedia = [];
  final Set<int> _allowGids = {};
  final Set<int> _allowCids = {};
  final Set<int> _denyGids = {};
  final Set<int> _denyCids = {};

  // Poll builder state (enabled automatically on servers with max_options >= 2,
  // and pre-populated when editing an existing poll post so votes are preserved).
  bool _pollEnabled = false;
  bool _pollMultiple = false;
  bool _pollHideTotals = false;
  int _pollExpiresInSeconds = 86400; // 1 day
  final List<TextEditingController> _pollOptionCtrls = [];

  void _initPollFromExisting(PollData poll) {
    _pollEnabled = true;
    _pollMultiple = poll.multiple;
    _pollHideTotals = poll.isTotalsHidden;
    final cfg = ref.read(pollConfigProvider);
    final remaining = poll.expiresAt != null
        ? poll.expiresAt!.toUtc().difference(DateTime.now().toUtc()).inSeconds
        : 86400;
    _pollExpiresInSeconds =
        remaining.clamp(cfg.effectiveMinExpiration, cfg.effectiveMaxExpiration);
    for (final opt in poll.options) {
      _pollOptionCtrls.add(TextEditingController(text: opt.title));
    }
    while (_pollOptionCtrls.length < 2) {
      _pollOptionCtrls.add(TextEditingController());
    }
  }

  void _togglePollBuilder(PollServerConfig pollConfig) {
    if (!_pollEnabled && _uploadedMedia.isNotEmpty) {
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(
          SnackBar(
            content: Text(
              context.tr(
                'Umfragen können nicht zusammen mit Medienanhängen gepostet werden.',
                'Polls cannot be combined with media attachments.',
              ),
            ),
          ),
        );
      return;
    }
    setState(() {
      _pollEnabled = !_pollEnabled;
      if (_pollEnabled) {
        if (_pollOptionCtrls.isEmpty) {
          _pollOptionCtrls.addAll([TextEditingController(), TextEditingController()]);
        }
        _pollExpiresInSeconds = _pollExpiresInSeconds.clamp(
          pollConfig.effectiveMinExpiration,
          pollConfig.effectiveMaxExpiration,
        );
      }
    });
  }

  PollDraft? _buildValidatedPollDraft(PollServerConfig pollConfig, {required bool showErrors}) {
    if (!_pollEnabled) return null;
    final trimmed = _pollOptionCtrls
        .map((c) => c.text.trim())
        .where((s) => s.isNotEmpty)
        .toList();
    if (trimmed.length < 2) {
      if (showErrors && mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              context.tr(
                'Bitte mindestens 2 Umfrage-Optionen eingeben.',
                'Please enter at least 2 poll options.',
              ),
            ),
          ),
        );
      }
      return null;
    }
    final uniqueLower = trimmed.map((e) => e.toLowerCase()).toSet();
    if (uniqueLower.length != trimmed.length) {
      if (showErrors && mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              context.tr(
                'Umfrage-Optionen müssen unterschiedlich sein.',
                'Poll options must be unique.',
              ),
            ),
          ),
        );
      }
      return null;
    }
    final maxChars = pollConfig.effectiveMaxChars;
    if (trimmed.any((o) => o.length > maxChars)) {
      if (showErrors && mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              context.tr(
                'Jede Option darf höchstens $maxChars Zeichen lang sein.',
                'Each poll option may be at most $maxChars characters long.',
              ),
            ),
          ),
        );
      }
      return null;
    }
    return PollDraft(
      options: trimmed,
      expiresInSeconds: _pollExpiresInSeconds.clamp(
        pollConfig.effectiveMinExpiration,
        pollConfig.effectiveMaxExpiration,
      ),
      multiple: _pollMultiple,
      hideTotals: _pollHideTotals,
    );
  }

  @override
  void initState() {
    super.initState();
    _titleCtrl = TextEditingController(
      text: widget.editStatus?.effectiveTitle ?? widget.draft?.title ?? '',
    );
    _cwCtrl = TextEditingController(
      text: widget.editStatus?.effectiveContentWarning ?? widget.draft?.spoilerText ?? '',
    );
    String initialBodyText = widget.draft?.body ?? widget.initialText;
    if (widget.editStatus != null) {
      final edit = widget.editStatus!;
      initialBodyText = FriendicaApiClient.cleanStatusSourceText(
        edit.plainText,
        knownUrls: [
          if (edit.card?.url.isNotEmpty ?? false) edit.card!.url,
          ...FriendicaApiClient.extractHtmlLinkUrls(edit.richHtml),
        ],
      );
    }
    _bodyCtrl = TextEditingController(text: initialBodyText);
    _initialTitle = _titleCtrl.text;
    _initialBody = _bodyCtrl.text;
    _bodyFocusNode = FocusNode(onKeyEvent: _handleBodyKeyEvent);
    if (widget.editStatus != null) {
      _visibility = widget.editStatus!.visibility;
      _sensitive = widget.editStatus!.sensitive;
      _showCw = widget.editStatus!.effectiveContentWarning.isNotEmpty;
      // Preserve existing media attachments so Friendica's `PUT /api/v1/statuses/:id`
      // does not delete them when saving the edited text.
      _uploadedMedia.addAll(widget.editStatus!.mediaAttachments);
      if (widget.editStatus!.poll != null) {
        _initPollFromExisting(widget.editStatus!.poll!);
      }
      Future.microtask(_loadEditSource);
    } else if (widget.draft != null) {
      _visibility = widget.draft!.visibility;
      _showCw = widget.draft!.spoilerText.isNotEmpty;
      _allowGids.addAll(widget.draft!.allowGids);
      _allowCids.addAll(widget.draft!.allowCids);
      _denyGids.addAll(widget.draft!.denyGids);
      _denyCids.addAll(widget.draft!.denyCids);
      _showAcl = _allowGids.isNotEmpty ||
          _allowCids.isNotEmpty ||
          _denyGids.isNotEmpty ||
          _denyCids.isNotEmpty;
    } else if (widget.replyTo != null) {
      _visibility = widget.replyTo!.visibility;
    }
    Future.microtask(_checkOAuthAppName);
  }

  Future<void> _checkOAuthAppName() async {
    final acc = ref.read(accountsProvider).activeAccount;
    final client = ref.read(apiClientProvider);
    if (acc == null || client == null || acc.authType != AuthType.oauth) return;
    final appName = await client.getCurrentOAuthAppName();
    if (!mounted) return;
    if (appName != null && appName.toLowerCase() != 'rarounic') {
      setState(() => _legacyOAuthAppName = appName);
    } else if (_legacyOAuthAppName != null) {
      setState(() => _legacyOAuthAppName = null);
    }
  }

  Future<void> _reauthorizeAsRarounic() async {
    final acc = ref.read(accountsProvider).activeAccount;
    if (acc == null || _reauthorizingApp) return;
    if (!(Platform.isWindows || Platform.isLinux || Platform.isMacOS)) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            context.tr(
              'Bitte melde dich kurz ab und per OAuth neu an, um die App als „Rarounic“ zu registrieren.',
              'Please sign out briefly and sign back in via OAuth to register the app as "Rarounic".',
            ),
          ),
        ),
      );
      return;
    }
    setState(() => _reauthorizingApp = true);
    try {
      final auth = ref.read(authServiceProvider);
      final result = await auth.loginWithDesktopOAuth(acc.instanceUrl);
      await ref.read(accountsProvider.notifier).addSession(result);
      if (mounted) {
        setState(() => _legacyOAuthAppName = null);
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              context.tr(
                'OAuth-Token aktualisiert — neue Beiträge erscheinen ab sofort als „von Rarounic“!',
                'OAuth token updated — new posts will now appear as "via Rarounic"!',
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
                'Neu-Autorisierung fehlgeschlagen: $e',
                'Re-authorization failed: $e',
              ),
            ),
          ),
        );
      }
    } finally {
      if (mounted) setState(() => _reauthorizingApp = false);
    }
  }

  @override
  void dispose() {
    _titleCtrl.dispose();
    _cwCtrl.dispose();
    _bodyCtrl.dispose();
    _bodyFocusNode.dispose();
    for (final c in _pollOptionCtrls) {
      c.dispose();
    }
    super.dispose();
  }

  static const _imageExtensions = {'.png', '.jpg', '.jpeg', '.gif', '.webp', '.bmp'};

  KeyEventResult _handleBodyKeyEvent(FocusNode node, KeyEvent event) {
    if (event is KeyDownEvent &&
        event.logicalKey == LogicalKeyboardKey.keyV &&
        (HardwareKeyboard.instance.isControlPressed ||
            HardwareKeyboard.instance.isMetaPressed) &&
        !HardwareKeyboard.instance.isAltPressed) {
      _handleSmartPaste();
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  void _insertTextAtCursor(String insertion) {
    final text = _bodyCtrl.text;
    final sel = _bodyCtrl.selection;
    final start = sel.isValid && sel.start >= 0 ? sel.start : text.length;
    final end = sel.isValid && sel.end >= 0 ? sel.end : text.length;
    final updated = text.replaceRange(start, end, insertion);
    _bodyCtrl.value = TextEditingValue(
      text: updated,
      selection: TextSelection.collapsed(offset: start + insertion.length),
    );
    if (mounted) setState(() {});
  }

  /// Smart paste (`Ctrl+V` / `Cmd+V`):
  /// - If clipboard holds an image or copied image file(s), uploads to Friendica
  ///   and inserts `[img]<url>[/img]` directly at the cursor position.
  /// - Otherwise pastes plain text normally.
  Future<void> _handleSmartPaste() async {
    if (_uploading) return;
    final handledImage = await _pasteImageFromClipboard(showEmptyMessage: false);
    if (handledImage) return;

    final data = await Clipboard.getData(Clipboard.kTextPlain);
    final plain = data?.text;
    if (plain != null && plain.isNotEmpty) {
      _insertTextAtCursor(plain);
    }
  }

  Future<bool> _pasteImageFromClipboard({bool showEmptyMessage = true}) async {
    final client = ref.read(apiClientProvider);
    if (client == null || _uploading) return false;

    final filesToUpload = <({File file, bool deleteAfter})>[];

    try {
      // 1. Check copied image files (e.g. Ctrl+C on an image in Explorer/Finder)
      final clipFiles = await Pasteboard.files();
      for (final path in clipFiles) {
        final ext = p.extension(path).toLowerCase();
        if (_imageExtensions.contains(ext)) {
          final f = File(path);
          if (await f.exists()) {
            filesToUpload.add((file: f, deleteAfter: false));
          }
        }
      }

      // 2. Check raw clipboard image bytes (e.g. Win+Shift+S screenshot, browser "Copy Image")
      if (filesToUpload.isEmpty) {
        final bytes = await Pasteboard.image;
        if (bytes != null && bytes.isNotEmpty) {
          final tmpDir = await getTemporaryDirectory();
          final stamp = DateFormat('yyyyMMdd_HHmmss_SSS').format(DateTime.now());
          final tmpFile = File(p.join(tmpDir.path, 'clipboard_$stamp.png'));
          await tmpFile.writeAsBytes(bytes, flush: true);
          filesToUpload.add((file: tmpFile, deleteAfter: true));
        }
      }
    } catch (_) {
      // Ignore clipboard probe errors and fall back to text paste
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

    setState(() {
      _uploading = true;
      _uploadStatusText = filesToUpload.length == 1
          ? context.tr(
              'Bild aus Zwischenablage wird hochgeladen…',
              'Uploading image from clipboard…',
            )
          : context.tr(
              '${filesToUpload.length} Bilder aus Zwischenablage werden hochgeladen…',
              'Uploading ${filesToUpload.length} images from clipboard…',
            );
    });

    int insertedCount = 0;
    try {
      for (final item in filesToUpload) {
        final media = await _uploadMediaWithExifPolicy(client, item.file);
        if (media.url.isNotEmpty) {
          final needsLeadingSpace =
              _bodyCtrl.text.isNotEmpty && !_bodyCtrl.text.endsWith('\n') && !_bodyCtrl.text.endsWith(' ');
          _insertTextAtCursor('${needsLeadingSpace ? '\n' : ''}${media.bbcode}\n');
          insertedCount++;
        } else if (mounted) {
          setState(() => _uploadedMedia.add(media));
          insertedCount++;
        }
      }
      if (mounted && insertedCount > 0) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              insertedCount == 1
                  ? context.tr(
                      'Bild hochgeladen und klickbar (Vollbild-Lightbox) eingefügt.',
                      'Image uploaded and inserted as clickable lightbox.',
                    )
                  : context.tr(
                      '$insertedCount Bilder hochgeladen und klickbar (Vollbild-Lightbox) eingefügt.',
                      '$insertedCount images uploaded and inserted as clickable lightbox.',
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
      if (mounted) {
        setState(() {
          _uploading = false;
          _uploadStatusText = null;
        });
      }
    }
    return true;
  }

  /// Handles files dragged & dropped onto the Composer (works for both public & private posts):
  /// - Images are uploaded to Friendica and inserted as clickable Lightbox BBCode at the cursor.
  /// - Video/audio files are uploaded and attached to the post.
  Future<void> _handleDroppedFiles(List<File> files) async {
    final client = ref.read(apiClientProvider);
    if (client == null || _uploading || files.isEmpty) return;

    setState(() {
      _uploading = true;
      _uploadStatusText = files.length == 1
          ? context.tr(
              'Datei wird per Drag & Drop hochgeladen…',
              'Uploading dropped file…',
            )
          : context.tr(
              '${files.length} Dateien werden per Drag & Drop hochgeladen…',
              'Uploading ${files.length} dropped files…',
            );
    });

    int inlineImages = 0;
    int attachments = 0;
    try {
      for (final file in files) {
        final ext = p.extension(file.path).toLowerCase();
        final isImage = FileDropZone.imageExtensions.contains(ext);
        final media = await _uploadMediaWithExifPolicy(client, file);
        if (isImage && media.url.isNotEmpty) {
          final needsLeadingSpace = _bodyCtrl.text.isNotEmpty &&
              !_bodyCtrl.text.endsWith('\n') &&
              !_bodyCtrl.text.endsWith(' ');
          _insertTextAtCursor('${needsLeadingSpace ? '\n' : ''}${media.bbcode}\n');
          inlineImages++;
        } else if (mounted) {
          setState(() => _uploadedMedia.add(media));
          attachments++;
        }
      }
      if (mounted && (inlineImages > 0 || attachments > 0)) {
        final total = inlineImages + attachments;
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              inlineImages > 0 && attachments == 0
                  ? (inlineImages == 1
                      ? context.tr(
                          'Bild per Drag & Drop hochgeladen und klickbar eingefügt.',
                          'Image uploaded via Drag & Drop and inserted.',
                        )
                      : context.tr(
                          '$inlineImages Bilder per Drag & Drop hochgeladen und eingefügt.',
                          '$inlineImages images uploaded via Drag & Drop and inserted.',
                        ))
                  : context.tr(
                      '$total Medium/Medien per Drag & Drop hochgeladen.',
                      '$total media item(s) uploaded via Drag & Drop.',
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
                'Drag & Drop upload failed: $e',
              ),
            ),
          ),
        );
      }
    } finally {
      if (mounted) {
        setState(() {
          _uploading = false;
          _uploadStatusText = null;
        });
      }
    }
  }

  void _wrapSelection(String prefix, String suffix, {String placeholder = 'Text'}) {
    final text = _bodyCtrl.text;
    final sel = _bodyCtrl.selection;
    final start = sel.isValid && sel.start >= 0 ? sel.start : text.length;
    final end = sel.isValid && sel.end >= 0 ? sel.end : text.length;
    if (start == end) {
      final updated = text.replaceRange(start, end, '$prefix$placeholder$suffix');
      _bodyCtrl.value = TextEditingValue(
        text: updated,
        selection: TextSelection(
          baseOffset: start + prefix.length,
          extentOffset: start + prefix.length + placeholder.length,
        ),
      );
    } else {
      // Preserve leading/trailing whitespace outside the BBCode tags so double-clicked
      // words never swallow spaces or newlines into the tag.
      final rawSelected = text.substring(start, end);
      final leadingLen = rawSelected.length - rawSelected.trimLeft().length;
      final trailingLen = rawSelected.length - rawSelected.trimRight().length;
      final innerStart = start + leadingLen;
      final innerEnd = (end - trailingLen).clamp(innerStart, end);
      final inner = text.substring(innerStart, innerEnd);
      final core = inner.isEmpty ? placeholder : inner;
      final updated = text.replaceRange(innerStart, innerEnd, '$prefix$core$suffix');
      _bodyCtrl.value = TextEditingValue(
        text: updated,
        selection: TextSelection.collapsed(offset: innerStart + prefix.length + core.length + suffix.length),
      );
    }
    if (mounted) setState(() {});
  }

  Future<MediaAttachment> _uploadMediaWithExifPolicy(
    FriendicaApiClient client,
    File file, {
    String description = '',
  }) async {
    final mode = ref.read(exifStripModeProvider);
    final prepared = await ExifUtils.prepareFileForUpload(file, mode: mode);
    try {
      return await client.uploadMedia(prepared.file, description: description);
    } finally {
      if (prepared.isTemp) {
        await ExifUtils.cleanupTempFile(prepared.file);
      }
    }
  }

  void _cycleExifStripMode() {
    final current = ref.read(exifStripModeProvider);
    final next = switch (current) {
      ExifStripMode.gpsOnly => ExifStripMode.all,
      ExifStripMode.all => ExifStripMode.none,
      ExifStripMode.none => ExifStripMode.gpsOnly,
    };
    ref.read(exifStripModeProvider.notifier).setMode(next);
    final label = switch (next) {
      ExifStripMode.gpsOnly => context.tr(
          'Foto-Upload: GPS-Daten entfernen (Kameradaten behalten)',
          'Photo upload: Strip GPS (keep camera EXIF)',
        ),
      ExifStripMode.all => context.tr(
          'Foto-Upload: Alle EXIF-Metadaten verlustfrei entfernen',
          'Photo upload: Losslessly strip all EXIF metadata',
        ),
      ExifStripMode.none => context.tr(
          'Foto-Upload: Original-EXIF unverändert behalten',
          'Photo upload: Keep original EXIF metadata',
        ),
    };
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(label)));
  }

  Future<void> _pickAndUploadMedia() async {
    if (_pollEnabled) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            context.tr(
              'Entferne zuerst die Umfrage, um Medien anzuhängen.',
              'Remove the poll first to attach media.',
            ),
          ),
        ),
      );
      return;
    }
    final client = ref.read(apiClientProvider);
    if (client == null) return;
    final picked = await FilePicker.pickFiles(
      type: FileType.media,
    );
    if (picked.isEmpty) return;

    setState(() => _uploading = true);
    try {
      for (final f in picked) {
        if (f.path == null) continue;
        final file = File(f.path!);
        final localExif = await ExifUtils.parseFromFile(file);
        final alt = await _askAltText(
          f.name,
          cameraCaption: localExif?.formatCameraCaption(),
        );
        final media = await _uploadMediaWithExifPolicy(
          client,
          file,
          description: alt ?? '',
        );
        if (mounted) setState(() => _uploadedMedia.add(media));
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('${context.tr('Upload-Fehler', 'Upload error')}: $e')),
        );
      }
    } finally {
      if (mounted) setState(() => _uploading = false);
    }
  }

  Future<String?> _askAltText(String filename, {String? cameraCaption}) async {
    final ctrl = TextEditingController();
    final camText = cameraCaption?.trim() ?? '';
    try {
      return await showDialog<String>(
        context: context,
        builder: (ctx) => StatefulBuilder(
          builder: (ctx, setLocal) {
            final isDesktop = isDesktopDialogViewport(ctx);
            final cs = Theme.of(ctx).colorScheme;
            final camAlreadyAdded = camText.isNotEmpty && ctrl.text.contains(camText);
            return AlertDialog(
              insetPadding: responsiveDialogInsetPadding(ctx),
              title: Row(
                children: [
                  Icon(Icons.subtitles_outlined, color: cs.primary, size: 21),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      ctx.tr('Alt-Text für $filename', 'Alt text for $filename'),
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                ],
              ),
              content: ResponsiveDialogContent(
                size: DialogSize.medium,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    TextField(
                      controller: ctrl,
                      autofocus: true,
                      onChanged: (_) => setLocal(() {}),
                      decoration: InputDecoration(
                        labelText: ctx.tr(
                          'Bildbeschreibung / Alt-Text (optional)',
                          'Image description / Alt text (optional)',
                        ),
                        hintText: ctx.tr(
                          'Beschreibe das Bild für Screenreader & Barrierefreiheit (reiner Text, kein BBCode)…',
                          'Describe the image for screen readers & accessibility (plain text, no BBCode)…',
                        ),
                        border: const OutlineInputBorder(),
                        alignLabelWithHint: true,
                      ),
                      minLines: isDesktop ? 6 : 3,
                      maxLines: isDesktop ? 12 : 6,
                    ),
                    const SizedBox(height: 6),
                    Text(
                      ctx.tr(
                        '${ctrl.text.trim().length} Zeichen • Reiner Text (kein BBCode)',
                        '${ctrl.text.trim().length} characters • Plain text (no BBCode)',
                      ),
                      style: Theme.of(ctx)
                          .textTheme
                          .bodySmall
                          ?.copyWith(color: cs.onSurfaceVariant),
                    ),
                    if (camText.isNotEmpty) ...[
                      const SizedBox(height: 10),
                      ActionChip(
                        avatar: Icon(
                          camAlreadyAdded ? Icons.check_rounded : Icons.camera_outlined,
                          size: 16,
                          color: cs.primary,
                        ),
                        label: Text(
                          camAlreadyAdded
                              ? ctx.tr('Kameradaten eingefügt', 'Camera info added')
                              : ctx.tr(
                                  'Kameradaten anhängen: $camText',
                                  'Append camera info: $camText',
                                ),
                          overflow: TextOverflow.ellipsis,
                        ),
                        onPressed: camAlreadyAdded
                            ? null
                            : () {
                                final cur = ctrl.text.trimRight();
                                ctrl.text = cur.isEmpty ? camText : '$cur\n\n$camText';
                                ctrl.selection = TextSelection.collapsed(offset: ctrl.text.length);
                                setLocal(() {});
                              },
                      ),
                    ],
                  ],
                ),
              ),
              actions: [
                TextButton(
                  onPressed: () => Navigator.pop(ctx, ''),
                  child: Text(ctx.tr('Überspringen', 'Skip')),
                ),
                FilledButton(
                  onPressed: () => Navigator.pop(ctx, ctrl.text),
                  child: Text(ctx.tr('Speichern', 'Save')),
                ),
              ],
            );
          },
        ),
      );
    } finally {
      ctrl.dispose();
    }
  }

  Future<void> _saveDraft() async {
    final acc = ref.read(accountsProvider).activeAccount;
    if (acc == null) return;
    final draft = PostDraft(
      id: widget.draft?.id ?? 'draft_${DateTime.now().millisecondsSinceEpoch}',
      accountId: acc.id,
      title: _titleCtrl.text,
      spoilerText: _cwCtrl.text,
      body: _bodyCtrl.text,
      visibility: _visibility,
      inReplyToId: widget.replyTo?.id,
      quoteId: widget.quoteStatus?.id,
      allowGids: _allowGids.toList(),
      allowCids: _allowCids.toList(),
      denyGids: _denyGids.toList(),
      denyCids: _denyCids.toList(),
      updatedAt: DateTime.now(),
    );
    await ref.read(draftsProvider.notifier).save(draft);
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(context.tr('Entwurf lokal gespeichert.', 'Draft saved locally.'))),
      );
      _allowPop = true;
      Navigator.of(context).pop();
    }
  }

  bool get _hasUnsavedChanges {
    final bodyChanged = _bodyCtrl.text.trim() != _initialBody.trim() && _bodyCtrl.text.trim().isNotEmpty;
    final titleChanged = _titleCtrl.text.trim() != _initialTitle.trim() && _titleCtrl.text.trim().isNotEmpty;
    final pollChanged = widget.editStatus == null &&
        _pollEnabled &&
        _pollOptionCtrls.any((c) => c.text.trim().isNotEmpty);
    return bodyChanged || titleChanged || _uploadedMedia.isNotEmpty || pollChanged;
  }

  Future<void> _requestClose() async {
    if (_posting) return;
    if (!_hasUnsavedChanges) {
      _allowPop = true;
      if (mounted) Navigator.of(context).pop();
      return;
    }
    if (_confirmingClose) return;
    _confirmingClose = true;
    try {
      final choice = await showDialog<String>(
        context: context,
        builder: (ctx) => AlertDialog(
          insetPadding: responsiveDialogInsetPadding(ctx),
          title: Text(ctx.tr('Ungespeicherter Beitrag', 'Unsaved post')),
          content: Text(
            ctx.tr(
              'Du hast bereits Text oder Medien eingegeben. Möchtest du deinen Beitrag als Entwurf sichern oder verwerfen?',
              'You have entered text or attached media. Would you like to save your post as a draft or discard it?',
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, 'stay'),
              child: Text(ctx.tr('Weiter schreiben', 'Keep editing')),
            ),
            TextButton(
              style: TextButton.styleFrom(foregroundColor: Theme.of(ctx).colorScheme.error),
              onPressed: () => Navigator.pop(ctx, 'discard'),
              child: Text(ctx.tr('Verwerfen', 'Discard')),
            ),
            if (widget.editStatus == null)
              FilledButton.icon(
                onPressed: () => Navigator.pop(ctx, 'draft'),
                icon: const Icon(Icons.save_outlined, size: 17),
                label: Text(ctx.tr('Als Entwurf sichern', 'Save draft')),
              ),
          ],
        ),
      );
      if (!mounted) return;
      if (choice == 'draft') {
        await _saveDraft();
      } else if (choice == 'discard') {
        _allowPop = true;
        Navigator.of(context).pop();
      }
    } finally {
      _confirmingClose = false;
    }
  }

  Future<void> _saveAclPreset() async {
    final ctrl = TextEditingController();
    final name = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        insetPadding: responsiveDialogInsetPadding(ctx),
        title: Text(ctx.tr('Datenschutz-Vorlage speichern', 'Save privacy preset')),
        content: ResponsiveDialogContent(
          size: DialogSize.compact,
          child: TextField(
            controller: ctrl,
            autofocus: true,
            decoration: InputDecoration(
              labelText: ctx.tr('Name der Vorlage', 'Preset name'),
              hintText: ctx.tr('z. B. Familie ohne Onkel Bob', 'e.g. Family without Uncle Bob'),
              border: const OutlineInputBorder(),
            ),
            onSubmitted: (v) => Navigator.pop(ctx, v),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: Text(ctx.tr('Abbrechen', 'Cancel')),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, ctrl.text),
            child: Text(ctx.tr('Speichern', 'Save')),
          ),
        ],
      ),
    );
    if (name == null || name.trim().isEmpty) return;
    await ref.read(privacyPresetsProvider.notifier).save(
          PrivacyPreset(
            id: 'preset_${DateTime.now().millisecondsSinceEpoch}',
            name: name.trim(),
            allowGids: _allowGids.toList(),
            allowCids: _allowCids.toList(),
            denyGids: _denyGids.toList(),
            denyCids: _denyCids.toList(),
          ),
        );
  }

  Future<void> _pickSchedule() async {
    final now = DateTime.now().add(const Duration(minutes: 10));
    final date = await showDatePicker(
      context: context,
      firstDate: now,
      lastDate: now.add(const Duration(days: 365)),
      initialDate: _scheduledAt ?? now,
    );
    if (date == null || !mounted) return;
    final time = await showTimePicker(
      context: context,
      initialTime: TimeOfDay.fromDateTime(_scheduledAt ?? now),
    );
    if (time == null || !mounted) return;
    setState(() {
      _scheduledAt = DateTime(date.year, date.month, date.day, time.hour, time.minute);
    });
  }

  Future<void> _loadEditSource() async {
    final edit = widget.editStatus;
    final client = ref.read(apiClientProvider);
    if (edit == null || client == null) return;
    try {
      final src = await client.getStatusSource(edit.id);
      if (mounted && src.text.isNotEmpty) {
        final knownUrls = <String>[
          if (edit.card?.url.isNotEmpty ?? false) edit.card!.url,
          ...FriendicaApiClient.extractHtmlLinkUrls(edit.richHtml),
        ];
        final cleaned = FriendicaApiClient.cleanStatusSourceText(
          src.text,
          knownUrls: knownUrls,
        );
        setState(() {
          _bodyCtrl.text = cleaned;
          _initialBody = cleaned;
        });
      }
    } catch (_) {}
  }

  Future<void> _publish() async {
    final client = ref.read(apiClientProvider);
    if (client == null) return;
    final pollConfig = ref.read(pollConfigProvider);
    if (_bodyCtrl.text.trim().isEmpty && _uploadedMedia.isEmpty && !_pollEnabled) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            context.tr(
              'Bitte Text eingeben oder Medium anhängen.',
              'Please enter text or attach media.',
            ),
          ),
        ),
      );
      return;
    }

    PollDraft? pollDraft;
    if (_pollEnabled) {
      pollDraft = _buildValidatedPollDraft(pollConfig, showErrors: true);
      if (pollDraft == null) return;
    }

    setState(() => _posting = true);
    try {
      FriendicaStatus? result;
      if (widget.editStatus != null) {
        final keepMediaIds = _uploadedMedia
            .map((m) => m.id.trim())
            .where((id) => id.isNotEmpty)
            .toList();
        final mediaAttrs = _uploadedMedia
            .where((m) => m.id.trim().isNotEmpty && (m.description?.trim().isNotEmpty ?? false))
            .map((m) => {'id': m.id.trim(), 'description': m.description!.trim()})
            .toList();
        result = await client.editStatus(
          statusId: widget.editStatus!.id,
          body: _bodyCtrl.text,
          title: _titleCtrl.text.trim(),
          spoilerText: _showCw ? _cwCtrl.text.trim() : '',
          sensitive: _sensitive,
          mediaIds: keepMediaIds,
          mediaAttributes: mediaAttrs,
          poll: pollDraft,
        );
      } else {
        result = await client.publishStatus(
          body: _bodyCtrl.text,
          title: _titleCtrl.text.trim(),
          spoilerText: _showCw ? _cwCtrl.text.trim() : '',
          visibility: _visibility,
          sensitive: _sensitive,
          inReplyToId: widget.replyTo?.id,
          quoteId: widget.quoteStatus?.id,
          scheduledAtIso: _scheduledAt?.toUtc().toIso8601String(),
          mediaIds: _uploadedMedia.map((m) => m.id).toList(),
          allowGids: _showAcl ? _allowGids.toList() : const [],
          allowCids: _showAcl ? _allowCids.toList() : const [],
          denyGids: _showAcl ? _denyGids.toList() : const [],
          denyCids: _showAcl ? _denyCids.toList() : const [],
          poll: pollDraft,
        );
      }
      if (widget.draft != null) {
        await ref.read(draftsProvider.notifier).remove(widget.draft!.id);
      }
      if (mounted) {
        if (_scheduledAt != null) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text(
                context.tr(
                  'Beitrag geplant für ${DateFormat('dd.MM.yyyy HH:mm').format(_scheduledAt!)}.',
                  'Post scheduled for ${DateFormat('yyyy-MM-dd HH:mm').format(_scheduledAt!)}.',
                ),
              ),
            ),
          );
        }
        _allowPop = true;
        Navigator.of(context).pop(result);
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              context.tr('Veröffentlichung fehlgeschlagen: $e', 'Publishing failed: $e'),
            ),
          ),
        );
      }
    } finally {
      if (mounted) setState(() => _posting = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final caps = ref.watch(serverCapabilitiesProvider);
    final circlesAsync = ref.watch(circlesWithMembersProvider);
    final presets = ref.watch(privacyPresetsProvider);
    final maxChars = ref.watch(accountsProvider).activeAccount?.maxCharacters ?? 200000;

    return PopScope(
      canPop: _allowPop || !_hasUnsavedChanges,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) _requestClose();
      },
      child: FileDropZone(
        enabled: !_uploading && !_posting,
        allowedExtensions: FileDropZone.mediaExtensions,
        overlayText: context.tr(
          'Bilder oder Medien hier ablegen zum Hochladen',
          'Drop images or media here to upload',
        ),
        onFilesDropped: _handleDroppedFiles,
        child: Column(
        children: [
        // Header
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 12, 8),
          child: Row(
            children: [
              Icon(
                widget.replyTo != null
                    ? Icons.reply_rounded
                    : widget.quoteStatus != null
                        ? Icons.format_quote_rounded
                        : Icons.edit_note_rounded,
                color: cs.primary,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  widget.editStatus != null
                      ? ((widget.editStatus!.inReplyToId?.isNotEmpty ?? false)
                          ? context.tr('Kommentar bearbeiten', 'Edit comment')
                          : context.tr('Beitrag bearbeiten', 'Edit post'))
                      : widget.replyTo != null
                          ? context.tr(
                              'Antwort an ${widget.replyTo!.account.effectiveName}',
                              'Reply to ${widget.replyTo!.account.effectiveName}',
                            )
                          : widget.quoteStatus != null
                              ? context.tr(
                                  'Zitat von ${widget.quoteStatus!.account.effectiveName}',
                                  'Quote ${widget.quoteStatus!.account.effectiveName}',
                                )
                              : (caps.isFriendica
                                  ? context.tr('Neuer Friendica-Beitrag', 'New Friendica post')
                                  : context.tr('Neuer Beitrag', 'New post')),
                  style: Theme.of(context)
                      .textTheme
                      .titleMedium
                      ?.copyWith(fontWeight: FontWeight.bold),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              if (MediaQuery.sizeOf(context).width >= 600)
                TextButton.icon(
                  onPressed: _saveDraft,
                  icon: const Icon(Icons.save_outlined, size: 18),
                  label: Text(context.tr('Entwurf', 'Draft')),
                )
              else
                IconButton(
                  tooltip: context.tr('Als Entwurf speichern', 'Save as draft'),
                  onPressed: _saveDraft,
                  icon: const Icon(Icons.save_outlined, size: 20),
                ),
              const SizedBox(width: 4),
              FilledButton.icon(
                onPressed: _posting ? null : _publish,
                icon: _posting
                    ? const SizedBox(
                        width: 16,
                        height: 16,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : Icon(_scheduledAt != null ? Icons.schedule_send : Icons.send_rounded,
                        size: 18),
                label: Text(
                  widget.editStatus != null
                      ? context.tr('Speichern', 'Save')
                      : _scheduledAt != null
                          ? context.tr('Planen', 'Schedule')
                          : (MediaQuery.sizeOf(context).width < 420
                              ? context.tr('Posten', 'Post')
                              : context.tr('Veröffentlichen', 'Publish')),
                ),
              ),
              IconButton(
                onPressed: _requestClose,
                icon: const Icon(Icons.close),
              ),
            ],
          ),
        ),
        const Divider(height: 1),

        if (_legacyOAuthAppName != null)
          Container(
            width: double.infinity,
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
            color: cs.tertiaryContainer.withValues(alpha: 0.45),
            child: Row(
              children: [
                Icon(Icons.info_outline_rounded, size: 18, color: cs.onTertiaryContainer),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    context.tr(
                      'Dein gespeichertes OAuth-Token ist auf dem Server noch als „$_legacyOAuthAppName“ registriert — deshalb zeigt Friendica „von $_legacyOAuthAppName“ an.',
                      'Your saved OAuth token is still registered on the server as "$_legacyOAuthAppName" — that is why Friendica shows "via $_legacyOAuthAppName".',
                    ),
                    style: TextStyle(fontSize: 12, color: cs.onTertiaryContainer),
                  ),
                ),
                const SizedBox(width: 8),
                FilledButton.tonalIcon(
                  onPressed: _reauthorizingApp ? null : _reauthorizeAsRarounic,
                  icon: _reauthorizingApp
                      ? const SizedBox(
                          width: 14,
                          height: 14,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Icon(Icons.refresh_rounded, size: 16),
                  label: Text(context.tr('Auf Rarounic umstellen', 'Switch to Rarounic')),
                ),
              ],
            ),
          ),

        Expanded(
          child: LayoutBuilder(
            builder: (context, constraints) {
              // IMPORTANT: Never switch widget tree structure based on `constraints.maxHeight`!
              // On Android/iOS (especially tablets in landscape), opening the virtual keyboard
              // shrinks `constraints.maxHeight` mid-animation; swapping between `Padding/Column`
              // and `SingleChildScrollView` unmounts the focused TextField, which dismisses the
              // keyboard and causes an infinite bounce loop. Always use ONE stable tree per platform.
              final useScrollLayout = isMobilePlatform;

              final headerFields = <Widget>[
                // Native Friendica Post Title (strictly separate from CW!)
                // Hidden for replies & edited comments since Friendica ignores titles on comments.
                if (caps.supportsPostTitles &&
                    widget.replyTo == null &&
                    !(widget.editStatus != null &&
                        (widget.editStatus!.inReplyToId?.isNotEmpty ?? false))) ...[
                  TextField(
                    controller: _titleCtrl,
                    cursorOpacityAnimates: false,
                    onChanged: (_) => setState(() {}),
                    spellCheckConfiguration: RarounicSpellCheck.configuration(
                      context,
                      enabled: ref.watch(spellCheckEnabledProvider),
                    ),
                    contextMenuBuilder: RarounicSpellCheck.contextMenuBuilder,
                    decoration: InputDecoration(
                      labelText: context.tr(
                        'Beitragstitel (optional — Friendica-nativ, KEINE CW)',
                        'Post title (optional — native Friendica, NOT a CW)',
                      ),
                      prefixIcon: const Icon(Icons.title_rounded),
                      border: const OutlineInputBorder(),
                      isDense: true,
                    ),
                  ),
                  const SizedBox(height: 10),
                ],

                if (_showCw) ...[
                  TextField(
                    controller: _cwCtrl,
                    cursorOpacityAnimates: false,
                    onChanged: (_) => setState(() {}),
                    spellCheckConfiguration: RarounicSpellCheck.configuration(
                      context,
                      enabled: ref.watch(spellCheckEnabledProvider),
                    ),
                    contextMenuBuilder: RarounicSpellCheck.contextMenuBuilder,
                    decoration: InputDecoration(
                      labelText: context.tr(
                        'Inhaltswarnung / Content Warning (CW)',
                        'Content Warning (CW)',
                      ),
                      prefixIcon: const Icon(Icons.warning_amber_rounded),
                      border: const OutlineInputBorder(),
                      isDense: true,
                    ),
                  ),
                  const SizedBox(height: 10),
                ],

                // BBCode / Markdown Formatting Toolbar
                Wrap(
                  spacing: 4,
                  runSpacing: 4,
                  children: [
                    _FmtBtn(
                      icon: Icons.format_bold,
                      tip: context.tr('Fett ([b])', 'Bold ([b])'),
                      onTap: () => _wrapSelection('[b]', '[/b]'),
                    ),
                    _FmtBtn(
                      icon: Icons.format_italic,
                      tip: context.tr('Kursiv ([i])', 'Italic ([i])'),
                      onTap: () => _wrapSelection('[i]', '[/i]'),
                    ),
                    _FmtBtn(
                      icon: Icons.format_quote,
                      tip: context.tr('Zitat ([quote])', 'Quote ([quote])'),
                      onTap: () => _wrapSelection('[quote]', '[/quote]'),
                    ),
                    _FmtBtn(
                      icon: Icons.code,
                      tip: 'Code ([code])',
                      onTap: () => _wrapSelection('[code]', '[/code]'),
                    ),
                    _FmtBtn(
                      icon: Icons.visibility_off_outlined,
                      tip: context.tr('Inline-Spoiler ([spoiler])', 'Inline spoiler ([spoiler])'),
                      onTap: () => _wrapSelection('[spoiler]', '[/spoiler]'),
                    ),
                    _FmtBtn(
                      icon: Icons.link,
                      tip: 'Link ([url=...])',
                      onTap: () => _wrapSelection('[url=https://]', '[/url]', placeholder: 'Link'),
                    ),
                    _FmtBtn(
                      icon: Icons.table_chart_outlined,
                      tip: context.tr('Tabelle ([table])', 'Table ([table])'),
                      onTap: () => _wrapSelection(
                        context.tr(
                          '[table][tr][th]Spalte 1[/th][th]Spalte 2[/th][/tr][tr][td]',
                          '[table][tr][th]Column 1[/th][th]Column 2[/th][/tr][tr][td]',
                        ),
                        context.tr('[/td][td]Wert[/td][/tr][/table]', '[/td][td]Value[/td][/tr][/table]'),
                        placeholder: context.tr('Wert', 'Value'),
                      ),
                    ),
                    const VerticalDivider(width: 12),
                    _FmtBtn(
                      icon: Icons.attach_file_rounded,
                      tip: context.tr('Bild/Video/Audio anhängen', 'Attach image/video/audio'),
                      onTap: _uploading ? () {} : _pickAndUploadMedia,
                    ),
                    if (caps.supportsPhotoAlbums)
                      _FmtBtn(
                        icon: Icons.photo_library_outlined,
                        tip: context.tr(
                          'Foto(s) aus Friendica-Alben einfügen',
                          'Insert photo(s) from Friendica albums',
                        ),
                        onTap: _uploading
                            ? () {}
                            : () async {
                                final photos = await showAlbumPhotoPicker(context);
                                if (photos == null || photos.isEmpty || !mounted) return;
                                final needsNewline = _bodyCtrl.text.isNotEmpty &&
                                    !_bodyCtrl.text.endsWith('\n') &&
                                    !_bodyCtrl.text.endsWith(' ');
                                final snippet = photos.map((p) => p.bbcode).join('\n');
                                _insertTextAtCursor('${needsNewline ? '\n' : ''}$snippet\n');
                                setState(() {});
                              },
                      ),
                    _FmtBtn(
                      icon: Icons.content_paste_go_rounded,
                      tip: isMobilePlatform
                          ? context.tr(
                              'Bild aus Zwischenablage einfügen',
                              'Paste image from clipboard',
                            )
                          : context.tr(
                              'Bild aus Zwischenablage einfügen (Strg+V)',
                              'Paste image from clipboard (Ctrl+V)',
                            ),
                      onTap: _uploading ? () {} : () => _pasteImageFromClipboard(),
                    ),
                    Builder(
                      builder: (ctx) {
                        final stripMode = ref.watch(exifStripModeProvider);
                        final icon = switch (stripMode) {
                          ExifStripMode.gpsOnly => Icons.location_off_outlined,
                          ExifStripMode.all => Icons.shield_outlined,
                          ExifStripMode.none => Icons.camera_outlined,
                        };
                        final tip = switch (stripMode) {
                          ExifStripMode.gpsOnly => ctx.tr(
                              'EXIF-Schutz: GPS entfernen (Klick zum Wechseln)',
                              'EXIF privacy: Strip GPS (click to cycle)',
                            ),
                          ExifStripMode.all => ctx.tr(
                              'EXIF-Schutz: Alle Metadaten entfernen (Klick zum Wechseln)',
                              'EXIF privacy: Strip all metadata (click to cycle)',
                            ),
                          ExifStripMode.none => ctx.tr(
                              'EXIF-Schutz: Aus — Original behalten (Klick zum Wechseln)',
                              'EXIF privacy: Off — keep original (click to cycle)',
                            ),
                        };
                        return _FmtBtn(
                          icon: icon,
                          tip: tip,
                          active: stripMode != ExifStripMode.none,
                          onTap: _cycleExifStripMode,
                        );
                      },
                    ),
                    _FmtBtn(
                      icon: Icons.emoji_emotions_outlined,
                      tip: context.tr('Emoji einfügen', 'Insert emoji'),
                      onTap: () async {
                        final picked = await showEmojiPicker(context);
                        if (picked != null && mounted) {
                          insertEmojiAtCursor(_bodyCtrl, picked);
                          setState(() {});
                        }
                      },
                    ),
                    _FmtBtn(
                      icon: Icons.warning_amber_rounded,
                      tip: context.tr('Inhaltswarnung (CW) ein/aus', 'Toggle Content Warning (CW)'),
                      active: _showCw,
                      onTap: () => setState(() => _showCw = !_showCw),
                    ),
                    if (ref.watch(pollConfigProvider).isSupported ||
                        widget.editStatus?.poll != null)
                      _FmtBtn(
                        icon: Icons.poll_outlined,
                        tip: context.tr(
                          'Umfrage hinzufügen / entfernen',
                          'Add / remove poll',
                        ),
                        active: _pollEnabled,
                        onTap: () => _togglePollBuilder(ref.read(pollConfigProvider)),
                      ),
                    _FmtBtn(
                      icon: Icons.schedule_rounded,
                      tip: context.tr('Veröffentlichung planen', 'Schedule post'),
                      active: _scheduledAt != null,
                      onTap: _pickSchedule,
                    ),
                    const SizedBox(width: 8),
                    _buildViewModeToggle(context),
                  ],
                ),
                const SizedBox(height: 8),
              ];

              final attachmentsAndStatus = <Widget>[
                if (_pollEnabled) ...[
                  const SizedBox(height: 10),
                  _buildPollBuilderCard(context, ref.watch(pollConfigProvider)),
                ],
                if (_scheduledAt != null) ...[
                  const SizedBox(height: 8),
                  Align(
                    alignment: Alignment.centerLeft,
                    child: Chip(
                      avatar: const Icon(Icons.schedule, size: 16),
                      label: Text(
                        context.tr(
                          'Geplant: ${DateFormat('dd.MM.yyyy HH:mm').format(_scheduledAt!)}',
                          'Scheduled: ${DateFormat('yyyy-MM-dd HH:mm').format(_scheduledAt!)}',
                        ),
                      ),
                      onDeleted: () => setState(() => _scheduledAt = null),
                    ),
                  ),
                ],
                if (_uploading)
                  Padding(
                    padding: const EdgeInsets.only(top: 8),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        const LinearProgressIndicator(),
                        if (_uploadStatusText != null) ...[
                          const SizedBox(height: 4),
                          Text(
                            _uploadStatusText!,
                            style: Theme.of(context)
                                .textTheme
                                .bodySmall
                                ?.copyWith(color: cs.primary),
                          ),
                        ],
                      ],
                    ),
                  ),
                if (_uploadedMedia.isNotEmpty) ...[
                  const SizedBox(height: 8),
                  Wrap(
                    spacing: 8,
                    runSpacing: 6,
                    children: _uploadedMedia
                        .map(
                          (m) => InputChip(
                            avatar: const Icon(Icons.image_outlined, size: 16),
                            label: Text(
                              m.description?.isNotEmpty == true
                                  ? m.description!
                                  : context.tr('Anhang #${m.id}', 'Attachment #${m.id}'),
                            ),
                            onDeleted: () => setState(() => _uploadedMedia.remove(m)),
                          ),
                        )
                        .toList(),
                  ),
                ],
              ];

              if (useScrollLayout) {
                final editorHeight = (constraints.maxHeight - 130).clamp(130.0, 420.0);
                return SingleChildScrollView(
                  keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.manual,
                  padding: const EdgeInsets.fromLTRB(16, 12, 16, 10),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      ...headerFields,
                      _buildEditorOrPreview(
                        context,
                        maxChars,
                        expandToFill: false,
                        fixedHeight: editorHeight,
                      ),
                      ...attachmentsAndStatus,
                    ],
                  ),
                );
              }

              return Padding(
                padding: const EdgeInsets.fromLTRB(16, 12, 16, 10),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    ...headerFields,
                    Expanded(
                      child: _buildEditorOrPreview(context, maxChars, expandToFill: true),
                    ),
                    ...attachmentsAndStatus,
                  ],
                ),
              );
            },
          ),
        ),

        // Sticky Bottom Permissions Bar (ALWAYS visible without scrolling!)
        const Divider(height: 1),
        Container(
          width: double.infinity,
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
          decoration: BoxDecoration(
            color: Theme.of(context).cardTheme.color ?? cs.surfaceContainerLow,
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Wrap(
                spacing: 10,
                runSpacing: 8,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 2),
                    decoration: BoxDecoration(
                      color: cs.surfaceContainerHighest.withValues(alpha: 0.45),
                      borderRadius: BorderRadius.circular(10),
                      border: Border.all(
                        color: (_allowGids.isNotEmpty ||
                                _allowCids.isNotEmpty ||
                                _denyGids.isNotEmpty ||
                                _denyCids.isNotEmpty ||
                                _visibility != 'public')
                            ? cs.primary.withValues(alpha: 0.55)
                            : cs.outlineVariant,
                      ),
                    ),
                    child: DropdownButtonHideUnderline(
                      child: DropdownButton<String>(
                        value: _visibility,
                        isDense: true,
                        items: [
                          DropdownMenuItem(
                            value: 'public',
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                const Icon(Icons.public_rounded, size: 16),
                                const SizedBox(width: 6),
                                Text(context.tr('Öffentlich', 'Public')),
                              ],
                            ),
                          ),
                          DropdownMenuItem(
                            value: 'unlisted',
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                const Icon(Icons.lock_open_rounded, size: 16),
                                const SizedBox(width: 6),
                                Text(context.tr('Ungelistet', 'Unlisted')),
                              ],
                            ),
                          ),
                          DropdownMenuItem(
                            value: 'private',
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                const Icon(Icons.group_rounded, size: 16),
                                const SizedBox(width: 6),
                                Text(context.tr('Privat (Standard-ACL)', 'Private (Default ACL)')),
                              ],
                            ),
                          ),
                          DropdownMenuItem(
                            value: 'direct',
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                const Icon(Icons.mail_outline_rounded, size: 16),
                                const SizedBox(width: 6),
                                Text(context.tr('Direkt (@Erwähnte)', 'Direct (@Mentioned)')),
                              ],
                            ),
                          ),
                        ],
                        onChanged: (v) {
                          if (v != null) setState(() => _visibility = v);
                        },
                      ),
                    ),
                  ),
                  if (caps.supportsCirclesAndAcl)
                    FilterChip(
                      avatar: const Icon(Icons.security_rounded, size: 16),
                      label: Text(
                        (_allowGids.isNotEmpty ||
                                _allowCids.isNotEmpty ||
                                _denyGids.isNotEmpty ||
                                _denyCids.isNotEmpty)
                            ? context.tr(
                                '4-Wege-ACL (+${_allowGids.length + _allowCids.length} / -${_denyGids.length + _denyCids.length})',
                                '4-Way ACL (+${_allowGids.length + _allowCids.length} / -${_denyGids.length + _denyCids.length})',
                              )
                            : context.tr(
                                '4-Wege-ACL (Kreise/Kontakte)',
                                '4-Way ACL (Circles/Contacts)',
                              ),
                      ),
                      selected: _showAcl ||
                          _allowGids.isNotEmpty ||
                          _allowCids.isNotEmpty ||
                          _denyGids.isNotEmpty ||
                          _denyCids.isNotEmpty,
                      onSelected: (_) => setState(() => _showAcl = !_showAcl),
                    ),
                  FilterChip(
                    avatar: const Icon(Icons.visibility_off_outlined, size: 16),
                    label: Text(context.tr('Sensible Medien', 'Sensitive media')),
                    selected: _sensitive,
                    onSelected: (v) => setState(() => _sensitive = v),
                  ),
                ],
              ),

              if (caps.supportsCirclesAndAcl && _showAcl) ...[
                const SizedBox(height: 10),
                ConstrainedBox(
                  constraints: BoxConstraints(
                    maxHeight: (MediaQuery.sizeOf(context).height * 0.28).clamp(140.0, 240.0),
                  ),
                  child: SingleChildScrollView(
                    child: Container(
                      padding: const EdgeInsets.all(12),
                      decoration: BoxDecoration(
                        color: cs.surfaceContainerHighest.withValues(alpha: 0.45),
                        borderRadius: BorderRadius.circular(10),
                        border: Border.all(color: cs.outlineVariant),
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            children: [
                              const Icon(Icons.admin_panel_settings_outlined, size: 18),
                              const SizedBox(width: 6),
                              Expanded(
                                child: Text(
                                  context.tr(
                                    'Granulare Friendica-Zugriffsrechte (Allow / Deny)',
                                    'Granular Friendica Access Control (Allow / Deny)',
                                  ),
                                  style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 13),
                                ),
                              ),
                              TextButton.icon(
                                onPressed: _saveAclPreset,
                                icon: const Icon(Icons.bookmark_add_outlined, size: 16),
                                label: Text(context.tr('Als Vorlage', 'Save preset')),
                              ),
                            ],
                          ),
                          if (presets.isNotEmpty) ...[
                            const SizedBox(height: 6),
                            Wrap(
                              spacing: 6,
                              children: presets
                                  .map(
                                    (p) => ActionChip(
                                      label: Text(p.name, style: const TextStyle(fontSize: 11.5)),
                                      onPressed: () => setState(() {
                                        _allowGids
                                          ..clear()
                                          ..addAll(p.allowGids);
                                        _allowCids
                                          ..clear()
                                          ..addAll(p.allowCids);
                                        _denyGids
                                          ..clear()
                                          ..addAll(p.denyGids);
                                        _denyCids
                                          ..clear()
                                          ..addAll(p.denyCids);
                                      }),
                                    ),
                                  )
                                  .toList(),
                            ),
                          ],
                          const SizedBox(height: 8),
                          circlesAsync.when(
                            loading: () => const LinearProgressIndicator(),
                            error: (e, _) => Text(
                              context.tr('Kreise nicht ladbar: $e', 'Failed to load circles: $e'),
                            ),
                            data: (circles) => Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  context.tr(
                                    'Sichtbar für Kreise (Erlauben):',
                                    'Visible to circles (Allow):',
                                  ),
                                  style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600),
                                ),
                                const SizedBox(height: 4),
                                Wrap(
                                  spacing: 6,
                                  runSpacing: 4,
                                  children: circles
                                      .map(
                                        (c) => FilterChip(
                                          label: Text('${c.name} (${c.members.length})',
                                              style: const TextStyle(fontSize: 12)),
                                          selected: _allowGids.contains(c.gid),
                                          visualDensity: VisualDensity.compact,
                                          onSelected: (sel) => setState(() {
                                            if (sel) {
                                              _allowGids.add(c.gid);
                                              _denyGids.remove(c.gid);
                                            } else {
                                              _allowGids.remove(c.gid);
                                            }
                                          }),
                                        ),
                                      )
                                      .toList(),
                                ),
                                const SizedBox(height: 8),
                                Text(
                                  context.tr(
                                    'Ausgeschlossene Kreise (Verweigern):',
                                    'Excluded circles (Deny):',
                                  ),
                                  style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600),
                                ),
                                const SizedBox(height: 4),
                                Wrap(
                                  spacing: 6,
                                  runSpacing: 4,
                                  children: circles
                                      .map(
                                        (c) => FilterChip(
                                          label: Text('${c.name} (${c.members.length})',
                                              style: const TextStyle(fontSize: 12)),
                                          selected: _denyGids.contains(c.gid),
                                          selectedColor: cs.errorContainer,
                                          visualDensity: VisualDensity.compact,
                                          onSelected: (sel) => setState(() {
                                            if (sel) {
                                              _denyGids.add(c.gid);
                                              _allowGids.remove(c.gid);
                                            } else {
                                              _denyGids.remove(c.gid);
                                            }
                                          }),
                                        ),
                                      )
                                      .toList(),
                                ),
                              ],
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ],
            ],
          ),
        ),
      ],
    ),
    ),
    );
  }

  Map<String, String>? _authImageHeaders() {
    final hdr = ref.read(accountsProvider).activeAuthHeader;
    if (hdr == null) {
      _cachedAuthHeader = null;
      _cachedImageHeaders = null;
      return null;
    }
    if (hdr != _cachedAuthHeader) {
      _cachedAuthHeader = hdr;
      _cachedImageHeaders = Map.unmodifiable({'Authorization': hdr});
    }
    return _cachedImageHeaders;
  }

  Widget _buildPollBuilderCard(BuildContext context, PollServerConfig pollConfig) {
    final cs = Theme.of(context).colorScheme;
    final maxOpts = pollConfig.effectiveMaxOptions;
    final maxChars = pollConfig.effectiveMaxChars;
    final isEditingExistingPoll = widget.editStatus?.poll != null;

    final rawPresets = <({int seconds, String de, String en})>[
      (seconds: 300, de: '5 Min.', en: '5 min'),
      (seconds: 1800, de: '30 Min.', en: '30 min'),
      (seconds: 3600, de: '1 Std.', en: '1 hour'),
      (seconds: 21600, de: '6 Std.', en: '6 hours'),
      (seconds: 86400, de: '1 Tag', en: '1 day'),
      (seconds: 259200, de: '3 Tage', en: '3 days'),
      (seconds: 604800, de: '7 Tage', en: '7 days'),
      (seconds: 2592000, de: '30 Tage', en: '30 days'),
    ];
    final validPresets = rawPresets
        .where((p) =>
            p.seconds >= pollConfig.effectiveMinExpiration &&
            p.seconds <= pollConfig.effectiveMaxExpiration)
        .toList();
    final dropdownOptions = validPresets.isNotEmpty
        ? validPresets
        : [(seconds: _pollExpiresInSeconds, de: 'Standard', en: 'Default')];
    final selectedDuration = dropdownOptions.any((p) => p.seconds == _pollExpiresInSeconds)
        ? _pollExpiresInSeconds
        : dropdownOptions.first.seconds;

    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: cs.surfaceContainerHighest.withValues(alpha: 0.35),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: cs.primary.withValues(alpha: 0.35)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Icon(Icons.poll_outlined, size: 18, color: cs.primary),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  context.tr('Umfrage', 'Poll'),
                  style: Theme.of(context)
                      .textTheme
                      .titleSmall
                      ?.copyWith(fontWeight: FontWeight.w700),
                ),
              ),
              TextButton.icon(
                style: TextButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                  foregroundColor: cs.error,
                ),
                onPressed: () => setState(() => _pollEnabled = false),
                icon: const Icon(Icons.close_rounded, size: 16),
                label: Text(context.tr('Entfernen', 'Remove')),
              ),
            ],
          ),
          if (isEditingExistingPoll) ...[
            const SizedBox(height: 4),
            Text(
              context.tr(
                'Hinweis: Wenn du Optionen oder Mehrfachauswahl änderst, setzt der Server die bisherigen Stimmen zurück. Textänderungen allein behalten alle Stimmen.',
                'Note: Changing options or multiple-choice resets existing votes on the server. Editing text only preserves all votes.',
              ),
              style: Theme.of(context)
                  .textTheme
                  .bodySmall
                  ?.copyWith(color: cs.onSurfaceVariant),
            ),
          ],
          const SizedBox(height: 8),
          for (var i = 0; i < _pollOptionCtrls.length; i++) ...[
            Padding(
              padding: const EdgeInsets.only(bottom: 6),
              child: Row(
                children: [
                  Expanded(
                    child: TextField(
                      controller: _pollOptionCtrls[i],
                      maxLength: maxChars,
                      style: const TextStyle(fontSize: 13.5),
                      decoration: InputDecoration(
                        isDense: true,
                        counterText: '',
                        labelText: context.tr('Option ${i + 1}', 'Option ${i + 1}'),
                        border: const OutlineInputBorder(),
                        contentPadding: const EdgeInsets.symmetric(horizontal: 10, vertical: 9),
                      ),
                    ),
                  ),
                  if (_pollOptionCtrls.length > 2) ...[
                    const SizedBox(width: 4),
                    IconButton(
                      tooltip: context.tr('Option entfernen', 'Remove option'),
                      visualDensity: VisualDensity.compact,
                      icon: const Icon(Icons.remove_circle_outline_rounded, size: 19),
                      onPressed: () => setState(() {
                        final removed = _pollOptionCtrls.removeAt(i);
                        removed.dispose();
                      }),
                    ),
                  ],
                ],
              ),
            ),
          ],
          Wrap(
            spacing: 10,
            runSpacing: 6,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              if (_pollOptionCtrls.length < maxOpts)
                OutlinedButton.icon(
                  style: OutlinedButton.styleFrom(visualDensity: VisualDensity.compact),
                  onPressed: () => setState(() => _pollOptionCtrls.add(TextEditingController())),
                  icon: const Icon(Icons.add_rounded, size: 16),
                  label: Text(context.tr('Option hinzufügen', 'Add option')),
                ),
              FilterChip(
                label: Text(
                  context.tr('Mehrfachauswahl', 'Multiple choice'),
                  style: const TextStyle(fontSize: 12),
                ),
                selected: _pollMultiple,
                visualDensity: VisualDensity.compact,
                onSelected: (v) => setState(() => _pollMultiple = v),
              ),
              FilterChip(
                label: Text(
                  context.tr('Ergebnisse verbergen', 'Hide totals'),
                  style: const TextStyle(fontSize: 12),
                ),
                selected: _pollHideTotals,
                visualDensity: VisualDensity.compact,
                onSelected: (v) => setState(() => _pollHideTotals = v),
              ),
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(Icons.timer_outlined, size: 16, color: cs.onSurfaceVariant),
                  const SizedBox(width: 4),
                  DropdownButtonHideUnderline(
                    child: DropdownButton<int>(
                      isDense: true,
                      value: selectedDuration,
                      items: [
                        for (final p in dropdownOptions)
                          DropdownMenuItem<int>(
                            value: p.seconds,
                            child: Text(
                              context.isDe ? p.de : p.en,
                              style: const TextStyle(fontSize: 12.5),
                            ),
                          ),
                      ],
                      onChanged: (v) {
                        if (v != null) setState(() => _pollExpiresInSeconds = v);
                      },
                    ),
                  ),
                ],
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildViewModeToggle(BuildContext context) {
    final canSplit = MediaQuery.sizeOf(context).width >= 860;
    final effectiveMode =
        (!canSplit && _viewMode == _ComposerViewMode.split) ? _ComposerViewMode.preview : _viewMode;

    return SegmentedButton<_ComposerViewMode>(
      showSelectedIcon: false,
      style: const ButtonStyle(
        visualDensity: VisualDensity.compact,
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
      ),
      segments: [
        ButtonSegment(
          value: _ComposerViewMode.write,
          icon: const Icon(Icons.edit_outlined, size: 15),
          label: Text(context.tr('Schreiben', 'Write'), style: const TextStyle(fontSize: 12)),
        ),
        if (canSplit)
          const ButtonSegment(
            value: _ComposerViewMode.split,
            icon: Icon(Icons.vertical_split_rounded, size: 15),
            label: Text('Split', style: TextStyle(fontSize: 12)),
          ),
        ButtonSegment(
          value: _ComposerViewMode.preview,
          icon: const Icon(Icons.visibility_outlined, size: 15),
          label: Text(context.tr('Vorschau', 'Preview'), style: const TextStyle(fontSize: 12)),
        ),
      ],
      selected: {effectiveMode},
      onSelectionChanged: (s) => setState(() => _viewMode = s.first),
    );
  }

  Widget _buildEditorOrPreview(
    BuildContext context,
    int maxChars, {
    required bool expandToFill,
    double? fixedHeight,
  }) {
    final cs = Theme.of(context).colorScheme;
    final size = MediaQuery.sizeOf(context);
    final canSplit = size.width >= 860;
    final effectiveMode =
        (!canSplit && _viewMode == _ComposerViewMode.split) ? _ComposerViewMode.preview : _viewMode;
    final fallbackHeight = fixedHeight ?? (size.height * 0.34).clamp(160.0, 320.0);

    final spellEnabled = ref.watch(spellCheckEnabledProvider);
    final editor = TextField(
      controller: _bodyCtrl,
      focusNode: _bodyFocusNode,
      expands: true,
      maxLines: null,
      minLines: null,
      cursorOpacityAnimates: false,
      textAlignVertical: TextAlignVertical.top,
      spellCheckConfiguration: RarounicSpellCheck.configuration(
        context,
        enabled: spellEnabled,
      ),
      contextMenuBuilder: RarounicSpellCheck.contextMenuBuilder,
      onChanged: (_) => setState(() {}),
      decoration: InputDecoration(
        hintText: context.tr(
          'Schreibe deinen Beitrag (BBCode & Markdown werden unterstützt)…',
          'Write your post (BBCode & Markdown supported)…',
        ),
        border: const OutlineInputBorder(),
        contentPadding: const EdgeInsets.all(14),
      ),
    );

    return ListenableBuilder(
      listenable: Listenable.merge([_bodyCtrl, _titleCtrl, _cwCtrl]),
      builder: (context, _) {
        final previewCard = _buildLivePreviewCard(context);

        final Widget mainArea = switch (effectiveMode) {
          _ComposerViewMode.write => editor,
          _ComposerViewMode.preview => previewCard,
          // Live Split View: Editor (Left) + Real Card Preview (Right) with identical height
          _ComposerViewMode.split => Row(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Expanded(child: editor),
                const SizedBox(width: 14),
                Expanded(child: previewCard),
              ],
            ),
        };

        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            MentionAutocompleteBar(
              controller: _bodyCtrl,
              focusNode: _bodyFocusNode,
              enableBangGroups: ref.watch(serverCapabilitiesProvider).isFriendica,
              priorityAccounts: [
                if (widget.replyTo != null) widget.replyTo!.account,
                if (widget.quoteStatus != null) widget.quoteStatus!.account,
              ],
            ),
            if (expandToFill)
              Expanded(child: mainArea)
            else
              SizedBox(height: fallbackHeight, child: mainArea),
            const SizedBox(height: 6),
            Text(
              context.tr(
                '${_bodyCtrl.text.length} / $maxChars Zeichen',
                '${_bodyCtrl.text.length} / $maxChars characters',
              ),
              style: Theme.of(context).textTheme.bodySmall?.copyWith(color: cs.onSurfaceVariant),
            ),
          ],
        );
      },
    );
  }

  Widget _buildLivePreviewCard(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final active = ref.watch(accountsProvider).activeAccount;
    final title = _titleCtrl.text.trim();
    final cw = _showCw ? _cwCtrl.text.trim() : '';
    final rawBody = _bodyCtrl.text;
    final previewHtml = FriendicaBbcodePreview.toHtml(rawBody);
    final headers = _authImageHeaders();

    final hasCustomAcl = _allowGids.isNotEmpty ||
        _allowCids.isNotEmpty ||
        _denyGids.isNotEmpty ||
        _denyCids.isNotEmpty;
    final visIcon = hasCustomAcl
        ? Icons.shield_outlined
        : switch (_visibility) {
            'public' => Icons.public_rounded,
            'unlisted' => Icons.lock_open_rounded,
            'private' => Icons.group_rounded,
            _ => Icons.mail_outline_rounded,
          };
    final visLabel = hasCustomAcl
        ? context.tr('4-Wege-ACL', '4-Way ACL')
        : switch (_visibility) {
            'public' => context.tr('Öffentlich', 'Public'),
            'unlisted' => context.tr('Nicht gelistet', 'Unlisted'),
            'private' => context.tr('Nur Kontakte', 'Contacts only'),
            _ => context.tr('Direkt', 'Direct'),
          };

    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: Theme.of(context).cardTheme.color ?? cs.surfaceContainerLow,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: cs.primary.withValues(alpha: 0.45)),
      ),
      child: SingleChildScrollView(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
          // Live Preview Header (matches real StatusCard look)
          Row(
            children: [
              CircleAvatar(
                radius: 18,
                backgroundColor: cs.primaryContainer,
                backgroundImage: (active?.avatarUrl.isNotEmpty == true)
                    ? CachedNetworkImageProvider(active!.avatarUrl)
                    : null,
                child: (active?.avatarUrl.isEmpty ?? true)
                    ? Icon(Icons.person_rounded, size: 18, color: cs.onPrimaryContainer)
                    : null,
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      active?.displayName ?? context.tr('Vorschau', 'Preview'),
                      style: const TextStyle(fontWeight: FontWeight.w700, fontSize: 13.5),
                      overflow: TextOverflow.ellipsis,
                    ),
                    Text(
                      '${active?.fullHandle ?? ''} • ${context.tr('Gerade eben', 'Just now')}',
                      style: TextStyle(fontSize: 11, color: cs.onSurfaceVariant),
                      overflow: TextOverflow.ellipsis,
                    ),
                  ],
                ),
              ),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                decoration: BoxDecoration(
                  color: cs.primaryContainer.withValues(alpha: 0.45),
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(visIcon, size: 13, color: cs.primary),
                    const SizedBox(width: 4),
                    Text(
                      visLabel,
                      style: TextStyle(
                        fontSize: 10.5,
                        fontWeight: FontWeight.w700,
                        color: cs.primary,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),

          const SizedBox(height: 10),

          // Optional CW Banner
          if (cw.isNotEmpty) ...[
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
              decoration: BoxDecoration(
                color: cs.errorContainer.withValues(alpha: 0.35),
                borderRadius: BorderRadius.circular(10),
                border: Border.all(color: cs.error.withValues(alpha: 0.4)),
              ),
              child: Row(
                children: [
                  Icon(Icons.warning_amber_rounded, size: 16, color: cs.error),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      'CW: $cw',
                      style: const TextStyle(fontWeight: FontWeight.w700, fontSize: 12.5),
                    ),
                  ),
                  TextButton(
                    onPressed: () => setState(() => _previewCwExpanded = !_previewCwExpanded),
                    child: Text(
                      _previewCwExpanded
                          ? context.tr('Verbergen', 'Hide')
                          : context.tr('Anzeigen', 'Show'),
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 8),
          ],

          if (cw.isEmpty || _previewCwExpanded) ...[
            // Optional Friendica Post Title
            if (title.isNotEmpty) ...[
              Text(
                title,
                style: Theme.of(context)
                    .textTheme
                    .titleMedium
                    ?.copyWith(fontWeight: FontWeight.w800),
              ),
              const SizedBox(height: 6),
            ],

            if (previewHtml.isEmpty && _uploadedMedia.isEmpty)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 28),
                child: Center(
                  child: Text(
                    context.tr(
                      'Deine Live-Beitragsvorschau erscheint hier automatisch beim Tippen…',
                      'Your live post preview appears here automatically as you type…',
                    ),
                    textAlign: TextAlign.center,
                    style: TextStyle(color: cs.onSurfaceVariant, fontSize: 12.5),
                  ),
                ),
              )
            else if (previewHtml.isNotEmpty)
              FriendicaHtmlBody(
                html: previewHtml,
                imageHeaders: headers,
                livePreview: true,
              ),

            // Attached media thumbnails (when uploaded via paperclip)
            if (_uploadedMedia.isNotEmpty) ...[
              const SizedBox(height: 10),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: _uploadedMedia
                    .where((m) => m.url.isNotEmpty)
                    .map(
                      (m) => ClipRRect(
                        borderRadius: BorderRadius.circular(10),
                        child: CachedNetworkImage(
                          imageUrl: m.previewUrl?.isNotEmpty == true ? m.previewUrl! : m.url,
                          httpHeaders: headers,
                          width: 140,
                          height: 100,
                          fit: BoxFit.cover,
                        ),
                      ),
                    )
                    .toList(),
              ),
            ],
          ],
        ],
        ),
      ),
    );
  }
}

class _FmtBtn extends StatelessWidget {
  const _FmtBtn({
    required this.icon,
    required this.tip,
    required this.onTap,
    this.active = false,
  });

  final IconData icon;
  final String tip;
  final VoidCallback onTap;
  final bool active;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Tooltip(
      message: tip,
      child: IconButton(
        visualDensity: VisualDensity.compact,
        style: active
            ? IconButton.styleFrom(
                backgroundColor: cs.primaryContainer,
                foregroundColor: cs.onPrimaryContainer,
              )
            : null,
        onPressed: onTap,
        icon: Icon(icon, size: 19),
      ),
    );
  }
}
