// SPDX-License-Identifier: AGPL-3.0-or-later

import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../core/api/friendica_api_client.dart';
import '../core/l10n/app_l10n.dart';
import '../core/models/friendica_models.dart';
import '../core/state/app_providers.dart';
import 'responsive_dialog.dart';

class _CachedAttendanceEntry {
  const _CachedAttendanceEntry(this.attendance, this.fetchedAt);
  final EventAttendance attendance;
  final DateTime fetchedAt;
}

class _CachedUriResolution {
  const _CachedUriResolution(this.statusId, this.fetchedAt);
  final String? statusId;
  final DateTime fetchedAt;
}

/// Shared account-scoped TTL cache for Friendica event RSVP state so responding
/// in the Timeline immediately reflects in the Calendar (and vice versa) without
/// redundant server calls.
class EventRsvpCache {
  EventRsvpCache._();

  static const _attendanceTtl = Duration(seconds: 90);
  static const _uriTtl = Duration(minutes: 5);
  static const _maxEntries = 180;

  static final ValueNotifier<int> changes = ValueNotifier<int>(0);
  static final Map<String, _CachedAttendanceEntry> _attendance = {};
  static final Map<String, Future<EventAttendance?>> _inFlightAttendance = {};
  static final Map<String, _CachedUriResolution> _uriToStatusId = {};
  static final Map<String, Future<String?>> _inFlightUri = {};

  static String _key(String accountId, String target) => '$accountId|$target';

  static EventAttendance? peekAttendance(String accountId, String statusId) {
    final k = _key(accountId, statusId);
    final entry = _attendance[k];
    if (entry == null) return null;
    if (DateTime.now().difference(entry.fetchedAt) > _attendanceTtl) {
      _attendance.remove(k);
      return null;
    }
    return entry.attendance;
  }

  static void putAttendance(String accountId, EventAttendance attendance) {
    final k = _key(accountId, attendance.statusId);
    if (_attendance.length >= _maxEntries) {
      _attendance.remove(_attendance.keys.first);
    }
    _attendance[k] = _CachedAttendanceEntry(attendance, DateTime.now());
    changes.value++;
  }

  static Future<EventAttendance?> fetchAttendance(
    FriendicaApiClient client,
    String accountId,
    String statusId,
  ) {
    final cached = peekAttendance(accountId, statusId);
    if (cached != null) return Future.value(cached);
    final k = _key(accountId, statusId);
    final running = _inFlightAttendance[k];
    if (running != null) return running;

    final fut = client.getEventAttendance(statusId).catchError((_) => null).then((res) {
      if (res != null) {
        if (_attendance.length >= _maxEntries) {
          _attendance.remove(_attendance.keys.first);
        }
        _attendance[k] = _CachedAttendanceEntry(res, DateTime.now());
      }
      return res;
    }).whenComplete(() {
      _inFlightAttendance.remove(k);
    });
    _inFlightAttendance[k] = fut;
    return fut;
  }

  static ({bool hit, String? statusId}) peekUri(String accountId, String eventUri) {
    final k = _key(accountId, eventUri);
    final entry = _uriToStatusId[k];
    if (entry == null) return (hit: false, statusId: null);
    if (DateTime.now().difference(entry.fetchedAt) > _uriTtl) {
      _uriToStatusId.remove(k);
      return (hit: false, statusId: null);
    }
    return (hit: true, statusId: entry.statusId);
  }

  static Future<String?> resolveStatusId(
    FriendicaApiClient client,
    String accountId,
    String eventUri,
  ) {
    final peek = peekUri(accountId, eventUri);
    if (peek.hit) return Future.value(peek.statusId);
    final k = _key(accountId, eventUri);
    final running = _inFlightUri[k];
    if (running != null) return running;

    final fut = client.resolveEventStatusId(eventUri).catchError((_) => null).then((id) {
      if (_uriToStatusId.length >= _maxEntries) {
        _uriToStatusId.remove(_uriToStatusId.keys.first);
      }
      _uriToStatusId[k] = _CachedUriResolution(id, DateTime.now());
      return id;
    }).whenComplete(() {
      _inFlightUri.remove(k);
    });
    _inFlightUri[k] = fut;
    return fut;
  }
}

/// Mobile-friendly, Friendica-only RSVP bar (`Teilnehmen` / `Vielleicht` / `Absagen`)
/// usable both directly on Timeline/Thread event posts (`statusId`) and inside
/// Calendar event cards (`eventUri`, lazily resolved to its linked status ID).
class EventRsvpBar extends ConsumerStatefulWidget {
  const EventRsvpBar.forStatus({
    super.key,
    required String this.statusId,
    this.compact = false,
  }) : eventUri = null;

  const EventRsvpBar.forEvent({
    super.key,
    required String this.eventUri,
    this.compact = false,
  }) : statusId = null;

  final String? statusId;
  final String? eventUri;
  final bool compact;

  @override
  ConsumerState<EventRsvpBar> createState() => _EventRsvpBarState();
}

class _EventRsvpBarState extends ConsumerState<EventRsvpBar> {
  String? _resolvedStatusId;
  EventAttendance? _attendance;
  bool _resolving = true;
  bool _unavailable = false;
  EventRsvpChoice? _submitting;

  @override
  void initState() {
    super.initState();
    EventRsvpCache.changes.addListener(_onCacheUpdated);
    _load();
  }

  @override
  void didUpdateWidget(covariant EventRsvpBar oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.statusId != widget.statusId || oldWidget.eventUri != widget.eventUri) {
      _resolvedStatusId = null;
      _attendance = null;
      _unavailable = false;
      _resolving = true;
      _load();
    }
  }

  @override
  void dispose() {
    EventRsvpCache.changes.removeListener(_onCacheUpdated);
    super.dispose();
  }

  void _onCacheUpdated() {
    final id = _resolvedStatusId;
    final accId = ref.read(accountsProvider).activeAccount?.id ?? '';
    if (id == null || accId.isEmpty || !mounted) return;
    final cached = EventRsvpCache.peekAttendance(accId, id);
    if (cached != null && !identical(cached, _attendance)) {
      setState(() => _attendance = cached);
    }
  }

  Future<void> _load() async {
    final caps = ref.read(serverCapabilitiesProvider);
    if (!caps.isFriendica) {
      if (mounted) setState(() => _unavailable = true);
      return;
    }
    final client = ref.read(apiClientProvider);
    final accId = ref.read(accountsProvider).activeAccount?.id ?? '';
    if (client == null || accId.isEmpty) {
      if (mounted) setState(() => _unavailable = true);
      return;
    }

    String? sid = widget.statusId?.trim();
    if (sid == null || sid.isEmpty) {
      final uri = widget.eventUri?.trim() ?? '';
      if (uri.isEmpty) {
        if (mounted) setState(() => _unavailable = true);
        return;
      }
      final peek = EventRsvpCache.peekUri(accId, uri);
      if (peek.hit) {
        sid = peek.statusId;
      } else {
        sid = await EventRsvpCache.resolveStatusId(client, accId, uri);
      }
    }

    if (!mounted) return;
    if (sid == null || sid.isEmpty) {
      setState(() {
        _resolving = false;
        _unavailable = true;
      });
      return;
    }

    _resolvedStatusId = sid;
    final cachedAtt = EventRsvpCache.peekAttendance(accId, sid);
    if (cachedAtt != null) {
      setState(() {
        _attendance = cachedAtt;
        _resolving = false;
      });
      return;
    }

    // Show buttons right away while fetching attendee counts in the background.
    setState(() => _resolving = false);
    final fetched = await EventRsvpCache.fetchAttendance(client, accId, sid);
    if (mounted && _resolvedStatusId == sid) {
      setState(() {
        _attendance = fetched ?? EventAttendance(statusId: sid!);
      });
    }
  }

  Future<void> _toggleChoice(EventRsvpChoice choice) async {
    final sid = _resolvedStatusId;
    final client = ref.read(apiClientProvider);
    final acc = ref.read(accountsProvider).activeAccount;
    if (sid == null || client == null || acc == null || _submitting != null) return;

    final current = _attendance?.myChoice(
      myAccountId: acc.accountId,
      myUsername: acc.username,
      myAcct: acc.acct,
    );
    final isRemoving = current == choice;

    setState(() => _submitting = choice);
    try {
      final updated = await client.respondToEvent(
        sid,
        choice: choice,
        remove: isRemoving,
      );
      if (!mounted) return;
      if (updated != null) {
        EventRsvpCache.putAttendance(acc.id, updated);
        setState(() => _attendance = updated);
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              context.tr(
                'Teilnahme konnte nicht gespeichert werden: $e',
                'Could not update RSVP: $e',
              ),
            ),
          ),
        );
      }
    } finally {
      if (mounted) setState(() => _submitting = null);
    }
  }

  Future<void> _showAttendeesSheet(BuildContext context, EventAttendance att) async {
    final isMobile = MediaQuery.sizeOf(context).width < 680;
    if (isMobile) {
      await showModalBottomSheet<void>(
        context: context,
        isScrollControlled: true,
        useSafeArea: true,
        showDragHandle: true,
        builder: (ctx) => SizedBox(
          height: MediaQuery.sizeOf(ctx).height * 0.62,
          child: _AttendeesListBody(attendance: att),
        ),
      );
      return;
    }

    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        insetPadding: responsiveDialogInsetPadding(ctx),
        title: Text(ctx.tr('Teilnahme-Übersicht', 'Event attendance')),
        content: ResponsiveDialogContent(
          size: DialogSize.medium,
          child: SizedBox(
            height: 360,
            child: _AttendeesListBody(attendance: att),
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

  @override
  Widget build(BuildContext context) {
    final caps = ref.watch(serverCapabilitiesProvider);
    if (!caps.isFriendica || _unavailable) return const SizedBox.shrink();
    if (_resolving) return const SizedBox.shrink();

    final cs = Theme.of(context).colorScheme;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final acc = ref.watch(accountsProvider).activeAccount;
    final att = _attendance;
    final activeChoice = att?.myChoice(
      myAccountId: acc?.accountId,
      myUsername: acc?.username,
      myAcct: acc?.acct,
    );

    final yesColor = isDark ? const Color(0xFF22C55E) : const Color(0xFF15803D);
    final maybeColor = isDark ? const Color(0xFFF59E0B) : const Color(0xFFB45309);
    final noColor = cs.error;

    return GestureDetector(
      // Prevent taps inside the RSVP bar from bubbling up to a parent StatusCard onTap.
      behavior: HitTestBehavior.opaque,
      onTap: () {},
      child: LayoutBuilder(
        builder: (context, constraints) {
          final narrow = widget.compact || constraints.maxWidth < 340;

          Widget buildBtn({
            required EventRsvpChoice choice,
            required Color color,
            required IconData icon,
            required IconData activeIcon,
            required String label,
            required int count,
          }) {
            final selected = activeChoice == choice;
            final busy = _submitting == choice;
            final disabled = _submitting != null;
            return Expanded(
              child: Material(
                color: selected
                    ? color.withValues(alpha: isDark ? 0.22 : 0.14)
                    : cs.surfaceContainerHighest.withValues(alpha: 0.45),
                borderRadius: BorderRadius.circular(10),
                child: InkWell(
                  borderRadius: BorderRadius.circular(10),
                  onTap: disabled ? null : () => _toggleChoice(choice),
                  child: Container(
                    constraints: const BoxConstraints(minHeight: 38),
                    padding: EdgeInsets.symmetric(
                      horizontal: narrow ? 6 : 10,
                      vertical: 7,
                    ),
                    decoration: BoxDecoration(
                      borderRadius: BorderRadius.circular(10),
                      border: Border.all(
                        color: selected
                            ? color.withValues(alpha: 0.78)
                            : cs.outlineVariant.withValues(alpha: 0.55),
                        width: selected ? 1.4 : 1,
                      ),
                    ),
                    child: Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        if (busy)
                          SizedBox(
                            width: 14,
                            height: 14,
                            child: CircularProgressIndicator(
                              strokeWidth: 2,
                              color: color,
                            ),
                          )
                        else
                          Icon(
                            selected ? activeIcon : icon,
                            size: 16,
                            color: selected ? color : cs.onSurfaceVariant,
                          ),
                        const SizedBox(width: 5),
                        Flexible(
                          child: Text(
                            label,
                            maxLines: 1,
                            softWrap: false,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: narrow ? 11.5 : 12.5,
                              fontWeight: selected ? FontWeight.w800 : FontWeight.w600,
                              color: selected ? color : cs.onSurface,
                            ),
                          ),
                        ),
                        if (count > 0) ...[
                          const SizedBox(width: 4),
                          Container(
                            padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
                            decoration: BoxDecoration(
                              color: (selected ? color : cs.onSurfaceVariant)
                                  .withValues(alpha: selected ? 0.22 : 0.14),
                              borderRadius: BorderRadius.circular(8),
                            ),
                            child: Text(
                              '$count',
                              style: TextStyle(
                                fontSize: 10.5,
                                fontWeight: FontWeight.w800,
                                color: selected ? color : cs.onSurfaceVariant,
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
          }

          final previewAttendees = <EventAttendee>[
            ...?att?.yes,
            ...?att?.maybe,
            ...?att?.no,
          ];

          return Container(
            margin: const EdgeInsets.only(top: 10),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    buildBtn(
                      choice: EventRsvpChoice.yes,
                      color: yesColor,
                      icon: Icons.check_circle_outline_rounded,
                      activeIcon: Icons.check_circle_rounded,
                      label: narrow
                          ? context.tr('Ja', 'Yes')
                          : context.tr('Teilnehmen', 'Attend'),
                      count: att?.yes.length ?? 0,
                    ),
                    const SizedBox(width: 6),
                    buildBtn(
                      choice: EventRsvpChoice.maybe,
                      color: maybeColor,
                      icon: Icons.help_outline_rounded,
                      activeIcon: Icons.help_rounded,
                      label: context.tr('Vielleicht', 'Maybe'),
                      count: att?.maybe.length ?? 0,
                    ),
                    const SizedBox(width: 6),
                    buildBtn(
                      choice: EventRsvpChoice.no,
                      color: noColor,
                      icon: Icons.cancel_outlined,
                      activeIcon: Icons.cancel_rounded,
                      label: narrow
                          ? context.tr('Nein', 'No')
                          : context.tr('Absagen', 'Decline'),
                      count: att?.no.length ?? 0,
                    ),
                  ],
                ),
                if (att != null && att.totalResponses > 0) ...[
                  const SizedBox(height: 6),
                  Align(
                    alignment: Alignment.centerLeft,
                    child: InkWell(
                      borderRadius: BorderRadius.circular(8),
                      onTap: () => _showAttendeesSheet(context, att),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 3),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            SizedBox(
                              width: 18.0 + ((previewAttendees.take(4).length - 1).clamp(0, 3) * 12.0),
                              height: 18,
                              child: Stack(
                                children: [
                                  for (int i = 0; i < previewAttendees.take(4).length; i++)
                                    Positioned(
                                      left: i * 12.0,
                                      child: Container(
                                        decoration: BoxDecoration(
                                          shape: BoxShape.circle,
                                          border: Border.all(
                                            color: Theme.of(context).cardTheme.color ?? cs.surface,
                                            width: 1.5,
                                          ),
                                        ),
                                        child: CircleAvatar(
                                          radius: 8,
                                          backgroundImage: previewAttendees[i].avatar.isNotEmpty
                                              ? CachedNetworkImageProvider(
                                                  previewAttendees[i].avatar,
                                                )
                                              : null,
                                          child: previewAttendees[i].avatar.isEmpty
                                              ? Text(
                                                  previewAttendees[i].displayName.isNotEmpty
                                                      ? previewAttendees[i].displayName[0].toUpperCase()
                                                      : '?',
                                                  style: const TextStyle(fontSize: 8),
                                                )
                                              : null,
                                        ),
                                      ),
                                    ),
                                ],
                              ),
                            ),
                            const SizedBox(width: 7),
                            Flexible(
                              child: Text(
                                _summaryText(context, att),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: Theme.of(context).textTheme.bodySmall?.copyWith(
                                      color: cs.onSurfaceVariant,
                                      fontSize: 11.5,
                                    ),
                              ),
                            ),
                            const SizedBox(width: 2),
                            Icon(
                              Icons.chevron_right_rounded,
                              size: 15,
                              color: cs.onSurfaceVariant,
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ],
              ],
            ),
          );
        },
      ),
    );
  }

  String _summaryText(BuildContext context, EventAttendance att) {
    final parts = <String>[];
    if (att.yes.isNotEmpty) {
      parts.add(
        att.yes.length == 1
            ? context.tr('1 Zusage', '1 attending')
            : context.tr('${att.yes.length} Zusagen', '${att.yes.length} attending'),
      );
    }
    if (att.maybe.isNotEmpty) {
      parts.add(context.tr('${att.maybe.length} Vielleicht', '${att.maybe.length} maybe'));
    }
    if (att.no.isNotEmpty) {
      parts.add(
        att.no.length == 1
            ? context.tr('1 Absage', '1 declined')
            : context.tr('${att.no.length} Absagen', '${att.no.length} declined'),
      );
    }
    return parts.join(' • ');
  }
}

class _AttendeesListBody extends StatelessWidget {
  const _AttendeesListBody({required this.attendance});
  final EventAttendance attendance;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final initialIndex = attendance.yes.isNotEmpty
        ? 0
        : (attendance.maybe.isNotEmpty ? 1 : 2);

    Widget buildList(List<EventAttendee> list, String emptyText) {
      if (list.isEmpty) {
        return Center(
          child: Text(
            emptyText,
            style: TextStyle(color: cs.onSurfaceVariant, fontSize: 13),
          ),
        );
      }
      return ListView.separated(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        itemCount: list.length,
        separatorBuilder: (_, _) => const SizedBox(height: 2),
        itemBuilder: (ctx, i) {
          final a = list[i];
          return ListTile(
            dense: true,
            contentPadding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
            leading: CircleAvatar(
              radius: 18,
              backgroundImage:
                  a.avatar.isNotEmpty ? CachedNetworkImageProvider(a.avatar) : null,
              child: a.avatar.isEmpty
                  ? Text(
                      a.displayName.isNotEmpty ? a.displayName[0].toUpperCase() : '?',
                      style: const TextStyle(fontWeight: FontWeight.w700),
                    )
                  : null,
            ),
            title: Text(
              a.displayName,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 13.5),
            ),
            subtitle: a.screenName.isNotEmpty
                ? Text(
                    '@${a.screenName}',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
                  )
                : null,
          );
        },
      );
    }

    return DefaultTabController(
      length: 3,
      initialIndex: initialIndex,
      child: Column(
        children: [
          TabBar(
            tabs: [
              Tab(text: context.tr('Zusagen (${attendance.yes.length})', 'Yes (${attendance.yes.length})')),
              Tab(text: context.tr('Vielleicht (${attendance.maybe.length})', 'Maybe (${attendance.maybe.length})')),
              Tab(text: context.tr('Absagen (${attendance.no.length})', 'No (${attendance.no.length})')),
            ],
          ),
          Expanded(
            child: TabBarView(
              children: [
                buildList(
                  attendance.yes,
                  context.tr('Noch keine Zusagen.', 'No attendees yet.'),
                ),
                buildList(
                  attendance.maybe,
                  context.tr('Niemand hat „Vielleicht“ gewählt.', 'No maybe responses.'),
                ),
                buildList(
                  attendance.no,
                  context.tr('Keine Absagen.', 'No declined responses.'),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
