// SPDX-License-Identifier: AGPL-3.0-or-later

import 'dart:io';

import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../app/theme.dart';
import '../../core/auth/master_password_service.dart';
import '../../core/l10n/app_l10n.dart';
import '../../core/models/friendica_models.dart';
import '../../core/state/app_providers.dart';
import '../../core/storage/linux_renderer_pref.dart';
import '../../core/xmpp/xmpp_models.dart';
import '../../core/xmpp/xmpp_provider.dart';
import '../../shared/responsive_dialog.dart';
import '../profile/account_profile_dialog.dart';
import 'embedded_settings_webview.dart';

class _FriendicaSettingsSection {
  const _FriendicaSettingsSection({
    required this.id,
    required this.category,
    required this.categoryEn,
    required this.title,
    required this.titleEn,
    required this.subtitle,
    required this.subtitleEn,
    required this.path,
    required this.icon,
    required this.keywords,
  });

  final String id;
  final String category;
  final String categoryEn;
  final String title;
  final String titleEn;
  final String subtitle;
  final String subtitleEn;
  final String path;
  final IconData icon;
  final String keywords;

  String localizedCategory(bool isDe) => isDe ? category : categoryEn;
  String localizedTitle(bool isDe) => isDe ? title : titleEn;
  String localizedSubtitle(bool isDe) => isDe ? subtitle : subtitleEn;
}

const _friendicaServerSections = <_FriendicaSettingsSection>[
  // Konto & Sicherheit
  _FriendicaSettingsSection(
    id: 'account',
    category: 'Konto & Sicherheit',
    categoryEn: 'Account & Security',
    title: 'Konto, E-Mail & Privatsphäre',
    titleEn: 'Account, Email & Privacy',
    subtitle: 'Passwort, Sprache, Benachrichtigungen, Auto-Ablauf, Sichtbarkeit',
    subtitleEn: 'Password, language, notifications, auto-expire, visibility',
    path: '/settings/account',
    icon: Icons.manage_accounts_rounded,
    keywords: 'passwort password email sprache language benachrichtigung ablauf standard sichtbar konto account',
  ),
  _FriendicaSettingsSection(
    id: '2fa',
    category: 'Konto & Sicherheit',
    categoryEn: 'Account & Security',
    title: 'Zwei-Faktor-Auth (2FA)',
    titleEn: 'Two-Factor Auth (2FA)',
    subtitle: 'Authenticator-App (TOTP), Recovery-Codes & vertrauenswürdige Geräte',
    subtitleEn: 'Authenticator app (TOTP), recovery codes & trusted devices',
    path: '/settings/2fa',
    icon: Icons.security_rounded,
    keywords: '2fa totp sicherheit security authenticator recovery code',
  ),
  _FriendicaSettingsSection(
    id: 'app_passwords',
    category: 'Konto & Sicherheit',
    categoryEn: 'Account & Security',
    title: 'App-Passwörter',
    titleEn: 'App Passwords',
    subtitle: 'Anwendungsspezifische Passwörter für Clients verwalten',
    subtitleEn: 'Manage application-specific passwords for clients',
    path: '/settings/2fa/app_specific',
    icon: Icons.key_rounded,
    keywords: 'app passwort password spezifisch client login',
  ),
  _FriendicaSettingsSection(
    id: 'oauth',
    category: 'Konto & Sicherheit',
    categoryEn: 'Account & Security',
    title: 'Verbundene Apps (OAuth)',
    titleEn: 'Connected Apps (OAuth)',
    subtitle: 'Zugriffsberechtigungen externer Apps einsehen & widerrufen',
    subtitleEn: 'Inspect & revoke permissions of external apps',
    path: '/settings/oauth',
    icon: Icons.apps_rounded,
    keywords: 'oauth token apps berechtigung permissions widerrufen revoke',
  ),
  _FriendicaSettingsSection(
    id: 'delegation',
    category: 'Konto & Sicherheit',
    categoryEn: 'Account & Security',
    title: 'Delegation & Kontowechsel',
    titleEn: 'Delegation & Account Switching',
    subtitle: 'Verwaltung anderer Konten, Foren & Seiten delegieren',
    subtitleEn: 'Delegate management of other accounts, forums & pages',
    path: '/settings/delegation',
    icon: Icons.supervisor_account_rounded,
    keywords: 'delegation forum seite page verwalten konto account',
  ),

  // Oberfläche & Features
  _FriendicaSettingsSection(
    id: 'features',
    category: 'Oberfläche & Features',
    categoryEn: 'Interface & Features',
    title: 'Zusatzfunktionen (Features)',
    titleEn: 'Additional Features',
    subtitle: 'Alle Friendica-Feature-Schalter: Kategorien, ACLs, Editor, Archiv',
    subtitleEn: 'All Friendica feature toggles: categories, ACLs, editor, archive',
    path: '/settings/features',
    icon: Icons.auto_awesome_rounded,
    keywords: 'features zusatzfunktionen kategorien categories editor archiv archive acl',
  ),
  _FriendicaSettingsSection(
    id: 'display',
    category: 'Oberfläche & Features',
    categoryEn: 'Interface & Features',
    title: 'Anzeige & Medien',
    titleEn: 'Display & Media',
    subtitle: 'Web-Theme, NSFW, Inhaltswarnungen (CW), GIFs, Datumsformat',
    subtitleEn: 'Web theme, NSFW, content warnings (CW), GIFs, date format',
    path: '/settings/display',
    icon: Icons.display_settings_rounded,
    keywords: 'anzeige display theme frio nsfw cw spoiler gif datum date sprache',
  ),
  _FriendicaSettingsSection(
    id: 'profile',
    category: 'Oberfläche & Features',
    categoryEn: 'Interface & Features',
    title: 'Erweiterte Profile',
    titleEn: 'Extended Profiles',
    subtitle: 'Mehrere Profile, Hobbys, Musik, Standort, Kontaktfelder',
    subtitleEn: 'Multiple profiles, hobbies, music, location, contact fields',
    path: '/settings/profile',
    icon: Icons.badge_rounded,
    keywords: 'profil profile hobbys musik music standort location felder fields',
  ),
  _FriendicaSettingsSection(
    id: 'channels',
    category: 'Oberfläche & Features',
    categoryEn: 'Interface & Features',
    title: 'Kanäle konfigurieren',
    titleEn: 'Configure Channels',
    subtitle: 'Gespeicherte Filter-Kanäle anlegen & bearbeiten',
    subtitleEn: 'Create & edit saved filter channels',
    path: '/settings/channels',
    icon: Icons.podcasts_rounded,
    keywords: 'kanäle channels filter',
  ),

  // Addons & Netzwerke
  _FriendicaSettingsSection(
    id: 'addons',
    category: 'Addons & Netzwerke',
    categoryEn: 'Addons & Networks',
    title: 'Addons & Plugins',
    titleEn: 'Addons & Plugins',
    subtitle: 'Alle installierten Instanz-Addons & persönlichen Plugin-Optionen',
    subtitleEn: 'All installed instance addons & personal plugin options',
    path: '/settings/addons',
    icon: Icons.extension_rounded,
    keywords: 'addons plugins crossposter erweiterungen extensions filter',
  ),
  _FriendicaSettingsSection(
    id: 'connectors',
    category: 'Addons & Netzwerke',
    categoryEn: 'Addons & Networks',
    title: 'Konnektoren & Brücken',
    titleEn: 'Connectors & Bridges',
    subtitle: 'Bluesky (AT-Protokoll), Diaspora, E-Mail, RSS/Atom, Crossposting',
    subtitleEn: 'Bluesky (AT Protocol), Diaspora, Email, RSS/Atom, crossposting',
    path: '/settings/connectors',
    icon: Icons.hub_rounded,
    keywords: 'konnektoren connectors bluesky at diaspora email rss twitter crosspost brücke bridge',
  ),
  _FriendicaSettingsSection(
    id: 'server',
    category: 'Addons & Netzwerke',
    categoryEn: 'Addons & Networks',
    title: 'Server & Instanz-Filter',
    titleEn: 'Server & Instance Filters',
    subtitle: 'Persönliche Server-Verbindungen & blockierte Instanzen',
    subtitleEn: 'Personal server connections & blocked instances',
    path: '/settings/server',
    icon: Icons.dns_rounded,
    keywords: 'server instanzen instances domain blockieren block föderation federation',
  ),

  // Daten & Administration
  _FriendicaSettingsSection(
    id: 'attachments',
    category: 'Daten & Admin',
    categoryEn: 'Data & Admin',
    title: 'Dateianhänge & Speicher',
    titleEn: 'Attachments & Storage',
    subtitle: 'Hochgeladene Dateien & Speicherplatz verwalten',
    subtitleEn: 'Manage uploaded files & storage quota',
    path: '/settings/attachments',
    icon: Icons.attach_file_rounded,
    keywords: 'anhänge attachments dateien files speicher storage upload',
  ),
  _FriendicaSettingsSection(
    id: 'importcontacts',
    category: 'Daten & Admin',
    categoryEn: 'Data & Admin',
    title: 'Kontakte importieren',
    titleEn: 'Import Contacts',
    subtitle: 'CSV- oder Fediverse-Kontaktlisten importieren',
    subtitleEn: 'Import CSV or Fediverse contact lists',
    path: '/settings/importcontacts',
    icon: Icons.upload_file_rounded,
    keywords: 'kontakte contacts import csv mastodon umzug migrate',
  ),
  _FriendicaSettingsSection(
    id: 'userexport',
    category: 'Daten & Admin',
    categoryEn: 'Data & Admin',
    title: 'Daten- & Konto-Export',
    titleEn: 'Data & Account Export',
    subtitle: 'Vollständigen Konto- & DSGVO-Export herunterladen',
    subtitleEn: 'Download full account & GDPR data export',
    path: '/settings/userexport',
    icon: Icons.download_rounded,
    keywords: 'export backup dsgvo gdpr daten data download herunterladen',
  ),
  _FriendicaSettingsSection(
    id: 'admin',
    category: 'Daten & Admin',
    categoryEn: 'Data & Admin',
    title: 'Instanz-Administration',
    titleEn: 'Instance Administration',
    subtitle: 'Server-Admin-Bereich (für Instanz-Administratoren)',
    subtitleEn: 'Server admin area (for instance administrators)',
    path: '/admin',
    icon: Icons.admin_panel_settings_rounded,
    keywords: 'admin server verwaltung logs nutzer users',
  ),
];

const _mastodonServerSections = <_FriendicaSettingsSection>[
  _FriendicaSettingsSection(
    id: 'm_profile',
    category: 'Profil & Erscheinungsbild',
    categoryEn: 'Profile & Appearance',
    title: 'Profil & Darstellung',
    titleEn: 'Profile & Appearance',
    subtitle: 'Profilfelder, Avatar, Banner, Design & Sprache',
    subtitleEn: 'Profile fields, avatar, header, appearance & language',
    path: '/settings/profile',
    icon: Icons.badge_rounded,
    keywords: 'profil profile avatar banner bio',
  ),
  _FriendicaSettingsSection(
    id: 'm_prefs',
    category: 'Profil & Erscheinungsbild',
    categoryEn: 'Profile & Appearance',
    title: 'Einstellungen & Anzeige',
    titleEn: 'Preferences & Display',
    subtitle: 'Beitrags-Standard, Medien, Sprachen & Barrierefreiheit',
    subtitleEn: 'Posting defaults, media, languages & accessibility',
    path: '/settings/preferences/appearance',
    icon: Icons.display_settings_rounded,
    keywords: 'anzeige display theme nsfw media sprache language',
  ),
  _FriendicaSettingsSection(
    id: 'm_notifications',
    category: 'Konto & Sicherheit',
    categoryEn: 'Account & Security',
    title: 'Benachrichtigungen',
    titleEn: 'Notifications',
    subtitle: 'E-Mail- & Push-Benachrichtigungen konfigurieren',
    subtitleEn: 'Configure email & push notifications',
    path: '/settings/preferences/notifications',
    icon: Icons.notifications_rounded,
    keywords: 'benachrichtigungen notifications email push',
  ),
  _FriendicaSettingsSection(
    id: 'm_account',
    category: 'Konto & Sicherheit',
    categoryEn: 'Account & Security',
    title: 'Konto, Passwort & 2FA',
    titleEn: 'Account, Password & 2FA',
    subtitle: 'E-Mail, Passwort, Zwei-Faktor-Authentifizierung & Sitzungen',
    subtitleEn: 'Email, password, two-factor auth & active sessions',
    path: '/auth/edit',
    icon: Icons.security_rounded,
    keywords: 'konto account passwort password 2fa totp sicherheit',
  ),
  _FriendicaSettingsSection(
    id: 'm_filters',
    category: 'Filter & Daten',
    categoryEn: 'Filters & Data',
    title: 'Server-Filter',
    titleEn: 'Server Filters',
    subtitle: 'Schlüsselwort-Filter auf dem Mastodon-Server verwalten',
    subtitleEn: 'Manage keyword filters on your Mastodon server',
    path: '/filters',
    icon: Icons.filter_alt_rounded,
    keywords: 'filter keywords stumm mute',
  ),
  _FriendicaSettingsSection(
    id: 'm_apps',
    category: 'Filter & Daten',
    categoryEn: 'Filters & Data',
    title: 'Autorisierte Apps',
    titleEn: 'Authorized Apps',
    subtitle: 'Verbundene OAuth-Clients einsehen & widerrufen',
    subtitleEn: 'Inspect & revoke connected OAuth clients',
    path: '/oauth/authorized_applications',
    icon: Icons.apps_rounded,
    keywords: 'oauth apps token berechtigungen',
  ),
  _FriendicaSettingsSection(
    id: 'm_export',
    category: 'Filter & Daten',
    categoryEn: 'Filters & Data',
    title: 'Import & Export',
    titleEn: 'Import & Export',
    subtitle: 'Konto-Archiv, Follower-Listen & Umzug',
    subtitleEn: 'Account archive, follow lists & migration',
    path: '/settings/export',
    icon: Icons.download_rounded,
    keywords: 'export import backup csv archiv',
  ),
];

/// Unified Settings Center combining:
/// 1. All 100+ native Friendica server & addon settings directly inside an embedded WebView
/// 2. Native API account privacy toggles, server preferences & follow requests
/// 3. Moderation lists (blocked & muted accounts)
/// 4. Local Rarounic app design, timeline defaults, XMPP & SQLite cache
class SettingsCenterView extends ConsumerStatefulWidget {
  const SettingsCenterView({super.key, this.initialTab = 0});

  final int initialTab;

  @override
  ConsumerState<SettingsCenterView> createState() => _SettingsCenterViewState();
}

class _SettingsCenterViewState extends ConsumerState<SettingsCenterView>
    with SingleTickerProviderStateMixin {
  late final TabController _tabController;

  // Tab 0 (Server WebView) state
  _FriendicaSettingsSection _selectedSection = _friendicaServerSections.first;
  final _sectionSearchCtrl = TextEditingController();
  bool _showLoginHint = true;

  // Tab 1 (Native Account & Privacy) state
  bool _loadingNative = true;
  bool _savingFlag = false;
  FriendicaAccount? _me;
  Map<String, dynamic> _serverPrefs = const {};
  List<FriendicaAccount> _followRequests = const [];
  String? _nativeError;

  // Tab 2 (Moderation) state
  bool _loadingMod = true;
  List<FriendicaAccount> _blocked = const [];
  List<FriendicaAccount> _muted = const [];
  String? _modError;

  // Tab 3 (Cache stats)
  ({int cachedPosts, int drafts, int filters, int presets})? _cacheStats;

  @override
  void initState() {
    super.initState();
    _tabController = TabController(
      length: 4,
      vsync: this,
      initialIndex: widget.initialTab.clamp(0, 3),
    );
    _loadNativeAccountData();
    _loadModerationLists();
    _loadCacheStats();
  }

  @override
  void dispose() {
    _tabController.dispose();
    _sectionSearchCtrl.dispose();
    super.dispose();
  }

  Future<void> _loadNativeAccountData() async {
    final client = ref.read(apiClientProvider);
    if (client == null) return;
    setState(() {
      _loadingNative = true;
      _nativeError = null;
    });
    try {
      final results = await Future.wait([
        client.verifyCredentials(),
        client.getServerPreferences().catchError((_) => const <String, dynamic>{}),
        client.getFollowRequests().catchError((_) => const <FriendicaAccount>[]),
      ]);
      if (!mounted) return;
      setState(() {
        _me = results[0] as FriendicaAccount;
        _serverPrefs = results[1] as Map<String, dynamic>;
        _followRequests = results[2] as List<FriendicaAccount>;
        _loadingNative = false;
      });
    } catch (e) {
      if (mounted) {
        setState(() {
          _nativeError = '$e';
          _loadingNative = false;
        });
      }
    }
  }

  Future<void> _loadModerationLists() async {
    final client = ref.read(apiClientProvider);
    if (client == null) return;
    setState(() {
      _loadingMod = true;
      _modError = null;
    });
    try {
      final results = await Future.wait([
        client.getBlockedAccounts(),
        client.getMutedAccounts(),
      ]);
      if (!mounted) return;
      setState(() {
        _blocked = results[0];
        _muted = results[1];
        _loadingMod = false;
      });
    } catch (e) {
      if (mounted) {
        setState(() {
          _modError = '$e';
          _loadingMod = false;
        });
      }
    }
  }

  Future<void> _loadCacheStats() async {
    final active = ref.read(accountsProvider).activeAccount;
    if (active == null) return;
    final stats = await ref.read(localDatabaseProvider).getCacheStats(active.id);
    if (mounted) setState(() => _cacheStats = stats);
  }

  Future<void> _updateFlag({bool? locked, bool? discoverable, bool? bot}) async {
    final client = ref.read(apiClientProvider);
    if (client == null || _savingFlag) return;
    setState(() => _savingFlag = true);
    try {
      final updated = await client.updateCredentials(
        locked: locked,
        discoverable: discoverable,
        bot: bot,
      );
      await ref.read(accountsProvider.notifier).refreshActiveAccount(updated);
      if (mounted) {
        setState(() {
          _me = updated;
          _savingFlag = false;
        });
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(context.tr('Kontoeinstellung gespeichert.', 'Account setting saved.'))),
        );
      }
    } catch (e) {
      if (mounted) {
        setState(() => _savingFlag = false);
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(context.tr('Speichern fehlgeschlagen: $e', 'Failed to save: $e')),
          ),
        );
      }
    }
  }

  Future<void> _handleFollowRequest(FriendicaAccount req, String action) async {
    final client = ref.read(apiClientProvider);
    if (client == null) return;
    try {
      await client.handleFollowRequest(req.id, action);
      setState(() {
        _followRequests = _followRequests.where((a) => a.id != req.id).toList();
      });
      if (mounted) {
        final label = switch (action) {
          'authorize' => context.tr('angenommen', 'accepted'),
          'ignore' => context.tr('ignoriert', 'ignored'),
          _ => context.tr('abgelehnt', 'rejected'),
        };
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              context.tr(
                'Anfrage von ${req.effectiveName} $label.',
                'Request from ${req.effectiveName} $label.',
              ),
            ),
          ),
        );
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('${context.tr('Fehler', 'Error')}: $e')),
        );
      }
    }
  }

  void _jumpToServerSection(String sectionId) {
    final target = _friendicaServerSections.firstWhere(
      (s) => s.id == sectionId,
      orElse: () => _friendicaServerSections.first,
    );
    setState(() => _selectedSection = target);
    _tabController.animateTo(0);
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final active = ref.watch(accountsProvider).activeAccount;
    final baseUrl = (active?.instanceUrl ?? '').replaceAll(RegExp(r'/+$'), '');
    final isDesktop = MediaQuery.sizeOf(context).width >= 960;

    return Column(
      children: [
        // Unified 56 px Full-Width Header on desktop + Tabs directly below
        if (isDesktop)
          Container(
            width: double.infinity,
            height: RarounicTheme.topBarHeight,
            padding: const EdgeInsets.symmetric(horizontal: 18),
            decoration: BoxDecoration(
              color: Theme.of(context).cardTheme.color,
              border: Border(
                bottom: BorderSide(color: cs.outlineVariant.withValues(alpha: 0.6)),
              ),
            ),
            child: Row(
              children: [
                Container(
                  padding: const EdgeInsets.all(7),
                  decoration: BoxDecoration(
                    color: cs.primary.withValues(alpha: 0.14),
                    borderRadius: BorderRadius.circular(9),
                  ),
                  child: Icon(Icons.tune_rounded, color: cs.primary, size: 18),
                ),
                const SizedBox(width: 10),
                Text(
                  context.tr('Einstellungen', 'Settings'),
                  style: Theme.of(context)
                      .textTheme
                      .titleMedium
                      ?.copyWith(fontWeight: FontWeight.w800),
                ),
                const SizedBox(width: 12),
                if (active != null)
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 3),
                    decoration: BoxDecoration(
                      color: cs.primaryContainer.withValues(alpha: 0.55),
                      borderRadius: BorderRadius.circular(20),
                    ),
                    child: Text(
                      active.fullHandle,
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                        color: cs.onPrimaryContainer,
                      ),
                    ),
                  ),
                const Spacer(),
                IconButton(
                  tooltip: context.tr('Neu laden', 'Reload'),
                  onPressed: () {
                    _loadNativeAccountData();
                    _loadModerationLists();
                    _loadCacheStats();
                  },
                  icon: const Icon(Icons.refresh_rounded, size: 20),
                ),
              ],
            ),
          ),
        Container(
          width: double.infinity,
          padding: EdgeInsets.symmetric(horizontal: isDesktop ? 12 : 4),
          decoration: BoxDecoration(
            color: Theme.of(context).cardTheme.color?.withValues(alpha: 0.65),
            border: Border(
              bottom: BorderSide(color: cs.outlineVariant.withValues(alpha: 0.45)),
            ),
          ),
          child: TabBar(
            controller: _tabController,
            isScrollable: true,
            tabAlignment: TabAlignment.start,
            tabs: [
                  Tab(
                    icon: isDesktop ? const Icon(Icons.public_rounded, size: 18) : null,
                    text: isDesktop
                        ? context.tr('Friendica-Server & Addons', 'Friendica Server & Addons')
                        : context.tr('Server & Addons', 'Server & Addons'),
                  ),
                  Tab(
                    icon: isDesktop
                        ? Badge(
                            isLabelVisible: _followRequests.isNotEmpty,
                            label: Text('${_followRequests.length}'),
                            child: const Icon(Icons.shield_outlined, size: 18),
                          )
                        : null,
                    text: _followRequests.isNotEmpty && !isDesktop
                        ? context.tr(
                            'Privatsphäre (${_followRequests.length})',
                            'Privacy (${_followRequests.length})',
                          )
                        : context.tr('Konto & Privatsphäre', 'Account & Privacy'),
                  ),
                  Tab(
                    icon: isDesktop ? const Icon(Icons.block_rounded, size: 18) : null,
                    text: context.tr(
                      'Blockiert & Stumm (${_blocked.length + _muted.length})',
                      'Blocked & Muted (${_blocked.length + _muted.length})',
                    ),
                  ),
                  Tab(
                    icon: isDesktop ? const Icon(Icons.palette_outlined, size: 18) : null,
                    text: context.tr('App & Design', 'App & Appearance'),
                  ),
                ],
          ),
        ),

        Expanded(
          child: TabBarView(
            controller: _tabController,
            physics: const NeverScrollableScrollPhysics(),
            children: [
              _buildServerWebViewTab(context, baseUrl),
              _buildNativeAccountTab(context),
              _buildModerationTab(context),
              _buildAppDesignTab(context),
            ],
          ),
        ),
      ],
    );
  }

  // ---------------------------------------------------------------------------
  // Tab 0: All 100+ Friendica Server & Addon Settings via Embedded WebView
  // ---------------------------------------------------------------------------

  Widget _buildServerWebViewTab(BuildContext context, String baseUrl) {
    final cs = Theme.of(context).colorScheme;
    final accState = ref.watch(accountsProvider);
    final caps = ref.watch(serverCapabilitiesProvider);
    final allSections =
        caps.supportsFriendicaSettings ? _friendicaServerSections : _mastodonServerSections;
    final effectiveSelected = allSections.any((s) => s.id == _selectedSection.id)
        ? _selectedSection
        : allSections.first;
    final hasBasicAutoLogin = (accState.activeAuthHeader ?? '').startsWith('Basic ');
    final query = _sectionSearchCtrl.text.trim().toLowerCase();
    final isDe = context.isDe;
    final filtered = query.isEmpty
        ? allSections
        : allSections.where((s) {
            return s.localizedTitle(isDe).toLowerCase().contains(query) ||
                s.localizedSubtitle(isDe).toLowerCase().contains(query) ||
                s.localizedCategory(isDe).toLowerCase().contains(query) ||
                s.keywords.toLowerCase().contains(query);
          }).toList();

    final fullUrl = '$baseUrl${effectiveSelected.path}';
    final wide = MediaQuery.sizeOf(context).width >= 820;

    final sectionList = Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 12, 12, 8),
          child: TextField(
            controller: _sectionSearchCtrl,
            onChanged: (_) => setState(() {}),
            decoration: InputDecoration(
              hintText: context.tr(
                'Einstellung suchen (z. B. 2FA, Bluesky, Addons)…',
                'Search settings (e.g. 2FA, Bluesky, addons)…',
              ),
              prefixIcon: const Icon(Icons.search_rounded, size: 18),
              suffixIcon: query.isNotEmpty
                  ? IconButton(
                      icon: const Icon(Icons.close_rounded, size: 16),
                      onPressed: () {
                        _sectionSearchCtrl.clear();
                        setState(() {});
                      },
                    )
                  : null,
              isDense: true,
              contentPadding: const EdgeInsets.symmetric(horizontal: 10, vertical: 10),
            ),
          ),
        ),
        Expanded(
          child: ListView(
            padding: const EdgeInsets.fromLTRB(8, 0, 8, 12),
            children: _buildGroupedSectionTiles(filtered, cs, isDe),
          ),
        ),
      ],
    );

    final webViewPane = Column(
      children: [
        if (_showLoginHint && !hasBasicAutoLogin)
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
            decoration: BoxDecoration(
              color: cs.primaryContainer.withValues(alpha: 0.35),
              border: Border(
                bottom: BorderSide(color: cs.outlineVariant.withValues(alpha: 0.35)),
              ),
            ),
            child: Row(
              children: [
                Icon(Icons.info_outline_rounded, size: 16, color: cs.primary),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    context.tr(
                      'Hinweis für OAuth-Konten: Friendica trennt OAuth-Tokens aus Sicherheitsgründen von der Web-Sitzung. Melde dich hier einmalig mit „Angemeldet bleiben“ an – die Sitzung bleibt dauerhaft gespeichert.',
                      'Note for OAuth accounts: Friendica separates OAuth tokens from the web session for security. Sign in once here with "Remember me" — your session will stay signed in.',
                    ),
                    style: TextStyle(fontSize: 12, color: cs.onSurface),
                  ),
                ),
                IconButton(
                  tooltip: context.tr('Hinweis ausblenden', 'Dismiss hint'),
                  visualDensity: VisualDensity.compact,
                  onPressed: () => setState(() => _showLoginHint = false),
                  icon: const Icon(Icons.close_rounded, size: 16),
                ),
              ],
            ),
          ),
        Expanded(
          child: EmbeddedSettingsWebView(
            url: fullUrl,
            sectionTitle: effectiveSelected.localizedTitle(isDe),
            instanceUrl: baseUrl,
            authorizationHeader: accState.activeAuthHeader,
            backgroundColor: cs.surface,
          ),
        ),
      ],
    );

    if (wide) {
      return Row(
        children: [
          Container(
            width: 276,
            decoration: BoxDecoration(
              color: cs.surfaceContainerLowest,
              border: Border(
                right: BorderSide(color: cs.outlineVariant.withValues(alpha: 0.4)),
              ),
            ),
            child: sectionList,
          ),
          Expanded(child: webViewPane),
        ],
      );
    }

    // Compact mobile layout: horizontal chips + WebView below
    return Column(
      children: [
        SizedBox(
          height: 52,
          child: ListView.separated(
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
            itemCount: allSections.length,
            separatorBuilder: (_, _) => const SizedBox(width: 6),
            itemBuilder: (_, i) {
              final s = allSections[i];
              return ChoiceChip(
                avatar: Icon(s.icon, size: 16),
                label: Text(s.localizedTitle(isDe)),
                selected: effectiveSelected.id == s.id,
                onSelected: (_) => setState(() => _selectedSection = s),
              );
            },
          ),
        ),
        Expanded(child: webViewPane),
      ],
    );
  }

  List<Widget> _buildGroupedSectionTiles(
    List<_FriendicaSettingsSection> items,
    ColorScheme cs,
    bool isDe,
  ) {
    final widgets = <Widget>[];
    String? currentCat;
    for (final s in items) {
      final cat = s.localizedCategory(isDe);
      if (cat != currentCat) {
        currentCat = cat;
        widgets.add(
          Padding(
            padding: const EdgeInsets.fromLTRB(10, 12, 10, 4),
            child: Text(
              currentCat.toUpperCase(),
              style: TextStyle(
                fontSize: 10.5,
                fontWeight: FontWeight.w800,
                letterSpacing: 0.7,
                color: cs.onSurfaceVariant,
              ),
            ),
          ),
        );
      }
      final selected = _selectedSection.id == s.id;
      widgets.add(
        Padding(
          padding: const EdgeInsets.only(bottom: 3),
          child: Material(
            color: selected
                ? cs.primaryContainer.withValues(alpha: 0.65)
                : Colors.transparent,
            borderRadius: BorderRadius.circular(12),
            child: InkWell(
              borderRadius: BorderRadius.circular(12),
              onTap: () => setState(() => _selectedSection = s),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 9),
                child: Row(
                  children: [
                    Icon(
                      s.icon,
                      size: 18,
                      color: selected ? cs.primary : cs.onSurfaceVariant,
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            s.localizedTitle(isDe),
                            style: TextStyle(
                              fontSize: 13,
                              fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
                              color: selected ? cs.onPrimaryContainer : cs.onSurface,
                            ),
                          ),
                          Text(
                            s.localizedSubtitle(isDe),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 11,
                              color: cs.onSurfaceVariant,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      );
    }
    return widgets;
  }

  // ---------------------------------------------------------------------------
  // Tab 1: Native Account & Privacy Settings (via Friendica REST API)
  // ---------------------------------------------------------------------------

  Widget _buildNativeAccountTab(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    if (_loadingNative) {
      return const Center(child: CircularProgressIndicator());
    }
    if (_nativeError != null) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              context.tr(
                'Konnte Kontodaten nicht laden: $_nativeError',
                'Could not load account data: $_nativeError',
              ),
            ),
            const SizedBox(height: 12),
            FilledButton(
              onPressed: _loadNativeAccountData,
              child: Text(context.tr('Erneut versuchen', 'Retry')),
            ),
          ],
        ),
      );
    }

    final me = _me;
    final prefVisibility = _serverPrefs['posting:default:visibility']?.toString() ?? '—';
    final prefLang = _serverPrefs['posting:default:language']?.toString() ?? '—';
    final prefMedia = _serverPrefs['reading:expand:media']?.toString() ?? '—';
    final prefSpoilers = _serverPrefs['reading:expand:spoilers'] == true
        ? context.tr('Immer ausklappen', 'Always expand')
        : context.tr('Standard', 'Default');

    return SingleChildScrollView(
      padding: const EdgeInsets.all(20),
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 780),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              // Native API switches
              Card(
                child: Padding(
                  padding: const EdgeInsets.all(18),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Icon(Icons.shield_rounded, color: cs.primary, size: 20),
                          const SizedBox(width: 8),
                          Text(
                            context.tr('Konto-Schalter (direkt per API)', 'Account toggles (direct API)'),
                            style: Theme.of(context)
                                .textTheme
                                .titleMedium
                                ?.copyWith(fontWeight: FontWeight.w700),
                          ),
                          const Spacer(),
                          if (_savingFlag)
                            const SizedBox(
                              width: 16,
                              height: 16,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            ),
                        ],
                      ),
                      const SizedBox(height: 10),
                      SwitchListTile(
                        contentPadding: EdgeInsets.zero,
                        title: Text(
                          context.tr(
                            'Folgeanfragen manuell bestätigen',
                            'Approve follow requests manually',
                          ),
                        ),
                        subtitle: Text(
                          context.tr(
                            'Neue Follower müssen erst von dir genehmigt werden (Friendica: Normal vs. Soapbox).',
                            'New followers must be approved by you first (Friendica: Normal vs. Soapbox).',
                          ),
                        ),
                        value: me?.locked ?? false,
                        onChanged: _savingFlag ? null : (v) => _updateFlag(locked: v),
                      ),
                      const Divider(height: 1),
                      SwitchListTile(
                        contentPadding: EdgeInsets.zero,
                        title: Text(
                          context.tr('Im Verzeichnis auffindbar', 'Discoverable in directory'),
                        ),
                        subtitle: Text(
                          context.tr(
                            'Profil im lokalen & globalen Friendica-Verzeichnis listen (net-publish).',
                            'List your profile in the local & global Friendica directory (net-publish).',
                          ),
                        ),
                        value: me?.discoverable ?? true,
                        onChanged: _savingFlag ? null : (v) => _updateFlag(discoverable: v),
                      ),
                      const Divider(height: 1),
                      SwitchListTile(
                        contentPadding: EdgeInsets.zero,
                        title: Text(context.tr('News- / Bot-Konto', 'News / Bot account')),
                        subtitle: Text(
                          context.tr(
                            'Markiert das Konto im Fediverse als automatisiertes News- oder Bot-Konto.',
                            'Marks this account in the Fediverse as an automated news or bot account.',
                          ),
                        ),
                        value: me?.bot ?? false,
                        onChanged: _savingFlag ? null : (v) => _updateFlag(bot: v),
                      ),
                    ],
                  ),
                ),
              ),
              const SizedBox(height: 16),

              // Read-only Server Preferences with 1-click jump to WebView
              Card(
                child: Padding(
                  padding: const EdgeInsets.all(18),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Icon(Icons.settings_applications_rounded, color: cs.primary, size: 20),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Text(
                              context.tr(
                                'Aktive Server-Voreinstellungen',
                                'Active Server Preferences',
                              ),
                              style: Theme.of(context)
                                  .textTheme
                                  .titleMedium
                                  ?.copyWith(fontWeight: FontWeight.w700),
                            ),
                          ),
                          OutlinedButton.icon(
                            onPressed: () => _jumpToServerSection('account'),
                            icon: const Icon(Icons.edit_rounded, size: 16),
                            label: Text(context.tr('Im Server-Tab ändern', 'Edit in Server tab')),
                          ),
                        ],
                      ),
                      const SizedBox(height: 12),
                      Wrap(
                        spacing: 12,
                        runSpacing: 10,
                        children: [
                          _PrefChip(
                            label: context.tr('Standard-Sichtbarkeit', 'Default visibility'),
                            value: prefVisibility,
                          ),
                          _PrefChip(
                            label: context.tr('Sprache', 'Language'),
                            value: prefLang.isEmpty ? 'Auto' : prefLang,
                          ),
                          _PrefChip(label: context.tr('NSFW / Medien', 'NSFW / Media'), value: prefMedia),
                          _PrefChip(
                            label: context.tr('Inhaltswarnungen (CW)', 'Content Warnings (CW)'),
                            value: prefSpoilers,
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
              ),
              const SizedBox(height: 16),

              // Follow Requests
              Card(
                child: Padding(
                  padding: const EdgeInsets.all(18),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Icon(Icons.person_add_alt_1_rounded, color: cs.primary, size: 20),
                          const SizedBox(width: 8),
                          Text(
                            context.tr(
                              'Offene Folgeanfragen (${_followRequests.length})',
                              'Pending Follow Requests (${_followRequests.length})',
                            ),
                            style: Theme.of(context)
                                .textTheme
                                .titleMedium
                                ?.copyWith(fontWeight: FontWeight.w700),
                          ),
                        ],
                      ),
                      const SizedBox(height: 10),
                      if (_followRequests.isEmpty)
                        Text(
                          context.tr(
                            'Keine offenen Folgeanfragen vorhanden.',
                            'No pending follow requests.',
                          ),
                          style: TextStyle(color: cs.onSurfaceVariant),
                        )
                      else
                        ..._followRequests.map(
                          (req) => ListTile(
                            contentPadding: EdgeInsets.zero,
                            leading: CircleAvatar(
                              backgroundImage: req.avatar.isNotEmpty
                                  ? CachedNetworkImageProvider(req.avatar)
                                  : null,
                              child: req.avatar.isEmpty ? const Icon(Icons.person) : null,
                            ),
                            title: Text(req.effectiveName),
                            subtitle: Text('@${req.acct}'),
                            onTap: () => showAccountProfile(context, req),
                            trailing: Wrap(
                              spacing: 6,
                              children: [
                                FilledButton.tonal(
                                  onPressed: () => _handleFollowRequest(req, 'authorize'),
                                  child: Text(context.tr('Annehmen', 'Accept')),
                                ),
                                OutlinedButton(
                                  onPressed: () => _handleFollowRequest(req, 'ignore'),
                                  child: Text(context.tr('Ignorieren', 'Ignore')),
                                ),
                                IconButton(
                                  tooltip: context.tr('Ablehnen', 'Reject'),
                                  onPressed: () => _handleFollowRequest(req, 'reject'),
                                  icon: Icon(Icons.close_rounded, color: cs.error),
                                ),
                              ],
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
      ),
    );
  }

  // ---------------------------------------------------------------------------
  // Tab 2: Blocked & Muted Accounts
  // ---------------------------------------------------------------------------

  Widget _buildModerationTab(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final client = ref.read(apiClientProvider);

    if (_loadingMod) {
      return const Center(child: CircularProgressIndicator());
    }
    if (_modError != null) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text('${context.tr('Fehler beim Laden', 'Failed to load')}: $_modError'),
            const SizedBox(height: 12),
            FilledButton(
              onPressed: _loadModerationLists,
              child: Text(context.tr('Erneut versuchen', 'Retry')),
            ),
          ],
        ),
      );
    }

    return SingleChildScrollView(
      padding: const EdgeInsets.all(20),
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 780),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              // Muted accounts
              Card(
                child: Padding(
                  padding: const EdgeInsets.all(18),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Icon(Icons.volume_off_rounded, color: cs.primary, size: 20),
                          const SizedBox(width: 8),
                          Text(
                            context.tr(
                              'Stummgeschaltete / ignorierte Konten (${_muted.length})',
                              'Muted / ignored accounts (${_muted.length})',
                            ),
                            style: Theme.of(context)
                                .textTheme
                                .titleMedium
                                ?.copyWith(fontWeight: FontWeight.w700),
                          ),
                        ],
                      ),
                      const SizedBox(height: 10),
                      if (_muted.isEmpty)
                        Text(
                          context.tr(
                            'Aktuell sind keine Konten stummgeschaltet.',
                            'No accounts are currently muted.',
                          ),
                          style: TextStyle(color: cs.onSurfaceVariant),
                        )
                      else
                        ..._muted.map(
                          (acc) => ListTile(
                            contentPadding: EdgeInsets.zero,
                            leading: CircleAvatar(
                              backgroundImage: acc.avatar.isNotEmpty
                                  ? CachedNetworkImageProvider(acc.avatar)
                                  : null,
                              child: acc.avatar.isEmpty ? const Icon(Icons.person) : null,
                            ),
                            title: Text(acc.effectiveName),
                            subtitle: Text('@${acc.acct}'),
                            onTap: () => showAccountProfile(context, acc),
                            trailing: OutlinedButton(
                              onPressed: client == null
                                  ? null
                                  : () async {
                                      await client.unmuteAccount(acc.id);
                                      setState(() {
                                        _muted = _muted.where((a) => a.id != acc.id).toList();
                                      });
                                    },
                              child: Text(context.tr('Aufheben', 'Unmute')),
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
              ),
              const SizedBox(height: 16),

              // Blocked accounts
              Card(
                child: Padding(
                  padding: const EdgeInsets.all(18),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Icon(Icons.block_rounded, color: cs.error, size: 20),
                          const SizedBox(width: 8),
                          Text(
                            context.tr(
                              'Blockierte Konten (${_blocked.length})',
                              'Blocked accounts (${_blocked.length})',
                            ),
                            style: Theme.of(context)
                                .textTheme
                                .titleMedium
                                ?.copyWith(fontWeight: FontWeight.w700),
                          ),
                        ],
                      ),
                      const SizedBox(height: 10),
                      if (_blocked.isEmpty)
                        Text(
                          context.tr(
                            'Aktuell sind keine Konten blockiert.',
                            'No accounts are currently blocked.',
                          ),
                          style: TextStyle(color: cs.onSurfaceVariant),
                        )
                      else
                        ..._blocked.map(
                          (acc) => ListTile(
                            contentPadding: EdgeInsets.zero,
                            leading: CircleAvatar(
                              backgroundImage: acc.avatar.isNotEmpty
                                  ? CachedNetworkImageProvider(acc.avatar)
                                  : null,
                              child: acc.avatar.isEmpty ? const Icon(Icons.person) : null,
                            ),
                            title: Text(acc.effectiveName),
                            subtitle: Text('@${acc.acct}'),
                            onTap: () => showAccountProfile(context, acc),
                            trailing: OutlinedButton(
                              onPressed: client == null
                                  ? null
                                  : () async {
                                      await client.unblockAccount(acc.id);
                                      setState(() {
                                        _blocked =
                                            _blocked.where((a) => a.id != acc.id).toList();
                                      });
                                    },
                              child: Text(context.tr('Entblocken', 'Unblock')),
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
      ),
    );
  }

  // ---------------------------------------------------------------------------
  // Tab 3: Local App Design, Timeline Defaults, XMPP & Offline SQLite Cache
  // ---------------------------------------------------------------------------

  Widget _buildAppDesignTab(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final themeMode = ref.watch(themeModeProvider);
    final accent = ref.watch(appAccentProvider);
    final order = ref.watch(timelineOrderProvider);
    final xmpp = ref.watch(xmppProvider);
    final active = ref.watch(accountsProvider).activeAccount;
    final selectedLocale = ref.watch(appLocaleProvider);
    final localeChoice = selectedLocale?.languageCode ?? 'auto';

    return SingleChildScrollView(
      padding: const EdgeInsets.all(20),
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 780),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              // Language / Sprache (Auto OS Detection + Manual Override)
              Card(
                child: Padding(
                  padding: const EdgeInsets.all(18),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Icon(Icons.translate_rounded, color: cs.primary, size: 20),
                          const SizedBox(width: 8),
                          Text(
                            context.tr('Sprache / Language', 'Language / Sprache'),
                            style: Theme.of(context)
                                .textTheme
                                .titleMedium
                                ?.copyWith(fontWeight: FontWeight.w700),
                          ),
                        ],
                      ),
                      const SizedBox(height: 6),
                      Text(
                        context.tr(
                          'Standardmäßig erkennt Rarounic automatisch die Sprache deines Betriebssystems (Deutsch bei deutschen Systemen, sonst Englisch).',
                          'By default, Rarounic automatically detects your operating system language (German on German systems, English otherwise).',
                        ),
                        style: Theme.of(context)
                            .textTheme
                            .bodySmall
                            ?.copyWith(color: cs.onSurfaceVariant),
                      ),
                      const SizedBox(height: 12),
                      SegmentedButton<String>(
                        segments: [
                          ButtonSegment(
                            value: 'auto',
                            icon: const Icon(Icons.auto_mode_rounded, size: 16),
                            label: Text(context.tr('Automatisch', 'Auto (System)')),
                          ),
                          const ButtonSegment(
                            value: 'de',
                            label: Text('Deutsch'),
                          ),
                          const ButtonSegment(
                            value: 'en',
                            label: Text('English'),
                          ),
                        ],
                        selected: {localeChoice},
                        onSelectionChanged: (s) {
                          final v = s.first;
                          ref
                              .read(appLocaleProvider.notifier)
                              .setLocale(v == 'auto' ? null : Locale(v));
                        },
                      ),
                    ],
                  ),
                ),
              ),
              const SizedBox(height: 16),

              // Design & Theme
              Card(
                child: Padding(
                  padding: const EdgeInsets.all(18),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        context.tr('Erscheinungsbild & Farbwelt', 'Appearance & Color Theme'),
                        style: Theme.of(context)
                            .textTheme
                            .titleMedium
                            ?.copyWith(fontWeight: FontWeight.w700),
                      ),
                      const SizedBox(height: 6),
                      Text(
                        themeMode == ThemeMode.system
                            ? context.tr(
                                'Folgt automatisch dem Hell-/Dunkel-Schema deines Geräts (aktuell: ${Theme.of(context).brightness == Brightness.dark ? 'Dunkel' : 'Hell'}).',
                                'Automatically follows your device’s Light/Dark appearance (currently: ${Theme.of(context).brightness == Brightness.dark ? 'Dark' : 'Light'}).',
                              )
                            : context.tr(
                                'Wähle Dunkel, Hell oder „System“, um automatisch dem Anzeige-Schema deines Geräts zu folgen.',
                                'Choose Dark, Light, or “System” to automatically follow your device’s appearance.',
                              ),
                        style: Theme.of(context)
                            .textTheme
                            .bodySmall
                            ?.copyWith(color: cs.onSurfaceVariant),
                      ),
                      const SizedBox(height: 12),
                      SwitchListTile(
                        contentPadding: EdgeInsets.zero,
                        dense: true,
                        secondary: Icon(Icons.brightness_auto_rounded, color: cs.primary),
                        title: Text(
                          context.tr(
                            'System-Anzeigeschema übernehmen',
                            'Follow system appearance',
                          ),
                          style: const TextStyle(fontWeight: FontWeight.w600),
                        ),
                        subtitle: Text(
                          context.tr(
                            'Passt Hell und Dunkel automatisch an dein Gerät an',
                            'Automatically switches between Light and Dark with your device',
                          ),
                        ),
                        value: themeMode == ThemeMode.system,
                        onChanged: (followSystem) {
                          if (followSystem) {
                            ref.read(themeModeProvider.notifier).setTheme(ThemeMode.system);
                          } else {
                            final currentBrightness = Theme.of(context).brightness;
                            ref.read(themeModeProvider.notifier).setTheme(
                                  currentBrightness == Brightness.dark
                                      ? ThemeMode.dark
                                      : ThemeMode.light,
                                );
                          }
                        },
                      ),
                      const SizedBox(height: 8),
                      SegmentedButton<ThemeMode>(
                        showSelectedIcon: false,
                        segments: [
                          ButtonSegment(
                            value: ThemeMode.dark,
                            icon: const Icon(Icons.dark_mode_rounded, size: 16),
                            label: Text(context.tr('Dunkel', 'Dark')),
                          ),
                          ButtonSegment(
                            value: ThemeMode.light,
                            icon: const Icon(Icons.light_mode_rounded, size: 16),
                            label: Text(context.tr('Hell', 'Light')),
                          ),
                          ButtonSegment(
                            value: ThemeMode.system,
                            icon: const Icon(Icons.brightness_auto_rounded, size: 16),
                            label: Text(context.tr('System', 'System')),
                          ),
                        ],
                        selected: {themeMode},
                        onSelectionChanged: (s) =>
                            ref.read(themeModeProvider.notifier).setTheme(s.first),
                      ),
                      const SizedBox(height: 16),
                      Wrap(
                        spacing: 10,
                        runSpacing: 10,
                        children: AppAccent.values.map((a) {
                          final selected = a == accent;
                          return InkWell(
                            borderRadius: BorderRadius.circular(14),
                            onTap: () => ref.read(appAccentProvider.notifier).setAccent(a),
                            child: AnimatedContainer(
                              duration: const Duration(milliseconds: 160),
                              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                              decoration: BoxDecoration(
                                color: selected
                                    ? a.primary.withValues(alpha: 0.22)
                                    : cs.surfaceContainerHighest.withValues(alpha: 0.45),
                                borderRadius: BorderRadius.circular(14),
                                border: Border.all(
                                  color: selected
                                      ? a.primary
                                      : cs.outlineVariant.withValues(alpha: 0.4),
                                  width: selected ? 2 : 1,
                                ),
                              ),
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  CircleAvatar(radius: 9, backgroundColor: a.primary),
                                  const SizedBox(width: 8),
                                  Text(
                                    a.label,
                                    style: TextStyle(
                                      fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          );
                        }).toList(),
                      ),
                    ],
                  ),
                ),
              ),
              const SizedBox(height: 16),

              // Font Size Slider (85% - 130%)
              Builder(
                builder: (ctx) {
                  final textScale = ref.watch(textScaleProvider);
                  final pct = (textScale * 100).round();
                  return Card(
                    child: Padding(
                      padding: const EdgeInsets.all(18),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            children: [
                              Icon(Icons.format_size_rounded, color: cs.primary, size: 20),
                              const SizedBox(width: 8),
                              Expanded(
                                child: Text(
                                  ctx.tr('Schriftgröße', 'Font size'),
                                  style: Theme.of(ctx)
                                      .textTheme
                                      .titleMedium
                                      ?.copyWith(fontWeight: FontWeight.w700),
                                ),
                              ),
                              Container(
                                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 3),
                                decoration: BoxDecoration(
                                  color: cs.primary.withValues(alpha: 0.14),
                                  borderRadius: BorderRadius.circular(10),
                                ),
                                child: Text(
                                  '$pct %',
                                  style: TextStyle(
                                    color: cs.primary,
                                    fontWeight: FontWeight.w700,
                                    fontSize: 12.5,
                                  ),
                                ),
                              ),
                              if (pct != 100) ...[
                                const SizedBox(width: 6),
                                TextButton(
                                  style: TextButton.styleFrom(
                                    visualDensity: VisualDensity.compact,
                                  ),
                                  onPressed: () =>
                                      ref.read(textScaleProvider.notifier).setScale(1.0),
                                  child: Text(ctx.tr('Standard', 'Reset')),
                                ),
                              ],
                            ],
                          ),
                          const SizedBox(height: 4),
                          Text(
                            ctx.tr(
                              'Skaliert Texte in der gesamten App (85 % – 130 %) für angenehmes Lesen auf Desktop, Tablet und Smartphone.',
                              'Scales text across the entire app (85% – 130%) for comfortable reading on desktop, tablet, and phone.',
                            ),
                            style: Theme.of(ctx)
                                .textTheme
                                .bodySmall
                                ?.copyWith(color: cs.onSurfaceVariant),
                          ),
                          const SizedBox(height: 8),
                          Row(
                            children: [
                              const Text('A', style: TextStyle(fontSize: 12)),
                              Expanded(
                                child: Slider(
                                  value: textScale,
                                  min: 0.85,
                                  max: 1.30,
                                  divisions: 9,
                                  label: '$pct %',
                                  onChanged: (v) =>
                                      ref.read(textScaleProvider.notifier).setScale(v),
                                ),
                              ),
                              const Text('A', style: TextStyle(fontSize: 20, fontWeight: FontWeight.w700)),
                            ],
                          ),
                        ],
                      ),
                    ),
                  );
                },
              ),
              const SizedBox(height: 16),

              // Local OS Spell Checking Toggle
              Builder(
                builder: (ctx) {
                  final spellCheckEnabled = ref.watch(spellCheckEnabledProvider);
                  return Card(
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 10),
                      child: SwitchListTile(
                        contentPadding: EdgeInsets.zero,
                        secondary: Icon(Icons.spellcheck_rounded, color: cs.primary),
                        title: Text(
                          ctx.tr('Rechtschreibprüfung', 'Spell checking'),
                          style: Theme.of(ctx)
                              .textTheme
                              .titleMedium
                              ?.copyWith(fontWeight: FontWeight.w700),
                        ),
                        subtitle: Text(
                          ctx.tr(
                            'Prüft Tippfehler 100 % lokal über dein Betriebssystem (ohne Cloud). BBCode, Links & @Erwähnungen werden ignoriert.',
                            'Checks typos 100% locally via your operating system (no cloud). Ignores BBCode, links & @mentions.',
                          ),
                        ),
                        value: spellCheckEnabled,
                        onChanged: (v) => ref.read(spellCheckEnabledProvider.notifier).set(v),
                      ),
                    ),
                  );
                },
              ),
              if (!kIsWeb && Platform.isLinux) ...[
                const SizedBox(height: 16),
                const _LinuxRendererSettingsCard(),
              ],
              const SizedBox(height: 16),

              // Default Timeline Order
              Card(
                child: Padding(
                  padding: const EdgeInsets.all(18),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        context.tr(
                          'Standard-Timeline-Sortierung (Friendica-nativ)',
                          'Default Timeline Sorting (Friendica-native)',
                        ),
                        style: Theme.of(context)
                            .textTheme
                            .titleMedium
                            ?.copyWith(fontWeight: FontWeight.w700),
                      ),
                      const SizedBox(height: 8),
                      ...TimelineOrder.values.map(
                        (o) => ListTile(
                          contentPadding: EdgeInsets.zero,
                          leading: Icon(
                            order == o
                                ? Icons.radio_button_checked_rounded
                                : Icons.radio_button_off_rounded,
                            color: order == o ? cs.primary : cs.onSurfaceVariant,
                          ),
                          title: Text(
                            switch (o) {
                              TimelineOrder.commented => context.tr('Aktivität', 'Activity'),
                              TimelineOrder.received => context.tr('Empfangen', 'Received'),
                              TimelineOrder.created => context.tr('Erstellt', 'Created'),
                              TimelineOrder.changed => context.tr('Geändert', 'Changed'),
                              TimelineOrder.edited => context.tr('Bearbeitet', 'Edited'),
                              TimelineOrder.id => 'ID',
                            },
                          ),
                          subtitle: Text(
                            switch (o) {
                              TimelineOrder.commented => context.tr(
                                  'Neueste Kommentare zuerst (Thread-Aktivität)',
                                  'Latest comments first (thread activity)',
                                ),
                              TimelineOrder.received => context.tr(
                                  'Nach Empfangszeitpunkt auf deinem Server',
                                  'By time received on your server',
                                ),
                              TimelineOrder.created => context.tr(
                                  'Nach Erstellungszeitpunkt des Beitrags',
                                  'By original post creation time',
                                ),
                              TimelineOrder.changed => context.tr(
                                  'Nach letzter Aktivität oder Änderung',
                                  'By latest activity or change',
                                ),
                              TimelineOrder.edited => context.tr(
                                  'Nach letzter Bearbeitung des Beitrags',
                                  'By last edit time',
                                ),
                              TimelineOrder.id => context.tr(
                                  'Chronologisch nach Beitrags-ID',
                                  'Chronologically by post ID',
                                ),
                            },
                          ),
                          onTap: () => ref.read(timelineOrderProvider.notifier).setOrder(o),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              const SizedBox(height: 16),

              // Stream Sub-Bar visibility & customization
              Builder(
                builder: (ctx) {
                  final subBar = ref.watch(streamSubBarConfigProvider);
                  final notifier = ref.read(streamSubBarConfigProvider.notifier);
                  return Card(
                    child: Padding(
                      padding: const EdgeInsets.all(18),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          SwitchListTile(
                            contentPadding: EdgeInsets.zero,
                            secondary: Icon(Icons.tune_rounded, color: cs.primary),
                            title: Text(
                              ctx.tr('Stream-Submenüleiste', 'Stream Sub-Bar'),
                              style: Theme.of(ctx)
                                  .textTheme
                                  .titleMedium
                                  ?.copyWith(fontWeight: FontWeight.w700),
                            ),
                            subtitle: Text(
                              ctx.tr(
                                'Zeigt Sortierung, Persönlich, Lesezeichen und Filter unter der Kopfzeile an. Ausgeblendet bleibt deine Standard-Sortierung aktiv.',
                                'Shows sorting, Personal, Bookmarks, and filters below the header. When hidden, your default sort order stays active.',
                              ),
                            ),
                            value: subBar.visible,
                            onChanged: (v) => notifier.update(subBar.copyWith(visible: v)),
                          ),
                          if (subBar.visible) ...[
                            const SizedBox(height: 8),
                            Text(
                              ctx.tr(
                                'Sichtbare Elemente in der Leiste:',
                                'Visible items in the bar:',
                              ),
                              style: Theme.of(ctx)
                                  .textTheme
                                  .labelMedium
                                  ?.copyWith(color: cs.onSurfaceVariant),
                            ),
                            const SizedBox(height: 8),
                            Wrap(
                              spacing: 8,
                              runSpacing: 8,
                              children: [
                                FilterChip(
                                  label: Text(
                                    ctx.tr('Sortierung', 'Sorting'),
                                  ),
                                  selected: subBar.showSortTabs,
                                  onSelected: (v) =>
                                      notifier.update(subBar.copyWith(showSortTabs: v)),
                                ),
                                FilterChip(
                                  label: Text(
                                    ctx.tr('Persönlich', 'Personal'),
                                  ),
                                  selected: subBar.showPersonalTab,
                                  onSelected: (v) =>
                                      notifier.update(subBar.copyWith(showPersonalTab: v)),
                                ),
                                FilterChip(
                                  label: Text(
                                    ctx.tr('Lesezeichen', 'Bookmarks'),
                                  ),
                                  selected: subBar.showBookmarksTab,
                                  onSelected: (v) =>
                                      notifier.update(subBar.copyWith(showBookmarksTab: v)),
                                ),
                                FilterChip(
                                  label: Text(
                                    ctx.tr('Medien', 'Media'),
                                  ),
                                  selected: subBar.showMediaFilter,
                                  onSelected: (v) =>
                                      notifier.update(subBar.copyWith(showMediaFilter: v)),
                                ),
                                FilterChip(
                                  label: const Text('Threads'),
                                  selected: subBar.showThreadsFilter,
                                  onSelected: (v) =>
                                      notifier.update(subBar.copyWith(showThreadsFilter: v)),
                                ),
                              ],
                            ),
                          ],
                        ],
                      ),
                    ),
                  );
                },
              ),
              const SizedBox(height: 16),

              // XMPP quick status + SQLite Offline Database
              Card(
                child: Padding(
                  padding: const EdgeInsets.all(18),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        context.tr(
                          'XMPP-Chat & Lokale Offline-Datenbank (SQLite + FTS5)',
                          'XMPP Chat & Local Offline Database (SQLite + FTS5)',
                        ),
                        style: Theme.of(context)
                            .textTheme
                            .titleMedium
                            ?.copyWith(fontWeight: FontWeight.w700),
                      ),
                      const SizedBox(height: 12),
                      ListTile(
                        contentPadding: EdgeInsets.zero,
                        leading: Icon(Icons.forum_rounded, color: cs.primary),
                        title: Text(context.tr('Integrierter XMPP-Chat', 'Built-in XMPP Chat')),
                        subtitle: Text(
                          xmpp.status == XmppConnectionStatus.connected
                              ? context.tr(
                                  'Verbunden als ${xmpp.config?.jid ?? ''}',
                                  'Connected as ${xmpp.config?.jid ?? ''}',
                                )
                              : context.tr(
                                  'Nicht verbunden – über das Chat-Symbol einblendbar',
                                  'Not connected — open via the chat icon',
                                ),
                        ),
                        trailing: FilledButton.tonal(
                          onPressed: () => ref.read(xmppProvider.notifier).setPanelOpen(true),
                          child: Text(context.tr('Chat öffnen', 'Open chat')),
                        ),
                      ),
                      const Divider(),
                      if (_cacheStats != null)
                        Wrap(
                          spacing: 12,
                          runSpacing: 10,
                          children: [
                            _PrefChip(
                              label: context.tr('Offline-Beiträge (FTS5)', 'Offline posts (FTS5)'),
                              value: '${_cacheStats!.cachedPosts}',
                            ),
                            _PrefChip(
                              label: context.tr('Entwürfe', 'Drafts'),
                              value: '${_cacheStats!.drafts}',
                            ),
                            _PrefChip(
                              label: context.tr('Lokale Filter', 'Local filters'),
                              value: '${_cacheStats!.filters}',
                            ),
                            _PrefChip(
                              label: context.tr('Privatsphäre-Vorlagen', 'Privacy presets'),
                              value: '${_cacheStats!.presets}',
                            ),
                          ],
                        ),
                      const SizedBox(height: 14),
                      OutlinedButton.icon(
                        onPressed: active == null
                            ? null
                            : () async {
                                await ref
                                    .read(localDatabaseProvider)
                                    .clearCachedStatuses(active.id);
                                await _loadCacheStats();
                                if (context.mounted) {
                                  ScaffoldMessenger.of(context).showSnackBar(
                                    SnackBar(
                                      content: Text(
                                        context.tr(
                                          'Offline-Timeline-Cache geleert (Entwürfe & Filter bleiben erhalten).',
                                          'Offline timeline cache cleared (drafts & filters kept).',
                                        ),
                                      ),
                                    ),
                                  );
                                }
                              },
                        icon: const Icon(Icons.cleaning_services_rounded, size: 18),
                        label: Text(
                          context.tr('Offline-Timeline-Cache leeren', 'Clear offline timeline cache'),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              const SizedBox(height: 16),

              // Master Password & Vault Encryption
              Card(
                child: Padding(
                  padding: const EdgeInsets.all(18),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Icon(
                            MasterPasswordService.isActive
                                ? Icons.enhanced_encryption_rounded
                                : Icons.shield_outlined,
                            color: MasterPasswordService.isActive
                                ? const Color(0xFF22C55E)
                                : cs.primary,
                            size: 20,
                          ),
                          const SizedBox(width: 8),
                          Text(
                            context.tr('Tresor & Master-Kennwort', 'Vault & Master Password'),
                            style: Theme.of(context)
                                .textTheme
                                .titleMedium
                                ?.copyWith(fontWeight: FontWeight.w700),
                          ),
                        ],
                      ),
                      const SizedBox(height: 6),
                      Text(
                        MasterPasswordService.isActive
                            ? context.tr(
                                'Aktiv: Zugangsdaten & OMEMO-Schlüssel sind mit deinem Master-Kennwort (Argon2id + AES-256-GCM + XChaCha20-Poly1305) geschützt und auf jedem PC portabel nutzbar.',
                                'Active: Credentials & OMEMO keys are protected with your master password (Argon2id + AES-256-GCM + XChaCha20-Poly1305) and portable across PCs.',
                              )
                            : context.tr(
                                'Aktuell über den Betriebssystem-Schlüsselspeicher (DPAPI / Keystore / Keychain) geschützt. Für USB-Sticks oder gemeinsamen PC-Zugriff kannst du zusätzlich ein Master-Kennwort aktivieren.',
                                'Currently protected via your OS credential store (DPAPI / Keystore / Keychain). For USB drives or shared PCs, you can optionally enable a master password.',
                              ),
                        style: Theme.of(context)
                            .textTheme
                            .bodySmall
                            ?.copyWith(color: cs.onSurfaceVariant),
                      ),
                      const SizedBox(height: 12),
                      FilledButton.tonalIcon(
                        onPressed: () => _showMasterPasswordDialog(context),
                        icon: Icon(
                          MasterPasswordService.isActive
                              ? Icons.password_rounded
                              : Icons.lock_outline_rounded,
                          size: 18,
                        ),
                        label: Text(
                          MasterPasswordService.isActive
                              ? context.tr('Master-Kennwort ändern', 'Change master password')
                              : context.tr('Master-Kennwort aktivieren', 'Enable master password'),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _showMasterPasswordDialog(BuildContext context) async {
    final isActive = MasterPasswordService.isActive;
    final currentCtrl = TextEditingController();
    final newCtrl = TextEditingController();
    final confirmCtrl = TextEditingController();
    final service = MasterPasswordService();
    bool busy = false;
    String? err;

    await showDialog<void>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setLocal) => AlertDialog(
          insetPadding: responsiveDialogInsetPadding(ctx),
          title: Text(
            isActive
                ? ctx.tr('Master-Kennwort ändern', 'Change master password')
                : ctx.tr('Master-Kennwort aktivieren', 'Enable master password'),
          ),
          content: ResponsiveDialogContent(
            size: DialogSize.compact,
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (isActive) ...[
                    TextField(
                      controller: currentCtrl,
                      autofocus: true,
                      obscureText: true,
                      decoration: InputDecoration(
                        labelText: ctx.tr('Aktuelles Master-Kennwort', 'Current master password'),
                      ),
                    ),
                    const SizedBox(height: 12),
                  ],
                  TextField(
                    controller: newCtrl,
                    autofocus: !isActive,
                    obscureText: true,
                    decoration: InputDecoration(
                      labelText: ctx.tr(
                        'Neues Master-Kennwort (min. 6 Zeichen)',
                        'New master password (min. 6 characters)',
                      ),
                    ),
                  ),
                  const SizedBox(height: 12),
                  TextField(
                    controller: confirmCtrl,
                    obscureText: true,
                    decoration: InputDecoration(
                      labelText: ctx.tr(
                        'Neues Master-Kennwort wiederholen',
                        'Repeat new master password',
                      ),
                    ),
                  ),
                  if (err != null) ...[
                    const SizedBox(height: 10),
                    Text(err!, style: TextStyle(color: Theme.of(ctx).colorScheme.error, fontSize: 12)),
                  ],
                ],
              ),
            ),
          ),
          actions: [
            TextButton(
              onPressed: busy ? null : () => Navigator.pop(ctx),
              child: Text(ctx.tr('Abbrechen', 'Cancel')),
            ),
            FilledButton(
              onPressed: busy
                  ? null
                  : () async {
                      if (newCtrl.text.length < 6) {
                        setLocal(
                          () => err = ctx.tr(
                            'Mindestens 6 Zeichen erforderlich.',
                            'At least 6 characters required.',
                          ),
                        );
                        return;
                      }
                      if (newCtrl.text != confirmCtrl.text) {
                        setLocal(
                          () => err = ctx.tr(
                            'Kennwörter stimmen nicht überein.',
                            'Passwords do not match.',
                          ),
                        );
                        return;
                      }
                      setLocal(() {
                        busy = true;
                        err = null;
                      });
                      final db = ref.read(localDatabaseProvider);
                      bool ok = true;
                      if (isActive) {
                        ok = await service.changeMasterPassword(
                          currentPassword: currentCtrl.text,
                          newPassword: newCtrl.text,
                          database: db,
                        );
                      } else {
                        await service.setupMasterPassword(newCtrl.text, database: db);
                      }
                      if (!ctx.mounted) return;
                      if (!ok) {
                        setLocal(() {
                          busy = false;
                          err = ctx.tr(
                            'Aktuelles Master-Kennwort ist falsch.',
                            'Current master password is incorrect.',
                          );
                        });
                        return;
                      }
                      Navigator.pop(ctx);
                      if (mounted) {
                        setState(() {});
                        ScaffoldMessenger.of(this.context).showSnackBar(
                          SnackBar(
                            content: Text(
                              isActive
                                  ? this.context.tr(
                                      'Master-Kennwort aktualisiert & Tresor neu verschlüsselt.',
                                      'Master password updated & vault re-encrypted.',
                                    )
                                  : this.context.tr(
                                      'Master-Kennwort aktiviert – Tresor & OMEMO-Schlüssel sind geschützt.',
                                      'Master password enabled — vault & OMEMO keys are protected.',
                                    ),
                            ),
                          ),
                        );
                      }
                    },
              child: busy
                  ? const SizedBox(
                      width: 16,
                      height: 16,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : Text(ctx.tr('Speichern', 'Save')),
            ),
          ],
        ),
      ),
    );
    currentCtrl.dispose();
    newCtrl.dispose();
    confirmCtrl.dispose();
  }
}

class _PrefChip extends StatelessWidget {
  const _PrefChip({required this.label, required this.value});
  final String label;
  final String value;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      decoration: BoxDecoration(
        color: cs.surfaceContainerHighest.withValues(alpha: 0.5),
        borderRadius: BorderRadius.circular(12),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(label, style: TextStyle(fontSize: 11, color: cs.onSurfaceVariant)),
          const SizedBox(height: 2),
          Text(value, style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w700)),
        ],
      ),
    );
  }
}

class _LinuxRendererSettingsCard extends StatefulWidget {
  const _LinuxRendererSettingsCard();

  @override
  State<_LinuxRendererSettingsCard> createState() => _LinuxRendererSettingsCardState();
}

class _LinuxRendererSettingsCardState extends State<_LinuxRendererSettingsCard> {
  LinuxRendererMode _mode = LinuxRendererMode.auto;
  bool _loaded = false;
  bool _changedSinceLaunch = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final mode = await LinuxRendererPref.load();
    if (mounted) {
      setState(() {
        _mode = mode;
        _loaded = true;
      });
    }
  }

  Future<void> _setMode(LinuxRendererMode next) async {
    setState(() {
      _mode = next;
      _changedSinceLaunch = true;
    });
    try {
      await LinuxRendererPref.save(next);
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('${context.tr('Fehler', 'Error')}: $e')),
        );
      }
    }
  }

  String _runtimeStatusLabel(BuildContext context) {
    final code = LinuxRendererPref.activeRuntimeCode;
    return switch (code) {
      'software_auto_nouveau' => context.tr(
          'Aktiv: Software-Rendering (automatischer Nouveau/X11-Schutz)',
          'Active: Software rendering (automatic Nouveau/X11 protection)',
        ),
      'software_pref' || 'software_cli' || 'software_env' => context.tr(
          'Aktiv: Software-Rendering (LIBGL_ALWAYS_SOFTWARE=1)',
          'Active: Software rendering (LIBGL_ALWAYS_SOFTWARE=1)',
        ),
      _ => LinuxRendererPref.isSoftwareActiveNow
          ? context.tr('Aktiv: Software-Rendering', 'Active: Software rendering')
          : context.tr('Aktiv: Hardware-GPU', 'Active: Hardware GPU'),
    };
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(18),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(Icons.memory_rounded, color: cs.primary, size: 22),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    context.tr('Grafik-Rendering (Linux)', 'Graphics rendering (Linux)'),
                    style: Theme.of(context)
                        .textTheme
                        .titleMedium
                        ?.copyWith(fontWeight: FontWeight.w700),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 6),
            Text(
              context.tr(
                'Im Modus „Auto“ nutzt Rarounic die Hardware-GPU und schaltet bei bekannten Nouveau-/X11-Treiberproblemen automatisch auf stabiles Software-Rendering um.',
                'In "Auto" mode, Rarounic uses hardware GPU acceleration and automatically switches to software rendering when the Nouveau driver is detected under X11 to prevent Xorg crashes.',
              ),
              style: Theme.of(context).textTheme.bodySmall?.copyWith(color: cs.onSurfaceVariant),
            ),
            const SizedBox(height: 6),
            Text(
              _runtimeStatusLabel(context),
              style: Theme.of(context).textTheme.labelMedium?.copyWith(
                    color: cs.primary,
                    fontWeight: FontWeight.w700,
                  ),
            ),
            const SizedBox(height: 12),
            SegmentedButton<LinuxRendererMode>(
              style: const ButtonStyle(visualDensity: VisualDensity.compact),
              segments: [
                ButtonSegment(
                  value: LinuxRendererMode.auto,
                  label: Text(context.tr('Auto', 'Auto')),
                ),
                ButtonSegment(
                  value: LinuxRendererMode.software,
                  label: Text(context.tr('Software', 'Software')),
                ),
                ButtonSegment(
                  value: LinuxRendererMode.gpu,
                  label: Text(context.tr('GPU', 'GPU')),
                ),
              ],
              selected: {_mode},
              onSelectionChanged: _loaded ? (s) => _setMode(s.first) : null,
            ),
            if (_changedSinceLaunch) ...[
              const SizedBox(height: 8),
              Text(
                context.tr(
                  'Gespeichert — Änderung wird beim nächsten Neustart von Rarounic aktiv.',
                  'Saved — takes effect the next time you restart Rarounic.',
                ),
                style: Theme.of(context).textTheme.labelSmall?.copyWith(color: cs.tertiary),
              ),
            ],
          ],
        ),
      ),
    );
  }
}
