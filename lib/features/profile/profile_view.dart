// SPDX-License-Identifier: AGPL-3.0-or-later

import 'dart:io';

import 'package:cached_network_image/cached_network_image.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/models/friendica_models.dart';
import '../../core/state/app_providers.dart';
import '../modules/photos_view.dart';
import '../timeline/widgets/friendica_html_body.dart';
import '../timeline/widgets/status_card.dart';

/// Own Friendica Profile screen:
/// - Change Avatar (`POST /api/account/update_profile_image`)
/// - Change Header Banner, Display Name, Bio, Privacy (`PATCH /api/v1/accounts/update_credentials`)
/// - Integrated tabs: Eigene Beiträge, Fotos & Alben, Profil-Infos (`/api/friendica/profile/show`)
class ProfileView extends ConsumerStatefulWidget {
  const ProfileView({super.key, required this.onSelectStatus});
  final ValueChanged<FriendicaStatus> onSelectStatus;

  @override
  ConsumerState<ProfileView> createState() => _ProfileViewState();
}

class _ProfileViewState extends ConsumerState<ProfileView> with SingleTickerProviderStateMixin {
  late final TabController _tabs;
  FriendicaAccount? _account;
  List<FriendicaStatus> _ownStatuses = [];
  Map<String, dynamic> _friendicaProfile = const {};
  bool _loading = true;
  bool _saving = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _tabs = TabController(length: 3, vsync: this);
    _load();
  }

  @override
  void dispose() {
    _tabs.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    final client = ref.read(apiClientProvider);
    if (client == null) return;
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final acc = await client.verifyCredentials();
      final statusesPage = await client.getAccountStatuses(
        acc.id,
        order: TimelineOrder.created,
        limit: 20,
      );
      Map<String, dynamic> rawProfile = const {};
      try {
        rawProfile = await client.getFriendicaProfileRaw();
      } catch (_) {}

      if (mounted) {
        setState(() {
          _account = acc;
          _ownStatuses = statusesPage.items;
          _friendicaProfile = rawProfile;
        });
      }
    } catch (e) {
      if (mounted) setState(() => _error = e.toString());
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _changeAvatar() async {
    final client = ref.read(apiClientProvider);
    if (client == null) return;
    final picked = await FilePicker.pickFiles(type: FileType.image);
    if (picked.isEmpty || picked.first.path == null) return;

    setState(() => _saving = true);
    try {
      final oldUrl = _account?.avatar;
      final updated = await client.updateProfileImage(File(picked.first.path!));
      if (oldUrl != null && oldUrl.isNotEmpty) {
        await CachedNetworkImage.evictFromCache(oldUrl);
      }
      await CachedNetworkImage.evictFromCache(updated.avatar);
      await ref.read(accountsProvider.notifier).refreshActiveAccount(updated);
      if (mounted) {
        setState(() => _account = updated);
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Profilbild erfolgreich aktualisiert!')),
        );
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Profilbild konnte nicht geändert werden: $e')),
        );
      }
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Future<void> _changeHeader() async {
    final client = ref.read(apiClientProvider);
    if (client == null) return;
    final picked = await FilePicker.pickFiles(type: FileType.image);
    if (picked.isEmpty || picked.first.path == null) return;

    setState(() => _saving = true);
    try {
      final oldUrl = _account?.header;
      final updated = await client.updateCredentials(headerFile: File(picked.first.path!));
      if (oldUrl != null && oldUrl.isNotEmpty) {
        await CachedNetworkImage.evictFromCache(oldUrl);
      }
      await CachedNetworkImage.evictFromCache(updated.header);
      if (mounted) {
        setState(() => _account = updated);
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Titelbild erfolgreich aktualisiert!')),
        );
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Titelbild konnte nicht geändert werden: $e')),
        );
      }
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Future<void> _editProfileDialog() async {
    final acc = _account;
    final client = ref.read(apiClientProvider);
    if (acc == null || client == null) return;

    final profiles = _friendicaProfile['profiles'];
    String plainBio = '';
    if (profiles is List && profiles.isNotEmpty && profiles.first is Map) {
      plainBio = (profiles.first as Map)['description']?.toString() ?? '';
    }

    final nameCtrl = TextEditingController(text: acc.displayName);
    final bioCtrl = TextEditingController(text: plainBio);
    bool locked = acc.locked;
    bool discoverable = true;

    final saved = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setLocal) => AlertDialog(
          title: const Text('Profil bearbeiten'),
          content: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 480),
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  TextField(
                    controller: nameCtrl,
                    decoration: const InputDecoration(
                      labelText: 'Anzeigename',
                      prefixIcon: Icon(Icons.badge_outlined),
                    ),
                  ),
                  const SizedBox(height: 12),
                  TextField(
                    controller: bioCtrl,
                    minLines: 4,
                    maxLines: 8,
                    decoration: const InputDecoration(
                      labelText: 'Über mich (Bio / BBCode)',
                      alignLabelWithHint: true,
                    ),
                  ),
                  const SizedBox(height: 8),
                  SwitchListTile(
                    contentPadding: EdgeInsets.zero,
                    value: locked,
                    title: const Text('Kontaktanfragen manuell bestätigen'),
                    onChanged: (v) => setLocal(() => locked = v),
                  ),
                  SwitchListTile(
                    contentPadding: EdgeInsets.zero,
                    value: discoverable,
                    title: const Text('Im Verzeichnis auffindbar'),
                    onChanged: (v) => setLocal(() => discoverable = v),
                  ),
                ],
              ),
            ),
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Abbrechen')),
            FilledButton(
              onPressed: () async {
                final updated = await client.updateCredentials(
                  displayName: nameCtrl.text.trim(),
                  note: bioCtrl.text.trim().isNotEmpty ? bioCtrl.text.trim() : null,
                  locked: locked,
                  discoverable: discoverable,
                );
                await ref.read(accountsProvider.notifier).refreshActiveAccount(updated);
                if (mounted) setState(() => _account = updated);
                if (ctx.mounted) Navigator.pop(ctx, true);
              },
              child: const Text('Speichern'),
            ),
          ],
        ),
      ),
    );
    if (saved == true) _load();
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    if (_loading && _account == null) {
      return const Center(child: CircularProgressIndicator());
    }
    if (_error != null && _account == null) {
      return Center(child: Text('Fehler: $_error', style: TextStyle(color: cs.error)));
    }
    final acc = _account;
    if (acc == null) return const SizedBox.shrink();

    return Column(
      children: [
        // Profile Hero Card (Header Banner + Avatar + Actions)
        Container(
          color: Theme.of(context).cardTheme.color,
          child: Column(
            children: [
              Stack(
                clipBehavior: Clip.none,
                children: [
                  // Header Banner
                  SizedBox(
                    height: 150,
                    width: double.infinity,
                    child: acc.header.isNotEmpty
                        ? CachedNetworkImage(
                            imageUrl: acc.header,
                            fit: BoxFit.cover,
                            errorWidget: (_, _, _) => Container(
                              decoration: BoxDecoration(
                                gradient: LinearGradient(
                                  colors: [cs.primary, cs.secondary],
                                ),
                              ),
                            ),
                          )
                        : Container(
                            decoration: BoxDecoration(
                              gradient: LinearGradient(
                                colors: [cs.primary, cs.secondary],
                              ),
                            ),
                          ),
                  ),
                  // Change Header Button
                  Positioned(
                    right: 14,
                    top: 12,
                    child: FilledButton.tonalIcon(
                      onPressed: _saving ? null : _changeHeader,
                      icon: const Icon(Icons.photo_camera_outlined, size: 16),
                      label: const Text('Titelbild ändern'),
                    ),
                  ),
                  // Avatar with Camera Overlay
                  Positioned(
                    left: 24,
                    bottom: -42,
                    child: Stack(
                      children: [
                        Container(
                          padding: const EdgeInsets.all(4),
                          decoration: BoxDecoration(
                            shape: BoxShape.circle,
                            color: Theme.of(context).cardTheme.color,
                          ),
                          child: CircleAvatar(
                            radius: 44,
                            backgroundImage: acc.avatar.isNotEmpty
                                ? CachedNetworkImageProvider(acc.avatar)
                                : null,
                            child: acc.avatar.isEmpty ? const Icon(Icons.person, size: 40) : null,
                          ),
                        ),
                        Positioned(
                          right: 0,
                          bottom: 0,
                          child: Tooltip(
                            message: 'Profilbild ändern',
                            child: Material(
                              color: cs.primary,
                              shape: const CircleBorder(),
                              elevation: 2,
                              child: InkWell(
                                customBorder: const CircleBorder(),
                                onTap: _saving ? null : _changeAvatar,
                                child: const Padding(
                                  padding: EdgeInsets.all(7),
                                  child: Icon(Icons.camera_alt_rounded,
                                      size: 16, color: Colors.white),
                                ),
                              ),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),

              // Profile Identity & Actions Row
              Padding(
                padding: const EdgeInsets.fromLTRB(132, 12, 20, 12),
                child: Row(
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            acc.effectiveName,
                            style: Theme.of(context)
                                .textTheme
                                .titleLarge
                                ?.copyWith(fontWeight: FontWeight.w800),
                          ),
                          Text(
                            '@${acc.acct} • ${acc.statusesCount} Beiträge • ${acc.followersCount} Follower • ${acc.followingCount} Folge ich',
                            style: Theme.of(context)
                                .textTheme
                                .bodySmall
                                ?.copyWith(color: cs.onSurfaceVariant),
                          ),
                        ],
                      ),
                    ),
                    Wrap(
                      spacing: 8,
                      children: [
                        OutlinedButton.icon(
                          onPressed: _saving ? null : _changeAvatar,
                          icon: const Icon(Icons.account_circle_outlined, size: 17),
                          label: const Text('Profilbild ändern'),
                        ),
                        FilledButton.icon(
                          onPressed: _saving ? null : _editProfileDialog,
                          icon: const Icon(Icons.edit_outlined, size: 17),
                          label: const Text('Profil bearbeiten'),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
              if (_saving) const LinearProgressIndicator(minHeight: 2),
              TabBar(
                controller: _tabs,
                tabs: const [
                  Tab(icon: Icon(Icons.article_outlined), text: 'Meine Beiträge'),
                  Tab(icon: Icon(Icons.photo_library_outlined), text: 'Fotos & Alben'),
                  Tab(icon: Icon(Icons.info_outline_rounded), text: 'Profil-Details'),
                ],
              ),
            ],
          ),
        ),

        Expanded(
          child: TabBarView(
            controller: _tabs,
            children: [
              // Tab 1: Own Posts
              Center(
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 840),
                  child: _ownStatuses.isEmpty
                      ? const Center(child: Text('Keine eigenen Beiträge geladen.'))
                      : ListView.builder(
                          padding: const EdgeInsets.symmetric(vertical: 10),
                          itemCount: _ownStatuses.length,
                          itemBuilder: (context, idx) => StatusCard(
                            status: _ownStatuses[idx],
                            onTap: () => widget.onSelectStatus(_ownStatuses[idx]),
                          ),
                        ),
                ),
              ),
              // Tab 2: Photos & Photoalbums right inside Profile!
              PhotosView(
                embedded: true,
                onSelectStatus: widget.onSelectStatus,
              ),
              // Tab 3: Bio & Custom Fields
              Center(
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 840),
                  child: ListView(
                    padding: const EdgeInsets.all(16),
                    children: [
                      if (acc.note.trim().isNotEmpty)
                        Card(
                          child: Padding(
                            padding: const EdgeInsets.all(16),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                const Text(
                                  'Über mich',
                                  style: TextStyle(fontWeight: FontWeight.w800, fontSize: 15),
                                ),
                                const SizedBox(height: 8),
                                FriendicaHtmlBody(html: acc.note),
                              ],
                            ),
                          ),
                        ),
                      if (acc.fields.isNotEmpty) ...[
                        const SizedBox(height: 12),
                        Card(
                          child: Padding(
                            padding: const EdgeInsets.all(16),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                const Text(
                                  'Profilfelder',
                                  style: TextStyle(fontWeight: FontWeight.w800, fontSize: 15),
                                ),
                                const SizedBox(height: 8),
                                for (final f in acc.fields)
                                  ListTile(
                                    dense: true,
                                    contentPadding: EdgeInsets.zero,
                                    title: Text(f.name,
                                        style: const TextStyle(fontWeight: FontWeight.w600)),
                                    subtitle: FriendicaHtmlBody(html: f.value),
                                  ),
                              ],
                            ),
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }
}
