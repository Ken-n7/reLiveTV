import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'catalog.dart';
import 'layout.dart';
import 'main.dart' show CardGrid, ChannelCard, Message, SettingsButton, SheetTitle, saved;
import 'motion.dart';
import 'schedule.dart' show ScheduleIndex, emptyIndex, schedules;
import 'settings.dart' show recent;
import 'theme.dart';

/// Browse and search in one place: a search field and filter chips on top;
/// rows by country and category when nothing is typed or picked, a results grid otherwise.
class DiscoverScreen extends StatefulWidget {
  final Catalog cat;
  final bool active; // this tab is on screen (keyboard shortcuts, Back behaviour)
  const DiscoverScreen(this.cat, {super.key, this.active = true});
  @override
  State<DiscoverScreen> createState() => _DiscoverScreenState();
}

class _DiscoverScreenState extends State<DiscoverScreen> {
  late List<BrowseRow> _rows = _buildRows();
  ScheduleIndex _index = emptyIndex;
  final _search = TextEditingController();
  final _searchFocus = FocusNode();
  String? _country, _region, _language, _category;
  List<Channel> _results = const [];

  bool get _filtering => _search.text.trim().isNotEmpty || _country != null || _region != null || _language != null || _category != null;

  @override
  void initState() {
    super.initState();
    HardwareKeyboard.instance.addHandler(_onKey);
    schedules.index().then((i) {
      if (mounted && i.known.isNotEmpty) {
        setState(() {
          _index = i;
          _rows = _buildRows();
        });
      }
    });
  }

  @override
  void didUpdateWidget(DiscoverScreen old) {
    super.didUpdateWidget(old);
    if (old.cat != widget.cat) {
      _rows = _buildRows(); // the daily refresh brought a new catalog
      _refilter();
    }
  }

  @override
  void dispose() {
    HardwareKeyboard.instance.removeHandler(_onKey);
    _search.dispose();
    _searchFocus.dispose();
    super.dispose();
  }

  List<BrowseRow> _buildRows() {
    final region = WidgetsBinding.instance.platformDispatcher.locale.countryCode;
    return browseRows(widget.cat, homeCountry(widget.cat, {...saved.value, ...recent.value}, region), known: _index.known, exact: {..._index.exact.keys});
  }

  void _refilter() => _results = _filtering
      ? filterChannels(widget.cat, query: _search.text, country: _country, region: _region, language: _language, category: _category)
      : const [];

  void _update(VoidCallback change) => setState(() {
    change();
    _refilter();
  });

  void _clearAll() => _update(() {
    _search.clear();
    _country = _region = _language = _category = null;
  });

  /// `/` or Ctrl+F jumps to search; Esc clears the search, then the filters.
  bool _onKey(KeyEvent e) {
    if (e is! KeyDownEvent || !widget.active || !mounted || !(ModalRoute.of(context)?.isCurrent ?? false)) return false;
    final key = e.logicalKey;
    final ctrl = HardwareKeyboard.instance.isControlPressed;
    if ((key == LogicalKeyboardKey.slash && !_searchFocus.hasFocus) || (ctrl && key == LogicalKeyboardKey.keyF)) {
      _searchFocus.requestFocus();
      return true;
    }
    if (key == LogicalKeyboardKey.escape && _filtering) {
      if (_search.text.isNotEmpty) {
        _update(_search.clear);
      } else {
        _clearAll();
      }
      return true;
    }
    return false;
  }

  @override
  Widget build(BuildContext context) {
    return PopScope(
      // Back clears the search and filters before it leaves the screen
      canPop: !(widget.active && _filtering),
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) _clearAll();
      },
      child: Scaffold(
        body: SafeArea(
          bottom: false,
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [_header(), Expanded(child: _body())]),
        ),
      ),
    );
  }

  Widget _body() => AnimatedSwitcher(duration: motion(context, Durations.short4), child: _filtering ? _resultsView() : _rowsView());

  /// Search and filters: on one line when there is room, else the filters below.
  /// (On wide windows Settings is in the side rail.)
  Widget _header() {
    final size = MediaQuery.sizeOf(context);
    if (size.width >= 1000) {
      return Padding(
        padding: EdgeInsets.fromLTRB(pageEdge(size), 16, 0, 4),
        child: Row(
          children: [
            ConstrainedBox(constraints: const BoxConstraints(maxWidth: 400), child: _searchField()),
            Expanded(child: _chips(edge: 12)),
          ],
        ),
      );
    }
    return Column(
      children: [
        Padding(
          padding: EdgeInsets.fromLTRB(pageEdge(size), 8, useRail(size) ? pageEdge(size) : 4, 4),
          child: Row(
            children: [
              Expanded(child: _searchField()),
              if (!useRail(size)) const SettingsButton(),
            ],
          ),
        ),
        _chips(edge: pageEdge(size)),
      ],
    );
  }

  // one-line field: up/down leave it instead of moving the cursor, so a TV remote
  // (or keyboard) can't get stuck in search; left/right still move the cursor
  Widget _searchField() => Shortcuts(
    shortcuts: const {
      SingleActivator(LogicalKeyboardKey.arrowDown): DirectionalFocusIntent(TraversalDirection.down, ignoreTextFields: false),
      SingleActivator(LogicalKeyboardKey.arrowUp): DirectionalFocusIntent(TraversalDirection.up, ignoreTextFields: false),
    },
    child: TextField(
      controller: _search,
      focusNode: _searchFocus,
      textInputAction: TextInputAction.search,
      onChanged: (_) => _update(() {}),
      decoration: InputDecoration(
        hintText: 'Search channels',
        prefixIcon: const Icon(Icons.search, size: 20),
        suffixIcon: _search.text.isEmpty ? null : IconButton(tooltip: 'Clear search', icon: const Icon(Icons.close, size: 18), onPressed: () => _update(_search.clear)),
      ),
    ),
  );

  Widget _chips({required double edge}) {
    final cat = widget.cat;
    final where = _region != null ? cat.regions.where((r) => r.code == _region).firstOrNull?.name : (_country != null ? cat.countries[_country] : null);
    return SizedBox(
      height: 48,
      child: ListView(
        scrollDirection: Axis.horizontal,
        padding: EdgeInsets.symmetric(horizontal: edge),
        children: [
          _FilterChip(
            label: where ?? 'Country',
            selected: where != null,
            onTap: () async {
              final pick = await _pick(context, 'Country or region', _region != null ? 'r:$_region' : (_country != null ? 'c:$_country' : ''), [
                ('Regions', [for (final r in cat.regions) _Option('r:${r.code}', r.name)]),
                ('Countries', [for (final e in cat.countries.entries) _Option('c:${e.key}', e.value)]),
              ]);
              if (pick == null) return;
              _update(() {
                _country = pick.startsWith('c:') ? pick.substring(2) : null;
                _region = pick.startsWith('r:') ? pick.substring(2) : null;
              });
            },
          ),
          _FilterChip(
            label: _language ?? 'Language',
            selected: _language != null,
            onTap: () async {
              final pick = await _pick(context, 'Language', _language ?? '', [
                ('', [for (final l in _byCount(cat, (c) => c.languages)) _Option(l.$1, l.$1, l.$2)]),
              ]);
              if (pick != null) _update(() => _language = pick.isEmpty ? null : pick);
            },
          ),
          _FilterChip(
            label: _category ?? 'Category',
            selected: _category != null,
            onTap: () async {
              final pick = await _pick(context, 'Category', _category ?? '', [
                ('', [for (final k in _byCount(cat, (c) => c.categories)) _Option(k.$1, k.$1, k.$2)]),
              ]);
              if (pick != null) _update(() => _category = pick.isEmpty ? null : pick);
            },
          ),
          if (_filtering)
            Center(
              child: TextButton(onPressed: _clearAll, child: const Text('Clear all')),
            ),
        ],
      ),
    );
  }

  Widget _rowsView() => ListView.builder(
    key: const ValueKey('rows'),
    padding: const EdgeInsets.only(bottom: 24),
    itemCount: _rows.length,
    itemBuilder: (_, i) {
      final (:title, :country, :channels) = _rows[i];
      final row = ChannelRow(title, channels, onSeeAll: () => _update(() => country == null ? _category = title : _country = country));
      return i < 4 ? FadeSlideIn(delay: Duration(milliseconds: 50 * i), child: row) : row;
    },
  );

  Widget _resultsView() {
    final cat = widget.cat;
    if (_results.isEmpty) {
      final q = _search.text.trim();
      return Message(
        key: const ValueKey('empty'),
        title: q.isEmpty ? 'No channels match these filters' : 'No channels match “$q”',
        // one tap removes each thing that narrowed the results
        action: Wrap(
          spacing: 8,
          runSpacing: 8,
          alignment: WrapAlignment.center,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            for (final (label, clear) in <(String, VoidCallback)>[
              if (q.isNotEmpty) ('“$q”', _search.clear),
              if (_country != null) (cat.countries[_country] ?? _country!, () => _country = null),
              if (_region != null) (cat.regions.where((r) => r.code == _region).firstOrNull?.name ?? _region!, () => _region = null),
              if (_language != null) (_language!, () => _language = null),
              if (_category != null) (_category!, () => _category = null),
            ])
              InputChip(label: Text(label), onDeleted: () => _update(clear)),
            TextButton(onPressed: _clearAll, child: const Text('Clear all')),
          ],
        ),
      );
    }
    return Column(
      key: const ValueKey('results'),
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: EdgeInsets.fromLTRB(pageEdge(MediaQuery.sizeOf(context)), 8, 16, 0),
          child: Text('${_count(context, _results.length)} ${_results.length == 1 ? 'channel' : 'channels'}', style: meta),
        ),
        Expanded(child: CardGrid(_results)),
      ],
    );
  }
}

/// 2623 → "2,623", the way the viewer's language writes it.
String _count(BuildContext context, int n) => MaterialLocalizations.of(context).formatDecimal(n);

/// Values used by the catalog's channels, most common first: (value, count).
List<(String, int)> _byCount(Catalog cat, List<String> Function(Channel) values) {
  final counts = <String, int>{};
  for (final c in cat.channels) {
    for (final v in values(c)) {
      counts[v] = (counts[v] ?? 0) + 1;
    }
  }
  return [for (final e in counts.entries) (e.key, e.value)]..sort((a, b) => b.$2 - a.$2);
}

class _FilterChip extends StatelessWidget {
  final String label;
  final bool selected;
  final VoidCallback onTap;
  const _FilterChip({required this.label, required this.selected, required this.onTap});
  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.only(right: 8),
    child: FilterChip(
      label: Row(
        mainAxisSize: MainAxisSize.min,
        children: [Text(label), const SizedBox(width: 4), Icon(Icons.expand_more, size: 16, color: selected ? deep : text3)],
      ),
      selected: selected,
      onSelected: (_) => onTap(),
    ),
  );
}

class _Option {
  final String value, label;
  final int? count;
  const _Option(this.value, this.label, [this.count]);
}

/// Searchable picker sheet. Returns the picked value, '' for "Any", null if dismissed.
/// [current] is the value picked now ('' = Any); it gets a check mark.
Future<String?> _pick(BuildContext context, String title, String current, List<(String, List<_Option>)> sections) {
  return showModalBottomSheet<String>(context: context, isScrollControlled: true, showDragHandle: true, builder: (_) => _PickerSheet(title, current, sections));
}

class _PickerSheet extends StatefulWidget {
  final String title, current;
  final List<(String, List<_Option>)> sections;
  const _PickerSheet(this.title, this.current, this.sections);
  @override
  State<_PickerSheet> createState() => _PickerSheetState();
}

class _PickerSheetState extends State<_PickerSheet> {
  String _q = '';

  Widget _row(String value, String label, [int? count]) {
    final picked = value == widget.current;
    return ListTile(
      selected: picked,
      selectedColor: text,
      // the current choice is checked and takes focus first, so a remote starts there
      autofocus: picked && _q.isEmpty,
      leading: Icon(picked ? Icons.check : null, size: 18),
      minLeadingWidth: 18,
      title: Text(label),
      trailing: count == null ? null : Text(_count(context, count), style: meta.copyWith(fontFeatures: tabular)),
      onTap: () => Navigator.pop(context, value),
    );
  }

  @override
  Widget build(BuildContext context) {
    final q = _q.toLowerCase();
    final total = widget.sections.fold<int>(0, (n, s) => n + s.$2.length);
    final rows = <Widget>[
      _row('', 'Any ${widget.title.toLowerCase()}'),
      // the current choice may be far down a long list (countries): repeat it up here
      if (q.isEmpty)
        for (final (_, options) in widget.sections)
          for (final o in options)
            if (o.value == widget.current) ...[_row(o.value, o.label, o.count), const Divider(height: 1)],
      for (final (header, options) in widget.sections) ...[
        if (header.isNotEmpty && options.any((o) => o.label.toLowerCase().contains(q)))
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
            child: Text(header, style: meta),
          ),
        for (final o in options)
          if (o.label.toLowerCase().contains(q))
            _row(o.value, o.label, o.count),
      ],
    ];
    return SizedBox(
      height: MediaQuery.sizeOf(context).height * 0.75,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SheetTitle(widget.title),
          if (total > 12)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
              child: TextField(
                autofocus: !isTouchOnly(context),
                decoration: InputDecoration(hintText: 'Find ${widget.title.toLowerCase()}', prefixIcon: const Icon(Icons.search, size: 20)),
                onChanged: (v) => setState(() => _q = v),
              ),
            ),
          Expanded(child: ListView(children: rows)),
        ],
      ),
    );
  }
}

/// A titled row of channel cards that scrolls sideways, with "See all".
/// With a mouse, hovering shows page arrows: a plain wheel can't scroll it sideways.
class ChannelRow extends StatefulWidget {
  final String title;
  final List<Channel> channels;
  final VoidCallback? onSeeAll;
  final bool showNow;
  const ChannelRow(this.title, this.channels, {super.key, this.onSeeAll, this.showNow = false});
  @override
  State<ChannelRow> createState() => _ChannelRowState();
}

class _ChannelRowState extends State<ChannelRow> {
  final _scroll = ScrollController();
  bool _hover = false;

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  void _page(int dir) {
    final p = _scroll.position;
    _scroll.animateTo(
      (p.pixels + dir * p.viewportDimension * 0.8).clamp(0.0, p.maxScrollExtent),
      duration: motion(context, Durations.medium2),
      curve: Easing.standard,
    );
  }

  Widget _arrow(int dir) => ListenableBuilder(
    listenable: _scroll,
    builder: (context, _) {
      final p = _scroll.hasClients ? _scroll.position : null;
      final can = p != null && p.hasContentDimensions && (dir < 0 ? p.pixels > 0 : p.pixels < p.maxScrollExtent);
      return AnimatedOpacity(
        opacity: _hover && can ? 1 : 0,
        duration: motion(context, Durations.short3),
        child: IgnorePointer(
          ignoring: !(_hover && can),
          // the arrows are for the mouse; keyboard and remotes move card by card
          child: ExcludeFocus(
            child: IconButton.filled(
              style: IconButton.styleFrom(backgroundColor: deep, foregroundColor: text, fixedSize: const Size(40, 40)),
              tooltip: dir < 0 ? 'Scroll left' : 'Scroll right',
              icon: Icon(dir < 0 ? Icons.chevron_left : Icons.chevron_right),
              onPressed: () => _page(dir),
            ),
          ),
        ),
      );
    },
  );

  @override
  Widget build(BuildContext context) {
    final ChannelRow(:title, :channels, :onSeeAll) = widget;
    final size = MediaQuery.sizeOf(context);
    final edge = pageEdge(size);
    final cardWidth = cardWidthFor(size);
    final tileHeight = cardWidth * 9 / 16;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: EdgeInsets.fromLTRB(edge, 16, edge - 12, 0),
          child: ConstrainedBox(
            constraints: const BoxConstraints(minHeight: 40),
            child: Row(
              children: [
                Expanded(child: Text(title, style: sectionTitle)),
                if (onSeeAll != null) TextButton(onPressed: onSeeAll, child: Text('See all ${_count(context, channels.length)}')),
              ],
            ),
          ),
        ),
        MouseRegion(
          onEnter: (_) => setState(() => _hover = true),
          onExit: (_) => setState(() => _hover = false),
          child: SizedBox(
            height: cardHeightFor(context, cardWidth) + 16, // + room for the focus ring
            child: Stack(
              children: [
                ListView.separated(
                  controller: _scroll,
                  scrollDirection: Axis.horizontal,
                  padding: EdgeInsets.symmetric(horizontal: edge, vertical: 8),
                  itemCount: channels.length,
                  separatorBuilder: (_, _) => SizedBox(width: cardGap(size)),
                  itemBuilder: (_, i) => SizedBox(
                    key: ValueKey(channels[i].key),
                    width: cardWidth,
                    child: ChannelCard(channels[i], among: channels, showNow: widget.showNow),
                  ),
                ),
                if (!isTouchOnly(context)) ...[
                  // centred on the logo tiles, not on tile + text
                  Positioned(left: 4, top: 8 + tileHeight / 2 - 20, child: _arrow(-1)),
                  Positioned(right: 4, top: 8 + tileHeight / 2 - 20, child: _arrow(1)),
                ],
              ],
            ),
          ),
        ),
      ],
    );
  }
}
