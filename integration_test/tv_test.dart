// TV mode driven only with remote keys (arrows + Select). Run on the laptop:
//   flutter test integration_test/tv_test.dart -d linux --dart-define=FORCE_TV=true
// Add --dart-define=SHOT_DIR=/some/dir for screenshots.
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:media_kit_video/media_kit_video.dart';
import 'package:tv_channels/catalog.dart';
import 'package:tv_channels/guide.dart';
import 'package:tv_channels/main.dart' as app;
import 'package:tv_channels/platform.dart';
import 'package:tv_channels/player.dart';
import 'package:tv_channels/schedule_view.dart';

Future<void> wait(WidgetTester t, int ms) async {
  for (var i = 0; i < ms ~/ 100; i++) {
    await t.pump();
    await Future<void>.delayed(const Duration(milliseconds: 100));
  }
}

Future<void> waitFor(WidgetTester t, Finder f, {int seconds = 90}) async {
  for (var i = 0; i < seconds * 5; i++) {
    await t.pump();
    if (f.evaluate().isNotEmpty) return;
    await Future<void>.delayed(const Duration(milliseconds: 200));
  }
  fail('timed out waiting for $f');
}

Future<void> shot(WidgetTester t, String name) async {
  const dir = String.fromEnvironment('SHOT_DIR');
  keepActive(t);
  await wait(t, 1200);
  if (dir.isEmpty) return;
  final view = t.binding.renderViews.first;
  final image = await (view.debugLayer! as OffsetLayer).toImage(Offset.zero & view.size);
  File('$dir/$name.png').writeAsBytesSync((await image.toByteData(format: ui.ImageByteFormat.png))!.buffer.asUint8List());
}

/// On desktop (not on Android) Flutter takes keyboard focus away while the window is inactive,
/// and a test window can lose activation at any time.
void keepActive(WidgetTester t) {
  final state = t.binding.lifecycleState;
  if (state == null || state == AppLifecycleState.resumed) return;
  // ignore: avoid_print
  print('test window was ${state.name}: making it active again');
  t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
}

Future<void> key(WidgetTester t, LogicalKeyboardKey k) async {
  keepActive(t);
  await t.sendKeyEvent(k, platform: 'android'); // a TV remote sends Android key events
  await wait(t, 400);
}

app.ChannelCard? focusedCard() => FocusManager.instance.primaryFocus?.context?.findAncestorWidgetOfExactType<app.ChannelCard>();

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('TV: everything reachable with arrows and Select', (t) async {
    expect(isTv, isTrue, reason: 'run with --dart-define=FORCE_TV=true');
    t.view.devicePixelRatio = 1;
    t.view.physicalSize = const Size(1280, 720); // a TV's 720p logical screen
    addTearDown(t.view.reset);
    app.main();
    await waitFor(t, find.text('Discover'));
    await shot(t, 'tv-home');

    // Discover tab (Home may hold saved channels, which would confuse the card checks)
    await t.tap(find.text('Discover'));
    await wait(t, 800);

    // nothing focused, as after a cold start: an arrow key lands somewhere, more arrows reach
    // the cards. (Unfocusing the scope itself would leave the keyboard with nowhere to go.)
    final focused = FocusManager.instance.primaryFocus;
    if (focused is! FocusScopeNode) focused?.unfocus();
    await key(t, LogicalKeyboardKey.arrowDown);
    expect(FocusManager.instance.primaryFocus, isNot(FocusManager.instance.rootScope), reason: 'an arrow key lands focus somewhere');
    for (var i = 0; i < 20 && focusedCard() == null; i++) {
      await key(t, LogicalKeyboardKey.arrowDown);
    }
    expect(focusedCard(), isNotNull, reason: 'arrows reach the channel cards');
    // the daily refresh brings a new list while the remote is on a card: it mustn't get lost
    final cat = app.store.catalog.value!;
    app.store.catalog.value = Catalog.fromJsonString(cat.toJsonString());
    await wait(t, 600);
    for (var i = 0; i < 6 && focusedCard() == null; i++) {
      await key(t, LogicalKeyboardKey.arrowDown);
    }
    final first = focusedCard();
    expect(first, isNotNull, reason: 'the cards can still be reached after a refresh');
    await key(t, LogicalKeyboardKey.arrowRight);
    final second = focusedCard();
    expect(second, isNotNull, reason: 'right stays on cards');
    expect(second!.c, isNot(first!.c), reason: 'right moves to the next card');
    await shot(t, 'tv-focus');

    // left from the first card of a row reaches the side rail
    await key(t, LogicalKeyboardKey.arrowLeft);
    var reachedRail = false;
    for (var i = 0; i < 4 && !reachedRail; i++) {
      await key(t, LogicalKeyboardKey.arrowLeft);
      reachedRail = FocusManager.instance.primaryFocus?.context?.findAncestorWidgetOfExactType<NavigationRail>() != null;
    }
    expect(reachedRail, isTrue, reason: 'left reaches the navigation rail');
    // back to content: right leaves the rail (to whatever is nearest), down reaches the cards
    await key(t, LogicalKeyboardKey.arrowRight);
    expect(FocusManager.instance.primaryFocus?.context?.findAncestorWidgetOfExactType<NavigationRail>(), isNull, reason: 'right leaves the rail');
    for (var i = 0; i < 6 && focusedCard() == null; i++) {
      await key(t, LogicalKeyboardKey.arrowDown);
    }
    expect(focusedCard(), isNotNull, reason: 'and down reaches the cards again');

    // the guide: down from the choices reaches the grid, whose cursor moves with the arrows
    await t.tap(find.text('Guide').first);
    await wait(t, 3000);
    final grid = find.byType(GuideGrid);
    if (grid.evaluate().isNotEmpty) {
      bool inGrid() => FocusManager.instance.primaryFocus?.context?.findAncestorWidgetOfExactType<GuideGrid>() != null;
      await key(t, LogicalKeyboardKey.arrowRight);
      for (var i = 0; i < 4 && !inGrid(); i++) {
        await key(t, LogicalKeyboardKey.arrowDown);
      }
      expect(inGrid(), isTrue, reason: 'arrows reach the guide');
      await key(t, LogicalKeyboardKey.arrowDown);
      await key(t, LogicalKeyboardKey.arrowRight);
      await shot(t, 'tv-guide');
      for (var i = 0; i < 4 && inGrid(); i++) {
        await key(t, LogicalKeyboardKey.arrowLeft);
      }
      expect(inGrid(), isFalse, reason: 'left gets back out of the guide');
    } else {
      // ignore: avoid_print
      print('SKIPPED guide check: the published schedules list no channels for it');
    }
    await t.tap(find.text('Discover'));
    await wait(t, 800);
    for (var i = 0; i < 20 && focusedCard() == null; i++) {
      await key(t, i == 0 ? LogicalKeyboardKey.arrowRight : LogicalKeyboardKey.arrowDown);
    }
    expect(focusedCard(), isNotNull);

    // Select opens the channel
    await key(t, LogicalKeyboardKey.select);
    await waitFor(t, find.byType(PlayerPage));
    for (var i = 0; i < 60 && playback.status != PlayStatus.playing; i++) {
      await wait(t, 500);
    }
    if (playback.status != PlayStatus.playing) {
      // the card the remote landed on may simply be down; use a channel that usually works
      final good = app.store.catalog.value!.channels.where((c) => c.id == 'PremierSports2.ph').firstOrNull;
      if (good != null) playback.play(good);
      for (var i = 0; i < 60 && playback.status != PlayStatus.playing; i++) {
        await wait(t, 500);
      }
    }
    await shot(t, 'tv-player');
    if (playback.status == PlayStatus.playing) {
      // Select toggles play/pause in the player
      await key(t, LogicalKeyboardKey.select);
      await wait(t, 600);
      expect(playback.player.state.playing, isFalse, reason: 'Select pauses');
      final banner = find.descendant(of: find.byType(ChannelBanner), matching: find.byType(DvrBar));
      expect(banner, findsOneWidget, reason: 'any key shows the channel banner');
      await shot(t, 'tv-banner');
      await wait(t, 4500);
      expect(banner, findsNothing, reason: 'and it goes away again');
      await key(t, LogicalKeyboardKey.select);
      await wait(t, 600);
      expect(playback.player.state.playing, isTrue, reason: 'Select plays again');
      expect(t.getSize(find.byType(Video)), const Size(1280, 720), reason: 'the picture fills the screen');
      // Down: schedule, sources and My List beside the picture
      await key(t, LogicalKeyboardKey.arrowDown);
      await wait(t, 600);
      expect(find.byType(SchedulePanel), findsOneWidget);
      expect(FocusManager.instance.primaryFocus?.context?.findAncestorWidgetOfExactType<app.MyListButton>(), isNotNull, reason: 'the remote is on My List');
      await shot(t, 'tv-panel');
      navigatorKey.currentState!.pop(); // Back
      await wait(t, 600);
      expect(find.byType(SchedulePanel), findsNothing);
      expect(find.byType(PlayerPage), findsOneWidget, reason: 'Back only closes the panel');
      await key(t, LogicalKeyboardKey.arrowDown);
      expect(find.byType(SchedulePanel), findsOneWidget, reason: 'and the remote works the player again');
      navigatorKey.currentState!.pop();
      await wait(t, 600);
    } else {
      // ignore: avoid_print
      print('SKIPPED play/pause check: stream did not start (${playback.status.name})');
    }
    navigatorKey.currentState!.maybePop();
    await wait(t, 800);
    playback.close();
  });
}
