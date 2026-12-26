import 'dart:async';
import 'dart:math';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'catalog.dart';
import 'failover.dart' show orderSources;
import 'layout.dart';
import 'main.dart' show LogoTile, Message, SettingsButton, saved;
import 'platform.dart' show isTv;
import 'player.dart' show openChannel;
import 'schedule.dart';
import 'schedule_view.dart' show clockTime;
import 'settings.dart' show recent, recentlyFailed;
import 'theme.dart';

/// The channels one choice at the top of the guide shows.
typedef GuideList = ({String title, List<Channel> channels});

/// My List and Recently watched with everything in them, then the channels whose schedule is known
/// to be the stream's own, by category, biggest first; what is in [language] leads. [exact] has
/// the channels matched by a stream's id and their language: they count when the stream they would
/// start with ([failed] ones go last) is such a one.
List<GuideList> guideLists(Catalog cat, {required Set<String> saved, required List<String> recent, required Map<String, String> exact, String? language, Set<String> failed = const {}}) {
  final byCategory = <String, List<Channel>>{};
  final known = [for (final c in cat.channels) if (exact.containsKey(c.id) && c.streams.isNotEmpty && streamKeys(c.streams[orderSources(c.streams, failed).first]).first.startsWith('plu-')) c];
  for (final c in [...known.where((c) => exact[c.id] == language), ...known.where((c) => exact[c.id] != language)]) {
    for (final k in c.categories) {
      (byCategory[k] ??= []).add(c);
    }
  }
  final categories = byCategory.entries.where((e) => e.value.length >= 3).toList()
    ..sort((a, b) => b.value.length != a.value.length ? b.value.length - a.value.length : a.key.compareTo(b.key));
  return [
    for (final (title, channels) in [
      ('My List', [for (final c in cat.channels) if (saved.contains(c.key)) c]),
      ('Recently watched', [for (final k in recent) ?cat.byKey[k]]),
    ])
      if (channels.isNotEmpty) (title: title, channels: channels),
    for (final e in categories) (title: e.key, channels: e.value),
  ];
}

/// The programme the guide's cursor is on: the one on at [at], else the first after it.
Programme? programmeAt(List<Programme> ps, DateTime at) => ps.where((p) => p.stop.isAfter(at)).firstOrNull;

/// What's on across channels: a grid of channels by time, or on phones a list with now and next.
class GuideScreen extends StatefulWidget {
  final Catalog cat;
  final bool active; // this tab is on screen
  final VoidCallback onDiscover;
  const GuideScreen(this.cat, {super.key, this.active = true, required this.onDiscover});
  @override
  State<GuideScreen> createState() => _GuideScreenState();
}

class _GuideScreenState extends State<GuideScreen> {
  Map<String, String>? _exact; // null while it loads
  String? _list;
  List<GuideList>? _lists; // worked out again when something they come from changes
  final _programmes = <String, List<Programme>>{}; // by channel key, once known
  final _asked = <String, DateTime>{};
  late final Timer _tick;

  @override
  void initState() {
    super.initState();
    saved.addListener(_changed);
    recent.addListener(_changed);
    _findExact();
    _tick = Timer.periodic(const Duration(seconds: 30), (_) {
      if (!widget.active || !mounted) return;
      setState(() => _lists = null);
      _findExact(); // the store has it, and looks for a newer one now and then
    });
  }

  @override
  void didUpdateWidget(GuideScreen old) {
    super.didUpdateWidget(old);
    if (old.cat != widget.cat) _lists = null;
    if (widget.active && !old.active) {
      _lists = null;
      _findExact();
    }
  }

  void _changed() => setState(() => _lists = null);

  @override
  void dispose() {
    saved.removeListener(_changed);
    recent.removeListener(_changed);
    _tick.cancel();
    super.dispose();
  }

  Future<void> _findExact() async {
    final ids = (await schedules.index()).exact;
    if (!mounted || identical(ids, _exact)) return;
    setState(() {
      _exact = ids;
      _lists = null;
    });
  }

  /// [c]'s programmes, or null while they load. Called for the rows on screen only; asks the
  /// store again now and then, which answers from the device unless there is something newer.
  List<Programme>? _of(Channel c) {
    final asked = _asked[c.key];
    if (asked == null || DateTime.now().difference(asked) > const Duration(minutes: 10)) {
      _asked[c.key] = DateTime.now();
      schedules.load(c).then((d) => d.programmes, onError: (_) => const <Programme>[]).then((ps) {
        if (mounted) setState(() => _programmes[c.key] = ps);
      });
    }
    return _programmes[c.key];
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    body: SafeArea(
      bottom: false,
      child: Builder(
        builder: (context) {
          final lists = _lists ??= guideLists(widget.cat, saved: saved.value, recent: recent.value, exact: _exact ?? const {}, language: scheduleLang ?? Localizations.localeOf(context).languageCode, failed: recentlyFailed());
          if (lists.isEmpty) {
            if (_exact == null) return const Center(child: SizedBox(width: 160, child: LinearProgressIndicator()));
            return Message(
              title: 'Nothing in the guide yet',
              detail: 'Save or watch a channel and its schedule shows up here',
              action: FilledButton(onPressed: widget.onDiscover, child: const Text('Browse channels')),
            );
          }
          final list = lists.where((l) => l.title == _list).firstOrNull ?? lists.first;
          final size = MediaQuery.sizeOf(context);
          final body = useRail(size)
              ? GuideGrid(list.channels, key: ValueKey(list.title), programmes: _of)
              : _NowNextList(list.channels, key: ValueKey(list.title), programmes: _of);
          return Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              _header(size, lists, list),
              Expanded(child: body),
            ],
          );
        },
      ),
    ),
  );

  Widget _header(Size size, List<GuideList> lists, GuideList chosen) {
    final edge = pageEdge(size);
    final chips = SizedBox(
      height: 48,
      child: ListView(
        scrollDirection: Axis.horizontal,
        padding: EdgeInsets.symmetric(horizontal: useRail(size) ? 16 : edge),
        children: [
          for (final l in lists)
            Padding(
              padding: const EdgeInsets.only(right: 8),
              child: Center(
                child: ChoiceChip(label: Text(l.title), selected: l.title == chosen.title, onSelected: (_) => setState(() => _list = l.title)),
              ),
            ),
        ],
      ),
    );
    const title = Text('Guide', style: pageTitle);
    if (useRail(size)) {
      return Padding(
        padding: EdgeInsets.fromLTRB(edge, 12, 0, 4),
        child: Row(children: [title, Expanded(child: chips)]),
      );
    }
    return Column(
      children: [
        Padding(
          padding: EdgeInsets.fromLTRB(edge, 8, 4, 0),
          child: const Row(children: [Expanded(child: title), SettingsButton()]),
        ),
        chips,
      ],
    );
  }
}

String _clock(BuildContext context, DateTime utc) =>
    clockTime(context, utc.toLocal());

/// Phones: a grid would be too cramped, so each channel shows what's on and what's next.
class _NowNextList extends StatelessWidget {
  final List<Channel> channels;
  final List<Programme>? Function(Channel) programmes;
  const _NowNextList(this.channels, {super.key, required this.programmes});

  @override
  Widget build(BuildContext context) => ListView.separated(
    padding: const EdgeInsets.only(top: 4, bottom: 24),
    itemCount: channels.length,
    separatorBuilder: (_, _) => const Divider(indent: 16, endIndent: 16),
    itemBuilder: (context, i) {
      final c = channels[i], ps = programmes(c);
      final t = DateTime.now().toUtc();
      final (:now, :next, later: _) = nowNext(ps ?? const [], t);
      return MergeSemantics(
        child: InkWell(
          onTap: () {
            final box = context.findRenderObject() as RenderBox?;
            openChannel(c, from: box == null ? null : box.localToGlobal(Offset.zero) & box.size, among: channels);
          },
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
            child: Row(
              children: [
                ClipRRect(borderRadius: BorderRadius.circular(radiusS), child: SizedBox(width: 88, height: 52, child: LogoTile(c, pad: 8))),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      if (now != null) Text(c.name, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 12, color: text2)), // a logo alone doesn't tell everyone
                      Text(
                        now?.title ?? c.name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w500, color: text),
                      ),
                      if (now != null) Padding(padding: const EdgeInsets.symmetric(vertical: 6), child: AirProgress(now.progressAt(t))) else const SizedBox(height: 2),
                      Text(
                        next != null ? '${_clock(context, next.start)}  ${next.title}' : (ps == null ? ' ' : (now == null ? 'No schedule' : c.name)),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: meta.copyWith(fontFeatures: tabular),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      );
    },
  );
}

const _tileWidth = 136.0, _perMinute = 6.0, _hours = 24;

/// Channels down the side, time across the top. One focus stop with its own cursor: arrows go
/// from programme to programme, Select watches; leaving at the top or the left edge moves the
/// focus on to the choices above or the side rail.
class GuideGrid extends StatefulWidget {
  final List<Channel> channels;
  final List<Programme>? Function(Channel) programmes; // null while they load
  const GuideGrid(this.channels, {super.key, required this.programmes});
  @override
  State<GuideGrid> createState() => _GuideGridState();
}

class _GuideGridState extends State<GuideGrid> {
  final _x = ScrollController(), _y = ScrollController();
  late DateTime _from = _halfHour(DateTime.now().toUtc()); // the grid's left edge
  int _row = 0;
  DateTime? _at; // the cursor's time; null follows the clock
  bool _focused = false;
  double _lane = 0, _rowHeight = 60; // as last laid out

  static DateTime _halfHour(DateTime t) => DateTime.utc(t.year, t.month, t.day, t.hour, t.minute < 30 ? 0 : 30);

  DateTime get _now => DateTime.now().toUtc();
  double _px(DateTime t) => t.difference(_from).inSeconds / 60 * _perMinute;
  double get _offset => _x.hasClients ? _x.offset : 0;

  Channel get _channel => widget.channels[min(_row, widget.channels.length - 1)];
  Programme? _selectedIn(Channel c) => programmeAt(widget.programmes(c) ?? const [], _at == null || _at!.isBefore(_now) ? _now : _at!);

  @override
  void didUpdateWidget(GuideGrid old) {
    super.didUpdateWidget(old);
    if (_row >= widget.channels.length) _row = max(0, widget.channels.length - 1); // removed from My List meanwhile
    // left open for a while: drop the hours that are over, keeping what is on screen in place
    final from = _halfHour(_now);
    if (from.difference(_from) >= const Duration(hours: 1)) {
      final moved = _px(from);
      _from = from;
      if (_x.hasClients) _x.jumpTo(max(0, _x.offset - moved));
    }
  }

  @override
  void dispose() {
    _x.dispose();
    _y.dispose();
    super.dispose();
  }

  void _scroll(ScrollController c, double to) {
    if (!c.hasClients) return;
    final target = to.clamp(0.0, c.position.maxScrollExtent);
    if (MediaQuery.disableAnimationsOf(context)) return c.jumpTo(target);
    c.animateTo(target, duration: Durations.short4, curve: Easing.standard);
  }

  void _select(int row, DateTime? at) {
    setState(() {
      _row = row;
      _at = at;
    });
    final top = row * _rowHeight;
    if (_y.hasClients) {
      final view = _y.position.viewportDimension;
      if (top < _y.offset) _scroll(_y, top);
      if (top + _rowHeight > _y.offset + view) _scroll(_y, top + _rowHeight - view);
    }
    final p = _selectedIn(_channel);
    if (p == null) return;
    final left = max(0.0, _px(p.start)), right = min(_px(p.stop), left + _lane / 2);
    if (left < _offset || right > _offset + _lane) _scroll(_x, left - (left < _offset ? 0 : _lane / 3));
  }

  void _open(Channel c, [Rect? from]) => openChannel(c, from: from, among: widget.channels);

  KeyEventResult _onKey(FocusNode _, KeyEvent e) {
    if (e is KeyUpEvent) return KeyEventResult.ignored;
    final p = _selectedIn(_channel);
    switch (e.logicalKey) {
      case LogicalKeyboardKey.arrowDown when _row + 1 < widget.channels.length:
        _select(_row + 1, _at);
      case LogicalKeyboardKey.arrowUp when _row > 0:
        _select(_row - 1, _at);
      case LogicalKeyboardKey.arrowRight:
        final next = p == null ? null : programmeAt(widget.programmes(_channel) ?? const [], p.stop);
        if (next != null && _px(next.start) < _hours * 60 * _perMinute) _select(_row, next.start);
      case LogicalKeyboardKey.arrowLeft when p != null && p.start.isAfter(_now):
        final before = widget.programmes(_channel)!.where((q) => q.start.isBefore(p.start) && q.stop.isAfter(_now)).lastOrNull;
        if (before == null) return KeyEventResult.ignored;
        _select(_row, before.start.isAfter(_now) ? before.start : null);
      case LogicalKeyboardKey.select || LogicalKeyboardKey.enter || LogicalKeyboardKey.numpadEnter || LogicalKeyboardKey.gameButtonA:
        if (e is KeyDownEvent) _open(_channel); // not again while it is held
      default:
        return KeyEventResult.ignored;
    }
    return KeyEventResult.handled;
  }

  /// On now: watch it. Later: show its details first, a second tap watches the channel.
  void _tap(BuildContext cell, int row, Programme p) {
    final c = widget.channels[row];
    final again = row == _row && identical(_selectedIn(c), p);
    if (!p.start.isAfter(_now) || again) {
      final box = cell.findRenderObject() as RenderBox?;
      return _open(c, box == null ? null : box.localToGlobal(Offset.zero) & box.size);
    }
    _select(row, p.start);
  }

  @override
  Widget build(BuildContext context) {
    if (widget.channels.isEmpty) return const SizedBox.shrink();
    final size = MediaQuery.sizeOf(context), edge = pageEdge(size);
    final scale = MediaQuery.textScalerOf(context);
    _rowHeight = max(60, scale.scale(14) * 1.4 + scale.scale(12) * 1.4 + 22);
    return Padding(
      padding: EdgeInsets.only(left: edge),
      child: Column(
        children: [
          if (size.height >= 480) Padding(padding: EdgeInsets.only(right: edge, top: 4, bottom: 12), child: _details(context)),
          Expanded(
            child: LayoutBuilder(
              builder: (context, box) {
                _lane = box.maxWidth - _tileWidth;
                return Focus(
                  onFocusChange: (v) => setState(() => _focused = v),
                  onKeyEvent: _onKey,
                  child: Column(
                    children: [
                      _times(context),
                      Expanded(
                        // the rows are as wide as the day but draw only the part in view, so the
                        // channel stays put on the left
                        child: Scrollbar(
                          controller: _x,
                          child: SingleChildScrollView(
                            controller: _x,
                            scrollDirection: Axis.horizontal,
                            child: SizedBox(
                              width: _tileWidth + _hours * 60 * _perMinute,
                              child: ScrollConfiguration(
                                behavior: ScrollConfiguration.of(context).copyWith(scrollbars: false),
                                child: ListView.builder(
                                  controller: _y,
                                  padding: const EdgeInsets.only(bottom: 24),
                                  itemExtent: _rowHeight,
                                  itemCount: widget.channels.length,
                                  itemBuilder: (_, i) => ListenableBuilder(
                                    listenable: _x,
                                    builder: (context, _) => Align(
                                      alignment: Alignment.centerLeft,
                                      child: Transform.translate(
                                        offset: Offset(_offset, 0),
                                        child: SizedBox(width: box.maxWidth, child: _rowOf(context, i)),
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
                );
              },
            ),
          ),
        ],
      ),
    );
  }

  /// What the cursor is on.
  Widget _details(BuildContext context) {
    final c = _channel, p = _selectedIn(c), now = _now;
    final live = p != null && !p.start.isAfter(now);
    final names = [c.name, if (p != null) '${_clock(context, p.start)} – ${_clock(context, p.stop)}'].join(', ');
    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(color: card, borderRadius: BorderRadius.circular(radiusM)),
      child: Row(
        children: [
          ClipRRect(borderRadius: BorderRadius.circular(radiusS), child: SizedBox(width: 100, height: 56, child: LogoTile(c, pad: 8))),
          const SizedBox(width: 16),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(p?.title ?? c.name, maxLines: 1, overflow: TextOverflow.ellipsis, style: sectionTitle),
                const SizedBox(height: 2),
                Text(p == null ? channelLine(c) : names, maxLines: 1, overflow: TextOverflow.ellipsis, style: meta.copyWith(fontFeatures: tabular)),
                const SizedBox(height: 8),
                SizedBox(width: 220, height: 3, child: live ? AirProgress(p.progressAt(now)) : null),
              ],
            ),
          ),
          // a remote watches with Select, without coming up here
          if (!isTv) Padding(padding: const EdgeInsets.only(left: 16), child: FilledButton(onPressed: () => _open(c), child: Text(live || p == null ? 'Watch' : 'Watch channel'))),
        ],
      ),
    );
  }

  String channelLine(Channel c) => widget.programmes(c) == null ? ' ' : 'No schedule for this channel. You can still watch it.';

  Widget _times(BuildContext context) => SizedBox(
    height: MediaQuery.textScalerOf(context).scale(13) * 1.4 + 10,
    child: ListenableBuilder(
      listenable: _x,
      builder: (context, _) {
        final now = _now, nowAt = _px(now) - _offset;
        return Stack(
          clipBehavior: Clip.hardEdge,
          children: [
            // for the mouse; a remote moves with its arrows
            if (!isTv)
              Positioned(
                left: 0,
                top: 0,
                child: ExcludeFocus(
                  child: Row(
                    children: [
                      _timeButton(Icons.chevron_left, 'Earlier', _offset > 0 ? () => _scroll(_x, _offset - _lane * 0.8) : null),
                      _timeButton(Icons.chevron_right, 'Later', () => _scroll(_x, _offset + _lane * 0.8)),
                      if (nowAt < 0)
                        TextButton(
                          style: const ButtonStyle(visualDensity: VisualDensity.compact, padding: WidgetStatePropertyAll(EdgeInsets.symmetric(horizontal: 8)), minimumSize: WidgetStatePropertyAll(Size.zero)),
                          onPressed: () => _scroll(_x, 0),
                          child: const Text('Now'),
                        ),
                    ],
                  ),
                ),
              ),
            for (var k = max(0, (_offset / (30 * _perMinute)).floor()); k <= _hours * 2 && k * 30 * _perMinute < _offset + _lane; k++)
              if (k * 30 * _perMinute >= _offset - 1 && (k * 30 * _perMinute - _offset - nowAt).abs() > 56)
                Positioned(
                  left: _tileWidth + k * 30 * _perMinute - _offset,
                  child: Text(_clock(context, _from.add(Duration(minutes: 30 * k))), style: meta.copyWith(fontFeatures: tabular)),
                ),
            if (nowAt >= 0)
              Positioned(
                left: _tileWidth + nowAt,
                child: FractionalTranslation(
                  translation: Offset(nowAt < 32 ? 0 : -0.5, 0),
                  child: Container(
                    padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
                    decoration: BoxDecoration(color: onAir, borderRadius: BorderRadius.circular(4)),
                    child: Text(
                      _clock(context, now),
                      style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: Colors.white, fontFeatures: tabular),
                    ),
                  ),
                ),
              ),
          ],
        );
      },
    ),
  );

  Widget _timeButton(IconData icon, String tooltip, VoidCallback? onPressed) => IconButton(
    icon: Icon(icon),
    iconSize: 20,
    tooltip: tooltip,
    padding: EdgeInsets.zero,
    constraints: const BoxConstraints.tightFor(width: 32, height: 22),
    style: const ButtonStyle(tapTargetSize: MaterialTapTargetSize.shrinkWrap),
    onPressed: onPressed,
  );

  Widget _rowOf(BuildContext context, int i) {
    final c = widget.channels[i], ps = widget.programmes(c), now = _now;
    final chosen = i == _row ? _selectedIn(c) : null;
    final nowAt = _px(now) - _offset;
    final inView = [
      for (final p in ps ?? const <Programme>[])
        if (p.stop.isAfter(_from) && _px(p.stop) > _offset && _px(p.start) < min(_offset + _lane, _hours * 60 * _perMinute)) p,
    ];
    final empty = ps != null && !ps.any((p) => p.stop.isAfter(now));
    return DecoratedBox(
      decoration: const BoxDecoration(
        border: Border(top: BorderSide(color: hairline)),
      ),
      child: Row(
        children: [
          SizedBox(
            width: _tileWidth,
            height: _rowHeight,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(0, 6, 12, 6),
              child: Semantics(
                button: true,
                label: 'Watch ${c.name}',
                excludeSemantics: true,
                child: Tooltip(
                  message: c.name,
                  child: GestureDetector(
                    onTap: () => _open(c),
                    child: MouseRegion(
                      cursor: SystemMouseCursors.click,
                      child: Container(
                        clipBehavior: Clip.antiAlias,
                        decoration: BoxDecoration(borderRadius: BorderRadius.circular(radiusS)),
                        // a channel without programmes still shows where the cursor is
                        foregroundDecoration: i == _row && chosen == null && _focused
                            ? BoxDecoration(
                                borderRadius: BorderRadius.circular(radiusS),
                                border: Border.all(color: text, width: 2),
                              )
                            : null,
                        child: LogoTile(c, pad: 8),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
          Expanded(
            child: ClipRect(
              child: Stack(
                children: [
                  for (final p in inView) _cell(p, now, chosen: identical(p, chosen)),
                  if (nowAt >= 0 && !empty) Positioned(left: nowAt - 1, top: 0, bottom: 0, width: 2, child: const ColoredBox(color: onAir)),
                  // over the line, so it never cuts through a title
                  for (final p in inView) _label(context, i, p, now),
                  if (empty)
                    const Align(
                      alignment: Alignment.centerLeft,
                      child: Text('No schedule for this channel. You can still watch it.', maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 13, color: text3)),
                    ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _cell(Programme p, DateTime now, {required bool chosen}) => Positioned(
    left: max(_px(p.start), 0) - _offset,
    width: max(1, _px(p.stop) - max(_px(p.start), 0)),
    top: 4,
    bottom: 4,
    child: Padding(
      padding: const EdgeInsets.only(right: 4),
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: !p.stop.isAfter(now) ? null : (p.start.isAfter(now) ? card : hover),
          borderRadius: BorderRadius.circular(radiusS),
          border: chosen ? Border.all(color: _focused ? text : text3, width: _focused ? 2 : 1) : null,
        ),
      ),
    ),
  );

  /// The title and times, kept in view while any of the programme is; the whole cell can be tapped.
  Widget _label(BuildContext context, int row, Programme p, DateTime now) {
    final left = max(max(_px(p.start), 0) - _offset, 0.0);
    final width = _px(p.stop) - _offset - left - 4;
    final on = !p.start.isAfter(now) && p.stop.isAfter(now), over = !p.stop.isAfter(now);
    final times = '${_clock(context, p.start)} – ${_clock(context, p.stop)}';
    return Positioned(
      left: left,
      width: max(1, width),
      top: 4,
      bottom: 4,
      child: Semantics(
        button: true,
        selected: row == _row && identical(_selectedIn(widget.channels[row]), p),
        label: '${widget.channels[row].name}, ${p.title}, $times',
        excludeSemantics: true,
        child: Builder(
          builder: (cell) => MouseRegion(
            cursor: SystemMouseCursors.click,
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: over ? null : () => _tap(cell, row, p),
              child: width < 40
                  ? null // too short to say anything; its details show when it is chosen
                  : Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 10),
                      child: Column(
                        mainAxisAlignment: MainAxisAlignment.center,
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            p.title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(fontSize: 14, height: 1.4, fontWeight: FontWeight.w500, color: over ? text3 : text),
                          ),
                          Text(
                            times,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(fontSize: 12, height: 1.4, color: on ? text2 : text3, fontFeatures: tabular),
                          ),
                        ],
                      ),
                    ),
            ),
          ),
        ),
      ),
    );
  }
}
