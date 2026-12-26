import 'dart:async';
import 'dart:math';

import 'package:flutter/material.dart';
import 'package:media_kit/media_kit.dart';

import 'catalog.dart';
import 'data.dart';
import 'discover.dart';
import 'guide.dart';
import 'layout.dart';
import 'motion.dart';
import 'platform.dart';
import 'player.dart';
import 'schedule.dart';
import 'schedule_view.dart';
import 'settings.dart';
import 'theme.dart';
import 'update.dart';

const appName = 'reLiveTV';

/// Set by release builds (--dart-define=APP_VERSION=1.2.0).
const appVersion = String.fromEnvironment('APP_VERSION', defaultValue: '0.1.0-dev');

/// The app name as shown at the top of the navigation.
class Wordmark extends StatelessWidget {
  final double size;
  const Wordmark({super.key, this.size = 20});
  @override
  Widget build(BuildContext context) => Text(
    appName,
    maxLines: 1,
    style: TextStyle(color: text, fontSize: size, fontWeight: FontWeight.w600),
  );
}

/// Keys of channels in My List, saved on the device.
final saved = ValueNotifier<Set<String>>({});

void toggleSaved(Channel c) {
  final next = {...saved.value};
  if (!next.remove(c.key)) next.add(c.key);
  saved.value = next;
  prefs.setStringList('saved', next.toList());
}

/// "+ My List" / "✓ My List" button that stays in sync everywhere.
class MyListButton extends StatelessWidget {
  final Channel c;
  final bool compact; // icon only, for tight spaces (phone held sideways)
  final bool autofocus;
  const MyListButton(this.c, {super.key, this.compact = false, this.autofocus = false});
  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder(
      valueListenable: saved,
      builder: (context, keys, _) {
        final inList = keys.contains(c.key);
        final icon = AnimatedSwitcher(
          duration: motion(context, Durations.short3),
          child: Icon(inList ? Icons.check : Icons.add, size: 18, key: ValueKey(inList)),
        );
        // screen readers hear the state, not just "My List"
        final label = inList ? 'In My List' : 'Add to My List';
        if (compact) {
          return IconButton(
            style: IconButton.styleFrom(backgroundColor: raised, foregroundColor: text),
            tooltip: label,
            onPressed: () => toggleSaved(c),
            icon: icon,
          );
        }
        return Semantics(
          toggled: inList,
          label: label,
          child: FilledButton.icon(
            autofocus: autofocus,
            style: FilledButton.styleFrom(backgroundColor: raised, foregroundColor: text),
            onPressed: () => toggleSaved(c),
            icon: icon,
            label: const Text('My List'),
          ),
        );
      },
    );
  }
}

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  MediaKit.ensureInitialized();
  await initSettings();
  saved.value = {...?prefs.getStringList('saved')};
  // decode logos at card size and keep the in-memory image cache modest
  PaintingBinding.instance.imageCache
    ..maximumSize = 300
    ..maximumSizeBytes = 50 << 20;
  store.catalog.addListener(_followRenames);
  unawaited(store.start());
  initPlatform();
  await detectTv();
  unawaited(schedules.cleanUp().then((_) {}, onError: (_) {})); // drop schedules that ran out
  unawaited(schedules.index()); // Discover's order comes from it
  unawaited(logos.open().then((_) {}, onError: (_) {})); // know which logos are here before the first cards ask
  // quiet daily check for a newer release (never blocks or nags; failures are ignored)
  unawaited(updates.check(appVersion).then((_) {}, onError: (_) {}));
  runApp(
    MaterialApp(
      title: appName,
      debugShowCheckedModeBanner: false,
      theme: appTheme,
      navigatorKey: navigatorKey,
      navigatorObservers: [popupObserver],
      builder: (context, child) => _TvFrame(
        child: ValueListenableBuilder(
          valueListenable: inPip,
          // picture-in-picture: only the video; the app stays alive underneath (Offstage keeps state)
          builder: (context, pip, _) => Stack(
            children: [
              Offstage(offstage: pip, child: child),
              if (pip)
                const ColoredBox(
                  color: Colors.black,
                  child: SizedBox.expand(child: PipVideo()),
                )
              else
                const MiniPlayer(),
            ],
          ),
        ),
      ),
      home: const HomePage(),
    ),
  );
}

final store = CatalogStore();

/// Saved channels that iptv-org renamed/replaced follow the new id.
void _followRenames() {
  final renames = store.catalog.value?.replacedBy ?? const {};
  final next = {for (final k in saved.value) renames[k] ?? k};
  if (next.length == saved.value.length && next.containsAll(saved.value)) return;
  saved.value = next;
  prefs.setStringList('saved', next.toList());
  recent.value = [for (final k in recent.value) renames[k] ?? k];
}

class HomePage extends StatefulWidget {
  const HomePage({super.key});
  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> {
  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: Listenable.merge([store.catalog, store.error]),
      builder: (context, _) => AnimatedSwitcher(duration: motion(context, Durations.medium2), child: _body()),
    );
  }

  Widget _body() {
    final cat = store.catalog.value;
    if (cat != null) return AppShell(cat, key: const ValueKey('app'));
    if (store.error.value != null) {
      return Scaffold(
        key: const ValueKey('error'),
        body: Message(
          title: "Couldn't load channels",
          detail: 'Check your connection and try again',
          action: FilledButton(
            autofocus: true, // a TV remote can press it straight away
            onPressed: store.refresh,
            child: const Text('Try again'),
          ),
        ),
      );
    }
    // first launch only, while the channel list downloads
    return const Scaffold(
      key: ValueKey('loading'),
      body: Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            SizedBox(width: 160, child: LinearProgressIndicator()),
            SizedBox(height: 16),
            Text('Getting the channel list', style: meta),
          ],
        ),
      ),
    );
  }
}

/// A centred title, a line of explanation and what to do next, for screens with nothing to list.
class Message extends StatelessWidget {
  final String title;
  final String? detail;
  final Widget action;
  const Message({super.key, required this.title, this.detail, required this.action});
  @override
  Widget build(BuildContext context) => Center(
    // scrolls instead of overflowing on short (landscape) screens
    child: SingleChildScrollView(
      padding: const EdgeInsets.all(32),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(title, textAlign: TextAlign.center, style: pageTitle),
          if (detail != null) ...[const SizedBox(height: 8), Text(detail!, textAlign: TextAlign.center, style: const TextStyle(fontSize: 14, color: text2))],
          const SizedBox(height: 24),
          action,
        ],
      ),
    ),
  );
}

/// Home (My List), the guide and Discover, with a side rail on wide windows and a bottom bar on phones.
class AppShell extends StatefulWidget {
  final Catalog cat;
  const AppShell(this.cat, {super.key});
  @override
  State<AppShell> createState() => _AppShellState();
}

class _AppShellState extends State<AppShell> {
  // nothing saved or watched yet: Home would be an empty page, so start where the channels are
  late int _tab = saved.value.isEmpty && recent.value.isEmpty ? _discover : 0;
  static const _discover = 2;
  final _contentKey = GlobalKey(); // moves with its search and scroll position when a rotation swaps rail and bottom bar
  late final _visited = {_tab}; // tabs are built on first visit, so their entrance plays then

  void _go(int i) => setState(() {
    _tab = i;
    _visited.add(i);
  });

  @override
  Widget build(BuildContext context) {
    final screens = [
      MyListScreen(widget.cat, onDiscover: () => _go(_discover)),
      GuideScreen(widget.cat, active: _tab == 1, onDiscover: () => _go(_discover)),
      DiscoverScreen(widget.cat, active: _tab == _discover),
    ];
    final d = motion(context, Durations.medium1);
    final rail = useRail(MediaQuery.sizeOf(context));
    // a fade between tabs; they stay alive so scroll position is kept
    final body = Stack(
      children: [
        for (var i = 0; i < screens.length; i++)
          if (_visited.contains(i))
            IgnorePointer(
              key: ValueKey(i), // visiting Home for the first time must not rebuild Discover
              ignoring: i != _tab,
              child: ExcludeFocus(
                excluding: i != _tab,
                child: ExcludeSemantics(
                  excluding: i != _tab,
                  child: AnimatedOpacity(
                    opacity: i == _tab ? 1 : 0,
                    duration: d,
                    curve: Easing.standard,
                    child: TickerMode(enabled: i == _tab, child: screens[i]),
                  ),
                ),
              ),
            ),
      ],
    );
    final content = Column(
      key: _contentKey,
      children: [
        Expanded(child: body),
        const UpdateBanner(),
      ],
    );
    if (rail) {
      return Scaffold(
        body: Row(
          children: [
            NavigationRail(
              minWidth: 88,
              selectedIndex: _tab,
              onDestinationSelected: _go,
              labelType: NavigationRailLabelType.all,
              scrollable: true, // short windows with large text
              leading: const Padding(
                padding: EdgeInsets.only(top: 8, bottom: 16),
                child: SizedBox(width: 72, child: FittedBox(fit: BoxFit.scaleDown, child: Wordmark(size: 15))),
              ),
              trailing: const Padding(padding: EdgeInsets.only(bottom: 12), child: SettingsButton()),
              trailingAtBottom: true,
              destinations: const [
                NavigationRailDestination(icon: Icon(Icons.home_outlined), selectedIcon: Icon(Icons.home), label: Text('Home')),
                NavigationRailDestination(icon: Icon(Icons.view_timeline_outlined), selectedIcon: Icon(Icons.view_timeline), label: Text('Guide')),
                NavigationRailDestination(icon: Icon(Icons.explore_outlined), selectedIcon: Icon(Icons.explore), label: Text('Discover')),
              ],
            ),
            Expanded(child: content),
          ],
        ),
      );
    }
    return Scaffold(
      body: content,
      bottomNavigationBar: NavigationBar(
        selectedIndex: _tab,
        onDestinationSelected: _go,
        destinations: const [
          NavigationDestination(icon: Icon(Icons.home_outlined), selectedIcon: Icon(Icons.home), label: 'Home'),
          NavigationDestination(icon: Icon(Icons.view_timeline_outlined), selectedIcon: Icon(Icons.view_timeline), label: 'Guide'),
          NavigationDestination(icon: Icon(Icons.explore_outlined), selectedIcon: Icon(Icons.explore), label: 'Discover'),
        ],
      ),
    );
  }
}

/// Home: recently watched and My List, each card showing what's on now.
class MyListScreen extends StatelessWidget {
  final Catalog cat;
  final VoidCallback onDiscover;
  const MyListScreen(this.cat, {super.key, required this.onDiscover});

  @override
  Widget build(BuildContext context) {
    final size = MediaQuery.sizeOf(context);
    return Scaffold(
      appBar: useRail(size) ? null : AppBar(title: const Wordmark(), actions: const [SettingsButton(), SizedBox(width: 4)]),
      body: SafeArea(
        bottom: false,
        child: ListenableBuilder(
          listenable: Listenable.merge([saved, recent]),
          builder: (context, _) {
            // ponytail: saved channels whose streams have all died drop out silently
            final mine = cat.channels.where((c) => saved.value.contains(c.key)).toList();
            final watched = [for (final k in recent.value) ?cat.byKey[k]];
            final recentRow = watched.isEmpty ? null : ChannelRow('Recently watched', watched, showNow: true);
            if (mine.isEmpty) {
              return Column(
                children: [
                  ?recentRow,
                  Expanded(
                    child: Message(
                      title: 'Your list is empty',
                      detail: "Save a channel with + My List and it shows up here with what's on now",
                      action: FilledButton(onPressed: onDiscover, child: const Text('Browse channels')),
                    ),
                  ),
                ],
              );
            }
            return CardGrid(
              mine,
              stagger: true,
              showNow: true,
              // scrolls away with the grid, so a short (landscape) screen keeps room for the list
              header: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  ?recentRow,
                  Padding(
                    padding: EdgeInsets.fromLTRB(pageEdge(size), 20, pageEdge(size), 0),
                    child: const Text('My List', style: sectionTitle),
                  ),
                ],
              ),
            );
          },
        ),
      ),
    );
  }
}

/// A channel's logo filling its box, on the colour that suits it ([plateFor]); the
/// channel's name when there is no logo or it can't be shown.
class LogoTile extends StatefulWidget {
  final Channel c;
  final double pad;
  const LogoTile(this.c, {super.key, this.pad = 20});
  @override
  State<LogoTile> createState() => _LogoTileState();
}

class _LogoTileState extends State<LogoTile> {
  LogoFile? _logo;

  @override
  void initState() {
    super.initState();
    _find();
  }

  @override
  void didUpdateWidget(LogoTile old) {
    super.didUpdateWidget(old);
    if (old.c.logo != widget.c.logo) _find();
  }

  Future<void> _find() async {
    final url = widget.c.logo;
    _logo = url == null ? null : logos.known(url);
    if (url == null || _logo != null) return;
    final got = await logos.get(url);
    if (!mounted || widget.c.logo != url) return;
    setState(() => _logo = got);
  }

  @override
  Widget build(BuildContext context) {
    final logo = _logo;
    final name = Center(
      child: Text(
        widget.c.name,
        textAlign: TextAlign.center,
        maxLines: 2,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(fontSize: widget.pad < 12 ? 10 : 16, fontWeight: FontWeight.w500, color: text2),
      ),
    );
    return ColoredBox(
      color: logo?.plate ?? raised,
      child: Padding(
        padding: EdgeInsets.all(widget.pad),
        child: SizedBox.expand(
          child: logo == null
              ? name // also while it loads
              : Image.file(
                  logo.file,
                  fit: BoxFit.contain,
                  // decoded at the size a card shows it on this screen, and shared by every place that shows it
                  cacheWidth: (cardWidthFor(MediaQuery.sizeOf(context)) * MediaQuery.devicePixelRatioOf(context)).round(),
                  frameBuilder: fadeInFrame,
                  errorBuilder: (_, _, _) => name,
                ),
        ),
      ),
    );
  }
}

/// "Geo-blocked · Philippines · News": what to know before opening it.
String channelSubtitle(Channel c) => [...c.badges, ?c.countryName, ...c.categories].join(' · ');

/// Logo tile, name, and one line about the channel. With [showNow] that line is the programme
/// on air, when the channel has a schedule, and the tile shows how far it has got.
class ChannelCard extends StatefulWidget {
  final Channel c;
  final List<Channel>? among; // the list this card is shown in, for channel up/down
  final bool showNow;
  const ChannelCard(this.c, {super.key, this.among, this.showNow = false});
  @override
  State<ChannelCard> createState() => _ChannelCardState();
}

class _ChannelCardState extends State<ChannelCard> {
  bool _hover = false, _pressed = false, _focused = false;

  @override
  Widget build(BuildContext context) {
    final c = widget.c;
    // one screen-reader item: "SMNI, Philippines · News, button"
    return MergeSemantics(
      child: InkWell(
        onTap: () {
          // grow the watch page out of this card
          final box = context.findRenderObject() as RenderBox?;
          openChannel(c, from: box == null ? null : box.localToGlobal(Offset.zero) & box.size, among: widget.among);
        },
        onHover: (v) => setState(() => _hover = v),
        onFocusChange: (v) => setState(() => _focused = v),
        onHighlightChanged: (v) => setState(() => _pressed = v),
        splashColor: Colors.transparent,
        highlightColor: Colors.transparent,
        hoverColor: Colors.transparent,
        focusColor: Colors.transparent,
        child: widget.showNow ? OnNow(c, builder: (_, now) => _content(c, now)) : _content(c, null),
      ),
    );
  }

  Widget _content(Channel c, Programme? now) {
    final sub = now?.title ?? channelSubtitle(c);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        AnimatedScale(
          scale: _pressed ? 0.98 : 1,
          duration: motion(context, Durations.short3),
          curve: Easing.standard,
          child: DecoratedBox(
            // focus ring for keyboard and TV remotes: outside the tile with a gap, so it
            // shows on white tiles too
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(radiusM),
              boxShadow: [
                if (_focused) ...const [BoxShadow(color: text, spreadRadius: 5), BoxShadow(color: bg, spreadRadius: 2)],
              ],
            ),
            child: Container(
              clipBehavior: Clip.antiAlias,
              decoration: BoxDecoration(borderRadius: BorderRadius.circular(radiusM)),
              foregroundDecoration: BoxDecoration(
                borderRadius: BorderRadius.circular(radiusM),
                border: Border.all(color: _hover ? text2 : hairline),
              ),
              child: AspectRatio(
                aspectRatio: 16 / 9,
                child: Stack(
                  children: [
                    Positioned.fill(child: LogoTile(c)),
                    if (now != null) Positioned(left: 0, right: 0, bottom: 0, child: AirProgress(now.progressAt(DateTime.now()), onTile: true)),
                  ],
                ),
              ),
            ),
          ),
        ),
        const SizedBox(height: 8),
        Text(
          c.name,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w500),
        ),
        const SizedBox(height: 2),
        Text(sub.isEmpty ? ' ' : sub, maxLines: 1, overflow: TextOverflow.ellipsis, style: meta),
      ],
    );
  }
}

class CardGrid extends StatelessWidget {
  final List<Channel> channels;
  final bool stagger; // fade the first cards in one after another
  final bool showNow;
  final Widget? header; // scrolls with the grid
  const CardGrid(this.channels, {super.key, this.stagger = false, this.showNow = false, this.header});
  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, box) {
        final size = MediaQuery.sizeOf(context);
        final pad = pageEdge(size), gap = cardGap(size);
        final target = cardWidthFor(size) + 20; // columns a bit wider than row cards at most
        final cols = max(1, ((box.maxWidth - 2 * pad + gap) / (target + gap)).ceil());
        final itemWidth = (box.maxWidth - 2 * pad - gap * (cols - 1)) / cols;
        return CustomScrollView(
          slivers: [
            if (header != null) SliverToBoxAdapter(child: header),
            SliverPadding(
              padding: EdgeInsets.fromLTRB(pad, 12, pad, 24),
              sliver: SliverGrid.builder(
                gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                  crossAxisCount: cols,
                  mainAxisExtent: cardHeightFor(context, itemWidth) + 8,
                  crossAxisSpacing: gap,
                  mainAxisSpacing: gap,
                ),
                itemCount: channels.length,
                itemBuilder: (_, i) {
                  final c = channels[i];
                  final tile = ChannelCard(c, key: ValueKey(c.key), among: channels, showNow: showNow);
                  if (!stagger || i >= 6) return tile;
                  return FadeSlideIn(
                    key: ValueKey(c.key),
                    delay: Duration(milliseconds: 40 * i),
                    child: tile,
                  );
                },
              ),
            ),
          ],
        );
      },
    );
  }
}

class SettingsButton extends StatelessWidget {
  const SettingsButton({super.key});
  @override
  Widget build(BuildContext context) => IconButton(
    icon: const Icon(Icons.settings_outlined),
    tooltip: 'Settings',
    onPressed: () => showModalBottomSheet(context: context, showDragHandle: true, builder: (_) => const SettingsSheet()),
  );
}

/// The title at the top of a bottom sheet.
class SheetTitle extends StatelessWidget {
  final String title;
  const SheetTitle(this.title, {super.key});
  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
    child: Text(title, style: pageTitle),
  );
}

/// Everything here is stored on this device only.
class SettingsSheet extends StatelessWidget {
  const SettingsSheet({super.key});
  @override
  Widget build(BuildContext context) {
    return SafeArea(
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const SheetTitle('Settings'),
            ValueListenableBuilder(
              valueListenable: backgroundPlay,
              builder: (_, on, _) => SwitchListTile(
                secondary: const Icon(Icons.play_circle_outline),
                title: const Text('Background play'),
                subtitle: const Text(
                  'Keep playing when you leave the app: picture-in-picture and a notification on Android. Uses more battery and data.',
                ),
                value: on,
                onChanged: (v) {
                  backgroundPlay.value = v;
                  if (v) requestNotificationPermission();
                },
              ),
            ),
            ListTile(
              leading: const Icon(Icons.cleaning_services_outlined),
              title: const Text('Clear cache'),
              subtitle: const Text('Channel list and logos download again. My List and settings stay'),
              onTap: () async {
                await store.clear();
                await logos.clear();
                PaintingBinding.instance.imageCache.clear();
                if (!context.mounted) return;
                Navigator.pop(context);
                ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Cache cleared. The channel list downloads again next launch.')));
              },
            ),
            ListTile(
              leading: const Icon(Icons.system_update_outlined),
              title: const Text('Check for updates'),
              subtitle: const Text('Looks for a newer reLiveTV release'),
              onTap: () async {
                final messenger = ScaffoldMessenger.of(context);
                Navigator.pop(context);
                try {
                  final r = await updates.check(appVersion, force: true);
                  messenger.showSnackBar(SnackBar(content: Text(r == null ? "You're on the latest version." : 'reLiveTV ${r.version} is available.')));
                } catch (_) {
                  messenger.showSnackBar(const SnackBar(content: Text("Couldn't check for updates. Check your connection.")));
                }
              },
            ),
            ListTile(
              leading: const Icon(Icons.info_outline),
              title: const Text('About reLiveTV'),
              subtitle: const Text('Version $appVersion'),
              onTap: () => showAboutDialog(
                context: context,
                applicationName: appName,
                applicationVersion: appVersion,
                applicationLegalese: 'Channel data comes from iptv-org (github.com/iptv-org), released into the public domain.',
                children: const [
                  SizedBox(height: 12),
                  Text('reLiveTV hosts no streams. It shows links that iptv-org lists publicly and plays them on your device.'),
                  SizedBox(height: 8),
                  Text('No accounts, no tracking. Your list and settings stay on this device.'),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// "reLiveTV 1.2.0 is available" — shown above the navigation until dismissed.
class UpdateBanner extends StatelessWidget {
  const UpdateBanner({super.key});
  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder(
      valueListenable: updates.available,
      builder: (context, r, _) {
        if (r == null) return const SizedBox.shrink();
        return Material(
          color: raised,
          child: SafeArea(
            top: false,
            child: ValueListenableBuilder(
              valueListenable: updates.progress,
              builder: (context, progress, _) => Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (progress != null) LinearProgressIndicator(value: progress),
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 8, 8, 8),
                    child: Row(
                      children: [
                        const Icon(Icons.system_update_outlined, size: 20),
                        const SizedBox(width: 12),
                        Expanded(child: Text(progress == null ? 'reLiveTV ${r.version} is available' : 'Downloading ${(progress * 100).round()}%')),
                        if (progress == null) ...[
                          TextButton(onPressed: () => updates.available.value = null, child: const Text('Later')),
                          FilledButton(
                            onPressed: () async {
                              final messenger = ScaffoldMessenger.of(context);
                              try {
                                if (await updates.install(r) == 'needsPermission') {
                                  messenger.showSnackBar(const SnackBar(content: Text('Allow installing from reLiveTV, then tap Update again.')));
                                }
                              } catch (e) {
                                messenger.showSnackBar(SnackBar(content: Text("Update didn't install: $e")));
                              }
                            },
                            child: const Text('Update'),
                          ),
                        ],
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
}

/// On TVs: keep everything inside the 5% overscan margin TVs may crop, and make
/// text a little bigger for viewing across a room. Elsewhere: no change.
class _TvFrame extends StatelessWidget {
  final Widget child;
  const _TvFrame({required this.child});
  @override
  Widget build(BuildContext context) {
    if (!isTv) return child;
    // the watch page fills the screen: only its picture reaches into the margin
    return ValueListenableBuilder(
      valueListenable: tvFullScreen,
      builder: (context, full, _) => TweenAnimationBuilder(
        tween: Tween(end: full ? 0.0 : 0.05),
        duration: motion(context, full ? Durations.short4 : Duration.zero), // back at once: the page behind shows again
        builder: (context, k, _) => _framed(context, k),
      ),
    );
  }

  Widget _framed(BuildContext context, double k) {
    final mq = MediaQuery.of(context);
    final margin = EdgeInsets.symmetric(horizontal: mq.size.width * k, vertical: mq.size.height * k);
    return ColoredBox(
      color: deep, // not black: the margin should read as part of the page
      child: Padding(
        padding: margin,
        child: MediaQuery(
          data: mq.copyWith(
            size: Size(mq.size.width - margin.horizontal, mq.size.height - margin.vertical),
            textScaler: TextScaler.linear(mq.textScaler.scale(1) * 1.15),
          ),
          child: child,
        ),
      ),
    );
  }
}
