// SPDX-License-Identifier: AGPL-3.0-or-later

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';
import 'package:material_ui/material_ui.dart';

import '../../app/theme.dart';
import '../../core/l10n/app_l10n.dart';
import '../../core/models/friendica_models.dart';
import '../../core/state/app_providers.dart';
import '../../shared/responsive_dialog.dart';
import '../timeline/widgets/friendica_html_body.dart';

enum _CalendarMode { month, agenda }

/// Native Friendica Calendar & Events view with interactive Month Grid
/// (including yearly recurring contact birthdays) and Agenda list.
class EventsView extends ConsumerStatefulWidget {
  const EventsView({super.key});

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
  static const _weekdaysDe = ['Mo', 'Di', 'Mi', 'Do', 'Fr', 'Sa', 'So'];
  static const _weekdaysEn = ['Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat', 'Sun'];

  List<FriendicaEvent> _events = [];
  bool _loading = true;
  bool _showBirthdays = true;
  _CalendarMode _mode = _CalendarMode.month;
  String? _error;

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

  Future<void> _load() async {
    final client = ref.read(apiClientProvider);
    if (client == null) return;
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final list = await client.getEvents(count: 300);
      list.sort((a, b) => b.startTime.compareTo(a.startTime));
      if (mounted) setState(() => _events = list);
    } catch (e) {
      if (mounted) setState(() => _error = e.toString());
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  /// Returns all events matching [day]. Birthdays automatically recur every year
  /// on the same month & day!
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
    final isWide = MediaQuery.of(context).size.width >= 900;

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
                          children: [
                            Expanded(
                              flex: 3,
                              child: _buildMonthGridPane(context, filtered),
                            ),
                            const VerticalDivider(width: 1),
                            SizedBox(
                              width: 360,
                              child: _buildDayDetailPane(context, filtered),
                            ),
                          ],
                        )
                      : ListView(
                          children: [
                            SizedBox(
                              height: 430,
                              child: _buildMonthGridPane(context, filtered),
                            ),
                            const Divider(height: 1),
                            _buildDayDetailPane(context, filtered, shrinkWrap: true),
                          ],
                        ),
        ),
      ],
    );
  }

  Widget _buildMonthGridPane(BuildContext context, List<FriendicaEvent> source) {
    final cs = Theme.of(context).colorScheme;
    final monthNames = context.isDe ? _monthNamesDe : _monthNamesEn;
    final weekdays = context.isDe ? _weekdaysDe : _weekdaysEn;
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);

    final firstOfMonth = DateTime(_displayedMonth.year, _displayedMonth.month, 1);
    final daysInMonth = DateTime(_displayedMonth.year, _displayedMonth.month + 1, 0).day;
    final leadingBlanks = (firstOfMonth.weekday - 1) % 7; // Monday = 0
    final totalCells = ((leadingBlanks + daysInMonth + 6) ~/ 7) * 7;

    return Padding(
      padding: const EdgeInsets.all(16),
      child: Column(
        children: [
          // Month Switcher Bar
          Row(
            children: [
              IconButton.filledTonal(
                tooltip: context.tr('Vorheriger Monat', 'Previous month'),
                icon: const Icon(Icons.chevron_left_rounded),
                onPressed: () => setState(() {
                  _displayedMonth = DateTime(_displayedMonth.year, _displayedMonth.month - 1);
                }),
              ),
              const SizedBox(width: 12),
              Text(
                '${monthNames[_displayedMonth.month - 1]} ${_displayedMonth.year}',
                style: Theme.of(context)
                    .textTheme
                    .titleLarge
                    ?.copyWith(fontWeight: FontWeight.w800),
              ),
              const SizedBox(width: 12),
              IconButton.filledTonal(
                tooltip: context.tr('Nächster Monat', 'Next month'),
                icon: const Icon(Icons.chevron_right_rounded),
                onPressed: () => setState(() {
                  _displayedMonth = DateTime(_displayedMonth.year, _displayedMonth.month + 1);
                }),
              ),
              const Spacer(),
              OutlinedButton.icon(
                onPressed: () => setState(() {
                  _displayedMonth = DateTime(today.year, today.month);
                  _selectedDay = today;
                }),
                icon: const Icon(Icons.today_rounded, size: 16),
                label: Text(context.tr('Heute', 'Today')),
              ),
            ],
          ),
          const SizedBox(height: 12),

          // Weekday Headers
          Row(
            children: [
              for (var i = 0; i < weekdays.length; i++)
                Expanded(
                  child: Center(
                    child: Padding(
                      padding: const EdgeInsets.symmetric(vertical: 6),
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

          // Calendar Cells Grid
          Expanded(
            child: GridView.builder(
              gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
                crossAxisCount: 7,
                crossAxisSpacing: 6,
                mainAxisSpacing: 6,
                childAspectRatio: 1.08,
              ),
              itemCount: totalCells,
              itemBuilder: (context, index) {
                final dayNum = index - leadingBlanks + 1;
                if (dayNum < 1 || dayNum > daysInMonth) {
                  return Container(
                    decoration: BoxDecoration(
                      color: cs.surfaceContainerHighest.withValues(alpha: 0.22),
                      borderRadius: BorderRadius.circular(12),
                    ),
                  );
                }

                final cellDate = DateTime(_displayedMonth.year, _displayedMonth.month, dayNum);
                final isToday = cellDate == today;
                final isSelected = cellDate == _selectedDay;
                final dayEvents = _eventsOnDay(cellDate, source);

                return Material(
                  color: isSelected
                      ? cs.primary.withValues(alpha: 0.14)
                      : Theme.of(context).cardTheme.color,
                  borderRadius: BorderRadius.circular(12),
                  child: InkWell(
                    borderRadius: BorderRadius.circular(12),
                    onTap: () => setState(() => _selectedDay = cellDate),
                    child: Container(
                      padding: const EdgeInsets.all(6),
                      decoration: BoxDecoration(
                        borderRadius: BorderRadius.circular(12),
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
                            children: [
                              Container(
                                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                                decoration: isToday
                                    ? BoxDecoration(
                                        color: cs.primary,
                                        borderRadius: BorderRadius.circular(8),
                                      )
                                    : null,
                                child: Text(
                                  '$dayNum',
                                  style: TextStyle(
                                    fontSize: 12,
                                    fontWeight: isToday || isSelected
                                        ? FontWeight.w800
                                        : FontWeight.w600,
                                    color: isToday ? cs.onPrimary : cs.onSurface,
                                  ),
                                ),
                              ),
                              const Spacer(),
                              if (dayEvents.length > 2)
                                Text(
                                  '+${dayEvents.length - 2}',
                                  style: TextStyle(
                                    fontSize: 10,
                                    color: cs.primary,
                                    fontWeight: FontWeight.bold,
                                  ),
                                ),
                            ],
                          ),
                          const SizedBox(height: 3),
                          for (final ev in dayEvents.take(2))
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
                                  fontSize: 10,
                                  fontWeight: FontWeight.w600,
                                  color: ev.isBirthday
                                      ? const Color(0xFFDB2777)
                                      : cs.primary,
                                ),
                              ),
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

    final content = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 16, 16, 10),
          child: Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      DateFormat('dd. MMMM yyyy').format(_selectedDay),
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
            padding: const EdgeInsets.all(24),
            child: Center(
              child: Column(
                children: [
                  Icon(Icons.event_available_outlined, size: 38, color: cs.onSurfaceVariant),
                  const SizedBox(height: 8),
                  Text(
                    context.tr(
                      'Kein Termin am ${DateFormat('dd.MM.yyyy').format(_selectedDay)}.',
                      'No events on ${DateFormat('dd.MM.yyyy').format(_selectedDay)}.',
                    ),
                    style: TextStyle(color: cs.onSurfaceVariant),
                  ),
                ],
              ),
            ),
          )
        else
          for (final ev in dayEvents)
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 10, 12, 0),
              child: _EventCard(
                event: ev,
                onDelete: ev.isBirthday
                    ? null
                    : () async {
                        final client = ref.read(apiClientProvider);
                        if (client == null) return;
                        await client.deleteEvent(ev.id);
                        _load();
                      },
              ),
            ),
      ],
    );

    if (shrinkWrap) return content;
    return SingleChildScrollView(child: content);
  }

  Widget _buildAgendaView(BuildContext context, List<FriendicaEvent> filtered) {
    if (filtered.isEmpty) {
      return Center(child: Text(context.tr('Keine Events gefunden.', 'No events found.')));
    }
    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 840),
        child: ListView.builder(
          padding: const EdgeInsets.all(14),
          itemCount: filtered.length,
          itemBuilder: (context, i) {
            final ev = filtered[i];
            return Padding(
              padding: const EdgeInsets.only(bottom: 10),
              child: _EventCard(
                event: ev,
                onDelete: ev.isBirthday
                    ? null
                    : () async {
                        final client = ref.read(apiClientProvider);
                        if (client == null) return;
                        await client.deleteEvent(ev.id);
                        _load();
                      },
              ),
            );
          },
        ),
      ),
    );
  }
}

class _EventCard extends StatelessWidget {
  const _EventCard({required this.event, this.onDelete});
  final FriendicaEvent event;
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
                      Text(
                        event.name,
                        style: const TextStyle(fontWeight: FontWeight.w700, fontSize: 14.5),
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
                if (onDelete != null)
                  IconButton(
                    tooltip: context.tr('Event löschen', 'Delete event'),
                    icon: const Icon(Icons.delete_outline, size: 19),
                    onPressed: onDelete,
                  ),
              ],
            ),
            if (event.descHtml.trim().isNotEmpty) ...[
              const SizedBox(height: 8),
              FriendicaHtmlBody(html: event.descHtml),
            ],
          ],
        ),
      ),
    );
  }
}
