// SPDX-License-Identifier: AGPL-3.0-or-later

import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../app/theme.dart';
import '../../core/auth/master_password_service.dart';
import '../../core/models/friendica_models.dart';
import '../../core/state/app_providers.dart';
import '../../core/xmpp/xmpp_models.dart';
import '../../core/xmpp/xmpp_provider.dart';
import '../../shared/responsive_dialog.dart';
import '../profile/account_profile_dialog.dart';
import 'embedded_settings_webview.dart';

class _FriendicaSettingsSection {
  const _FriendicaSettingsSection({
    required this.id,
    required this.category,
    required this.title,
    required this.subtitle,
    required this.path,
    required this.icon,
    required this.keywords,
  });

  final String id;
  final String category;
  final String title;
  final String subtitle;
  final String path;
  final IconData icon;
  final String keywords;
}

const _friendicaServerSections = <_FriendicaSettingsSection>[
  // Konto & Sicherheit
  _FriendicaSettingsSection(
    id: 'account',
    category: 'Konto & Sicherheit',
    title: 'Konto, E-Mail & Privatsphäre',
    subtitle: 'Passwort, Sprache, Benachrichtigungen, Auto-Ablauf, Sichtbarkeit',
    path: '/settings/account',
    icon: Icons.manage_accounts_rounded,
    keywords: 'passwort email sprache benachrichtigung ablauf standard sichtbar konto',
  ),
  _FriendicaSettingsSection(
    id: '2fa',
    category: 'Konto & Sicherheit',
    title: 'Zwei-Faktor-Auth (2FA)',
    subtitle: 'Authenticator-App (TOTP), Recovery-Codes & vertrauenswürdige Geräte',
    path: '/settings/2fa',
    icon: Icons.security_rounded,
    keywords: '2fa totp sicherheit authenticator recovery code',
  ),
  _FriendicaSettingsSection(
    id: 'app_passwords',
    category: 'Konto & Sicherheit',
    title: 'App-Passwörter',
    subtitle: 'Anwendungsspezifische Passwörter für Clients verwalten',
    path: '/settings/2fa/app_specific',
    icon: Icons.key_rounded,
    keywords: 'app passwort spezifisch client login',
  ),
  _FriendicaSettingsSection(
    id: 'oauth',
    category: 'Konto & Sicherheit',
    title: 'Verbundene Apps (OAuth)',
    subtitle: 'Zugriffsberechtigungen externer Apps einsehen & widerrufen',
    path: '/settings/oauth',
    icon: Icons.apps_rounded,
    keywords: 'oauth token apps berechtigung widerrufen',
  ),
  _FriendicaSettingsSection(
    id: 'delegation',
    category: 'Konto & Sicherheit',
    title: 'Delegation & Kontowechsel',
    subtitle: 'Verwaltung anderer Konten, Foren & Seiten delegieren',
    path: '/settings/delegation',
    icon: Icons.supervisor_account_rounded,
    keywords: 'delegation forum seite verwalten konto',
  ),

  // Oberfläche & Features
  _FriendicaSettingsSection(
    id: 'features',
    category: 'Oberfläche & Features',
    title: 'Zusatzfunktionen (Features)',
    subtitle: 'Alle Friendica-Feature-Schalter: Kategorien, ACLs, Editor, Archiv',
    path: '/settings/features',
    icon: Icons.auto_awesome_rounded,
    keywords: 'features zusatzfunktionen kategorien editor archiv acl',
  ),
  _FriendicaSettingsSection(
    id: 'display',
    category: 'Oberfläche & Features',
    title: 'Anzeige & Medien',
    subtitle: 'Web-Theme, NSFW, Inhaltswarnungen (CW), GIFs, Datumsformat',
    path: '/settings/display',
    icon: Icons.display_settings_rounded,
    keywords: 'anzeige theme frio nsfw cw spoiler gif datum sprache',
  ),
  _FriendicaSettingsSection(
    id: 'profile',
    category: 'Oberfläche & Features',
    title: 'Erweiterte Profile',
    subtitle: 'Mehrere Profile, Hobbys, Musik, Standort, Kontaktfelder',
    path: '/settings/profile',
    icon: Icons.badge_rounded,
    keywords: 'profil hobbys musik standort mehrere profile felder',
  ),
  _FriendicaSettingsSection(
    id: 'channels',
    category: 'Oberfläche & Features',
    title: 'Kanäle konfigurieren',
    subtitle: 'Gespeicherte Filter-Kanäle anlegen & bearbeiten',
    path: '/settings/channels',
    icon: Icons.podcasts_rounded,
    keywords: 'kanäle channels filter',
  ),

  // Addons & Netzwerke
  _FriendicaSettingsSection(
    id: 'addons',
    category: 'Addons & Netzwerke',
    title: 'Addons & Plugins',
    subtitle: 'Alle installierten Instanz-Addons & persönlichen Plugin-Optionen',
    path: '/settings/addons',
    icon: Icons.extension_rounded,
    keywords: 'addons plugins crossposter erweiterungen filter',
  ),
  _FriendicaSettingsSection(
    id: 'connectors',
    category: 'Addons & Netzwerke',
    title: 'Konnektoren & Brücken',
    subtitle: 'Bluesky (AT-Protokoll), Diaspora, E-Mail, RSS/Atom, Crossposting',
    path: '/settings/connectors',
    icon: Icons.hub_rounded,
    keywords: 'konnektoren bluesky at diaspora email rss twitter crosspost brücke',
  ),
  _FriendicaSettingsSection(
    id: 'server',
    category: 'Addons & Netzwerke',
    title: 'Server & Instanz-Filter',
    subtitle: 'Persönliche Server-Verbindungen & blockierte Instanzen',
    path: '/settings/server',
    icon: Icons.dns_rounded,
    keywords: 'server instanzen domain blockieren föderation',
  ),

  // Daten & Administration
  _FriendicaSettingsSection(
    id: 'attachments',
    category: 'Daten & Admin',
    title: 'Dateianhänge & Speicher',
    subtitle: 'Hochgeladene Dateien & Speicherplatz verwalten',
    path: '/settings/attachments',
    icon: Icons.attach_file_rounded,
    keywords: 'anhänge dateien speicher upload',
  ),
  _FriendicaSettingsSection(
    id: 'importcontacts',
    category: 'Daten & Admin',
    title: 'Kontakte importieren',
    subtitle: 'CSV- oder Fediverse-Kontaktlisten importieren',
    path: '/settings/importcontacts',
    icon: Icons.upload_file_rounded,
    keywords: 'kontakte import csv mastodon umzug',
  ),
  _FriendicaSettingsSection(
    id: 'userexport',
    category: 'Daten & Admin',
    title: 'Daten- & Konto-Export',
    subtitle: 'Vollständigen Konto- & DSGVO-Export herunterladen',
    path: '/settings/userexport',
    icon: Icons.download_rounded,
    keywords: 'export backup dsgvo daten herunterladen',
  ),
  _FriendicaSettingsSection(
    id: 'admin',
    category: 'Daten & Admin',
    title: 'Instanz-Administration',
    subtitle: 'Server-Admin-Bereich (für Instanz-Administratoren)',
    path: '/admin',
    icon: Icons.admin_panel_settings_rounded,
    keywords: 'admin server verwaltung logs nutzer',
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
          const SnackBar(content: Text('Kontoeinstellung gespeichert.')),
        );
      }
    } catch (e) {
      if (mounted) {
        setState(() => _savingFlag = false);
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Speichern fehlgeschlagen: $e')),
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
          'authorize' => 'angenommen',
          'ignore' => 'ignoriert',
          _ => 'abgelehnt',
        };
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Anfrage von ${req.effectiveName} $label.')),
        );
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Fehler: $e')),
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
                  'Einstellungen',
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
                  tooltip: 'Neu laden',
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
                    text: isDesktop ? 'Friendica-Server & Addons' : 'Server & Addons',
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
                        ? 'Privatsphäre (${_followRequests.length})'
                        : 'Konto & Privatsphäre',
                  ),
                  Tab(
                    icon: isDesktop ? const Icon(Icons.block_rounded, size: 18) : null,
                    text: 'Blockiert & Stumm (${_blocked.length + _muted.length})',
                  ),
                  Tab(
                    icon: isDesktop ? const Icon(Icons.palette_outlined, size: 18) : null,
                    text: 'App & Design',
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
    final hasBasicAutoLogin = (accState.activeAuthHeader ?? '').startsWith('Basic ');
    final query = _sectionSearchCtrl.text.trim().toLowerCase();
    final filtered = query.isEmpty
        ? _friendicaServerSections
        : _friendicaServerSections.where((s) {
            return s.title.toLowerCase().contains(query) ||
                s.subtitle.toLowerCase().contains(query) ||
                s.category.toLowerCase().contains(query) ||
                s.keywords.toLowerCase().contains(query);
          }).toList();

    final fullUrl = '$baseUrl${_selectedSection.path}';
    final wide = MediaQuery.sizeOf(context).width >= 820;

    final sectionList = Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 12, 12, 8),
          child: TextField(
            controller: _sectionSearchCtrl,
            onChanged: (_) => setState(() {}),
            decoration: InputDecoration(
              hintText: 'Einstellung suchen (z. B. 2FA, Bluesky, Addons)…',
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
            children: _buildGroupedSectionTiles(filtered, cs),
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
                    'Hinweis für OAuth-Konten: Friendica trennt OAuth-Tokens aus Sicherheitsgründen von der Web-Sitzung. Melde dich hier einmalig mit „Angemeldet bleiben“ an – die Sitzung bleibt dauerhaft gespeichert.',
                    style: TextStyle(fontSize: 12, color: cs.onSurface),
                  ),
                ),
                IconButton(
                  tooltip: 'Hinweis ausblenden',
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
            sectionTitle: _selectedSection.title,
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
            itemCount: _friendicaServerSections.length,
            separatorBuilder: (_, _) => const SizedBox(width: 6),
            itemBuilder: (_, i) {
              final s = _friendicaServerSections[i];
              return ChoiceChip(
                avatar: Icon(s.icon, size: 16),
                label: Text(s.title),
                selected: _selectedSection.id == s.id,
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
  ) {
    final widgets = <Widget>[];
    String? currentCat;
    for (final s in items) {
      if (s.category != currentCat) {
        currentCat = s.category;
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
                            s.title,
                            style: TextStyle(
                              fontSize: 13,
                              fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
                              color: selected ? cs.onPrimaryContainer : cs.onSurface,
                            ),
                          ),
                          Text(
                            s.subtitle,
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
            Text('Konnte Kontodaten nicht laden: $_nativeError'),
            const SizedBox(height: 12),
            FilledButton(onPressed: _loadNativeAccountData, child: const Text('Erneut versuchen')),
          ],
        ),
      );
    }

    final me = _me;
    final prefVisibility = _serverPrefs['posting:default:visibility']?.toString() ?? '—';
    final prefLang = _serverPrefs['posting:default:language']?.toString() ?? '—';
    final prefMedia = _serverPrefs['reading:expand:media']?.toString() ?? '—';
    final prefSpoilers = _serverPrefs['reading:expand:spoilers'] == true ? 'Immer ausklappen' : 'Standard';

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
                            'Konto-Schalter (direkt per API)',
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
                        title: const Text('Folgeanfragen manuell bestätigen'),
                        subtitle: const Text(
                          'Neue Follower müssen erst von dir genehmigt werden (Friendica: Normal vs. Soapbox).',
                        ),
                        value: me?.locked ?? false,
                        onChanged: _savingFlag ? null : (v) => _updateFlag(locked: v),
                      ),
                      const Divider(height: 1),
                      SwitchListTile(
                        contentPadding: EdgeInsets.zero,
                        title: const Text('Im Verzeichnis auffindbar'),
                        subtitle: const Text(
                          'Profil im lokalen & globalen Friendica-Verzeichnis listen (net-publish).',
                        ),
                        value: me?.discoverable ?? true,
                        onChanged: _savingFlag ? null : (v) => _updateFlag(discoverable: v),
                      ),
                      const Divider(height: 1),
                      SwitchListTile(
                        contentPadding: EdgeInsets.zero,
                        title: const Text('News- / Bot-Konto'),
                        subtitle: const Text(
                          'Markiert das Konto im Fediverse als automatisiertes News- oder Bot-Konto.',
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
                              'Aktive Server-Voreinstellungen',
                              style: Theme.of(context)
                                  .textTheme
                                  .titleMedium
                                  ?.copyWith(fontWeight: FontWeight.w700),
                            ),
                          ),
                          OutlinedButton.icon(
                            onPressed: () => _jumpToServerSection('account'),
                            icon: const Icon(Icons.edit_rounded, size: 16),
                            label: const Text('Im Server-Tab ändern'),
                          ),
                        ],
                      ),
                      const SizedBox(height: 12),
                      Wrap(
                        spacing: 12,
                        runSpacing: 10,
                        children: [
                          _PrefChip(label: 'Standard-Sichtbarkeit', value: prefVisibility),
                          _PrefChip(label: 'Sprache', value: prefLang.isEmpty ? 'Auto' : prefLang),
                          _PrefChip(label: 'NSFW / Medien', value: prefMedia),
                          _PrefChip(label: 'Inhaltswarnungen (CW)', value: prefSpoilers),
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
                            'Offene Folgeanfragen (${_followRequests.length})',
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
                          'Keine offenen Folgeanfragen vorhanden.',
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
                                  child: const Text('Annehmen'),
                                ),
                                OutlinedButton(
                                  onPressed: () => _handleFollowRequest(req, 'ignore'),
                                  child: const Text('Ignorieren'),
                                ),
                                IconButton(
                                  tooltip: 'Ablehnen',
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
            Text('Fehler beim Laden: $_modError'),
            const SizedBox(height: 12),
            FilledButton(onPressed: _loadModerationLists, child: const Text('Erneut versuchen')),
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
                            'Stummgeschaltete / ignorierte Konten (${_muted.length})',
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
                          'Aktuell sind keine Konten stummgeschaltet.',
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
                              child: const Text('Aufheben'),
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
                            'Blockierte Konten (${_blocked.length})',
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
                          'Aktuell sind keine Konten blockiert.',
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
                              child: const Text('Entblocken'),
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

    return SingleChildScrollView(
      padding: const EdgeInsets.all(20),
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 780),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              // Design & Theme
              Card(
                child: Padding(
                  padding: const EdgeInsets.all(18),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        'Erscheinungsbild & Farbwelt',
                        style: Theme.of(context)
                            .textTheme
                            .titleMedium
                            ?.copyWith(fontWeight: FontWeight.w700),
                      ),
                      const SizedBox(height: 12),
                      SegmentedButton<ThemeMode>(
                        segments: const [
                          ButtonSegment(
                            value: ThemeMode.dark,
                            icon: Icon(Icons.dark_mode_rounded, size: 16),
                            label: Text('Dunkel'),
                          ),
                          ButtonSegment(
                            value: ThemeMode.light,
                            icon: Icon(Icons.light_mode_rounded, size: 16),
                            label: Text('Hell'),
                          ),
                          ButtonSegment(
                            value: ThemeMode.system,
                            icon: Icon(Icons.brightness_auto_rounded, size: 16),
                            label: Text('System'),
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

              // Default Timeline Order
              Card(
                child: Padding(
                  padding: const EdgeInsets.all(18),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        'Standard-Timeline-Sortierung (Friendica-nativ)',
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
                          title: Text(o.label),
                          subtitle: Text(o.description),
                          onTap: () => ref.read(timelineOrderProvider.notifier).setOrder(o),
                        ),
                      ),
                    ],
                  ),
                ),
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
                        'XMPP-Chat & Lokale Offline-Datenbank (SQLite + FTS5)',
                        style: Theme.of(context)
                            .textTheme
                            .titleMedium
                            ?.copyWith(fontWeight: FontWeight.w700),
                      ),
                      const SizedBox(height: 12),
                      ListTile(
                        contentPadding: EdgeInsets.zero,
                        leading: Icon(Icons.forum_rounded, color: cs.primary),
                        title: const Text('Integrierter XMPP-Chat'),
                        subtitle: Text(
                          xmpp.status == XmppConnectionStatus.connected
                              ? 'Verbunden als ${xmpp.config?.jid ?? ''}'
                              : 'Nicht verbunden – über das Chat-Symbol einblendbar',
                        ),
                        trailing: FilledButton.tonal(
                          onPressed: () => ref.read(xmppProvider.notifier).setPanelOpen(true),
                          child: const Text('Chat öffnen'),
                        ),
                      ),
                      const Divider(),
                      if (_cacheStats != null)
                        Wrap(
                          spacing: 12,
                          runSpacing: 10,
                          children: [
                            _PrefChip(
                              label: 'Offline-Beiträge (FTS5)',
                              value: '${_cacheStats!.cachedPosts}',
                            ),
                            _PrefChip(
                              label: 'Entwürfe',
                              value: '${_cacheStats!.drafts}',
                            ),
                            _PrefChip(
                              label: 'Lokale Filter',
                              value: '${_cacheStats!.filters}',
                            ),
                            _PrefChip(
                              label: 'Privatsphäre-Vorlagen',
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
                                    const SnackBar(
                                      content: Text(
                                        'Offline-Timeline-Cache geleert (Entwürfe & Filter bleiben erhalten).',
                                      ),
                                    ),
                                  );
                                }
                              },
                        icon: const Icon(Icons.cleaning_services_rounded, size: 18),
                        label: const Text('Offline-Timeline-Cache leeren'),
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
                            'Tresor & Master-Kennwort',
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
                            ? 'Aktiv: Zugangsdaten & OMEMO-Schlüssel sind mit deinem Master-Kennwort (PBKDF2-SHA256 + AES-256-GCM) geschützt und auf jedem PC portabel nutzbar.'
                            : 'Aktuell über den Betriebssystem-Schlüsselspeicher (DPAPI / Keystore / Keychain) geschützt. Für USB-Sticks oder gemeinsamen PC-Zugriff kannst du zusätzlich ein Master-Kennwort aktivieren.',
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
                              ? 'Master-Kennwort ändern'
                              : 'Master-Kennwort aktivieren',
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
          title: Text(isActive ? 'Master-Kennwort ändern' : 'Master-Kennwort aktivieren'),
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
                      decoration: const InputDecoration(labelText: 'Aktuelles Master-Kennwort'),
                    ),
                    const SizedBox(height: 12),
                  ],
                  TextField(
                    controller: newCtrl,
                    autofocus: !isActive,
                    obscureText: true,
                    decoration: const InputDecoration(labelText: 'Neues Master-Kennwort (min. 6 Zeichen)'),
                  ),
                  const SizedBox(height: 12),
                  TextField(
                    controller: confirmCtrl,
                    obscureText: true,
                    decoration: const InputDecoration(labelText: 'Neues Master-Kennwort wiederholen'),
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
              child: const Text('Abbrechen'),
            ),
            FilledButton(
              onPressed: busy
                  ? null
                  : () async {
                      if (newCtrl.text.length < 6) {
                        setLocal(() => err = 'Mindestens 6 Zeichen erforderlich.');
                        return;
                      }
                      if (newCtrl.text != confirmCtrl.text) {
                        setLocal(() => err = 'Kennwörter stimmen nicht überein.');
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
                          err = 'Aktuelles Master-Kennwort ist falsch.';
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
                                  ? 'Master-Kennwort aktualisiert & Tresor neu verschlüsselt.'
                                  : 'Master-Kennwort aktiviert – Tresor & OMEMO-Schlüssel sind geschützt.',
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
                  : const Text('Speichern'),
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
