import 'dart:async';

import 'package:flutter/material.dart';

import 'catalog.dart';
import 'main.dart' show SheetTitle, store;
import 'schedule.dart';
import 'theme.dart';

/// 20:26 or 8:26 PM, as the device is set.
String clockTime(BuildContext context, DateTime wall) =>
    MaterialLocalizations.of(context).formatTimeOfDay(TimeOfDay.fromDateTime(wall), alwaysUse24HourFormat: MediaQuery.alwaysUse24HourFormatOf(context));

/// Rebuilds [builder] with the programme on air on [c] now; null while that isn't known, or
/// when the channel has no schedule.
class OnNow extends StatefulWidget {
  final Channel c;
  final StreamSource? stream; // the one playing, else the one [c] would start with
  final Widget Function(BuildContext context, Programme? now) builder;
  const OnNow(this.c, {super.key, this.stream, required this.builder});
  @override
  State<OnNow> createState() => _OnNowState();
}

class _OnNowState extends State<OnNow> {
  List<Programme> _programmes = const [];
  DateTime _asked = DateTime.now();
  late final Timer _tick = Timer.periodic(const Duration(seconds: 30), (_) {
    if (_programmes.isNotEmpty) setState(() {});
    // the listings ran out (a TV left on for days) or couldn't be had: ask again now and then.
    // The store answers from the device unless there is something newer to fetch.
    if (DateTime.now().difference(_asked) > Duration(minutes: _now == null ? 10 : 60)) _load();
  });

  Programme? get _now => nowNext(_programmes, DateTime.now().toUtc()).now;

  @override
  void initState() {
    super.initState();
    _tick; // start ticking
    _load();
  }

  @override
  void didUpdateWidget(OnNow old) {
    super.didUpdateWidget(old);
    if (old.c.id == widget.c.id && old.stream?.url == widget.stream?.url) return;
    _programmes = const [];
    _load();
  }

  Future<void> _load() async {
    _asked = DateTime.now();
    final id = widget.c.id, url = widget.stream?.url;
    final data = await schedules.load(widget.c, widget.stream);
    if (mounted && widget.c.id == id && widget.stream?.url == url && data.programmes.isNotEmpty) setState(() => _programmes = data.programmes);
  }

  @override
  void dispose() {
    _tick.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.builder(context, _now);
}

/// The channel's schedule: "Schedule" header with the time-zone choice, then the
/// programmes from now on, grouped by day, the live one highlighted. On wide screens
/// it fills the side panel and scrolls by itself ([embedded] false); in portrait it is
/// part of the page's scroll. Says so when the channel has no schedule.
/// Updates every 30 s, only while the watch page is open.
class SchedulePanel extends StatefulWidget {
  final Channel c;
  final bool embedded;
  final bool compact; // phone held sideways: no card, smaller type, icon-only time-zone button
  final StreamSource? stream; // the one playing: versions of a channel can have their own schedules
  const SchedulePanel(this.c, {super.key, this.stream, this.embedded = false, this.compact = false});
  @override
  State<SchedulePanel> createState() => _SchedulePanelState();
}

class _SchedulePanelState extends State<SchedulePanel> {
  late Future<ScheduleData> _schedule = _load();
  Future<ScheduleData> _load() => schedules.load(widget.c, widget.stream);
  late final Timer _tick = Timer.periodic(const Duration(seconds: 30), (_) => setState(() {}));

  @override
  void initState() {
    super.initState();
    _tick; // start ticking
  }

  @override
  void didUpdateWidget(SchedulePanel old) {
    super.didUpdateWidget(old);
    if (old.c.id != widget.c.id || old.stream?.url != widget.stream?.url) _schedule = _load();
  }

  @override
  void dispose() {
    _tick.cancel();
    super.dispose();
  }

  Map<String, int> get _offsets => store.catalog.value?.timezoneOffsets ?? const {};

  /// (offset in minutes or null for device time, label for the button)
  // ponytail: iptv-org's timezones.json has fixed offsets (no daylight saving), so "channel's
  // time" can be 1 h off in DST zones in summer; use the `timezone` package (IANA rules) if that matters.
  (int?, String) _zone() {
    final z = scheduleZone;
    if (z == 'channel' && widget.c.timezone != null && _offsets.containsKey(widget.c.timezone)) {
      return (_offsets[widget.c.timezone], "Channel's time (${_city(widget.c.timezone!)})");
    }
    if (z != 'local' && z != 'channel' && _offsets.containsKey(z)) return (_offsets[z], _city(z));
    return (null, 'My time');
  }

  String _time(BuildContext context, DateTime utc, int? off) => clockTime(context, wallClock(utc, off));

  String _day(BuildContext context, DateTime wall, DateTime today) {
    final d = DateTime(wall.year, wall.month, wall.day);
    final diff = d.difference(DateTime(today.year, today.month, today.day)).inDays;
    if (diff == 0) return 'Today';
    if (diff == 1) return 'Tomorrow';
    return MaterialLocalizations.of(context).formatMediumDate(d);
  }

  @override
  Widget build(BuildContext context) {
    return FutureBuilder<ScheduleData>(
      future: _schedule,
      builder: (context, snap) {
        final now = DateTime.now().toUtc();
        final data = snap.data ?? ScheduleData.empty;
        final upcoming = data.programmes.where((p) => p.stop.isAfter(now)).toList();
        final (off, label) = _zone();
        final channelOff = widget.c.timezone == null ? null : _offsets[widget.c.timezone];
        final deviceOff = DateTime.now().timeZoneOffset.inMinutes;

        Future<void> pickZone() async {
          final pick = await showModalBottomSheet<String>(
            context: context,
            isScrollControlled: true,
            showDragHandle: true,
            builder: (_) => _ZoneSheet(channelZone: widget.c.timezone, offsets: _offsets),
          );
          if (pick != null) setState(() => scheduleZone = pick);
        }

        final compact = widget.compact;
        final edge = compact ? 12.0 : 16.0;
        final header = Padding(
          padding: compact ? const EdgeInsets.fromLTRB(12, 4, 4, 0) : const EdgeInsets.fromLTRB(16, 8, 4, 0),
          child: Row(
            children: [
              // the title keeps its width; on narrow panels the time-zone button shortens instead
              Text('Schedule', style: sectionTitle.copyWith(fontSize: compact ? 14 : null)),
              const SizedBox(width: 8),
              const Spacer(),
              // listings exist in several languages: let the viewer pick (remembered on the device)
              if (data.langs.length > 1)
                PopupMenuButton<String>(
                  tooltip: 'Schedule language',
                  initialValue: data.lang,
                  onSelected: (lang) => setState(() {
                    scheduleLang = lang;
                    _schedule = _load();
                  }),
                  itemBuilder: (_) => [for (final l in data.langs) PopupMenuItem(value: l, child: Text(languageName(l)))],
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 8),
                    child: compact
                        ? const Icon(Icons.translate, size: 18, color: text2)
                        : Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Text(languageName(data.lang ?? data.langs.first), style: meta.copyWith(fontWeight: FontWeight.w500)),
                              const SizedBox(width: 4),
                              const Icon(Icons.expand_more, size: 16, color: text3),
                            ],
                          ),
                  ),
                ),
              if (upcoming.isNotEmpty && compact)
                IconButton(visualDensity: VisualDensity.compact, iconSize: 18, color: text2, tooltip: 'Times: $label', icon: const Icon(Icons.schedule), onPressed: pickZone)
              else if (upcoming.isNotEmpty)
                Flexible(
                  flex: 100,
                  child: TextButton(
                    onPressed: pickZone,
                    child: Text('Times: $label', overflow: TextOverflow.ellipsis),
                  ),
                ),
            ],
          ),
        );

        final Widget body;
        if (snap.connectionState != ConnectionState.done) {
          body = const Padding(
            padding: EdgeInsets.all(24),
            child: Center(
              child: SizedBox(width: 120, child: LinearProgressIndicator()),
            ),
          );
        } else if (upcoming.isEmpty) {
          body = const _NoSchedule();
        } else {
          final today = wallClock(now, off);
          final rows = <Widget>[
            if (channelOff != null && channelOff != deviceOff && off != channelOff)
              Padding(
                padding: EdgeInsets.fromLTRB(edge, 0, edge, 4),
                child: Text(
                  "It's ${_time(context, now, channelOff)} in ${_city(widget.c.timezone!)}",
                  style: const TextStyle(fontSize: 12, color: text2),
                ),
              ),
          ];
          String? lastDay;
          for (final p in upcoming) {
            final day = _day(context, wallClock(p.start.isBefore(now) ? now : p.start, off), today);
            if (day != lastDay) {
              lastDay = day;
              rows.add(
                Padding(
                  padding: EdgeInsets.fromLTRB(edge, 12, edge, 8),
                  child: Text(day, style: meta.copyWith(fontWeight: FontWeight.w500)),
                ),
              );
            }
            rows.add(
              _ProgrammeRow(compact: compact, p, live: !p.start.isAfter(now), start: _time(context, p.start, off), stop: _time(context, p.stop, off), now: now),
            );
          }
          body = widget.embedded
              ? Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: rows)
              : Expanded(
                  child: ListView(padding: const EdgeInsets.only(bottom: 16), children: rows),
                );
        }

        // in the side panel everything below the header scrolls, so a short panel never overflows
        // and without a schedule the panel is only as tall as its two lines
        final content = widget.embedded || body is Expanded ? body : Flexible(child: SingleChildScrollView(child: body));
        return Container(
          decoration: compact ? null : BoxDecoration(color: card, borderRadius: BorderRadius.circular(radiusM), border: Border.all(color: hairline)),
          clipBehavior: compact ? Clip.none : Clip.antiAlias, // nothing to clip without the card
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [header, content],
          ),
        );
      },
    );
  }
}

class _NoSchedule extends StatelessWidget {
  const _NoSchedule();
  @override
  Widget build(BuildContext context) => const Padding(
    padding: EdgeInsets.fromLTRB(16, 4, 16, 24),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text('No schedule available', style: TextStyle(fontSize: 14)),
        SizedBox(height: 4),
        Text('No listings site we read covers this channel yet', style: meta),
      ],
    ),
  );
}

String _duration(Duration d) {
  final h = d.inHours, m = d.inMinutes % 60;
  if (h == 0 && m == 0) return '<1m'; // promos and idents
  return h == 0 ? '${m}m' : (m == 0 ? '${h}h' : '${h}h ${m}m');
}

/// One programme: time, title, length. The one on air gets the tally light, a
/// progress bar and the time left.
class _ProgrammeRow extends StatelessWidget {
  final Programme p;
  final bool live;
  final String start, stop;
  final DateTime now;
  final bool compact;
  const _ProgrammeRow(this.p, {required this.live, required this.start, required this.stop, required this.now, this.compact = false});

  @override
  Widget build(BuildContext context) {
    final k = compact ? 0.88 : 1.0; // smaller type on a phone held sideways
    final figures = TextStyle(fontSize: 13 * k, color: text2, fontFeatures: tabular);
    if (!live) {
      return Padding(
        padding: EdgeInsets.symmetric(horizontal: compact ? 12 : 16, vertical: compact ? 4 : 8),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.baseline,
          textBaseline: TextBaseline.alphabetic,
          children: [
            SizedBox(width: compact ? 60 : 72, child: Text(start, style: figures)),
            Expanded(
              child: Text(
                p.title,
                style: TextStyle(fontSize: 14 * k),
                maxLines: compact ? 1 : 2,
                overflow: TextOverflow.ellipsis,
              ),
            ),
            const SizedBox(width: 8),
            Text(_duration(p.stop.difference(p.start)), style: figures.copyWith(color: text3)),
          ],
        ),
      );
    }
    // the box sticks out so that its text lines up with the rows below
    final gap = compact ? 4.0 : 8.0;
    return Container(
      margin: EdgeInsets.fromLTRB(gap, 0, gap, 8),
      padding: const EdgeInsets.all(8),
      decoration: BoxDecoration(color: raised, borderRadius: BorderRadius.circular(radiusS)),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Semantics(label: 'Live', child: const Tally()),
              const SizedBox(width: 8),
              Expanded(child: Text('$start – $stop', style: figures)),
              Text('${_duration(p.stop.difference(now))} left', style: figures),
            ],
          ),
          const SizedBox(height: 4),
          Text(
            p.title,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(fontSize: 16 * k, fontWeight: FontWeight.w600),
          ),
          const SizedBox(height: 8),
          AirProgress(p.progressAt(now)),
        ],
      ),
    );
  }
}

String _city(String zone) => zone.split('/').last.replaceAll('_', ' ');

String _utc(int minutes) {
  final sign = minutes < 0 ? '−' : '+';
  final m = minutes.abs();
  return 'UTC$sign${(m ~/ 60).toString().padLeft(2, '0')}:${(m % 60).toString().padLeft(2, '0')}';
}

class _ZoneSheet extends StatefulWidget {
  final String? channelZone;
  final Map<String, int> offsets;
  const _ZoneSheet({required this.channelZone, required this.offsets});
  @override
  State<_ZoneSheet> createState() => _ZoneSheetState();
}

class _ZoneSheetState extends State<_ZoneSheet> {
  String _q = '';

  @override
  Widget build(BuildContext context) {
    final q = _q.toLowerCase();
    final zones = widget.offsets.entries.where((e) => e.key.toLowerCase().replaceAll('_', ' ').contains(q)).toList()
      ..sort((a, b) => a.value != b.value ? a.value - b.value : a.key.compareTo(b.key));
    return SizedBox(
      height: MediaQuery.sizeOf(context).height * 0.75,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const SheetTitle('Show schedule times in'),
          ListTile(
            leading: const Icon(Icons.phone_android),
            title: const Text('My time'),
            subtitle: Text('This device (${DateTime.now().timeZoneName})'),
            onTap: () => Navigator.pop(context, 'local'),
          ),
          if (widget.channelZone != null && widget.offsets.containsKey(widget.channelZone))
            ListTile(
              leading: const Icon(Icons.live_tv),
              title: const Text("Channel's time"),
              subtitle: Text('${_city(widget.channelZone!)} · ${_utc(widget.offsets[widget.channelZone]!)}'),
              onTap: () => Navigator.pop(context, 'channel'),
            ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
            child: TextField(
              decoration: const InputDecoration(hintText: 'Find a city or zone', prefixIcon: Icon(Icons.search, size: 20)),
              onChanged: (v) => setState(() => _q = v),
            ),
          ),
          Expanded(
            child: ListView.builder(
              itemCount: zones.length,
              itemBuilder: (_, i) => ListTile(
                dense: true,
                title: Text(_city(zones[i].key)),
                subtitle: Text(zones[i].key),
                trailing: Text(_utc(zones[i].value), style: meta.copyWith(fontFeatures: tabular)),
                onTap: () => Navigator.pop(context, zones[i].key),
              ),
            ),
          ),
        ],
      ),
    );
  }
}
