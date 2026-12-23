// SPDX-License-Identifier: AGPL-3.0-or-later

import 'dart:convert';
import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';
import 'package:material_ui/material_ui.dart';

import '../../app/theme.dart';
import '../../core/l10n/app_l10n.dart';
import '../../core/models/friendica_models.dart';
import '../../core/state/app_providers.dart';
import '../../shared/event_rsvp_bar.dart';
import '../../shared/responsive_dialog.dart';
import '../timeline/widgets/friendica_html_body.dart';

enum _CalendarMode { month, agenda }

/// Native Friendica Calendar & Events view with interactive Month Grid (incl. ISO
/// calendar weeks, deduplicated yearly birthdays, double-tap to create), top-aligned
/// Day Details + Upcoming 30-day sidebar, structured Agenda with search, and 1-click `.ics` export.
class EventsView extends ConsumerStatefulWidget {
  const EventsView({super.key});

  /// Deduplicates Friendica's `/api/friendica/events` list where recurring birthdays
  /// are often returned as one database row per year (causing 2x–5x duplicate pills).
  static List<FriendicaEvent> deduplicateEvents(List<FriendicaEvent> raw) {
    final seenBirthdays = <String>{};
    final seenEvents = <String>{};
    final out = <FriendicaEvent>[];

    for (final ev in raw) {
      final local = ev.startTime.toLocal();
      if (ev.isBirthday) {
        final key = '${ev.name.trim().toLowerCase()}|${local.month}|${local.day}';
        if (seenBirthdays.add(key)) {
          out.add(ev);
        }
      } else {
        final key =
            '${ev.name.trim().toLowerCase()}|${ev.startTime.toUtc().millisecondsSinceEpoch}|${ev.endTime?.toUtc().millisecondsSinceEpoch ?? 0}';
        if (seenEvents.add(key)) {
          out.add(ev);
        }
      }
    }
    return out;
  }

  /// Calculates the ISO-8601 calendar week number (KW) for [date].
  static int isoWeekNumber(DateTime date) {
    final thursday = date.add(Duration(days: 4 - date.weekday));
    final jan1 = DateTime(thursday.year, 1, 1);
    return (thursday.difference(jan1).inDays ~/ 7) + 1;
  }

  /// Generates a standards-compliant RFC 5545 `.ics` (iCalendar) payload for [event].
  static String buildIcsContent(FriendicaEvent event) {
    String fmtUtc(DateTime dt) {
      final u = dt.toUtc();
      String p2(int n) => n.toString().padLeft(2, '0');
      return '${u.year}${p2(u.month)}${p2(u.day)}T${p2(u.hour)}${p2(u.minute)}${p2(u.second)}Z';
    }

    String fmtDate(DateTime dt) {
      String p2(int n) => n.toString().padLeft(2, '0');
      return '${dt.year}${p2(dt.month)}${p2(dt.day)}';
    }

    String esc(String s) => s
        .replaceAll(r'\', r'\\')
        .replaceAll('\r\n', r'\n')
        .replaceAll('\n', r'\n')
        .replaceAll(',', r'\,')
        .replaceAll(';', r'\;');

    final plainDesc = event.descHtml
        .replaceAll(RegExp(r'<br\s*/?>', caseSensitive: false), '\n')
        .replaceAll(RegExp(r'</p>', caseSensitive: false), '\n')
        .replaceAll(RegExp(r'<[^>]+>'), '')
        .trim();

    final buf = StringBuffer()
      ..writeln('BEGIN:VCALENDAR')
      ..writeln('VERSION:2.0')
      ..writeln('PRODID:-//Rarounic//Friendica Calendar//EN')
      ..writeln('CALSCALE:GREGORIAN')
      ..writeln('BEGIN:VEVENT')
      ..writeln('UID:rarounic-event-${event.id}@friendica')
      ..writeln('DTSTAMP:${fmtUtc(DateTime.now())}')
      ..writeln('SUMMARY:${esc(event.name)}');

    if (event.isBirthday) {
      final local = event.startTime.toLocal();
      final nextDay = DateTime(local.year, local.month, local.day + 1);
      buf
        ..writeln('DTSTART;VALUE=DATE:${fmtDate(local)}')
        ..writeln('DTEND;VALUE=DATE:${fmtDate(nextDay)}')
        ..writeln('RRULE:FREQ=YEARLY');
    } else {
      final end = event.endTime ?? event.startTime.add(const Duration(hours: 1));
      buf
        ..writeln('DTSTART:${fmtUtc(event.startTime)}')
        ..writeln('DTEND:${fmtUtc(end)}');
    }
    if (event.place.trim().isNotEmpty) {
      buf.writeln('LOCATION:${esc(event.place.trim())}');
    }
    if (plainDesc.isNotEmpty) {
      buf.writeln('DESCRIPTION:${esc(plainDesc)}');
    }
    buf
      ..writeln('END:VEVENT')
      ..writeln('END:VCALENDAR');
    return buf.toString();
  }

  @override
  ConsumerState<EventsView> createState() => _EventsViewState();
}

class _EventsViewState extends ConsumerState<EventsView> {
  static const _monthNamesDe = [
    'Januar', 'Februar', 'März', 'April', 'Mai', 'Juni',
    'Juli', 'August', 'September', 'Oktober', 'November', 'Dezember',
  ];
  static const _monthNamesEn = [
    'January', 'February', 'March', 'April', 'May', 'June',
    'July', 'August', 'September', 'October', 'November', 'December',
  ];
  static const _weekdaysShortDe = ['Mo', 'Di', 'Mi', 'Do', 'Fr', 'Sa', 'So'];
  static const _weekdaysShortEn = ['Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat', 'Sun'];
  static const _weekdaysFullDe = [
    'Montag', 'Dienstag', 'Mittwoch', 'Donnerstag', 'Freitag', 'Samstag', 'Sonntag',
  ];
  static const _weekdaysFullEn = [
    'Monday', 'Tuesday', 'Wednesday', 'Thursday', 'Friday', 'Saturday', 'Sunday',
  ];

  List<FriendicaEvent> _events = [];
  bool _loading = true;
  bool _showBirthdays = true;
  _CalendarMode _mode = _CalendarMode.month;
  String? _error;
  final _agendaSearchCtrl = TextEditingController();

  late DateTime _displayedMonth;
  late DateTime _selectedDay;

  @override
  void initState() {
    super.initState();
    final now = DateTime.now();
    _displayedMonth = DateTime(now.year, now.month);
    _selectedDay = DateTime(now.year, now.month, now.day);
    _load();
  }

  @override
  void dispose() {
    _agendaSearchCtrl.dispose();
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
      final raw = await client.getEvents(count: 300);
      final list = EventsView.deduplicateEvents(raw);
      if (mounted) setState(() => _events = list);
    } catch (e) {
      if (mounted) setState(() => _error = e.toString());
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  String _formatFullDate(BuildContext context, DateTime day) {
    final wd = (context.isDe ? _weekdaysFullDe : _weekdaysFullEn)[day.weekday - 1];
    final mon = (context.isDe ? _monthNamesDe : _monthNamesEn)[day.month - 1];
    return context.isDe
        ? '$wd, ${day.day}. $mon ${day.year}'
        : '$wd, $mon ${day.day}, ${day.year}';
  }

  /// Returns all events matching [day]. Birthdays automatically recur every year
  /// on the same month & day (already deduplicated).
  List<FriendicaEvent> _eventsOnDay(DateTime day, List<FriendicaEvent> source) {
    final result = <FriendicaEvent>[];
    for (final ev in source) {
      final startLocal = ev.startTime.toLocal();
      if (ev.isBirthday) {
        if (startLocal.month == day.month && startLocal.day == day.day) {
          result.add(ev);
        }
      } else {
        final sDate = DateTime(startLocal.year, startLocal.month, startLocal.day);
        final endLocal = ev.endTime?.toLocal();
        final eDate = endLocal != null
            ? DateTime(endLocal.year, endLocal.month, endLocal.day)
            : sDate;
        if (!day.isBefore(sDate) && !day.isAfter(eDate)) {
          result.add(ev);
        }
      }
    }
    return result;
  }

  /// Computes the next upcoming date of [ev] on or after [today] (maps yearly
  /// birthdays to this year or next year; returns `null` for past non-birthdays).
  DateTime? _nextOccurrence(FriendicaEvent ev, DateTime today) {
    final local = ev.startTime.toLocal();
    if (ev.isBirthday) {
      final thisYear = DateTime(today.year, local.month, local.day);
      if (!thisYear.isBefore(today)) return thisYear;
      return DateTime(today.year + 1, local.month, local.day);
    }
    final startDay = DateTime(local.year, local.month, local.day);
    final endLocal = ev.endTime?.toLocal();
    final endDay = endLocal != null
        ? DateTime(endLocal.year, endLocal.month, endLocal.day)
        : startDay;
    if (endDay.isBefore(today)) return null;
    return startDay.isBefore(today) ? today : startDay;
  }

  List<({FriendicaEvent event, DateTime occurrenceDate, int daysUntil})> _upcomingEvents(
    List<FriendicaEvent> source, {
    int? withinDays,
  }) {
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    final items = <({FriendicaEvent event, DateTime occurrenceDate, int daysUntil})>[];
    for (final ev in source) {
      final occ = _nextOccurrence(ev, today);
      if (occ == null) continue;
      final diff = occ.difference(today).inDays;
      if (withinDays != null && diff > withinDays) continue;
      items.add((event: ev, occurrenceDate: occ, daysUntil: diff));
    }
    items.sort((a, b) {
      final cmp = a.occurrenceDate.compareTo(b.occurrenceDate);
      if (cmp != 0) return cmp;
      return a.event.startTime.compareTo(b.event.startTime);
    });
    return items;
  }

  String _countdownLabel(BuildContext context, int daysUntil) {
    if (daysUntil <= 0) return context.tr('Heute!', 'Today!');
    if (daysUntil == 1) return context.tr('Morgen', 'Tomorrow');
    return context.tr('in $daysUntil Tagen', 'in $daysUntil days');
  }

  Future<void> _exportEventIcs(FriendicaEvent ev) async {
    final ics = EventsView.buildIcsContent(ev);
    final safeName = ev.name
        .replaceAll(RegExp(r'[^\w\-\s]+', unicode: true), '')
        .trim()
        .replaceAll(RegExp(r'\s+'), '_');
    final fileName = '${safeName.isNotEmpty ? safeName : 'event_${ev.id}'}.ics';

    try {
      final savedUri = await FilePicker.saveFile(
        dialogTitle: context.tr('Termin als .ics exportieren', 'Export event as .ics'),
        fileName: fileName,
        bytes: Uint8List.fromList(utf8.encode(ics)),
      );
      if (savedUri == null) return;
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              context.tr('Kalenderdatei gespeichert: $fileName', 'Calendar file saved: $fileName'),
            ),
          ),
        );
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('${context.tr('Export fehlgeschlagen', 'Export failed')}: $e')),
        );
      }
    }
  }

  bool _canDeleteEvent(FriendicaEvent ev) {
    final active = ref.read(accountsProvider).activeAccount;
    return ev.isOwnedBy(
      myAccountId: active?.accountId,
      myInstanceUrl: active?.instanceUrl,
    );
  }

  Future<void> _confirmAndDeleteEvent(FriendicaEvent ev) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        insetPadding: responsiveDialogInsetPadding(ctx),
        title: Text(ctx.tr('Event löschen?', 'Delete event?')),
        content: Text(
          ctx.tr(
            'Möchtest du „${ev.name}“ wirklich dauerhaft aus deinem Friendica-Kalender löschen?',
            'Do you really want to permanently delete "${ev.name}" from your Friendica calendar?',
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: Text(ctx.tr('Abbrechen', 'Cancel')),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: Theme.of(ctx).colorScheme.error,
              foregroundColor: Theme.of(ctx).colorScheme.onError,
            ),
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(ctx.tr('Löschen', 'Delete')),
          ),
        ],
      ),
    );
    if (confirmed != true) return;
    final client = ref.read(apiClientProvider);
    if (client == null) return;
    try {
      await client.deleteEvent(ev.id);
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(context.tr('Event gelöscht.', 'Event deleted.'))),
        );
        await _load();
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('${context.tr('Fehler', 'Error')}: $e')),
        );
      }
    }
  }

  Future<void> _createEventDialog({DateTime? initialDate}) async {
    final nameCtrl = TextEditingController();
    final placeCtrl = TextEditingController();
    final descCtrl = TextEditingController();
    final base = initialDate ?? _selectedDay;
    DateTime start = DateTime(base.year, base.month, base.day, 18, 0);
    DateTime? end;
    bool publish = true;
    bool saving = false;

    Future<DateTime?> pickDateTime(BuildContext ctx, DateTime initial) async {
      final d = await showDatePicker(
        context: ctx,
        firstDate: DateTime(2020),
        lastDate: DateTime(2035),
        initialDate: initial,
      );
      if (d == null || !ctx.mounted) return null;
      final t = await showTimePicker(
        context: ctx,
        initialTime: TimeOfDay.fromDateTime(initial),
      );
      if (t == null) return null;
      return DateTime(d.year, d.month, d.day, t.hour, t.minute);
    }

    bool? created;
    try {
      created = await showDialog<bool>(
        context: context,
        builder: (ctx) => StatefulBuilder(
          builder: (ctx, setLocal) {
            final isDesktop = isDesktopDialogViewport(ctx);
            final cs = Theme.of(ctx).colorScheme;

            Widget buildDateTile({
              required IconData icon,
              required String label,
              required String value,
              required VoidCallback onPick,
              VoidCallback? onClear,
            }) {
              return Container(
                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                decoration: BoxDecoration(
                  color: cs.surfaceContainerHighest.withValues(alpha: 0.35),
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(color: cs.outlineVariant.withValues(alpha: 0.6)),
                ),
                child: Row(
                  children: [
                    Icon(icon, size: 18, color: cs.primary),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(
                            label,
                            style: Theme.of(ctx)
                                .textTheme
                                .labelSmall
                                ?.copyWith(color: cs.onSurfaceVariant),
                          ),
                          Text(
                            value,
                            style: const TextStyle(fontWeight: FontWeight.w600),
                            overflow: TextOverflow.ellipsis,
                          ),
                        ],
                      ),
                    ),
                    TextButton(
                      onPressed: saving ? null : onPick,
                      child: Text(ctx.tr('Ändern', 'Change')),
                    ),
                    if (onClear != null)
                      IconButton(
                        tooltip: ctx.tr('Endzeit entfernen', 'Remove end time'),
                        visualDensity: VisualDensity.compact,
                        onPressed: saving ? null : onClear,
                        icon: const Icon(Icons.close_rounded, size: 17),
                      ),
                  ],
                ),
              );
            }

            final startTile = buildDateTile(
              icon: Icons.event_rounded,
              label: ctx.tr('Start *', 'Start *'),
              value: DateFormat('dd.MM.yyyy • HH:mm').format(start),
              onPick: () async {
                final picked = await pickDateTime(ctx, start);
                if (picked == null) return;
                setLocal(() {
                  start = picked;
                  if (end != null && end!.isBefore(start)) {
                    end = start.add(const Duration(hours: 2));
                  }
                });
              },
            );

            final endTile = buildDateTile(
              icon: Icons.event_available_rounded,
              label: ctx.tr('Ende (optional)', 'End (optional)'),
              value: end != null
                  ? DateFormat('dd.MM.yyyy • HH:mm').format(end!)
                  : ctx.tr('Kein Ende gesetzt', 'No end time set'),
              onPick: () async {
                final picked = await pickDateTime(
                  ctx,
                  end ?? start.add(const Duration(hours: 2)),
                );
                if (picked == null) return;
                setLocal(() => end = picked.isBefore(start) ? start : picked);
              },
              onClear: end != null ? () => setLocal(() => end = null) : null,
            );

            return AlertDialog(
              insetPadding: responsiveDialogInsetPadding(ctx),
              title: Row(
                children: [
                  Icon(Icons.calendar_month_rounded, color: cs.primary, size: 22),
                  const SizedBox(width: 10),
                  Expanded(child: Text(ctx.tr('Neues Friendica-Event', 'New Friendica Event'))),
                ],
              ),
              content: ResponsiveDialogContent(
                size: DialogSize.large,
                child: SingleChildScrollView(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      TextField(
                        controller: nameCtrl,
                        autofocus: true,
                        decoration: InputDecoration(
                          labelText: ctx.tr('Titel *', 'Title *'),
                          hintText: ctx.tr(
                            'z. B. Community-Treffen, Stammtisch, Release-Party…',
                            'e.g. Community meetup, hangout, release party…',
                          ),
                          prefixIcon: const Icon(Icons.title_rounded),
                        ),
                      ),
                      const SizedBox(height: 12),
                      if (isDesktop)
                        Row(
                          children: [
                            Expanded(child: startTile),
                            const SizedBox(width: 12),
                            Expanded(child: endTile),
                          ],
                        )
                      else ...[
                        startTile,
                        const SizedBox(height: 8),
                        endTile,
                      ],
                      const SizedBox(height: 12),
                      TextField(
                        controller: placeCtrl,
                        decoration: InputDecoration(
                          labelText: ctx.tr('Ort (optional)', 'Location (optional)'),
                          hintText: ctx.tr(
                            'Adresse, Stadt oder Online-Link',
                            'Address, city, or online link',
                          ),
                          prefixIcon: const Icon(Icons.place_outlined),
                        ),
                      ),
                      const SizedBox(height: 12),
                      TextField(
                        controller: descCtrl,
                        minLines: isDesktop ? 7 : 3,
                        maxLines: isDesktop ? 14 : 6,
                        decoration: InputDecoration(
                          labelText: ctx.tr('Beschreibung (optional)', 'Description (optional)'),
                          hintText: ctx.tr(
                            'Details, Ablauf, Links oder BBCode-Formatierung…',
                            'Details, schedule, links, or BBCode formatting…',
                          ),
                          alignLabelWithHint: true,
                        ),
                      ),
                      const SizedBox(height: 6),
                      CheckboxListTile(
                        contentPadding: EdgeInsets.zero,
                        value: publish,
                        title: Text(
                          ctx.tr(
                            'Als Beitrag im Stream veröffentlichen',
                            'Publish as a post in the stream',
                          ),
                        ),
                        onChanged: saving ? null : (v) => setLocal(() => publish = v ?? true),
                      ),
                    ],
                  ),
                ),
              ),
              actions: [
                TextButton(
                  onPressed: saving ? null : () => Navigator.pop(ctx, false),
                  child: Text(ctx.tr('Abbrechen', 'Cancel')),
                ),
                FilledButton.icon(
                  onPressed: saving
                      ? null
                      : () async {
                          if (nameCtrl.text.trim().isEmpty) return;
                          final client = ref.read(apiClientProvider);
                          if (client == null) return;
                          setLocal(() => saving = true);
                          try {
                            await client.createEvent(
                              name: nameCtrl.text.trim(),
                              startTime: start,
                              endTime: end,
                              place: placeCtrl.text.trim(),
                              desc: descCtrl.text.trim(),
                              publish: publish,
                            );
                            if (ctx.mounted) Navigator.pop(ctx, true);
                          } finally {
                            if (ctx.mounted) setLocal(() => saving = false);
                          }
                        },
                  icon: const Icon(Icons.check_rounded, size: 18),
                  label: Text(ctx.tr('Erstellen', 'Create')),
                ),
              ],
            );
          },
        ),
      );
    } finally {
      nameCtrl.dispose();
      placeCtrl.dispose();
      descCtrl.dispose();
    }
    if (created == true) _load();
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final filtered =
        _showBirthdays ? _events : _events.where((e) => !e.isBirthday).toList();

    return LayoutBuilder(
      builder: (context, constraints) {
        final availWidth = constraints.maxWidth;
        final isWide = availWidth >= 760;
        final detailWidth = (availWidth * 0.36).clamp(280.0, 368.0);

        return Column(
      children: [
        // Unified Full-Width Top Header (aligns with 56 px Sidebar & XMPP bar on desktop)
        Container(
          width: double.infinity,
          constraints: BoxConstraints(minHeight: isWide ? RarounicTheme.topBarHeight : 0),
          alignment: Alignment.centerLeft,
          padding: EdgeInsets.symmetric(
            horizontal: isWide ? 18 : 10,
            vertical: 6,
          ),
          decoration: BoxDecoration(
            color: Theme.of(context).cardTheme.color,
            border: Border(bottom: BorderSide(color: cs.outlineVariant.withValues(alpha: 0.6))),
          ),
          child: isWide
              ? Wrap(
                  spacing: 12,
                  runSpacing: 6,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Container(
                          padding: const EdgeInsets.all(8),
                          decoration: BoxDecoration(
                            color: cs.primary.withValues(alpha: 0.14),
                            borderRadius: BorderRadius.circular(10),
                          ),
                          child: Icon(Icons.calendar_month_rounded, color: cs.primary, size: 20),
                        ),
                        const SizedBox(width: 10),
                        Text(
                          context.tr('Kalender & Events', 'Calendar & Events'),
                          style: Theme.of(context)
                              .textTheme
                              .titleMedium
                              ?.copyWith(fontWeight: FontWeight.w800),
                        ),
                      ],
                    ),
                    SegmentedButton<_CalendarMode>(
                      style: const ButtonStyle(visualDensity: VisualDensity.compact),
                      segments: [
                        ButtonSegment(
                          value: _CalendarMode.month,
                          icon: const Icon(Icons.calendar_view_month_rounded, size: 16),
                          label: Text(context.tr('Monat', 'Month')),
                        ),
                        ButtonSegment(
                          value: _CalendarMode.agenda,
                          icon: const Icon(Icons.view_agenda_outlined, size: 16),
                          label: Text(context.tr('Liste', 'List')),
                        ),
                      ],
                      selected: {_mode},
                      onSelectionChanged: (s) => setState(() => _mode = s.first),
                    ),
                    FilterChip(
                      avatar: const Icon(Icons.cake_outlined, size: 15),
                      label: Text(
                        context.tr('Geburtstage', 'Birthdays'),
                        style: const TextStyle(fontSize: 12),
                      ),
                      selected: _showBirthdays,
                      visualDensity: VisualDensity.compact,
                      onSelected: (v) => setState(() => _showBirthdays = v),
                    ),
                    FilledButton.icon(
                      onPressed: () => _createEventDialog(initialDate: _selectedDay),
                      icon: const Icon(Icons.add_rounded, size: 18),
                      label: Text(context.tr('Event erstellen', 'Create event')),
                    ),
                    IconButton(
                      tooltip: context.tr('Aktualisieren', 'Refresh'),
                      onPressed: _load,
                      icon: const Icon(Icons.refresh_rounded),
                    ),
                  ],
                )
              : Row(
                  children: [
                    SegmentedButton<_CalendarMode>(
                      showSelectedIcon: false,
                      style: const ButtonStyle(visualDensity: VisualDensity.compact),
                      segments: [
                        ButtonSegment(
                          value: _CalendarMode.month,
                          label: Text(
                            context.tr('Monat', 'Month'),
                            style: const TextStyle(fontSize: 12),
                          ),
                        ),
                        ButtonSegment(
                          value: _CalendarMode.agenda,
                          label: Text(
                            context.tr('Liste', 'List'),
                            style: const TextStyle(fontSize: 12),
                          ),
                        ),
                      ],
                      selected: {_mode},
                      onSelectionChanged: (s) => setState(() => _mode = s.first),
                    ),
                    const Spacer(),
                    IconButton(
                      tooltip: _showBirthdays
                          ? context.tr('Geburtstage ausblenden', 'Hide birthdays')
                          : context.tr('Geburtstage anzeigen', 'Show birthdays'),
                      visualDensity: VisualDensity.compact,
                      onPressed: () => setState(() => _showBirthdays = !_showBirthdays),
                      icon: Icon(
                        Icons.cake_outlined,
                        size: 20,
                        color: _showBirthdays ? cs.primary : cs.onSurfaceVariant,
                      ),
                    ),
                    FilledButton.tonalIcon(
                      style: FilledButton.styleFrom(
                        visualDensity: VisualDensity.compact,
                        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                      ),
                      onPressed: () => _createEventDialog(initialDate: _selectedDay),
                      icon: const Icon(Icons.add_rounded, size: 16),
                      label: const Text('Event', style: TextStyle(fontSize: 12.5)),
                    ),
                    IconButton(
                      tooltip: context.tr('Aktualisieren', 'Refresh'),
                      visualDensity: VisualDensity.compact,
                      onPressed: _load,
                      icon: const Icon(Icons.refresh_rounded, size: 20),
                    ),
                  ],
                ),
        ),
        if (_error != null)
          Padding(
            padding: const EdgeInsets.all(12),
            child: Text(_error!, style: TextStyle(color: cs.error)),
          ),
        Expanded(
          child: _loading
              ? const Center(child: CircularProgressIndicator())
              : _mode == _CalendarMode.agenda
                  ? _buildAgendaView(context, filtered)
                  : isWide
                      ? Row(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            Expanded(
                              flex: 3,
                              child: _buildMonthGridPane(context, filtered, isWide: true),
                            ),
                            const VerticalDivider(width: 1),
                            SizedBox(
                              width: detailWidth,
                              child: _buildDayDetailPane(context, filtered),
                            ),
                          ],
                        )
                      : ListView(
                          children: [
                            SizedBox(
                              height: 410,
                              child: _buildMonthGridPane(context, filtered, isWide: false),
                            ),
                            const Divider(height: 1),
                            _buildDayDetailPane(context, filtered, shrinkWrap: true),
                          ],
                        ),
        ),
      ],
    );
      },
    );
  }

  Widget _buildMonthGridPane(
    BuildContext context,
    List<FriendicaEvent> source, {
    required bool isWide,
  }) {
    final cs = Theme.of(context).colorScheme;
    final monthNames = context.isDe ? _monthNamesDe : _monthNamesEn;
    final weekdays = context.isDe ? _weekdaysShortDe : _weekdaysShortEn;
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);

    final firstOfMonth = DateTime(_displayedMonth.year, _displayedMonth.month, 1);
    final daysInMonth = DateTime(_displayedMonth.year, _displayedMonth.month + 1, 0).day;
    final leadingBlanks = (firstOfMonth.weekday - 1) % 7; // Monday = 0
    final weekCount = (leadingBlanks + daysInMonth + 6) ~/ 7;

    return Padding(
      padding: EdgeInsets.all(isWide ? 16 : 10),
      child: Column(
        children: [
          // Month Switcher Bar
          Row(
            children: [
              IconButton.filledTonal(
                tooltip: context.tr('Vorheriger Monat', 'Previous month'),
                visualDensity: isWide ? VisualDensity.standard : VisualDensity.compact,
                icon: const Icon(Icons.chevron_left_rounded),
                onPressed: () => setState(() {
                  _displayedMonth = DateTime(_displayedMonth.year, _displayedMonth.month - 1);
                }),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  '${monthNames[_displayedMonth.month - 1]} ${_displayedMonth.year}',
                  style: (isWide
                          ? Theme.of(context).textTheme.titleLarge
                          : Theme.of(context).textTheme.titleMedium)
                      ?.copyWith(fontWeight: FontWeight.w800),
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              IconButton.filledTonal(
                tooltip: context.tr('Nächster Monat', 'Next month'),
                visualDensity: isWide ? VisualDensity.standard : VisualDensity.compact,
                icon: const Icon(Icons.chevron_right_rounded),
                onPressed: () => setState(() {
                  _displayedMonth = DateTime(_displayedMonth.year, _displayedMonth.month + 1);
                }),
              ),
              const SizedBox(width: 8),
              OutlinedButton.icon(
                style: OutlinedButton.styleFrom(
                  visualDensity: isWide ? VisualDensity.standard : VisualDensity.compact,
                ),
                onPressed: () => setState(() {
                  _displayedMonth = DateTime(today.year, today.month);
                  _selectedDay = today;
                }),
                icon: const Icon(Icons.today_rounded, size: 16),
                label: Text(context.tr('Heute', 'Today')),
              ),
            ],
          ),
          const SizedBox(height: 10),

          // Weekday Headers (with subtle KW column)
          Row(
            children: [
              SizedBox(
                width: isWide ? 34 : 24,
                child: Center(
                  child: Text(
                    context.tr('KW', 'W'),
                    style: TextStyle(
                      fontSize: 10.5,
                      fontWeight: FontWeight.w700,
                      color: cs.onSurfaceVariant.withValues(alpha: 0.7),
                    ),
                  ),
                ),
              ),
              for (var i = 0; i < weekdays.length; i++)
                Expanded(
                  child: Center(
                    child: Padding(
                      padding: const EdgeInsets.symmetric(vertical: 5),
                      child: Text(
                        weekdays[i],
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w700,
                          color: i >= 5 ? cs.primary : cs.onSurfaceVariant,
                        ),
                      ),
                    ),
                  ),
                ),
            ],
          ),
          const SizedBox(height: 4),

          // Week Rows Grid (always fills full pane cleanly without awkward gaps)
          Expanded(
            child: Column(
              children: [
                for (int w = 0; w < weekCount; w++) ...[
                  if (w > 0) const SizedBox(height: 5),
                  Expanded(
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        // ISO Calendar Week Number
                        Builder(
                          builder: (_) {
                            final weekStart = firstOfMonth.add(Duration(days: w * 7 - leadingBlanks));
                            final kw = EventsView.isoWeekNumber(weekStart);
                            return SizedBox(
                              width: isWide ? 34 : 24,
                              child: Center(
                                child: Text(
                                  '$kw',
                                  style: TextStyle(
                                    fontSize: 10.5,
                                    fontWeight: FontWeight.w600,
                                    color: cs.onSurfaceVariant.withValues(alpha: 0.55),
                                  ),
                                ),
                              ),
                            );
                          },
                        ),
                        for (int d = 0; d < 7; d++) ...[
                          if (d > 0) const SizedBox(width: 5),
                          Expanded(
                            child: _buildDayCell(
                              context,
                              dayNum: w * 7 + d - leadingBlanks + 1,
                              daysInMonth: daysInMonth,
                              today: today,
                              source: source,
                              isWide: isWide,
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildDayCell(
    BuildContext context, {
    required int dayNum,
    required int daysInMonth,
    required DateTime today,
    required List<FriendicaEvent> source,
    required bool isWide,
  }) {
    final cs = Theme.of(context).colorScheme;
    if (dayNum < 1 || dayNum > daysInMonth) {
      return Container(
        decoration: BoxDecoration(
          color: cs.surfaceContainerHighest.withValues(alpha: 0.20),
          borderRadius: BorderRadius.circular(11),
        ),
      );
    }

    final cellDate = DateTime(_displayedMonth.year, _displayedMonth.month, dayNum);
    final isToday = cellDate == today;
    final isSelected = cellDate == _selectedDay;
    final dayEvents = _eventsOnDay(cellDate, source);
    final maxVisiblePills = isWide ? 2 : 1;

    return Tooltip(
      message: isWide
          ? context.tr(
              'Klick: Tag anzeigen • Doppelklick: Event anlegen',
              'Click: View day • Double-click: Create event',
            )
          : '',
      waitDuration: const Duration(milliseconds: 900),
      child: Material(
        color: isSelected
            ? cs.primary.withValues(alpha: 0.14)
            : Theme.of(context).cardTheme.color,
        borderRadius: BorderRadius.circular(11),
        child: InkWell(
          borderRadius: BorderRadius.circular(11),
          onTap: () => setState(() => _selectedDay = cellDate),
          onDoubleTap: () {
            setState(() => _selectedDay = cellDate);
            _createEventDialog(initialDate: cellDate);
          },
          child: Container(
            padding: EdgeInsets.all(isWide ? 6 : 4),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(11),
              border: Border.all(
                color: isSelected
                    ? cs.primary
                    : isToday
                        ? cs.primary.withValues(alpha: 0.6)
                        : cs.outlineVariant.withValues(alpha: 0.5),
                width: isSelected ? 2 : (isToday ? 1.5 : 1),
              ),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    Flexible(
                      child: FittedBox(
                        fit: BoxFit.scaleDown,
                        alignment: Alignment.centerLeft,
                        child: Container(
                          padding: EdgeInsets.symmetric(
                            horizontal: isWide ? 5 : (isToday ? 4 : 2),
                            vertical: 1.5,
                          ),
                          decoration: isToday
                              ? BoxDecoration(
                                  color: cs.primary,
                                  borderRadius: BorderRadius.circular(7),
                                )
                              : null,
                          child: Text(
                            '$dayNum',
                            maxLines: 1,
                            style: TextStyle(
                              fontSize: isWide ? 12 : 11,
                              fontWeight: isToday || isSelected ? FontWeight.w800 : FontWeight.w600,
                              color: isToday ? cs.onPrimary : cs.onSurface,
                            ),
                          ),
                        ),
                      ),
                    ),
                    if (dayEvents.length > maxVisiblePills)
                      Flexible(
                        child: FittedBox(
                          fit: BoxFit.scaleDown,
                          alignment: Alignment.centerRight,
                          child: Text(
                            '+${dayEvents.length - maxVisiblePills}',
                            maxLines: 1,
                            style: TextStyle(
                              fontSize: isWide ? 9.5 : 8.5,
                              color: cs.primary,
                              fontWeight: FontWeight.bold,
                            ),
                          ),
                        ),
                      ),
                  ],
                ),
                if (dayEvents.isNotEmpty) ...[
                  const SizedBox(height: 2),
                  for (final ev in dayEvents.take(maxVisiblePills))
                    Container(
                      width: double.infinity,
                      margin: const EdgeInsets.only(bottom: 2),
                      padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 1.5),
                      decoration: BoxDecoration(
                        color: ev.isBirthday
                            ? const Color(0xFFEC4899).withValues(alpha: 0.16)
                            : cs.primary.withValues(alpha: 0.16),
                        borderRadius: BorderRadius.circular(5),
                      ),
                      child: Text(
                        ev.name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: isWide ? 10 : 9,
                          fontWeight: FontWeight.w600,
                          color: ev.isBirthday ? const Color(0xFFDB2777) : cs.primary,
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

  Widget _buildDayDetailPane(
    BuildContext context,
    List<FriendicaEvent> source, {
    bool shrinkWrap = false,
  }) {
    final cs = Theme.of(context).colorScheme;
    final dayEvents = _eventsOnDay(_selectedDay, source);
    final upcoming30 = _upcomingEvents(source, withinDays: 30);

    final content = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 16, 14, 12),
          child: Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      _formatFullDate(context, _selectedDay),
                      style: Theme.of(context)
                          .textTheme
                          .titleMedium
                          ?.copyWith(fontWeight: FontWeight.w800),
                    ),
                    Text(
                      dayEvents.isEmpty
                          ? context.tr('Keine Einträge an diesem Tag', 'No entries on this day')
                          : '${dayEvents.length} ${dayEvents.length == 1 ? context.tr("Eintrag", "entry") : context.tr("Einträge", "entries")}',
                      style: Theme.of(context)
                          .textTheme
                          .bodySmall
                          ?.copyWith(color: cs.onSurfaceVariant),
                    ),
                  ],
                ),
              ),
              IconButton.filledTonal(
                tooltip: context.tr('Event an diesem Tag anlegen', 'Create event on this day'),
                onPressed: () => _createEventDialog(initialDate: _selectedDay),
                icon: const Icon(Icons.add_rounded, size: 19),
              ),
            ],
          ),
        ),
        const Divider(height: 1),
        if (dayEvents.isEmpty)
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 22),
            child: Column(
              children: [
                Icon(Icons.event_available_outlined, size: 32, color: cs.onSurfaceVariant),
                const SizedBox(height: 6),
                Text(
                  context.tr(
                    'Kein Termin am ${DateFormat('dd.MM.yyyy').format(_selectedDay)}.',
                    'No events on ${DateFormat('dd.MM.yyyy').format(_selectedDay)}.',
                  ),
                  style: TextStyle(color: cs.onSurfaceVariant, fontSize: 13),
                  textAlign: TextAlign.center,
                ),
              ],
            ),
          )
        else
          for (final ev in dayEvents)
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 10, 12, 0),
              child: _EventCard(
                event: ev,
                onExportIcs: () => _exportEventIcs(ev),
                onDelete: _canDeleteEvent(ev) ? () => _confirmAndDeleteEvent(ev) : null,
              ),
            ),

        // Upcoming 30 days section (keeps the right pane always useful!)
        if (upcoming30.isNotEmpty) ...[
          const SizedBox(height: 16),
          const Divider(height: 1),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 14, 16, 6),
            child: Row(
              children: [
                Icon(Icons.upcoming_outlined, size: 16, color: cs.primary),
                const SizedBox(width: 6),
                Text(
                  context.tr(
                    'Als Nächstes (30 Tage) • ${upcoming30.length}',
                    'Coming up (30 days) • ${upcoming30.length}',
                  ),
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w800,
                    color: cs.onSurfaceVariant,
                  ),
                ),
              ],
            ),
          ),
          for (final item in upcoming30.take(15))
            InkWell(
              onTap: () => setState(() {
                _selectedDay = item.occurrenceDate;
                _displayedMonth = DateTime(item.occurrenceDate.year, item.occurrenceDate.month);
              }),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 7),
                child: Row(
                  children: [
                    Icon(
                      item.event.isBirthday ? Icons.cake_rounded : Icons.event_rounded,
                      size: 17,
                      color: item.event.isBirthday ? const Color(0xFFEC4899) : cs.primary,
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            item.event.name,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
                          ),
                          Text(
                            DateFormat('dd.MM.yyyy').format(item.occurrenceDate),
                            style: TextStyle(fontSize: 11, color: cs.onSurfaceVariant),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(width: 8),
                    Container(
                      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2.5),
                      decoration: BoxDecoration(
                        color: (item.daysUntil == 0
                                ? cs.primary
                                : (item.event.isBirthday
                                    ? const Color(0xFFEC4899)
                                    : cs.primary))
                            .withValues(alpha: item.daysUntil == 0 ? 0.22 : 0.12),
                        borderRadius: BorderRadius.circular(10),
                      ),
                      child: Text(
                        _countdownLabel(context, item.daysUntil),
                        style: TextStyle(
                          fontSize: 11,
                          fontWeight: FontWeight.w700,
                          color: item.event.isBirthday ? const Color(0xFFDB2777) : cs.primary,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          const SizedBox(height: 16),
        ],
      ],
    );

    if (shrinkWrap) return content;
    return Align(
      alignment: Alignment.topCenter,
      child: SingleChildScrollView(child: content),
    );
  }

  Widget _buildAgendaView(BuildContext context, List<FriendicaEvent> filtered) {
    final cs = Theme.of(context).colorScheme;
    final query = _agendaSearchCtrl.text.trim().toLowerCase();
    final searched = query.isEmpty
        ? filtered
        : filtered.where((e) {
            return e.name.toLowerCase().contains(query) ||
                e.place.toLowerCase().contains(query) ||
                e.descHtml.toLowerCase().contains(query);
          }).toList();

    final upcoming = _upcomingEvents(searched);
    final upcomingIds = upcoming.map((u) => u.event.id).toSet();
    final past = searched
        .where((e) => !e.isBirthday && !upcomingIds.contains(e.id))
        .toList()
      ..sort((a, b) => b.startTime.compareTo(a.startTime));

    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 840),
        child: Column(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(14, 12, 14, 6),
              child: TextField(
                controller: _agendaSearchCtrl,
                onChanged: (_) => setState(() {}),
                decoration: InputDecoration(
                  hintText: context.tr(
                    'Events & Geburtstage durchsuchen…',
                    'Search events & birthdays…',
                  ),
                  prefixIcon: const Icon(Icons.search_rounded, size: 19),
                  suffixIcon: query.isNotEmpty
                      ? IconButton(
                          icon: const Icon(Icons.close_rounded, size: 17),
                          onPressed: () {
                            _agendaSearchCtrl.clear();
                            setState(() {});
                          },
                        )
                      : null,
                  isDense: true,
                ),
              ),
            ),
            Expanded(
              child: (upcoming.isEmpty && past.isEmpty)
                  ? Center(
                      child: Text(
                        context.tr('Keine Events gefunden.', 'No events found.'),
                        style: TextStyle(color: cs.onSurfaceVariant),
                      ),
                    )
                  : ListView(
                      padding: const EdgeInsets.fromLTRB(14, 6, 14, 24),
                      children: [
                        if (upcoming.isNotEmpty) ...[
                          Padding(
                            padding: const EdgeInsets.symmetric(vertical: 8),
                            child: Text(
                              context.tr(
                                'Anstehend (${upcoming.length})',
                                'Upcoming (${upcoming.length})',
                              ),
                              style: Theme.of(context).textTheme.titleSmall?.copyWith(
                                    fontWeight: FontWeight.w800,
                                    color: cs.primary,
                                  ),
                            ),
                          ),
                          for (final item in upcoming)
                            Padding(
                              padding: const EdgeInsets.only(bottom: 10),
                              child: _EventCard(
                                event: item.event,
                                countdownText: _countdownLabel(context, item.daysUntil),
                                onExportIcs: () => _exportEventIcs(item.event),
                                onDelete: _canDeleteEvent(item.event)
                                    ? () => _confirmAndDeleteEvent(item.event)
                                    : null,
                              ),
                            ),
                        ],
                        if (past.isNotEmpty) ...[
                          Padding(
                            padding: const EdgeInsets.fromLTRB(0, 14, 0, 8),
                            child: Text(
                              context.tr('Vergangen (${past.length})', 'Past (${past.length})'),
                              style: Theme.of(context).textTheme.titleSmall?.copyWith(
                                    fontWeight: FontWeight.w800,
                                    color: cs.onSurfaceVariant,
                                  ),
                            ),
                          ),
                          for (final ev in past)
                            Padding(
                              padding: const EdgeInsets.only(bottom: 10),
                              child: Opacity(
                                opacity: 0.78,
                                child: _EventCard(
                                  event: ev,
                                  onExportIcs: () => _exportEventIcs(ev),
                                  onDelete: _canDeleteEvent(ev)
                                      ? () => _confirmAndDeleteEvent(ev)
                                      : null,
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
}

class _EventCard extends StatelessWidget {
  const _EventCard({
    required this.event,
    this.countdownText,
    this.onExportIcs,
    this.onDelete,
  });

  final FriendicaEvent event;
  final String? countdownText;
  final VoidCallback? onExportIcs;
  final VoidCallback? onDelete;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final badgeColor = event.isBirthday ? const Color(0xFFEC4899) : cs.primary;
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                CircleAvatar(
                  backgroundColor: badgeColor.withValues(alpha: 0.15),
                  child: Icon(
                    event.isBirthday ? Icons.cake_rounded : Icons.event_rounded,
                    color: badgeColor,
                    size: 20,
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Expanded(
                            child: Text(
                              event.name,
                              style: const TextStyle(fontWeight: FontWeight.w700, fontSize: 14.5),
                            ),
                          ),
                          if (countdownText != null) ...[
                            const SizedBox(width: 6),
                            Container(
                              padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                              decoration: BoxDecoration(
                                color: badgeColor.withValues(alpha: 0.14),
                                borderRadius: BorderRadius.circular(8),
                              ),
                              child: Text(
                                countdownText!,
                                style: TextStyle(
                                  fontSize: 10.5,
                                  fontWeight: FontWeight.w700,
                                  color: badgeColor,
                                ),
                              ),
                            ),
                          ],
                        ],
                      ),
                      Text(
                        event.isBirthday
                            ? context.tr(
                                'Jährlich am ${DateFormat('dd.MM.').format(event.startTime.toLocal())}',
                                'Yearly on ${DateFormat('dd.MM.').format(event.startTime.toLocal())}',
                              )
                            : DateFormat('dd.MM.yyyy HH:mm').format(event.startTime.toLocal()) +
                                (event.endTime != null
                                    ? ' – ${DateFormat('dd.MM.yyyy HH:mm').format(event.endTime!.toLocal())}'
                                    : ''),
                        style: Theme.of(context)
                            .textTheme
                            .bodySmall
                            ?.copyWith(color: cs.onSurfaceVariant),
                      ),
                      if (event.place.isNotEmpty)
                        Text(
                          context.tr('Ort: ${event.place}', 'Location: ${event.place}'),
                          style: Theme.of(context)
                              .textTheme
                              .bodySmall
                              ?.copyWith(color: cs.primary, fontWeight: FontWeight.w600),
                        ),
                    ],
                  ),
                ),
                if (onExportIcs != null)
                  IconButton(
                    tooltip: context.tr('Als .ics exportieren', 'Export as .ics'),
                    visualDensity: VisualDensity.compact,
                    icon: const Icon(Icons.download_outlined, size: 19),
                    onPressed: onExportIcs,
                  ),
                if (onDelete != null)
                  IconButton(
                    tooltip: context.tr('Event löschen', 'Delete event'),
                    visualDensity: VisualDensity.compact,
                    icon: const Icon(Icons.delete_outline, size: 19),
                    onPressed: onDelete,
                  ),
              ],
            ),
            if (event.descHtml.trim().isNotEmpty) ...[
              const SizedBox(height: 8),
              FriendicaHtmlBody(html: event.descHtml),
            ],
            if (!event.isBirthday && event.uri.trim().isNotEmpty)
              EventRsvpBar.forEvent(
                key: ValueKey('ev_rsvp_${event.id}_${event.uri}'),
                eventUri: event.uri,
              ),
          ],
        ),
      ),
    );
  }
}
