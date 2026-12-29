// SPDX-License-Identifier: AGPL-3.0-or-later

import 'dart:async';
import 'dart:convert';

import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../app/theme.dart';
import '../../core/l10n/app_l10n.dart';
import '../../core/models/friendica_models.dart';
import '../../core/push/unified_push_service.dart';
import '../../core/state/app_providers.dart';
import '../../core/xmpp/xmpp_models.dart';
import '../../core/xmpp/xmpp_provider.dart';
import '../../shared/platform_logo.dart';
import '../../shared/responsive_dialog.dart';
import '../auth/login_screen.dart';
import '../composer/composer_dialog.dart';
import '../modules/contacts_circles_view.dart';
import '../modules/events_view.dart';
import '../modules/messages_view.dart';
import '../modules/notifications_view.dart';
import '../modules/photos_view.dart';
import '../modules/search_filters_view.dart';
import '../profile/profile_view.dart';
import '../settings/settings_center_view.dart';
import '../thread/thread_view.dart';
import '../timeline/timeline_view.dart';
import '../xmpp/xmpp_chat_panel.dart';
import 'command_palette.dart';

enum _Section {
  timeline,
  notifications,
  messages,
  events,
  photos,
  contacts,
  search,
  profile,
  settings,
}

class HomeShell extends ConsumerStatefulWidget {
  const HomeShell({super.key});

  @override
  ConsumerState<HomeShell> createState() => _HomeShellState();
}

class _HomeShellState extends ConsumerState<HomeShell> {
  static const _prefSectionKey = 'last_section_v1';
  static const _prefStreamKey = 'last_stream_v1';
  static const _prefExpandedKey = 'sidebar_expanded_v1';
  static const _deckColumnWidth = 430.0;
  static const _deckColumnGap = 10.0;
  static const _deckColumnStep = _deckColumnWidth + _deckColumnGap;

  _Section _section = _Section.timeline;
  int _settingsInitialTab = SettingsCenterView.tabApp;
  int _settingsTabRequestSeq = 0;
  TimelineSpec _activeStream = const TimelineSpec(kind: 'home', title: 'Netzwerk');
  Map<String, bool> _expandedSections = {'circles': true};
  bool _workspaceRestored = false;
  bool _editingSidebar = false;
  AppAccent? _accentBeforeMenu;
  _Section? _lastSavedSection;
  String? _lastSavedStreamJson;
  Timer? _badgePollTimer;
  StreamSubscription<String>? _pushTapSub;
  StreamSubscription<void>? _pushMsgSub;
  final ScrollController _deckScrollCtrl = ScrollController();
  bool _deckCanScrollLeft = false;
  bool _deckCanScrollRight = false;
  DateTime? _lastWheelZoomAt;

  @override
  void initState() {
    super.initState();
    _deckScrollCtrl.addListener(_syncDeckScrollButtons);
    Future.microtask(_restoreWorkspace);
    if (UnifiedPushService.isSupportedPlatform) {
      // Triggers UnifiedPushNotifier only to check persisted opt-in preference
      // (remains completely idle when push is disabled — the default).
      Future.microtask(() {
        if (!mounted) return;
        ref.read(unifiedPushProvider);
      });
      _pushTapSub = UnifiedPushService.instance.notificationTaps.listen((_) {
        if (!mounted) return;
        setState(() => _section = _Section.notifications);
        ref.invalidate(unreadNotificationCountProvider);
      });
      _pushMsgSub = UnifiedPushService.instance.incomingMessages.listen((_) {
        if (!mounted) return;
        ref.invalidate(unreadNotificationCountProvider);
      });
    }
    _badgePollTimer = Timer.periodic(const Duration(minutes: 2), (_) {
      if (!mounted) return;
      ref.invalidate(unreadNotificationCountProvider);
      ref.invalidate(unreadDmCountProvider);
    });
  }

  @override
  void dispose() {
    _pushTapSub?.cancel();
    _pushMsgSub?.cancel();
    _badgePollTimer?.cancel();
    _deckScrollCtrl.removeListener(_syncDeckScrollButtons);
    _deckScrollCtrl.dispose();
    super.dispose();
  }

  void _syncDeckScrollButtons() {
    if (!mounted) return;
    final hasClients = _deckScrollCtrl.hasClients;
    final left = hasClients && _deckScrollCtrl.position.pixels > 4.0;
    final right = hasClients &&
        _deckScrollCtrl.position.maxScrollExtent > 4.0 &&
        _deckScrollCtrl.position.pixels < _deckScrollCtrl.position.maxScrollExtent - 4.0;
    if (left != _deckCanScrollLeft || right != _deckCanScrollRight) {
      setState(() {
        _deckCanScrollLeft = left;
        _deckCanScrollRight = right;
      });
    }
  }

  void _scrollDeckBy(double delta, {bool animate = true}) {
    if (!_deckScrollCtrl.hasClients) return;
    final pos = _deckScrollCtrl.position;
    if (pos.maxScrollExtent <= 0) return;
    final target = (pos.pixels + delta).clamp(0.0, pos.maxScrollExtent);
    if (animate) {
      _deckScrollCtrl.animateTo(
        target,
        duration: const Duration(milliseconds: 240),
        curve: Curves.easeOutCubic,
      );
    } else {
      _deckScrollCtrl.jumpTo(target);
    }
  }

  void _scrollDeckToEndAfterFrame() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_deckScrollCtrl.hasClients) return;
      final maxExtent = _deckScrollCtrl.position.maxScrollExtent;
      if (maxExtent > 0) {
        _deckScrollCtrl.animateTo(
          maxExtent,
          duration: const Duration(milliseconds: 280),
          curve: Curves.easeOutCubic,
        );
      }
      _syncDeckScrollButtons();
    });
  }

  Future<void> _restoreWorkspace() async {
    final db = ref.read(localDatabaseProvider);
    final savedSec = await db.getPref(_prefSectionKey);
    final savedStreamRaw = await db.getPref(_prefStreamKey);
    final savedExpandedRaw = await db.getPref(_prefExpandedKey);

    _Section nextSec = _section;
    if (savedSec != null && savedSec.isNotEmpty) {
      nextSec = _Section.values.firstWhere(
        (s) => s.name == savedSec,
        orElse: () => _Section.timeline,
      );
    }

    // If the app was cold-launched by tapping a local UnifiedPush notification,
    // open Notifications directly instead of restoring the previous section.
    if (UnifiedPushService.isSupportedPlatform) {
      final pushCfg = await UnifiedPushService.instance.loadConfig(db);
      if (pushCfg.enabled &&
          await UnifiedPushService.instance.launchedFromNotification()) {
        nextSec = _Section.notifications;
      }
    }

    TimelineSpec nextStream = _activeStream;
    if (savedStreamRaw != null && savedStreamRaw.isNotEmpty) {
      try {
        final decoded = jsonDecode(savedStreamRaw);
        if (decoded is Map<String, dynamic>) {
          nextStream = TimelineSpec.fromJson(decoded);
        }
      } catch (_) {}
    }

    final nextExpanded = Map<String, bool>.from(_expandedSections);
    if (savedExpandedRaw != null && savedExpandedRaw.isNotEmpty) {
      try {
        final decoded = jsonDecode(savedExpandedRaw);
        if (decoded is Map) {
          for (final entry in decoded.entries) {
            if (entry.key is String && entry.value is bool) {
              nextExpanded[entry.key as String] = entry.value as bool;
            }
          }
        }
      } catch (_) {}
    }

    _lastSavedSection = nextSec;
    _lastSavedStreamJson = jsonEncode(nextStream.toJson());
    if (mounted) {
      setState(() {
        _section = nextSec;
        _activeStream = nextStream;
        _expandedSections = nextExpanded;
        _workspaceRestored = true;
      });
    } else {
      _expandedSections = nextExpanded;
      _workspaceRestored = true;
    }
  }

  bool _isSectionExpanded(String id, {bool fallback = false}) =>
      _expandedSections[id] ?? fallback;

  void _setSectionExpanded(String id, bool expanded) {
    if (_expandedSections[id] == expanded) return;
    _expandedSections[id] = expanded;
    if (_workspaceRestored) {
      ref
          .read(localDatabaseProvider)
          .setPref(_prefExpandedKey, jsonEncode(_expandedSections));
    }
  }

  void _persistWorkspaceIfChanged() {
    if (!_workspaceRestored) return;
    final db = ref.read(localDatabaseProvider);
    if (_lastSavedSection != _section) {
      _lastSavedSection = _section;
      db.setPref(_prefSectionKey, _section.name);
    }
    final streamJson = jsonEncode(_activeStream.toJson());
    if (_lastSavedStreamJson != streamJson) {
      _lastSavedStreamJson = streamJson;
      db.setPref(_prefStreamKey, streamJson);
    }
  }

  void _openStream(TimelineSpec spec) {
    // Always leave Deck mode when explicitly opening a single stream (e.g. Circle, Hashtag, Forum).
    ref.read(deckModeProvider.notifier).set(false);
    setState(() {
      _section = _Section.timeline;
      _activeStream = spec;
    });
    _persistWorkspaceIfChanged();
  }

  Future<void> _addStreamToDeck(TimelineSpec spec) async {
    final existing = ref.read(deckColumnsProvider);
    final alreadyInDeck = existing.any((c) => c.cacheKey == spec.cacheKey);
    if (!alreadyInDeck) {
      await ref.read(deckColumnsProvider.notifier).addColumn(spec);
    }
    if (!mounted) return;
    final displayTitle = spec.localizedTitle(context.isDe);
    final alreadyViewingDeck = ref.read(deckModeProvider) && _section == _Section.timeline;
    final messenger = ScaffoldMessenger.of(context);
    messenger
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          persist: false,
          duration: const Duration(seconds: 4),
          showCloseIcon: true,
          content: Text(
            alreadyInDeck
                ? context.tr(
                    '„$displayTitle“ ist bereits im Multi-Deck.',
                    '"$displayTitle" is already in Multi-Deck.',
                  )
                : context.tr(
                    '„$displayTitle“ zum Multi-Deck hinzugefügt.',
                    'Added "$displayTitle" to Multi-Deck.',
                  ),
          ),
          action: alreadyViewingDeck
              ? null
              : SnackBarAction(
                  label: context.tr('Deck öffnen', 'Open Deck'),
                  onPressed: () {
                    messenger.hideCurrentSnackBar();
                    ref.read(deckModeProvider.notifier).set(true);
                    setState(() => _section = _Section.timeline);
                  },
                ),
        ),
      );
  }

  void _openHashtag(String tag) {
    final clean = tag.replaceFirst('#', '');
    _openStream(TimelineSpec(kind: 'tag', title: '#$clean', param: clean));
  }

  void _selectStatus(FriendicaStatus status, bool hasSplitPane) {
    if (hasSplitPane) {
      ref.read(selectedThreadProvider.notifier).select(status);
    } else {
      Navigator.of(context).push(
        MaterialPageRoute(
          builder: (_) => Scaffold(
            body: SafeArea(
              child: ThreadView(
                rootStatus: status,
                showCloseButton: true,
                onClose: () => Navigator.of(context).pop(),
                onOpenHashtag: (tag) {
                  Navigator.of(context).pop();
                  _openHashtag(tag);
                },
              ),
            ),
          ),
        ),
      );
    }
  }

  Future<void> _openComposer() async {
    await showComposerDialog(context);
  }

  void _openCommandPalette(bool isDesktop, bool hasSplitPane) {
    final caps = ref.read(serverCapabilitiesProvider);
    final lists = ref.read(listsProvider).asData?.value ?? const <FriendicaList>[];
    final followedTags = ref.read(followedTagsProvider).asData?.value ?? const <String>[];
    final actions = <PaletteAction>[
      PaletteAction(
        title: context.tr('Neuer Beitrag', 'New post'),
        subtitle: caps.isFriendica
            ? context.tr(
                'Composer mit Titel, BBCode, 4-Wege-ACL & Medien öffnen',
                'Open composer with title, BBCode, 4-way ACL & media',
              )
            : context.tr(
                'Composer für neuen Beitrag & Medien öffnen',
                'Open composer for a new post & media',
              ),
        icon: Icons.edit_rounded,
        badge: isMobilePlatform ? null : context.tr('Strg+N', 'Ctrl+N'),
        onRun: _openComposer,
      ),
      PaletteAction(
        title: context.tr('XMPP Chat ein-/ausblenden', 'Toggle XMPP Chat'),
        subtitle: context.tr(
          'Direktes Chat-Seitenpanel öffnen oder schließen',
          'Open or close the direct chat side panel',
        ),
        icon: Icons.chat_rounded,
        badge: isMobilePlatform ? null : context.tr('Strg+M', 'Ctrl+M'),
        onRun: () => ref.read(xmppProvider.notifier).togglePanel(),
      ),
      if (isDesktop)
        PaletteAction(
          title: context.tr(
            'Multi-Spalten Deck-Modus umschalten',
            'Toggle Multi-Column Deck Mode',
          ),
          subtitle: context.tr(
            'Mehrere Friendica-Streams nebeneinander anzeigen',
            'View multiple Friendica streams side by side',
          ),
          icon: Icons.view_column_rounded,
          badge: isMobilePlatform ? null : context.tr('Strg+D', 'Ctrl+D'),
          onRun: () {
            ref.read(deckModeProvider.notifier).toggle();
            setState(() => _section = _Section.timeline);
          },
        ),
      PaletteAction(
        title: context.tr('Netzwerk (Home)', 'Network (Home)'),
        subtitle: context.tr('Persönliche Friendica-Timeline', 'Personal Friendica timeline'),
        icon: Icons.dynamic_feed_rounded,
        onRun: () => _openStream(const TimelineSpec(kind: 'home', title: 'Netzwerk')),
      ),
      PaletteAction(
        title: context.tr('Persönlich', 'Personal'),
        subtitle: context.tr(
          'Erwähnungen und persönliche Interaktionen',
          'Mentions and personal interactions',
        ),
        icon: Icons.alternate_email_rounded,
        onRun: () => _openStream(const TimelineSpec(kind: 'personal', title: 'Persönlich')),
      ),
      if (caps.supportsCirclesAndAcl)
        PaletteAction(
          title: context.tr(
            'Kreise, Kontakte & Geplante Posts',
            'Circles, Contacts & Scheduled Posts',
          ),
          subtitle: context.tr(
            'Kreise verwalten, Verzeichnis & geplante Beiträge',
            'Manage circles, directory & scheduled posts',
          ),
          icon: Icons.groups_rounded,
          onRun: () => setState(() => _section = _Section.contacts),
        ),
      if (caps.supportsEvents)
        PaletteAction(
          title: context.tr('Kalender & Events', 'Calendar & Events'),
          subtitle: context.tr(
            'Monatskalender, Geburtstage & Termine',
            'Monthly calendar, birthdays & appointments',
          ),
          icon: Icons.calendar_month_rounded,
          onRun: () => setState(() => _section = _Section.events),
        ),
      if (caps.supportsDirectMessages)
        PaletteAction(
          title: context.tr('Private Nachrichten', 'Direct Messages'),
          subtitle: context.tr('Gruppierte Direktnachrichten', 'Grouped direct messages'),
          icon: Icons.forum_rounded,
          onRun: () => setState(() => _section = _Section.messages),
        ),
      if (caps.supportsPhotoAlbums)
        PaletteAction(
          title: context.tr('Fotos & Fotoalben', 'Photos & Albums'),
          subtitle: context.tr('Eigene Alben, Uploads & Galerie', 'Your albums, uploads & gallery'),
          icon: Icons.photo_library_rounded,
          onRun: () => setState(() => _section = _Section.photos),
        ),
      PaletteAction(
        title: context.tr('Mein Profil', 'My Profile'),
        subtitle: context.tr(
          'Profilbild, Titelbild, Bio & eigene Beiträge',
          'Avatar, header image, bio & your posts',
        ),
        icon: Icons.account_circle_rounded,
        onRun: () => setState(() => _section = _Section.profile),
      ),
      PaletteAction(
        title: context.tr(
          'App-Einstellungen & Design',
          'App Settings & Appearance',
        ),
        subtitle: context.tr(
          'Darkmode, Schriftgröße, Streams, Push, XMPP & Cache (ohne Server-Abruf)',
          'Dark mode, font size, streams, push, XMPP & cache (local only)',
        ),
        icon: Icons.palette_outlined,
        badge: isMobilePlatform ? null : context.tr('Strg+,', 'Ctrl+,'),
        onRun: () => _openSettings(tab: SettingsCenterView.tabApp),
      ),
      PaletteAction(
        title: context.tr(
          'Server-Einstellungen & Addons (WebView)',
          'Server Settings & Addons (WebView)',
        ),
        subtitle: context.tr(
          'Friendica-/Mastodon-Konto, 2FA, Addons & Konnektoren auf dem Server',
          'Friendica/Mastodon account, 2FA, addons & connectors on your server',
        ),
        icon: Icons.public_rounded,
        onRun: () => _openSettings(tab: SettingsCenterView.tabServer),
      ),
      for (final l in lists)
        PaletteAction(
          title: l.title,
          subtitle: switch (l.kind) {
            FriendicaListKind.circle => context.tr('Kreis-Stream öffnen', 'Open circle stream'),
            FriendicaListKind.channel => context.tr('Kanal-Stream öffnen', 'Open channel stream'),
            FriendicaListKind.group => context.tr('Forum/Gruppe öffnen', 'Open forum/group'),
          },
          icon: switch (l.kind) {
            FriendicaListKind.circle => Icons.donut_large_rounded,
            FriendicaListKind.channel => Icons.auto_awesome_rounded,
            FriendicaListKind.group => Icons.forum_outlined,
          },
          onRun: () => _openStream(TimelineSpec(kind: 'list', title: l.title, param: l.id)),
        ),
      for (final tag in followedTags)
        PaletteAction(
          title: '#$tag',
          subtitle: context.tr('Gefolgter Hashtag', 'Followed hashtag'),
          icon: Icons.tag_rounded,
          onRun: () => _openHashtag(tag),
        ),
    ];

    showCommandPalette(
      context,
      actions: actions,
      onSelectStatus: (s) => _selectStatus(s, hasSplitPane),
    );
  }

  Future<void> _addDeckColumnDialog() async {
    final lists = ref.read(listsProvider).asData?.value ?? const <FriendicaList>[];
    final followedTags = ref.read(followedTagsProvider).asData?.value ?? const <String>[];
    final activeKeys = ref.read(deckColumnsProvider).map((c) => c.cacheKey).toSet();

    final circles = lists.where((l) => l.kind == FriendicaListKind.circle).toList();
    final groups = lists.where((l) => l.kind == FriendicaListKind.group).toList();
    final channels = lists.where((l) => l.kind == FriendicaListKind.channel).toList();

    final picked = await showDialog<TimelineSpec>(
      context: context,
      builder: (ctx) {
        final cs = Theme.of(ctx).colorScheme;

        Widget sectionHeader(String title) => Padding(
              padding: const EdgeInsets.fromLTRB(12, 12, 12, 4),
              child: Text(
                title.toUpperCase(),
                style: Theme.of(ctx).textTheme.labelSmall?.copyWith(
                      color: cs.onSurfaceVariant,
                      fontWeight: FontWeight.w800,
                      letterSpacing: 0.7,
                    ),
              ),
            );

        Widget itemTile(TimelineSpec spec, IconData icon, {Color? iconColor}) {
          final isOpen = activeKeys.contains(spec.cacheKey);
          return ListTile(
            dense: true,
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
            leading: Icon(icon, size: 19, color: iconColor ?? cs.onSurfaceVariant),
            title: Text(
              spec.localizedTitle(ctx.isDe),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontWeight: isOpen ? FontWeight.w700 : FontWeight.w500,
              ),
            ),
            trailing: isOpen
                ? Icon(Icons.check_rounded, size: 16, color: cs.primary)
                : null,
            onTap: () => Navigator.pop(ctx, spec),
          );
        }

        return AlertDialog(
          insetPadding: responsiveDialogInsetPadding(ctx),
          title: Text(ctx.tr('Deck-Spalte hinzufügen', 'Add Deck Column')),
          content: ResponsiveDialogContent(
            size: DialogSize.compact,
            desktopHeight: 500,
            mobileHeight: 420,
            child: ListView(
              children: [
                sectionHeader(ctx.tr('Streams', 'Streams')),
                itemTile(
                  const TimelineSpec(kind: 'home', title: 'Netzwerk'),
                  Icons.home_outlined,
                ),
                itemTile(
                  const TimelineSpec(kind: 'personal', title: 'Persönlich'),
                  Icons.person_outline_rounded,
                ),
                itemTile(
                  const TimelineSpec(kind: 'local', title: 'Lokale Community'),
                  Icons.groups_2_outlined,
                ),
                itemTile(
                  const TimelineSpec(kind: 'federated', title: 'Globales Fediverse'),
                  Icons.public_rounded,
                ),
                itemTile(
                  const TimelineSpec(kind: 'bookmarks', title: 'Lesezeichen'),
                  Icons.bookmark_border_rounded,
                ),
                if (circles.isNotEmpty) ...[
                  sectionHeader(ctx.tr('Kreise', 'Circles')),
                  for (final c in circles)
                    itemTile(
                      TimelineSpec(kind: 'list', title: c.title, param: c.id),
                      Icons.donut_large_rounded,
                      iconColor: cs.primary,
                    ),
                ],
                if (groups.isNotEmpty) ...[
                  sectionHeader(ctx.tr('Gruppen & Foren', 'Groups & Forums')),
                  for (final g in groups)
                    itemTile(
                      TimelineSpec(kind: 'list', title: g.title, param: g.id),
                      Icons.forum_outlined,
                      iconColor: cs.primary,
                    ),
                ],
                if (channels.isNotEmpty) ...[
                  sectionHeader(ctx.tr('Kanäle', 'Channels')),
                  for (final ch in channels)
                    itemTile(
                      TimelineSpec(kind: 'list', title: ch.title, param: ch.id),
                      Icons.auto_awesome_rounded,
                      iconColor: cs.primary,
                    ),
                ],
                if (followedTags.isNotEmpty) ...[
                  sectionHeader(ctx.tr('Gefolgte Hashtags', 'Followed Hashtags')),
                  for (final tag in followedTags)
                    itemTile(
                      TimelineSpec(kind: 'tag', title: '#$tag', param: tag),
                      Icons.tag_rounded,
                      iconColor: cs.primary,
                    ),
                ],
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: Text(ctx.tr('Abbrechen', 'Cancel')),
            ),
          ],
        );
      },
    );
    if (picked != null) {
      await ref.read(deckColumnsProvider.notifier).addColumn(picked);
      _scrollDeckToEndAfterFrame();
    }
  }

  @override
  Widget build(BuildContext context) {
    _persistWorkspaceIfChanged();
    final width = MediaQuery.of(context).size.width;
    final isDesktop = width >= 960;
    final selectedThread = ref.watch(selectedThreadProvider);
    final unreadCount = ref.watch(unreadNotificationCountProvider).asData?.value ?? 0;
    final unreadDmCount = ref.watch(unreadDmCountProvider).asData?.value ?? 0;
    final caps = ref.watch(serverCapabilitiesProvider);
    final xmppState = ref.watch(xmppProvider);
    final hasSplitPane = xmppState.isPanelOpen ? width >= 1460 : width >= 1240;
    final sidebarWidth = width >= 1360 ? 282.0 : 244.0;
    final xmppPanelWidth = width >= 1360 ? 380.0 : 336.0;
    final deckMode = isDesktop && ref.watch(deckModeProvider);

    // If user switched to a Mastodon account while on a Friendica-only section,
    // gracefully fall back to the timeline instead of showing API errors.
    final unsupportedSection = !caps.isFriendica &&
        (_section == _Section.messages ||
            _section == _Section.events ||
            _section == _Section.photos ||
            _section == _Section.contacts);
    if (unsupportedSection) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) setState(() => _section = _Section.timeline);
      });
    }

    void toggleXmppChat() {
      if (isDesktop) {
        ref.read(xmppProvider.notifier).togglePanel();
      } else {
        showModalBottomSheet<void>(
          context: context,
          isScrollControlled: true,
          useSafeArea: true,
          builder: (ctx) => Padding(
            padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(ctx).bottom),
            child: SizedBox(
              height: MediaQuery.sizeOf(ctx).height * 0.90,
              child: XmppChatPanel(onClose: () => Navigator.of(ctx).pop()),
            ),
          ),
        );
      }
    }

    Future<void> adjustFontScale(double delta) async {
      final next = await ref.read(textScaleProvider.notifier).stepBy(delta);
      if (!context.mounted) return;
      final pct = (next * 100).round();
      ScaffoldMessenger.of(context)
        ..clearSnackBars()
        ..showSnackBar(
          SnackBar(
            duration: const Duration(milliseconds: 1100),
            behavior: SnackBarBehavior.floating,
            width: 240,
            content: Text(
              context.tr('Schriftgröße: $pct %', 'Font size: $pct%'),
              textAlign: TextAlign.center,
            ),
          ),
        );
    }

    Future<void> resetFontScale() async {
      await ref.read(textScaleProvider.notifier).reset();
      if (!context.mounted) return;
      ScaffoldMessenger.of(context)
        ..clearSnackBars()
        ..showSnackBar(
          SnackBar(
            duration: const Duration(milliseconds: 1100),
            behavior: SnackBarBehavior.floating,
            width: 240,
            content: Text(
              context.tr('Schriftgröße: 100 %', 'Font size: 100%'),
              textAlign: TextAlign.center,
            ),
          ),
        );
    }

    void zoomIn() => adjustFontScale(TextScaleNotifier.step);
    void zoomOut() => adjustFontScale(-TextScaleNotifier.step);
    void zoomReset() => resetFontScale();

    return CallbackShortcuts(
      bindings: {
        // Windows / Linux (Ctrl)
        const SingleActivator(LogicalKeyboardKey.keyN, control: true): _openComposer,
        const SingleActivator(LogicalKeyboardKey.keyK, control: true): () =>
            _openCommandPalette(isDesktop, hasSplitPane),
        const SingleActivator(LogicalKeyboardKey.keyM, control: true): toggleXmppChat,
        const SingleActivator(LogicalKeyboardKey.keyD, control: true): () {
          if (isDesktop) {
            ref.read(deckModeProvider.notifier).toggle();
            setState(() => _section = _Section.timeline);
          }
        },
        const SingleActivator(LogicalKeyboardKey.comma, control: true): () {
          _openSettings(tab: SettingsCenterView.tabApp);
        },
        const SingleActivator(LogicalKeyboardKey.add, control: true): zoomIn,
        const SingleActivator(LogicalKeyboardKey.add, control: true, shift: true): zoomIn,
        const SingleActivator(LogicalKeyboardKey.equal, control: true): zoomIn,
        const SingleActivator(LogicalKeyboardKey.equal, control: true, shift: true): zoomIn,
        const SingleActivator(LogicalKeyboardKey.numpadAdd, control: true): zoomIn,
        const SingleActivator(LogicalKeyboardKey.minus, control: true): zoomOut,
        const SingleActivator(LogicalKeyboardKey.numpadSubtract, control: true): zoomOut,
        const SingleActivator(LogicalKeyboardKey.digit0, control: true): zoomReset,
        const SingleActivator(LogicalKeyboardKey.numpad0, control: true): zoomReset,
        // macOS (Cmd / Meta)
        const SingleActivator(LogicalKeyboardKey.keyN, meta: true): _openComposer,
        const SingleActivator(LogicalKeyboardKey.keyK, meta: true): () =>
            _openCommandPalette(isDesktop, hasSplitPane),
        const SingleActivator(LogicalKeyboardKey.keyM, meta: true): toggleXmppChat,
        const SingleActivator(LogicalKeyboardKey.keyD, meta: true): () {
          if (isDesktop) {
            ref.read(deckModeProvider.notifier).toggle();
            setState(() => _section = _Section.timeline);
          }
        },
        const SingleActivator(LogicalKeyboardKey.comma, meta: true): () {
          _openSettings(tab: SettingsCenterView.tabApp);
        },
        const SingleActivator(LogicalKeyboardKey.add, meta: true): zoomIn,
        const SingleActivator(LogicalKeyboardKey.add, meta: true, shift: true): zoomIn,
        const SingleActivator(LogicalKeyboardKey.equal, meta: true): zoomIn,
        const SingleActivator(LogicalKeyboardKey.equal, meta: true, shift: true): zoomIn,
        const SingleActivator(LogicalKeyboardKey.numpadAdd, meta: true): zoomIn,
        const SingleActivator(LogicalKeyboardKey.minus, meta: true): zoomOut,
        const SingleActivator(LogicalKeyboardKey.numpadSubtract, meta: true): zoomOut,
        const SingleActivator(LogicalKeyboardKey.digit0, meta: true): zoomReset,
        const SingleActivator(LogicalKeyboardKey.numpad0, meta: true): zoomReset,
      },
      child: Listener(
        onPointerSignal: (event) {
          if (event is PointerScrollEvent &&
              (HardwareKeyboard.instance.isControlPressed ||
                  HardwareKeyboard.instance.isMetaPressed)) {
            final dy = event.scrollDelta.dy;
            if (dy == 0) return;
            final now = DateTime.now();
            if (_lastWheelZoomAt != null &&
                now.difference(_lastWheelZoomAt!).inMilliseconds < 90) {
              return;
            }
            _lastWheelZoomAt = now;
            if (dy < 0) {
              zoomIn();
            } else {
              zoomOut();
            }
          }
        },
        child: Focus(
          autofocus: true,
          child: Scaffold(
          appBar: isDesktop
              ? null
              : AppBar(
                  toolbarHeight: 52,
                  titleSpacing: 4,
                  title: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      ClipRRect(
                        borderRadius: BorderRadius.circular(7),
                        child: Image.asset(
                          'assets/icon/rarounic_logo.png',
                          width: 22,
                          height: 22,
                        ),
                      ),
                      const SizedBox(width: 8),
                      Flexible(
                        child: Text(
                          _mobileTitle(),
                          style: const TextStyle(fontWeight: FontWeight.w700, fontSize: 17),
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                    ],
                  ),
                  actions: [
                    if (_section == _Section.timeline)
                      Builder(
                        builder: (ctx) {
                          final subBar = ref.watch(streamSubBarConfigProvider);
                          return IconButton(
                            tooltip: subBar.visible
                                ? ctx.tr('Submenüleiste ausblenden', 'Hide stream sub-bar')
                                : ctx.tr('Submenüleiste einblenden', 'Show stream sub-bar'),
                            icon: Icon(
                              Icons.tune_rounded,
                              color: subBar.visible
                                  ? null
                                  : Theme.of(ctx)
                                      .colorScheme
                                      .onSurfaceVariant
                                      .withValues(alpha: 0.7),
                            ),
                            onPressed: () =>
                                ref.read(streamSubBarConfigProvider.notifier).toggleVisible(),
                          );
                        },
                      ),
                    IconButton(
                      tooltip: context.tr('XMPP Chat einblenden', 'Show XMPP Chat'),
                      icon: Badge(
                        isLabelVisible: xmppState.totalUnread > 0,
                        label: Text('${xmppState.totalUnread}'),
                        child: Icon(
                          Icons.chat_rounded,
                          color: xmppState.status == XmppConnectionStatus.connected
                              ? xmppState.ownPresence.color
                              : null,
                        ),
                      ),
                      onPressed: toggleXmppChat,
                    ),
                    IconButton(
                      tooltip: context.tr('Schnellstart & Suche', 'Quick launch & search'),
                      icon: const Icon(Icons.search_rounded),
                      onPressed: () => _openCommandPalette(isDesktop, hasSplitPane),
                    ),
                    if (_section != _Section.timeline)
                      IconButton(
                        tooltip: context.tr('Neuer Beitrag', 'New post'),
                        icon: const Icon(Icons.edit_note_rounded),
                        onPressed: _openComposer,
                      ),
                  ],
                ),
          drawer: isDesktop
              ? null
              : Drawer(
                  backgroundColor: RarounicTheme.sidebarOf(context).bg,
                  child: SafeArea(
                    child: _buildSidebar(
                      context,
                      unreadCount,
                      unreadDmCount: unreadDmCount,
                      isDesktop: false,
                      hasSplitPane: false,
                      closeDrawerOnTap: true,
                    ),
                  ),
                ),
          floatingActionButton: (!isDesktop && _section == _Section.timeline)
              ? FloatingActionButton(
                  onPressed: _openComposer,
                  tooltip: context.tr('Neuer Beitrag', 'New post'),
                  child: const Icon(Icons.edit_rounded),
                )
              : null,
          bottomNavigationBar: isDesktop
              ? null
              : NavigationBar(
                  height: 64,
                  selectedIndex: _mobileNavIndex(caps),
                  onDestinationSelected: (idx) {
                    setState(() {
                      if (caps.isFriendica) {
                        switch (idx) {
                          case 0:
                            _section = _Section.timeline;
                            break;
                          case 1:
                            _section = _Section.notifications;
                            break;
                          case 2:
                            _section = _Section.messages;
                            break;
                          case 3:
                            _section = _Section.events;
                            break;
                          case 4:
                            _section = _Section.photos;
                            break;
                        }
                      } else {
                        switch (idx) {
                          case 0:
                            _section = _Section.timeline;
                            break;
                          case 1:
                            _section = _Section.notifications;
                            break;
                          case 2:
                            _section = _Section.search;
                            break;
                          case 3:
                            _section = _Section.profile;
                            break;
                        }
                      }
                    });
                  },
                  destinations: [
                    NavigationDestination(
                      icon: const Icon(Icons.dynamic_feed_outlined),
                      selectedIcon: const Icon(Icons.dynamic_feed_rounded),
                      label: context.tr('Stream', 'Stream'),
                    ),
                    NavigationDestination(
                      icon: Badge(
                        isLabelVisible: unreadCount > 0,
                        label: Text('$unreadCount'),
                        child: const Icon(Icons.notifications_outlined),
                      ),
                      selectedIcon: Badge(
                        isLabelVisible: unreadCount > 0,
                        label: Text('$unreadCount'),
                        child: const Icon(Icons.notifications_rounded),
                      ),
                      label: context.tr('Hinweise', 'Alerts'),
                    ),
                    if (caps.isFriendica) ...[
                      NavigationDestination(
                        icon: Badge(
                          isLabelVisible: unreadDmCount > 0,
                          label: Text('$unreadDmCount'),
                          child: const Icon(Icons.mail_outline_rounded),
                        ),
                        selectedIcon: Badge(
                          isLabelVisible: unreadDmCount > 0,
                          label: Text('$unreadDmCount'),
                          child: const Icon(Icons.mail_rounded),
                        ),
                        label: context.tr('DMs', 'DMs'),
                      ),
                      NavigationDestination(
                        icon: const Icon(Icons.calendar_month_outlined),
                        selectedIcon: const Icon(Icons.calendar_month_rounded),
                        label: context.tr('Events', 'Events'),
                      ),
                      NavigationDestination(
                        icon: const Icon(Icons.photo_library_outlined),
                        selectedIcon: const Icon(Icons.photo_library_rounded),
                        label: context.tr('Fotos', 'Photos'),
                      ),
                    ] else ...[
                      NavigationDestination(
                        icon: const Icon(Icons.search_outlined),
                        selectedIcon: const Icon(Icons.search_rounded),
                        label: context.tr('Suche', 'Search'),
                      ),
                      NavigationDestination(
                        icon: const Icon(Icons.person_outline_rounded),
                        selectedIcon: const Icon(Icons.person_rounded),
                        label: context.tr('Profil', 'Profile'),
                      ),
                    ],
                  ],
                ),
          body: SafeArea(
            top: isDesktop,
            bottom: false,
            child: Row(
              children: [
                if (isDesktop)
                  SizedBox(
                    width: sidebarWidth,
                    child: Container(
                      decoration: BoxDecoration(
                        color: RarounicTheme.sidebarOf(context).bg,
                        border: Border(
                          right: BorderSide(color: RarounicTheme.sidebarOf(context).border),
                        ),
                      ),
                      child: _buildSidebar(
                        context,
                        unreadCount,
                        unreadDmCount: unreadDmCount,
                        isDesktop: true,
                        hasSplitPane: hasSplitPane,
                      ),
                    ),
                  ),
                Expanded(
                  flex: 3,
                  child: _section == _Section.timeline && deckMode
                      ? _buildDeckView(hasSplitPane, selectedThread)
                      : _buildMainContent(hasSplitPane, selectedThread),
                ),
                if (hasSplitPane && selectedThread != null) ...[
                  const VerticalDivider(width: 1),
                  Expanded(
                    flex: 2,
                    child: ThreadView(
                      rootStatus: selectedThread,
                      showCloseButton: true,
                      onClose: () => ref.read(selectedThreadProvider.notifier).select(null),
                      onOpenHashtag: _openHashtag,
                    ),
                  ),
                ],
                if (isDesktop && xmppState.isPanelOpen) ...[
                  const VerticalDivider(width: 1),
                  SizedBox(
                    width: xmppPanelWidth,
                    child: XmppChatPanel(
                      onClose: () => ref.read(xmppProvider.notifier).setPanelOpen(false),
                    ),
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
      ),
    );
  }

  Widget _buildDeckView(bool hasSplitPane, FriendicaStatus? selectedThread) {
    final cs = Theme.of(context).colorScheme;
    final columns = ref.watch(deckColumnsProvider);
    final showDeckArrows = _deckCanScrollLeft || _deckCanScrollRight;

    return Column(
      children: [
        Listener(
          onPointerSignal: (event) {
            if (event is PointerScrollEvent &&
                !HardwareKeyboard.instance.isControlPressed &&
                !HardwareKeyboard.instance.isMetaPressed) {
              final delta = event.scrollDelta.dx != 0
                  ? event.scrollDelta.dx
                  : event.scrollDelta.dy;
              if (delta != 0) _scrollDeckBy(delta, animate: false);
            }
          },
          child: Container(
            height: RarounicTheme.topBarHeight,
            padding: const EdgeInsets.symmetric(horizontal: 16),
            decoration: BoxDecoration(
              color: Theme.of(context).cardTheme.color,
              border: Border(bottom: BorderSide(color: cs.outlineVariant.withValues(alpha: 0.6))),
            ),
            child: Row(
              children: [
                Icon(Icons.view_column_rounded, color: cs.primary, size: 20),
                const SizedBox(width: 8),
                Flexible(
                  child: Text(
                    context.tr(
                      'Deck-Modus (${columns.length} Live-Spalten)',
                      'Deck Mode (${columns.length} live columns)',
                    ),
                    overflow: TextOverflow.ellipsis,
                    style: Theme.of(context)
                        .textTheme
                        .titleSmall
                        ?.copyWith(fontWeight: FontWeight.w800),
                  ),
                ),
                if (showDeckArrows) ...[
                  const SizedBox(width: 10),
                  IconButton(
                    visualDensity: VisualDensity.compact,
                    tooltip: context.tr(
                      'Nach links scrollen (Shift + Mausrad)',
                      'Scroll left (Shift + mouse wheel)',
                    ),
                    onPressed: _deckCanScrollLeft
                        ? () => _scrollDeckBy(-_deckColumnStep)
                        : null,
                    icon: const Icon(Icons.chevron_left_rounded, size: 22),
                  ),
                  IconButton(
                    visualDensity: VisualDensity.compact,
                    tooltip: context.tr(
                      'Nach rechts scrollen (Shift + Mausrad)',
                      'Scroll right (Shift + mouse wheel)',
                    ),
                    onPressed: _deckCanScrollRight
                        ? () => _scrollDeckBy(_deckColumnStep)
                        : null,
                    icon: const Icon(Icons.chevron_right_rounded, size: 22),
                  ),
                ],
                const Spacer(),
                FilledButton.tonalIcon(
                  onPressed: _addDeckColumnDialog,
                  icon: const Icon(Icons.add_rounded, size: 17),
                  label: Text(context.tr('Spalte hinzufügen', 'Add column')),
                ),
                const SizedBox(width: 8),
                OutlinedButton.icon(
                  onPressed: () => ref.read(deckModeProvider.notifier).set(false),
                  icon: const Icon(Icons.fullscreen_exit_rounded, size: 17),
                  label: Text(context.tr('Fokus-Ansicht', 'Focus view')),
                ),
              ],
            ),
          ),
        ),
        Expanded(
          child: Scrollbar(
            controller: _deckScrollCtrl,
            thumbVisibility: true,
            trackVisibility: true,
            interactive: true,
            scrollbarOrientation: ScrollbarOrientation.bottom,
            child: NotificationListener<ScrollMetricsNotification>(
              onNotification: (_) {
                WidgetsBinding.instance.addPostFrameCallback((_) => _syncDeckScrollButtons());
                return false;
              },
              child: ReorderableListView.builder(
                scrollController: _deckScrollCtrl,
                scrollDirection: Axis.horizontal,
                buildDefaultDragHandles: false,
                padding: const EdgeInsets.fromLTRB(10, 10, 10, 18),
                itemCount: columns.length,
                onReorderItem: (oldIndex, newIndex) {
                  ref.read(deckColumnsProvider.notifier).moveTo(oldIndex, newIndex);
                },
                proxyDecorator: (child, index, animation) {
                  return AnimatedBuilder(
                    animation: animation,
                    builder: (context, c) => Material(
                      color: Colors.transparent,
                      elevation: 10,
                      borderRadius: BorderRadius.circular(14),
                      shadowColor: Colors.black.withValues(alpha: 0.45),
                      child: c,
                    ),
                    child: child,
                  );
                },
                itemBuilder: (context, idx) {
                  final spec = columns[idx];
                  final isLast = idx == columns.length - 1;
                  return Padding(
                    key: ValueKey('deck_${spec.cacheKey}'),
                    padding: EdgeInsets.only(right: isLast ? 0 : _deckColumnGap),
                    child: Container(
                      width: _deckColumnWidth,
                      clipBehavior: Clip.antiAlias,
                      decoration: BoxDecoration(
                        color: Theme.of(context).scaffoldBackgroundColor,
                        borderRadius: BorderRadius.circular(14),
                        border: Border.all(color: cs.outlineVariant.withValues(alpha: 0.7)),
                      ),
                      child: TimelineView(
                        spec: spec,
                        isDeckColumn: true,
                        deckColumnIndex: idx,
                        deckColumnCount: columns.length,
                        selectedStatusId: selectedThread?.id,
                        onSelectStatus: (s) => _selectStatus(s, hasSplitPane),
                        onOpenHashtag: _openHashtag,
                        onRemoveDeckColumn: columns.length > 1
                            ? () => ref.read(deckColumnsProvider.notifier).removeAt(idx)
                            : null,
                      ),
                    ),
                  );
                },
              ),
            ),
          ),
        ),
      ],
    );
  }

  String _mobileTitle() => switch (_section) {
        _Section.timeline => _activeStream.localizedTitle(context.isDe),
        _Section.notifications => context.tr('Benachrichtigungen', 'Notifications'),
        _Section.messages => context.tr('Private Nachrichten', 'Direct Messages'),
        _Section.events => context.tr('Kalender & Events', 'Calendar & Events'),
        _Section.photos => context.tr('Fotoalben', 'Photo Albums'),
        _Section.contacts => context.tr('Kreise & Kontakte', 'Circles & Contacts'),
        _Section.search => context.tr('Suche & Filter', 'Search & Filters'),
        _Section.profile => context.tr('Mein Profil', 'My Profile'),
        _Section.settings => context.tr('Einstellungen', 'Settings'),
      };

  int _mobileNavIndex(ServerCapabilities caps) {
    if (!caps.isFriendica) {
      return switch (_section) {
        _Section.timeline => 0,
        _Section.notifications => 1,
        _Section.search => 2,
        _Section.profile => 3,
        _ => 0,
      };
    }
    return switch (_section) {
      _Section.timeline => 0,
      _Section.notifications => 1,
      _Section.messages => 2,
      _Section.events => 3,
      _Section.photos => 4,
      _ => 0,
    };
  }

  Widget _buildMainContent(bool hasSplitPane, FriendicaStatus? selectedThread) {
    return switch (_section) {
      _Section.timeline => TimelineView(
          key: ValueKey('main_${_activeStream.cacheKey}'),
          spec: _activeStream,
          selectedStatusId: selectedThread?.id,
          onSelectStatus: (s) => _selectStatus(s, hasSplitPane),
          onOpenHashtag: _openHashtag,
          onSwitchStream: _openStream,
          onAddToDeck: MediaQuery.sizeOf(context).width >= 960
              ? () => _addStreamToDeck(_activeStream)
              : null,
        ),
      _Section.notifications => NotificationsView(
          onSelectStatus: (s) => _selectStatus(s, hasSplitPane),
        ),
      _Section.messages => const MessagesView(),
      _Section.events => const EventsView(),
      _Section.photos => PhotosView(
          onSelectStatus: (s) => _selectStatus(s, hasSplitPane),
        ),
      _Section.contacts => ContactsCirclesView(
          onOpenCircleStream: (c) => _openStream(
            TimelineSpec(kind: 'list', title: 'Kreis: ${c.name}', param: c.gid.toString()),
          ),
          onAddCircleToDeck: MediaQuery.sizeOf(context).width >= 960
              ? (c) => _addStreamToDeck(
                    TimelineSpec(kind: 'list', title: 'Kreis: ${c.name}', param: c.gid.toString()),
                  )
              : null,
          onSelectStatus: (s) => _selectStatus(s, hasSplitPane),
          onOpenHashtag: _openHashtag,
        ),
      _Section.search => SearchFiltersView(
          onSelectStatus: (s) => _selectStatus(s, hasSplitPane),
          onOpenHashtag: _openHashtag,
        ),
      _Section.profile => ProfileView(
          onSelectStatus: (s) => _selectStatus(s, hasSplitPane),
        ),
      _Section.settings => SettingsCenterView(
          initialTab: _settingsInitialTab,
          tabRequestSeq: _settingsTabRequestSeq,
        ),
    };
  }

  void _openSettings({int tab = SettingsCenterView.tabApp}) {
    setState(() {
      _section = _Section.settings;
      _settingsInitialTab = tab;
      _settingsTabRequestSeq++;
    });
  }

  Widget _buildSidebar(
    BuildContext context,
    int unreadCount, {
    int unreadDmCount = 0,
    required bool isDesktop,
    required bool hasSplitPane,
    bool closeDrawerOnTap = false,
  }) {
    final accState = ref.watch(accountsProvider);
    final active = accState.activeAccount;
    final listsAsync = ref.watch(listsProvider);
    final followedTags = ref.watch(followedTagsProvider).asData?.value ?? const <String>[];
    final themeMode = ref.watch(themeModeProvider);
    final accent = ref.watch(appAccentProvider);
    final xmppState = ref.watch(xmppProvider);
    final protoFilter = ref.watch(protocolFilterProvider);
    final accTypeFilter = ref.watch(accountTypeFilterProvider);
    final deckMode = ref.watch(deckModeProvider);
    final sidebarLayout = ref.watch(sidebarLayoutProvider);
    final sb = RarounicTheme.sidebarOf(context);

    void maybeClose() {
      if (closeDrawerOnTap && Navigator.of(context).canPop()) {
        Navigator.of(context).pop();
      }
    }

    return Column(
      children: [
        // Rarounic Brand Header (aligned to exact RarounicTheme.topBarHeight line)
        Container(
          height: RarounicTheme.topBarHeight,
          padding: const EdgeInsets.symmetric(horizontal: 14),
          decoration: BoxDecoration(
            border: Border(bottom: BorderSide(color: sb.border)),
          ),
          child: Row(
            children: [
              ClipRRect(
                borderRadius: BorderRadius.circular(8),
                child: Image.asset(
                  'assets/icon/rarounic_logo.png',
                  width: 26,
                  height: 26,
                ),
              ),
              const SizedBox(width: 9),
              Text(
                'Rarounic',
                style: TextStyle(
                  fontWeight: FontWeight.w800,
                  fontSize: 15.5,
                  letterSpacing: 0.2,
                  color: sb.text,
                ),
              ),
              const Spacer(),
              if (active != null && active.friendicaVersion.isNotEmpty)
                Tooltip(
                  message:
                      'Friendica-Server: ${active.friendicaVersion}${active.friendicaCodename.isNotEmpty ? ' (${active.friendicaCodename})' : ''}',
                  child: Container(
                    padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                    decoration: BoxDecoration(
                      color: sb.surface,
                      borderRadius: BorderRadius.circular(8),
                      border: Border.all(color: sb.border),
                    ),
                    child: Text(
                      active.friendicaVersion,
                      style: TextStyle(
                        fontSize: 10,
                        fontWeight: FontWeight.w600,
                        color: sb.muted,
                      ),
                    ),
                  ),
                ),
            ],
          ),
        ),
        // Account Profile Card
        if (active != null)
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 8, 12, 8),
            child: Material(
              color: _section == _Section.profile
                  ? accent.primary.withValues(alpha: 0.18)
                  : sb.surface,
              borderRadius: BorderRadius.circular(14),
              child: InkWell(
                borderRadius: BorderRadius.circular(14),
                onTap: () {
                  setState(() => _section = _Section.profile);
                  maybeClose();
                },
                child: Container(
                  padding: const EdgeInsets.all(11),
                  decoration: BoxDecoration(
                    borderRadius: BorderRadius.circular(14),
                    border: Border.all(
                      color: _section == _Section.profile
                          ? accent.primary
                          : sb.border,
                    ),
                  ),
                  child: Row(
                    children: [
                      Container(
                        padding: const EdgeInsets.all(2),
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          gradient: LinearGradient(colors: [accent.primary, accent.secondary]),
                        ),
                        child: CircleAvatar(
                          radius: 19,
                          backgroundColor: sb.bg,
                          backgroundImage: active.avatarUrl.isNotEmpty
                              ? CachedNetworkImageProvider(
                                  active.avatarUrl,
                                  headers: active.authHeadersForUrl(
                                    active.avatarUrl,
                                    accState.activeAuthHeader,
                                  ),
                                )
                              : null,
                          child: active.avatarUrl.isEmpty
                              ? Icon(Icons.person, color: sb.text)
                              : null,
                        ),
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              active.displayName,
                              style: TextStyle(
                                fontWeight: FontWeight.w700,
                                fontSize: 13.5,
                                color: sb.text,
                              ),
                              overflow: TextOverflow.ellipsis,
                            ),
                            Text(
                              active.fullHandle,
                              style: TextStyle(
                                fontSize: 11,
                                color: sb.muted,
                              ),
                              overflow: TextOverflow.ellipsis,
                            ),
                          ],
                        ),
                      ),
                      PopupMenuButton<String>(
                        tooltip: context.tr('Konten', 'Accounts'),
                        icon: Icon(Icons.more_vert, size: 18, color: sb.muted),
                        onSelected: (val) async {
                          if (val == 'profile') {
                            setState(() => _section = _Section.profile);
                            maybeClose();
                          } else if (val == 'settings') {
                            _openSettings(tab: SettingsCenterView.tabApp);
                            maybeClose();
                          } else if (val == 'add') {
                            Navigator.of(context).push(
                              MaterialPageRoute(builder: (_) => const LoginScreen(isModal: true)),
                            );
                          } else if (val == 'logout') {
                            await ref.read(accountsProvider.notifier).logoutActive();
                          } else if (val.startsWith('switch:')) {
                            await ref
                                .read(accountsProvider.notifier)
                                .switchAccount(val.substring(7));
                            ref.invalidate(listsProvider);
                            ref.invalidate(circlesWithMembersProvider);
                          }
                        },
                        itemBuilder: (_) => [
                          PopupMenuItem(
                            value: 'profile',
                            child: Text(
                              context.tr('Mein Profil & Profilbild', 'My Profile & Avatar'),
                            ),
                          ),
                          PopupMenuItem(
                            value: 'settings',
                            child: Text(
                              context.tr('Einstellungen (App & Server)', 'Settings (App & Server)'),
                            ),
                          ),
                          for (final a in accState.accounts)
                            if (a.id != active.id)
                              PopupMenuItem(
                                value: 'switch:${a.id}',
                                child: Text(
                                  context.tr('Wechseln: ${a.fullHandle}', 'Switch: ${a.fullHandle}'),
                                ),
                              ),
                          PopupMenuItem(
                            value: 'add',
                            child: Text(
                              context.tr('Weiteres Konto hinzufügen', 'Add another account'),
                            ),
                          ),
                          const PopupMenuDivider(),
                          PopupMenuItem(
                            value: 'logout',
                            child: Text(context.tr('Abmelden', 'Sign out')),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),

        // Spotlight Quick Search Button (`Strg+K`) + Gradient Compose CTA
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 3),
          child: Row(
            children: [
              Expanded(
                child: Material(
                  color: Colors.transparent,
                  child: InkWell(
                    borderRadius: BorderRadius.circular(11),
                    onTap: () {
                      maybeClose();
                      _openComposer();
                    },
                    child: Ink(
                      decoration: BoxDecoration(
                        gradient: LinearGradient(colors: [accent.primary, accent.secondary]),
                        borderRadius: BorderRadius.circular(11),
                        boxShadow: [
                          BoxShadow(
                            color: accent.primary.withValues(alpha: 0.30),
                            blurRadius: 10,
                            offset: const Offset(0, 3),
                          ),
                        ],
                      ),
                      padding: const EdgeInsets.symmetric(vertical: 10, horizontal: 12),
                      child: Row(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          const Icon(Icons.edit_rounded, size: 17, color: Colors.white),
                          const SizedBox(width: 7),
                          Text(
                            context.tr('Neuer Beitrag', 'New post'),
                            style: const TextStyle(
                              color: Colors.white,
                              fontWeight: FontWeight.w700,
                              fontSize: 13,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 6),
              Tooltip(
                message: isMobilePlatform
                    ? context.tr('Schnellsuche & Aktionen', 'Quick search & actions')
                    : context.tr(
                        'Spotlight Schnellstart (Strg+K)',
                        'Spotlight quick launch (Ctrl+K)',
                      ),
                child: Material(
                  color: sb.surface,
                  borderRadius: BorderRadius.circular(11),
                  child: InkWell(
                    borderRadius: BorderRadius.circular(11),
                    onTap: () {
                      maybeClose();
                      _openCommandPalette(isDesktop, hasSplitPane);
                    },
                    child: Container(
                      padding: const EdgeInsets.all(10),
                      decoration: BoxDecoration(
                        borderRadius: BorderRadius.circular(11),
                        border: Border.all(color: sb.border),
                      ),
                      child: Icon(Icons.bolt_rounded, size: 18, color: sb.text),
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),

        const SizedBox(height: 4),

        // Optional Sidebar Reorder Banner (Drag & Drop + ↑/↓ arrows for Desktop & Mobile)
        if (_editingSidebar)
          Container(
            margin: const EdgeInsets.fromLTRB(10, 2, 10, 6),
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
            decoration: BoxDecoration(
              color: accent.primary.withValues(alpha: 0.14),
              borderRadius: BorderRadius.circular(10),
              border: Border.all(color: accent.primary.withValues(alpha: 0.45)),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    Icon(Icons.drag_indicator_rounded, size: 16, color: accent.primary),
                    const SizedBox(width: 5),
                    Expanded(
                      child: Text(
                        context.tr('Menü sortieren', 'Reorder menu'),
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w800,
                          color: sb.text,
                        ),
                      ),
                    ),
                    InkWell(
                      borderRadius: BorderRadius.circular(6),
                      onTap: () => ref.read(sidebarLayoutProvider.notifier).reset(),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                        child: Text(
                          context.tr('Standard', 'Reset'),
                          style: TextStyle(
                            fontSize: 11,
                            color: sb.muted,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(width: 4),
                    InkWell(
                      borderRadius: BorderRadius.circular(6),
                      onTap: () => setState(() => _editingSidebar = false),
                      child: Container(
                        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                        decoration: BoxDecoration(
                          color: accent.primary,
                          borderRadius: BorderRadius.circular(6),
                        ),
                        child: Text(
                          context.tr('Fertig', 'Done'),
                          style: const TextStyle(
                            fontSize: 11,
                            color: Colors.white,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 3),
                Text(
                  context.tr(
                    'Gruppen & Einträge am ≡ Griff ziehen oder mit ↑ / ↓ verschieben.',
                    'Drag groups & items by the ≡ handle or move with ↑ / ↓.',
                  ),
                  style: TextStyle(fontSize: 10.5, color: sb.muted),
                ),
              ],
            ),
          ),

        // Scrollable & Customizable Friendica Navigation Tree
        Expanded(
          child: _buildSidebarNavTree(
            context: context,
            isDesktop: isDesktop,
            closeDrawerOnTap: closeDrawerOnTap,
            unreadCount: unreadCount,
            unreadDmCount: unreadDmCount,
            accent: accent,
            xmppState: xmppState,
            deckMode: deckMode,
            listsAsync: listsAsync,
            followedTags: followedTags,
            protoFilter: protoFilter,
            accTypeFilter: accTypeFilter,
            sidebarLayout: sidebarLayout,
            maybeClose: maybeClose,
          ),
        ),

        // Bottom Theme, Accent & Menu-Order Bar
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
          decoration: BoxDecoration(
            border: Border(top: BorderSide(color: sb.border)),
          ),
          child: Row(
            children: [
              PopupMenuButton<AppAccent>(
                tooltip: context.tr(
                  'Farbschema wählen (${accent.label})',
                  'Choose color scheme (${accent.label})',
                ),
                position: PopupMenuPosition.over,
                offset: const Offset(0, -10),
                constraints: const BoxConstraints(maxHeight: 380, minWidth: 210),
                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
                onOpened: () => _accentBeforeMenu = ref.read(appAccentProvider),
                onCanceled: () {
                  final prev = _accentBeforeMenu;
                  _accentBeforeMenu = null;
                  if (prev != null) {
                    ref.read(appAccentProvider.notifier).preview(prev);
                  }
                },
                onSelected: (a) {
                  _accentBeforeMenu = null;
                  ref.read(appAccentProvider.notifier).setAccent(a);
                },
                itemBuilder: (ctx) {
                  final savedAccent = _accentBeforeMenu ?? accent;
                  return [
                    for (final a in AppAccent.values)
                      PopupMenuItem<AppAccent>(
                        value: a,
                        height: 38,
                        child: MouseRegion(
                          onEnter: isMobilePlatform
                              ? null
                              : (_) => ref.read(appAccentProvider.notifier).preview(a),
                          child: Row(
                            children: [
                              Container(
                                width: 15,
                                height: 15,
                                decoration: BoxDecoration(
                                  shape: BoxShape.circle,
                                  color: a.primary,
                                  border: Border.all(
                                    color: a == savedAccent
                                        ? Theme.of(ctx).colorScheme.onSurface
                                        : Colors.transparent,
                                    width: 1.8,
                                  ),
                                ),
                              ),
                              const SizedBox(width: 10),
                              Expanded(
                                child: Text(
                                  a.label,
                                  style: TextStyle(
                                    fontSize: 13,
                                    fontWeight:
                                        a == savedAccent ? FontWeight.w700 : FontWeight.w500,
                                  ),
                                ),
                              ),
                              if (a == savedAccent)
                                Icon(
                                  Icons.check_rounded,
                                  size: 16,
                                  color: a.primary,
                                ),
                            ],
                          ),
                        ),
                      ),
                  ];
                },
                child: Container(
                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
                  decoration: BoxDecoration(
                    color: sb.surface,
                    borderRadius: BorderRadius.circular(8),
                    border: Border.all(color: sb.border),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Container(
                        width: 12,
                        height: 12,
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          color: accent.primary,
                        ),
                      ),
                      const SizedBox(width: 6),
                      Text(
                        context.tr('Farbe', 'Color'),
                        style: TextStyle(
                          fontSize: 11.5,
                          color: sb.text,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      const SizedBox(width: 2),
                      Icon(
                        Icons.unfold_more_rounded,
                        size: 14,
                        color: sb.muted,
                      ),
                    ],
                  ),
                ),
              ),
              const Spacer(),
              Tooltip(
                message: _editingSidebar
                    ? context.tr('Sortiermodus beenden', 'Finish reordering')
                    : (isMobilePlatform
                        ? context.tr('Menü sortieren (↑↓ / Ziehen)', 'Reorder menu (↑↓ / Drag)')
                        : context.tr(
                            'Menü sortieren (Drag & Drop / ↑↓)',
                            'Reorder menu (Drag & Drop / ↑↓)',
                          )),
                child: InkWell(
                  borderRadius: BorderRadius.circular(8),
                  onTap: () => setState(() => _editingSidebar = !_editingSidebar),
                  child: Container(
                    padding: const EdgeInsets.all(5),
                    decoration: BoxDecoration(
                      color: _editingSidebar
                          ? accent.primary.withValues(alpha: 0.25)
                          : sb.surface,
                      borderRadius: BorderRadius.circular(8),
                      border: _editingSidebar
                          ? Border.all(color: accent.primary.withValues(alpha: 0.6))
                          : Border.all(color: sb.border),
                    ),
                    child: Icon(
                      _editingSidebar ? Icons.check_rounded : Icons.swap_vert_rounded,
                      size: 15,
                      color: _editingSidebar ? accent.primary : sb.text,
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 6),
              Builder(
                builder: (ctx) {
                  final isDarkNow = Theme.of(ctx).brightness == Brightness.dark;
                  final isSystem = themeMode == ThemeMode.system;
                  return Tooltip(
                    message: isSystem
                        ? context.tr(
                            'Systemdesign aktiv (tippen zum manuellen Umschalten)',
                            'Following system theme (tap to switch manually)',
                          )
                        : (isDarkNow
                            ? context.tr('Helles Design', 'Light theme')
                            : context.tr('Dunkles Design', 'Dark theme')),
                    child: InkWell(
                      borderRadius: BorderRadius.circular(8),
                      onTap: () {
                        final next = isDarkNow ? ThemeMode.light : ThemeMode.dark;
                        ref.read(themeModeProvider.notifier).setTheme(next);
                      },
                      child: Container(
                        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
                        decoration: BoxDecoration(
                          color: sb.surface,
                          borderRadius: BorderRadius.circular(8),
                          border: Border.all(color: sb.border),
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(
                              isSystem
                                  ? Icons.brightness_auto_rounded
                                  : (isDarkNow
                                      ? Icons.light_mode_rounded
                                      : Icons.dark_mode_rounded),
                              size: 14,
                              color: sb.text,
                            ),
                            const SizedBox(width: 5),
                            Text(
                              isSystem
                                  ? context.tr('Auto', 'Auto')
                                  : (isDarkNow
                                      ? context.tr('Hell', 'Light')
                                      : context.tr('Dunkel', 'Dark')),
                              style: TextStyle(
                                fontSize: 11.5,
                                color: sb.text,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  );
                },
              ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildSidebarNavTree({
    required BuildContext context,
    required bool isDesktop,
    required bool closeDrawerOnTap,
    required int unreadCount,
    required int unreadDmCount,
    required AppAccent accent,
    required XmppState xmppState,
    required bool deckMode,
    required AsyncValue<List<FriendicaList>> listsAsync,
    required List<String> followedTags,
    required String protoFilter,
    required String accTypeFilter,
    required SidebarLayoutConfig sidebarLayout,
    required VoidCallback maybeClose,
  }) {
    final sb = RarounicTheme.sidebarOf(context);
    final caps = ref.watch(serverCapabilitiesProvider);
    final lists = listsAsync.asData?.value ?? const <FriendicaList>[];
    final circles = lists.where((l) => l.kind == FriendicaListKind.circle).toList();
    final channels = lists.where((l) => l.kind == FriendicaListKind.channel).toList();
    final groups = lists.where((l) => l.kind == FriendicaListKind.group).toList();

    String groupLabel(String groupId) => switch (groupId) {
          'streams' => 'STREAMS',
          'communication' => context.tr('KOMMUNIKATION', 'COMMUNICATION'),
          'collections' => caps.isFriendica
              ? context.tr('KREISE, FOREN & KANÄLE', 'CIRCLES, FORUMS & CHANNELS')
              : context.tr('LISTEN & HASHTAGS', 'LISTS & HASHTAGS'),
          'tools' => context.tr('MEDIEN & WERKZEUGE', 'MEDIA & TOOLS'),
          'filters' => caps.supportsProtocolFilter
              ? context.tr('FILTER (PROTOKOLLE & TYP)', 'FILTERS (PROTOCOLS & TYPE)')
              : context.tr('FILTER', 'FILTERS'),
          _ => groupId.toUpperCase(),
        };

    ({IconData icon, String label}) itemMeta(String itemId) => switch (itemId) {
          'home' => (icon: Icons.dynamic_feed_rounded, label: context.tr('Netzwerk (Home)', 'Network (Home)')),
          'local' => (icon: Icons.home_work_outlined, label: context.tr('Lokale Community', 'Local Community')),
          'federated' => (icon: Icons.public_rounded, label: context.tr('Globales Fediverse', 'Global Fediverse')),
          'deck' => (icon: Icons.view_column_rounded, label: context.tr('Deck-Modus (Multi-Spalten)', 'Deck Mode (Multi-Column)')),
          'notifications' => (icon: Icons.notifications_outlined, label: context.tr('Benachrichtigungen', 'Notifications')),
          'messages' => (icon: Icons.forum_outlined, label: context.tr('Private Nachrichten', 'Direct Messages')),
          'xmpp' => (icon: Icons.chat_rounded, label: 'XMPP Chat'),
          'circles' => (icon: Icons.donut_large_rounded, label: context.tr('Kreise (${circles.length})', 'Circles (${circles.length})')),
          'groups' => (icon: Icons.forum_outlined, label: context.tr('Gruppen & Foren (${groups.length})', 'Groups & Forums (${groups.length})')),
          'channels' => (icon: Icons.auto_awesome_rounded, label: context.tr('Kanäle (${channels.length})', 'Channels (${channels.length})')),
          'hashtags' => (
            icon: Icons.tag_rounded,
            label: context.tr('Gefolgte Hashtags (${followedTags.length})', 'Followed Hashtags (${followedTags.length})')
          ),
          'photos' => (icon: Icons.photo_library_outlined, label: context.tr('Fotos & Fotoalben', 'Photos & Albums')),
          'events' => (icon: Icons.calendar_month_outlined, label: context.tr('Kalender & Events', 'Calendar & Events')),
          'contacts' => (icon: Icons.groups_rounded, label: context.tr('Kreise, Kontakte & Geplant', 'Circles, Contacts & Scheduled')),
          'search' => (icon: Icons.search_rounded, label: context.tr('Suche, Filter & Entwürfe', 'Search, Filters & Drafts')),
          'settings' => (icon: Icons.tune_rounded, label: context.tr('Einstellungen (App & Server)', 'Settings (App & Server)')),
          'protocols' => (icon: Icons.hub_outlined, label: context.tr('Protokolle', 'Protocols')),
          'account_types' => (icon: Icons.category_outlined, label: context.tr('Kontenarten', 'Account types')),
          _ => (icon: Icons.circle_outlined, label: itemId),
        };

    bool isItemVisibleInNormalMode(String itemId) => switch (itemId) {
          'deck' => isDesktop,
          'messages' => caps.supportsDirectMessages,
          'photos' => caps.supportsPhotoAlbums,
          'events' => caps.supportsEvents,
          'contacts' => caps.supportsCirclesAndAcl,
          'protocols' => caps.supportsProtocolFilter,
          'circles' => circles.isNotEmpty,
          'groups' => caps.isFriendica && groups.isNotEmpty,
          'channels' => caps.isFriendica && channels.isNotEmpty,
          'hashtags' => followedTags.isNotEmpty,
          _ => true,
        };

    bool isItemVisibleInEditMode(String itemId) => switch (itemId) {
          'deck' => isDesktop,
          'messages' => caps.supportsDirectMessages,
          'photos' => caps.supportsPhotoAlbums,
          'events' => caps.supportsEvents,
          'contacts' => caps.supportsCirclesAndAcl,
          'protocols' => caps.supportsProtocolFilter,
          'groups' => caps.isFriendica,
          'channels' => caps.isFriendica,
          _ => true,
        };

    Widget buildNormalItem(String itemId) {
      switch (itemId) {
        case 'home':
          return _DarkNavTile(
            icon: Icons.dynamic_feed_rounded,
            label: context.tr('Netzwerk (Home)', 'Network (Home)'),
            accent: accent.primary,
            selected: _section == _Section.timeline &&
                !deckMode &&
                (_activeStream.kind == 'home' ||
                    _activeStream.kind == 'personal' ||
                    _activeStream.kind == 'bookmarks'),
            onTap: () {
              _openStream(const TimelineSpec(kind: 'home', title: 'Netzwerk'));
              maybeClose();
            },
          );
        case 'local':
          return _DarkNavTile(
            icon: Icons.home_work_outlined,
            label: context.tr('Lokale Community', 'Local Community'),
            accent: accent.primary,
            selected: _section == _Section.timeline && !deckMode && _activeStream.kind == 'local',
            onTap: () {
              _openStream(const TimelineSpec(kind: 'local', title: 'Lokale Community'));
              maybeClose();
            },
          );
        case 'federated':
          return _DarkNavTile(
            icon: Icons.public_rounded,
            label: context.tr('Globales Fediverse', 'Global Fediverse'),
            accent: accent.primary,
            selected:
                _section == _Section.timeline && !deckMode && _activeStream.kind == 'federated',
            onTap: () {
              _openStream(const TimelineSpec(kind: 'federated', title: 'Globales Fediverse'));
              maybeClose();
            },
          );
        case 'deck':
          return _DarkNavTile(
            icon: Icons.view_column_rounded,
            label: context.tr('Deck-Modus (Multi-Spalten)', 'Deck Mode (Multi-Column)'),
            accent: accent.primary,
            selected: _section == _Section.timeline && deckMode,
            onTap: () {
              ref.read(deckModeProvider.notifier).toggle();
              setState(() => _section = _Section.timeline);
            },
          );
        case 'notifications':
          return _DarkNavTile(
            icon: Icons.notifications_outlined,
            label: context.tr('Benachrichtigungen', 'Notifications'),
            accent: accent.primary,
            badgeCount: unreadCount,
            selected: _section == _Section.notifications,
            onTap: () {
              setState(() => _section = _Section.notifications);
              maybeClose();
            },
          );
        case 'messages':
          return _DarkNavTile(
            icon: Icons.forum_outlined,
            label: context.tr('Private Nachrichten', 'Direct Messages'),
            accent: accent.primary,
            badgeCount: unreadDmCount,
            selected: _section == _Section.messages,
            onTap: () {
              setState(() => _section = _Section.messages);
              maybeClose();
            },
          );
        case 'xmpp':
          return _DarkNavTile(
            icon: Icons.chat_rounded,
            label: xmppState.status == XmppConnectionStatus.connected
                ? context.tr('XMPP Chat (Online)', 'XMPP Chat (Online)')
                : context.tr('XMPP Chat einblenden', 'Show XMPP Chat'),
            accent: xmppState.status == XmppConnectionStatus.connected
                ? xmppState.ownPresence.color
                : accent.primary,
            badgeCount: xmppState.totalUnread,
            selected: xmppState.isPanelOpen,
            onTap: () {
              if (closeDrawerOnTap && Navigator.of(context).canPop()) {
                Navigator.of(context).pop();
                showModalBottomSheet<void>(
                  context: context,
                  isScrollControlled: true,
                  useSafeArea: true,
                  builder: (ctx) => SizedBox(
                    height: MediaQuery.of(ctx).size.height * 0.85,
                    child: XmppChatPanel(onClose: () => Navigator.of(ctx).pop()),
                  ),
                );
              } else {
                ref.read(xmppProvider.notifier).togglePanel();
              }
            },
          );
        case 'circles':
          return _DarkCollapsibleSection(
            expansionKey: ValueKey('sidebar_exp_circles_$_workspaceRestored'),
            title: caps.isFriendica
                ? context.tr('Kreise (${circles.length})', 'Circles (${circles.length})')
                : context.tr('Listen (${circles.length})', 'Lists (${circles.length})'),
            icon: caps.isFriendica ? Icons.donut_large_rounded : Icons.list_alt_rounded,
            accent: accent.primary,
            initiallyExpanded: _isSectionExpanded('circles', fallback: true),
            onExpansionChanged: (v) => _setSectionExpanded('circles', v),
            trailingAction: caps.supportsCirclesAndAcl
                ? IconButton(
                    tooltip: context.tr('Kreise bearbeiten', 'Edit circles'),
                    visualDensity: VisualDensity.compact,
                    icon: Icon(
                      Icons.edit_outlined,
                      size: 15,
                      color: sb.muted,
                    ),
                    onPressed: () {
                      setState(() => _section = _Section.contacts);
                      maybeClose();
                    },
                  )
                : null,
            items: circles,
            activeParam: _section == _Section.timeline && !deckMode && _activeStream.kind == 'list'
                ? _activeStream.param
                : null,
            onSelect: (l) {
              _openStream(
                TimelineSpec(
                  kind: 'list',
                  title: caps.isFriendica ? 'Kreis: ${l.title}' : l.title,
                  param: l.id,
                ),
              );
              maybeClose();
            },
          );
        case 'groups':
          return _DarkCollapsibleSection(
            expansionKey: ValueKey('sidebar_exp_groups_$_workspaceRestored'),
            title: context.tr(
              'Gruppen & Foren (${groups.length})',
              'Groups & Forums (${groups.length})',
            ),
            icon: Icons.forum_outlined,
            accent: accent.primary,
            initiallyExpanded: _isSectionExpanded('groups'),
            onExpansionChanged: (v) => _setSectionExpanded('groups', v),
            items: groups,
            activeParam: _section == _Section.timeline && !deckMode && _activeStream.kind == 'list'
                ? _activeStream.param
                : null,
            onSelect: (l) {
              _openStream(
                TimelineSpec(kind: 'list', title: 'Forum: ${l.title}', param: l.id),
              );
              maybeClose();
            },
          );
        case 'channels':
          return _DarkCollapsibleSection(
            expansionKey: ValueKey('sidebar_exp_channels_$_workspaceRestored'),
            title: context.tr('Kanäle (${channels.length})', 'Channels (${channels.length})'),
            icon: Icons.auto_awesome_rounded,
            accent: accent.primary,
            initiallyExpanded: _isSectionExpanded('channels'),
            onExpansionChanged: (v) => _setSectionExpanded('channels', v),
            items: channels,
            activeParam: _section == _Section.timeline && !deckMode && _activeStream.kind == 'list'
                ? _activeStream.param
                : null,
            onSelect: (l) {
              _openStream(
                TimelineSpec(kind: 'list', title: 'Kanal: ${l.title}', param: l.id),
              );
              maybeClose();
            },
          );
        case 'hashtags':
          return Theme(
            data: Theme.of(context).copyWith(dividerColor: Colors.transparent),
            child: ExpansionTile(
              key: ValueKey('sidebar_exp_hashtags_$_workspaceRestored'),
              initiallyExpanded: _isSectionExpanded('hashtags'),
              onExpansionChanged: (v) => _setSectionExpanded('hashtags', v),
              tilePadding: const EdgeInsets.symmetric(horizontal: 10),
              childrenPadding: const EdgeInsets.only(left: 10),
              iconColor: accent.primary,
              collapsedIconColor: sb.muted,
              dense: true,
              leading: Icon(Icons.tag_rounded, size: 17, color: accent.primary),
              title: Text(
                context.tr(
                  'Gefolgte Hashtags (${followedTags.length})',
                  'Followed Hashtags (${followedTags.length})',
                ),
                style: TextStyle(
                  fontSize: 12.5,
                  fontWeight: FontWeight.w600,
                  color: sb.text,
                ),
              ),
              children: followedTags
                  .map(
                    (t) => _DarkNavTile(
                      icon: Icons.tag_rounded,
                      label: '#$t',
                      accent: accent.primary,
                      selected: _section == _Section.timeline &&
                          !deckMode &&
                          _activeStream.kind == 'tag' &&
                          _activeStream.param == t,
                      onTap: () {
                        _openHashtag(t);
                        maybeClose();
                      },
                    ),
                  )
                  .toList(),
            ),
          );
        case 'photos':
          return _DarkNavTile(
            icon: Icons.photo_library_outlined,
            label: context.tr('Fotos & Fotoalben', 'Photos & Albums'),
            accent: accent.primary,
            selected: _section == _Section.photos,
            onTap: () {
              setState(() => _section = _Section.photos);
              maybeClose();
            },
          );
        case 'events':
          return _DarkNavTile(
            icon: Icons.calendar_month_outlined,
            label: context.tr('Kalender & Events', 'Calendar & Events'),
            accent: accent.primary,
            selected: _section == _Section.events,
            onTap: () {
              setState(() => _section = _Section.events);
              maybeClose();
            },
          );
        case 'contacts':
          return _DarkNavTile(
            icon: Icons.groups_rounded,
            label: context.tr('Kreise, Kontakte & Geplant', 'Circles, Contacts & Scheduled'),
            accent: accent.primary,
            selected: _section == _Section.contacts,
            onTap: () {
              setState(() => _section = _Section.contacts);
              maybeClose();
            },
          );
        case 'search':
          return _DarkNavTile(
            icon: Icons.search_rounded,
            label: context.tr('Suche, Filter & Entwürfe', 'Search, Filters & Drafts'),
            accent: accent.primary,
            selected: _section == _Section.search,
            onTap: () {
              setState(() => _section = _Section.search);
              maybeClose();
            },
          );
        case 'settings':
          return _DarkNavTile(
            icon: Icons.tune_rounded,
            label: context.tr('Einstellungen (App & Server)', 'Settings (App & Server)'),
            accent: accent.primary,
            selected: _section == _Section.settings,
            onTap: () {
              _openSettings(tab: SettingsCenterView.tabApp);
              maybeClose();
            },
          );
        case 'protocols':
          return Theme(
            data: Theme.of(context).copyWith(dividerColor: Colors.transparent),
            child: ExpansionTile(
              key: ValueKey('sidebar_exp_protocols_$_workspaceRestored'),
              initiallyExpanded: _isSectionExpanded('protocols'),
              onExpansionChanged: (v) => _setSectionExpanded('protocols', v),
              tilePadding: const EdgeInsets.symmetric(horizontal: 10),
              childrenPadding: const EdgeInsets.only(left: 10),
              iconColor: accent.primary,
              collapsedIconColor: sb.muted,
              dense: true,
              leading: Icon(Icons.hub_outlined, size: 17, color: accent.primary),
              title: Text(
                protoFilter == 'all'
                    ? context.tr('Protokolle (Alle)', 'Protocols (All)')
                    : context.tr('Protokoll: $protoFilter', 'Protocol: $protoFilter'),
                style: TextStyle(
                  fontSize: 12.5,
                  fontWeight: FontWeight.w600,
                  color: sb.text,
                ),
              ),
              children: [
                for (final p in [
                  ('all', context.tr('Alle Protokolle', 'All protocols'), Icons.all_inclusive_rounded, null),
                  ('activitypub', 'ActivityPub / Mastodon', Icons.public_rounded, 'activitypub'),
                  ('at', context.tr('AT Protokoll (Bluesky)', 'AT Protocol (Bluesky)'), Icons.cloud_outlined, 'bluesky'),
                  ('dfrn', 'DFRN (Friendica)', Icons.hub_rounded, 'friendica'),
                  ('diaspora', 'Diaspora', Icons.star_outline_rounded, 'diaspora'),
                  ('mail', context.tr('E-Mail', 'Email'), Icons.mail_outline_rounded, 'email'),
                  ('feed', 'RSS / Feeds', Icons.rss_feed_rounded, 'rss'),
                ])
                  _DarkNavTile(
                    icon: p.$3,
                    leadingWidget: p.$4 != null
                        ? PlatformLogo(
                            platform: p.$4,
                            size: 16,
                            showTooltip: false,
                          )
                        : null,
                    label: p.$2,
                    accent: accent.primary,
                    selected: protoFilter == p.$1,
                    onTap: () {
                      ref.read(protocolFilterProvider.notifier).set(p.$1);
                      setState(() => _section = _Section.timeline);
                      maybeClose();
                    },
                  ),
              ],
            ),
          );
        case 'account_types':
          return Theme(
            data: Theme.of(context).copyWith(dividerColor: Colors.transparent),
            child: ExpansionTile(
              key: ValueKey('sidebar_exp_account_types_$_workspaceRestored'),
              initiallyExpanded: _isSectionExpanded('account_types'),
              onExpansionChanged: (v) => _setSectionExpanded('account_types', v),
              tilePadding: const EdgeInsets.symmetric(horizontal: 10),
              childrenPadding: const EdgeInsets.only(left: 10),
              iconColor: accent.primary,
              collapsedIconColor: sb.muted,
              dense: true,
              leading: Icon(Icons.category_outlined, size: 17, color: accent.primary),
              title: Text(
                accTypeFilter == 'all'
                    ? context.tr('Kontenarten (Alle)', 'Account types (All)')
                    : context.tr('Kontenart: $accTypeFilter', 'Account type: $accTypeFilter'),
                style: TextStyle(
                  fontSize: 12.5,
                  fontWeight: FontWeight.w600,
                  color: sb.text,
                ),
              ),
              children: [
                for (final t in [
                  ('all', context.tr('Alle Kontenarten', 'All account types'), Icons.people_outline_rounded),
                  ('person', context.tr('Personen', 'People'), Icons.person_outline_rounded),
                  ('group', context.tr('Gruppen & Foren', 'Groups & Forums'), Icons.forum_outlined),
                  ('bot', context.tr('Seiten & Feeds/Bots', 'Pages & Feeds/Bots'), Icons.smart_toy_outlined),
                ])
                  _DarkNavTile(
                    icon: t.$3,
                    label: t.$2,
                    accent: accent.primary,
                    selected: accTypeFilter == t.$1,
                    onTap: () {
                      ref.read(accountTypeFilterProvider.notifier).set(t.$1);
                      setState(() => _section = _Section.timeline);
                      maybeClose();
                    },
                  ),
              ],
            ),
          );
        default:
          return const SizedBox.shrink();
      }
    }

    // -------------------------------------------------------------------------
    // EDIT MODE: Drag & Drop + ↑/↓ arrows for BOTH top-level groups & items!
    // -------------------------------------------------------------------------
    if (_editingSidebar) {
      final layoutNotifier = ref.read(sidebarLayoutProvider.notifier);
      final groupOrder = sidebarLayout.groupOrder;

      return ReorderableListView.builder(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
        buildDefaultDragHandles: false,
        proxyDecorator: (child, index, animation) => Material(
          color: Colors.transparent,
          elevation: 6,
          shadowColor: Colors.black54,
          borderRadius: BorderRadius.circular(12),
          child: child,
        ),
        itemCount: groupOrder.length,
        onReorderItem: (oldIndex, newIndex) => layoutNotifier.reorderGroup(oldIndex, newIndex),
        itemBuilder: (context, gIdx) {
          final groupId = groupOrder[gIdx];
          final visibleItems =
              sidebarLayout.itemsFor(groupId).where(isItemVisibleInEditMode).toList();

          return Container(
            key: ValueKey('sb_grp_$groupId'),
            margin: const EdgeInsets.only(bottom: 8),
            decoration: BoxDecoration(
              color: sb.surface.withValues(alpha: 0.72),
              borderRadius: BorderRadius.circular(12),
              border: Border.all(color: sb.border),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                // Draggable Group Header + ↑/↓ buttons
                Container(
                  padding: const EdgeInsets.fromLTRB(6, 5, 4, 5),
                  decoration: BoxDecoration(
                    color: accent.primary.withValues(alpha: 0.12),
                    borderRadius: const BorderRadius.vertical(top: Radius.circular(11)),
                  ),
                  child: Row(
                    children: [
                      ReorderableDragStartListener(
                        index: gIdx,
                        child: MouseRegion(
                          cursor: SystemMouseCursors.grab,
                          child: Padding(
                            padding: const EdgeInsets.all(4),
                            child: Icon(
                              Icons.drag_indicator_rounded,
                              size: 16,
                              color: accent.primary,
                            ),
                          ),
                        ),
                      ),
                      const SizedBox(width: 4),
                      Expanded(
                        child: Text(
                          groupLabel(groupId),
                          style: TextStyle(
                            fontSize: 10.5,
                            letterSpacing: 0.9,
                            fontWeight: FontWeight.w800,
                            color: sb.text,
                          ),
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      _MiniMoveBtn(
                        icon: Icons.keyboard_arrow_up_rounded,
                        tooltip: context.tr('Gruppe nach oben', 'Move group up'),
                        enabled: gIdx > 0,
                        onTap: () => layoutNotifier.moveGroup(groupId, -1),
                      ),
                      _MiniMoveBtn(
                        icon: Icons.keyboard_arrow_down_rounded,
                        tooltip: context.tr('Gruppe nach unten', 'Move group down'),
                        enabled: gIdx < groupOrder.length - 1,
                        onTap: () => layoutNotifier.moveGroup(groupId, 1),
                      ),
                    ],
                  ),
                ),

                // Draggable Items inside this Group + ↑/↓ buttons
                ReorderableListView.builder(
                  shrinkWrap: true,
                  physics: const NeverScrollableScrollPhysics(),
                  buildDefaultDragHandles: false,
                  padding: const EdgeInsets.fromLTRB(6, 4, 6, 6),
                  proxyDecorator: (child, index, animation) => Material(
                    color: sb.bg,
                    elevation: 4,
                    borderRadius: BorderRadius.circular(8),
                    child: child,
                  ),
                  itemCount: visibleItems.length,
                  onReorderItem: (oldIdx, newIdx) =>
                      layoutNotifier.reorderItem(groupId, visibleItems, oldIdx, newIdx),
                  itemBuilder: (context, iIdx) {
                    final itemId = visibleItems[iIdx];
                    final meta = itemMeta(itemId);
                    return Container(
                      key: ValueKey('sb_item_${groupId}_$itemId'),
                      margin: const EdgeInsets.symmetric(vertical: 1.5),
                      padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 4),
                      decoration: BoxDecoration(
                        color: sb.bg.withValues(alpha: 0.55),
                        borderRadius: BorderRadius.circular(8),
                      ),
                      child: Row(
                        children: [
                          ReorderableDragStartListener(
                            index: iIdx,
                            child: MouseRegion(
                              cursor: SystemMouseCursors.grab,
                              child: Padding(
                                padding: const EdgeInsets.all(3),
                                child: Icon(
                                  Icons.drag_handle_rounded,
                                  size: 15,
                                  color: sb.muted,
                                ),
                              ),
                            ),
                          ),
                          const SizedBox(width: 4),
                          Icon(meta.icon, size: 15, color: accent.primary),
                          const SizedBox(width: 7),
                          Expanded(
                            child: Text(
                              meta.label,
                              style: TextStyle(
                                fontSize: 12,
                                color: sb.text,
                                fontWeight: FontWeight.w500,
                              ),
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                          _MiniMoveBtn(
                            icon: Icons.keyboard_arrow_up_rounded,
                            tooltip: context.tr('Nach oben', 'Move up'),
                            enabled: iIdx > 0,
                            onTap: () =>
                                layoutNotifier.moveItem(groupId, visibleItems, itemId, -1),
                          ),
                          _MiniMoveBtn(
                            icon: Icons.keyboard_arrow_down_rounded,
                            tooltip: context.tr('Nach unten', 'Move down'),
                            enabled: iIdx < visibleItems.length - 1,
                            onTap: () =>
                                layoutNotifier.moveItem(groupId, visibleItems, itemId, 1),
                          ),
                        ],
                      ),
                    );
                  },
                ),
              ],
            ),
          );
        },
      );
    }

    // -------------------------------------------------------------------------
    // NORMAL MODE: Clean ordered sidebar according to user's saved layout
    // -------------------------------------------------------------------------
    final normalChildren = <Widget>[];
    for (int gIdx = 0; gIdx < sidebarLayout.groupOrder.length; gIdx++) {
      final groupId = sidebarLayout.groupOrder[gIdx];
      final itemIds = sidebarLayout.itemsFor(groupId);

      if (groupId == 'collections') {
        final visibleCollectionItems = itemIds.where(isItemVisibleInNormalMode).toList();
        if (listsAsync.isLoading) {
          if (normalChildren.isNotEmpty) normalChildren.add(const SizedBox(height: 8));
          normalChildren.add(_SidebarSectionLabel(groupLabel(groupId)));
          normalChildren.add(
            const Padding(
              padding: EdgeInsets.all(12),
              child: LinearProgressIndicator(minHeight: 2),
            ),
          );
          continue;
        }
        if (listsAsync.hasError) {
          if (normalChildren.isNotEmpty) normalChildren.add(const SizedBox(height: 8));
          normalChildren.add(_SidebarSectionLabel(groupLabel(groupId)));
          normalChildren.add(
            Padding(
              padding: const EdgeInsets.all(8),
              child: Text(
                context.tr('Listen nicht ladbar', 'Failed to load lists'),
                style: const TextStyle(color: Colors.redAccent, fontSize: 12),
              ),
            ),
          );
          continue;
        }
        if (visibleCollectionItems.isEmpty) continue;
        if (normalChildren.isNotEmpty) normalChildren.add(const SizedBox(height: 8));
        normalChildren.add(_SidebarSectionLabel(groupLabel(groupId)));
        for (final id in visibleCollectionItems) {
          normalChildren.add(buildNormalItem(id));
        }
        continue;
      }

      final visibleItems = itemIds.where(isItemVisibleInNormalMode).toList();
      if (visibleItems.isEmpty) continue;
      if (normalChildren.isNotEmpty) normalChildren.add(const SizedBox(height: 8));
      normalChildren.add(_SidebarSectionLabel(groupLabel(groupId)));
      for (final id in visibleItems) {
        normalChildren.add(buildNormalItem(id));
      }
    }

    return ListView(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
      children: normalChildren,
    );
  }
}

class _MiniMoveBtn extends StatelessWidget {
  const _MiniMoveBtn({
    required this.icon,
    required this.tooltip,
    required this.enabled,
    required this.onTap,
  });

  final IconData icon;
  final String tooltip;
  final bool enabled;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final sb = RarounicTheme.sidebarOf(context);
    return Tooltip(
      message: tooltip,
      child: InkWell(
        borderRadius: BorderRadius.circular(6),
        onTap: enabled ? onTap : null,
        child: Padding(
          padding: const EdgeInsets.all(2.5),
          child: Icon(
            icon,
            size: 16,
            color: enabled
                ? sb.text.withValues(alpha: 0.85)
                : sb.muted.withValues(alpha: 0.25),
          ),
        ),
      ),
    );
  }
}

class _SidebarSectionLabel extends StatelessWidget {
  const _SidebarSectionLabel(this.text);
  final String text;

  @override
  Widget build(BuildContext context) {
    final sb = RarounicTheme.sidebarOf(context);
    return Padding(
      padding: const EdgeInsets.fromLTRB(10, 6, 10, 4),
      child: Text(
        text,
        style: TextStyle(
          fontSize: 10,
          letterSpacing: 1.0,
          fontWeight: FontWeight.w700,
          color: sb.muted,
        ),
      ),
    );
  }
}

class _DarkNavTile extends StatelessWidget {
  const _DarkNavTile({
    required this.icon,
    required this.label,
    required this.accent,
    required this.selected,
    required this.onTap,
    this.badgeCount = 0,
    this.leadingWidget,
  });

  final IconData icon;
  final String label;
  final Color accent;
  final bool selected;
  final VoidCallback onTap;
  final int badgeCount;
  final Widget? leadingWidget;

  @override
  Widget build(BuildContext context) {
    final sb = RarounicTheme.sidebarOf(context);
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 1.5),
      child: Material(
        color: selected ? accent.withValues(alpha: 0.16) : Colors.transparent,
        borderRadius: BorderRadius.circular(10),
        child: InkWell(
          borderRadius: BorderRadius.circular(10),
          hoverColor: sb.hover,
          onTap: onTap,
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7.5),
            decoration: selected
                ? BoxDecoration(
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(color: accent.withValues(alpha: 0.35)),
                  )
                : null,
            child: Row(
              children: [
                leadingWidget ??
                    Icon(
                      icon,
                      size: 17,
                      color: selected ? accent : sb.muted,
                    ),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    label,
                    style: TextStyle(
                      fontSize: 12.8,
                      fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
                      color: selected ? sb.text : sb.text.withValues(alpha: 0.85),
                    ),
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                if (badgeCount > 0)
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                    decoration: BoxDecoration(
                      color: const Color(0xFFEF4444),
                      borderRadius: BorderRadius.circular(10),
                    ),
                    child: Text(
                      '$badgeCount',
                      style: const TextStyle(
                        color: Colors.white,
                        fontSize: 10.5,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _DarkCollapsibleSection extends StatelessWidget {
  const _DarkCollapsibleSection({
    required this.title,
    required this.icon,
    required this.accent,
    required this.items,
    required this.onSelect,
    this.activeParam,
    this.initiallyExpanded = false,
    this.onExpansionChanged,
    this.expansionKey,
    this.trailingAction,
  });

  final String title;
  final IconData icon;
  final Color accent;
  final List<FriendicaList> items;
  final ValueChanged<FriendicaList> onSelect;
  final String? activeParam;
  final bool initiallyExpanded;
  final ValueChanged<bool>? onExpansionChanged;
  final Key? expansionKey;
  final Widget? trailingAction;

  @override
  Widget build(BuildContext context) {
    final sb = RarounicTheme.sidebarOf(context);
    return Theme(
      data: Theme.of(context).copyWith(
        dividerColor: Colors.transparent,
        unselectedWidgetColor: sb.muted,
      ),
      child: ExpansionTile(
        key: expansionKey,
        initiallyExpanded: initiallyExpanded,
        onExpansionChanged: onExpansionChanged,
        tilePadding: const EdgeInsets.symmetric(horizontal: 10),
        childrenPadding: const EdgeInsets.only(left: 10),
        iconColor: accent,
        collapsedIconColor: sb.muted,
        dense: true,
        leading: Icon(icon, size: 17, color: accent),
        title: Row(
          children: [
            Expanded(
              child: Text(
                title,
                style: TextStyle(
                  fontSize: 12.5,
                  fontWeight: FontWeight.w600,
                  color: sb.text,
                ),
                overflow: TextOverflow.ellipsis,
              ),
            ),
            ?trailingAction,
          ],
        ),
        children: items
            .map(
              (l) => _DarkNavTile(
                icon: Icons.tag_rounded,
                label: l.title,
                accent: accent,
                selected: activeParam == l.id,
                onTap: () => onSelect(l),
              ),
            )
            .toList(),
      ),
    );
  }
}
