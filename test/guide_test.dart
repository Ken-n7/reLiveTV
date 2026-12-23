import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tv_channels/catalog.dart';
import 'package:tv_channels/guide.dart';
import 'package:tv_channels/schedule.dart';
import 'package:tv_channels/theme.dart';

void main() {
  Channel ch(String id, {List<String> categories = const []}) => Channel(id: id, name: id, categories: categories)..streams.add(StreamSource(url: 'https://jmp2.uk/plu-${'a' * 24}.m3u8'));

  test('lists: own channels first, then exactly matched ones by category', () {
    final cat = Catalog(channels: [
      ch('a', categories: ['News']),
      for (var i = 0; i < 4; i++) ch('m$i', categories: ['Movies']),
      for (var i = 0; i < 3; i++) ch('s$i', categories: ['Sports', 'Movies']),
    ], countryInfo: const {}, categories: const [], languages: const [], regions: const [], timezoneOffsets: const {}, replacedBy: const {}, builtAt: DateTime(2026));
    cat.channels[1].streams.insert(0, StreamSource(url: 'https://x/hd', quality: '1080p')); // m0 starts with another stream
    final exact = {for (final c in cat.channels) c.id!: c.id == 's2' ? 'en' : 'it'}..remove('m3');
    final lists = guideLists(cat, saved: {'a'}, recent: ['m1', 'gone', 'a'], exact: exact, language: 'en');
    expect([for (final l in lists) (l.title, l.channels.length)], [('My List', 1), ('Recently watched', 2), ('Movies', 5), ('Sports', 3)],
        reason: 'News has a single channel; m3 is not matched exactly, nor is the stream m0 starts with');
    expect(lists[2].channels.first.id, 's2', reason: "the viewer's language leads");
    expect(guideLists(cat, saved: {}, recent: [], exact: {}), isEmpty);
  });

  testWidgets('arrows move from programme to programme and stay on the same time', (t) async {
    t.view
      ..devicePixelRatio = 1
      ..physicalSize = const Size(1100, 700);
    addTearDown(t.view.reset);
    final now = DateTime.now().toUtc();
    Programme p(int from, int to, String title) => Programme(now.add(Duration(minutes: from)), now.add(Duration(minutes: to)), title);
    final data = {
      'a': [p(-90, -20, 'A over'), p(-20, 40, 'A now'), p(40, 100, 'A next'), p(100, 400, 'A late')],
      'b': [p(-10, 20, 'B now'), p(20, 90, 'B next')],
      'c': <Programme>[],
    };
    await t.pumpWidget(MaterialApp(
      theme: appTheme,
      home: Scaffold(body: Column(children: [
        TextButton(onPressed: () {}, child: const Text('above')),
        Expanded(child: GuideGrid([ch('a'), ch('b'), ch('c')], programmes: (c) => data[c.id])),
      ])),
    ));
    String chosen() => (t.widgetList<Text>(find.byType(Text)).firstWhere((w) => w.style == sectionTitle)).data!;
    Future<void> key(LogicalKeyboardKey k) async {
      await t.sendKeyEvent(k);
      await t.pumpAndSettle();
    }

    expect(chosen(), 'A now');
    Focus.of(t.element(find.text('A next'))).requestFocus();
    await t.pump();
    await key(LogicalKeyboardKey.arrowRight);
    expect(chosen(), 'A next');
    await key(LogicalKeyboardKey.arrowDown);
    expect(chosen(), 'B next', reason: 'what is on at the same time one row down');
    await key(LogicalKeyboardKey.arrowDown);
    expect(chosen(), 'c', reason: 'a channel without a schedule can still be reached');
    await key(LogicalKeyboardKey.arrowRight);
    expect(chosen(), 'c');
    await key(LogicalKeyboardKey.arrowUp);
    await key(LogicalKeyboardKey.arrowUp);
    expect(chosen(), 'A next');
    await key(LogicalKeyboardKey.arrowRight);
    expect(chosen(), 'A late');
    await key(LogicalKeyboardKey.arrowRight);
    expect(chosen(), 'A late', reason: 'nothing after it');
    await key(LogicalKeyboardKey.arrowLeft);
    await key(LogicalKeyboardKey.arrowLeft);
    expect(chosen(), 'A now', reason: 'and never onto what is over');
    await key(LogicalKeyboardKey.arrowUp);
    expect(FocusManager.instance.primaryFocus?.context?.findAncestorWidgetOfExactType<FilledButton>(), isNotNull, reason: 'up leaves the grid, for the Watch button above it');
    // the clock's buttons move through the day and back
    await t.tap(find.byTooltip('Later'));
    await t.pumpAndSettle();
    expect(find.text('A now'), findsOneWidget, reason: 'only in the details, no longer in the grid');
    await t.tap(find.text('Now'));
    await t.pumpAndSettle();
    expect(find.text('A now'), findsNWidgets(2));
    // a tap on a later programme shows it instead of leaving
    await t.tap(find.text('B next'));
    await t.pumpAndSettle();
    expect(chosen(), 'B next');
    await t.pumpWidget(const SizedBox());
  });
}
