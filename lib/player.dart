import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';

import 'catalog.dart';
import 'failover.dart';
import 'layout.dart';
import 'main.dart' show LogoTile, MyListButton, SheetTitle, channelSubtitle;
import 'motion.dart';
import 'platform.dart' show isTv;
import 'schedule_view.dart';
import 'settings.dart';
import 'theme.dart';

final navigatorKey = GlobalKey<NavigatorState>();

enum PlayStatus { connecting, playing, retrying, failed, noStreams }

/// One player for the whole app, so playback survives leaving the channel
/// page and continues in the mini player. Retries and fails over between a
/// channel's sources before telling the viewer it isn't responding.
class Playback extends ChangeNotifier {
  late final player = Player(
    configuration: const PlayerConfiguration(
      // live TV doesn't need a big buffer; less memory
      bufferSize: 16 << 20,
      // security: only what network streams need. The default also allows file:, udp, rtp —
      // a crowd-edited playlist must never make the player read local files.
      protocolWhitelist: ['http', 'https', 'tls', 'tcp', 'crypto', 'data'],
    ),
  ); // created on first play, after MediaKit init
  late final video = VideoController(player);
  Channel? channel;
  int streamIndex = 0;
  PlayStatus status = PlayStatus.connecting;
  List<VideoTrack> qualities = []; // one per HLS variant, highest first
  VideoTrack? quality; // null = auto
  bool mini = false;

  /// The list the channel was opened from (My List, a row, search results): channel up/down moves in it.
  List<Channel> lineup = const [];
  bool get canStep => neighbour(lineup, channel?.key, 1) != null;

  /// Channel up (+1) / down (-1).
  void step(int d) {
    final next = neighbour(lineup, channel?.key, d);
    if (next != null) play(next);
  }

  // --- time shift, like a YouTube live stream: pausing, rewinding or a stall leaves the
  // viewer behind the broadcast; they stay there until they seek forward or go live.
  // The live edge is a clock: where playback started, plus the time gone by since.
  DateTime? _edgeAt;
  Duration _edgePos = Duration.zero;
  int _steady = 0; // seconds of smooth playback since the stream opened
  static const _settled = 5; // until then it is still starting up: stutters there are not "behind"

  /// What can be seeked within: the part of the broadcast still held on this device.
  Duration rewindStart = Duration.zero, _cacheEnd = Duration.zero;
  static const _liveSlack = Duration(seconds: 5); // this close to the edge counts as live

  /// Where "now" is, as a playback position.
  Duration get liveEdge => _edgeAt == null ? player.state.position : _edgePos + DateTime.now().difference(_edgeAt!);

  /// How far behind the broadcast the picture is.
  Duration get behind {
    final b = liveEdge - player.state.position;
    return b.isNegative ? Duration.zero : b;
  }

  bool get atLive => behind < _liveSlack;

  void seekTo(Duration t) {
    if (channel == null || _edgeAt == null) return;
    if (t >= liveEdge - _liveSlack) return goLive();
    player.seek(t < rewindStart ? rewindStart : (t > _cacheEnd ? _cacheEnd : t));
  }

  void seekBy(Duration d) => seekTo(player.state.position + d);

  /// Catches up with the broadcast: a seek when that part is already downloaded,
  /// otherwise (long pause, slow connection) rejoins the stream.
  void goLive() {
    if (channel == null || _edgeAt == null) return;
    final edge = liveEdge;
    if (_cacheEnd >= edge - _liveSlack) {
      final safe = _cacheEnd - const Duration(seconds: 1);
      final target = edge < safe ? edge : safe;
      // as live as this connection gets: the clock restarts here, so the badge says Live
      _edgeAt = DateTime.now();
      _edgePos = target;
      player.seek(target);
      player.play();
    } else {
      _retry?.cancel();
      _open(streamIndex, PlayStatus.connecting);
    }
  }

  Future<void> _readCache() async {
    final native = player.platform;
    if (native is! NativePlayer) return;
    final url = channel?.streams[streamIndex].url;
    final r = seekableRange(await native.getProperty('demuxer-cache-state'), player.state.position);
    if (r == null || channel?.streams[streamIndex].url != url) return; // changed stream meanwhile
    rewindStart = r.$1;
    _cacheEnd = r.$2;
  }

  Failover? _failover;
  Timer? _watchdog, _retry;
  Duration _lastPos = Duration.zero, _lastBuf = Duration.zero;
  DateTime _lastProgress = DateTime.now();
  bool _started = false, _hadError = false, _listening = false, _suspended = false;

  int get attempt => _failover?.attempt ?? 1;
  int get sourceNumber => _failover?.sourceNumber ?? 1;

  void _listen() {
    if (_listening) return;
    _listening = true;
    final native = player.platform;
    if (native is NativePlayer) {
      // no youtube-dl/yt-dlp hand-off and no user scripts: nothing outside the stream runs
      native.setProperty('ytdl', 'no');
      native.setProperty('load-scripts', 'no');
      // phones: "auto" quality picks the best variant up to ~2.5 Mbit/s (≈720p) instead of the
      // highest — saves data and battery, and starts on slow connections. Quality menu still offers all.
      // TVs are on mains power and a big screen: no cap.
      if (Platform.isAndroid && !isTv) native.setProperty('hls-bitrate', '2500000');
      // rewind: how much already-played broadcast is kept (in memory) to seek back into.
      // 64 MiB ≈ 3–4 min at a phone's 2.5 Mbit/s; desktops get more for their higher bitrates.
      // ponytail: RAM-bound, so minutes not hours; point mpv's cache-on-disk at the cache dir for a longer window
      final backMiB = Platform.isAndroid ? (isTv ? 96 : 64) : 256;
      native.setProperty('demuxer-max-back-bytes', '${backMiB << 20}');
    }
    // mpv also reports non-fatal errors (a bad segment, a subtitle track): note it, let the watchdog decide
    player.stream.error.listen((_) => _hadError = true);
    player.stream.tracks.listen((t) {
      // mpv lists each HLS variant as its own video track; keep the best bitrate per height
      final byHeight = <int, VideoTrack>{};
      for (final v in t.video) {
        if (v.h == null) continue; // skips the "auto"/"no" pseudo-tracks
        final prev = byHeight[v.h!];
        if (prev == null || (v.bitrate ?? 0) > (prev.bitrate ?? 0)) byHeight[v.h!] = v;
      }
      qualities = byHeight.values.toList()..sort((a, b) => b.h! - a.h!);
      notifyListeners();
    });
  }

  /// Starts [c] from its best source (or [index], when the viewer picked one).
  void play(Channel c, [int? index]) {
    _listen();
    _stopTimers();
    channel = c;
    qualities = [];
    quality = null;
    if (c.streams.isEmpty) {
      status = PlayStatus.noStreams;
      player.stop();
      notifyListeners();
      return;
    }
    rememberWatched(c.key);
    _failover = Failover(orderSources(c.streams, recentlyFailed()));
    if (index != null) _failover!.jumpTo(index);
    _open(_failover!.current, PlayStatus.connecting);
  }

  /// Viewer picked a source chip.
  void playSource(int index) {
    if (channel == null) return;
    _retry?.cancel();
    _failover?.jumpTo(index);
    _open(index, PlayStatus.connecting);
  }

  void _open(int index, PlayStatus st) {
    final s = channel!.streams[index];
    streamIndex = index;
    status = st;
    _started = false;
    _hadError = false;
    // baseline: the player may still report the previous stream's position for a moment
    _lastPos = player.state.position;
    _lastBuf = Duration.zero;
    _lastProgress = DateTime.now();
    _edgeAt = null; // a newly opened stream starts at the broadcast's edge
    _steady = 0;
    rewindStart = _cacheEnd = Duration.zero;
    notifyListeners();
    player.open(Media(s.url, httpHeaders: s.headers));
    _watchdog ??= Timer.periodic(const Duration(seconds: 1), (_) => _tick());
  }

  /// Paused because the app went to the background: not a stall.
  void suspend(bool v) {
    _suspended = v;
    _lastProgress = DateTime.now();
  }

  void _tick() {
    if (_suspended || (_retry?.isActive ?? false)) return; // backgrounded, or waiting before the next attempt
    final pos = player.state.position;
    if (_started) unawaited(_readCache());
    if (pos > Duration.zero && pos != _lastPos && player.state.playing) {
      // many streams show a first picture and then buffer for a while: the clock starts
      // once playback runs smoothly. Later, getting ahead of the clock (the stream skipped
      // forward) also means this is live.
      if (_steady < _settled) _steady = pos - _lastPos > const Duration(milliseconds: 500) ? _steady + 1 : 0;
      if (_steady < _settled || pos > liveEdge) {
        _edgeAt = DateTime.now();
        _edgePos = pos;
      }
      _lastPos = pos;
      _lastProgress = DateTime.now();
      if (status != PlayStatus.playing) {
        _started = true;
        _hadError = false;
        status = PlayStatus.playing;
        _failover?.succeeded();
        notifyListeners();
      }
      return;
    }
    if (_started && !player.state.playing) {
      _lastProgress = DateTime.now(); // paused on purpose: not a stall
      return;
    }
    // data still arriving (buffer growing) = slow, not dead
    final buf = player.state.buffer;
    if (buf > _lastBuf) {
      _lastBuf = buf;
      _lastProgress = DateTime.now();
      return;
    }
    // first picture gets longer than a mid-play stall; an error with nothing arriving fails fast
    final limit = Duration(seconds: _hadError ? 6 : (_started ? 15 : 30));
    if (DateTime.now().difference(_lastProgress) > limit) _failed();
  }

  void _failed() {
    final failedUrl = channel!.streams[streamIndex].url;
    switch (_failover!.failed()) {
      case RetrySame(:final delay):
        status = PlayStatus.retrying;
        player.stop();
        notifyListeners();
        _retry = Timer(delay, () => _open(streamIndex, PlayStatus.retrying));
      case NextSource(:final index):
        rememberFailed(failedUrl);
        _open(index, PlayStatus.retrying);
      case GiveUp():
        rememberFailed(failedUrl);
        _stopTimers();
        status = PlayStatus.failed;
        player.stop();
        notifyListeners();
    }
  }

  void _stopTimers() {
    _watchdog?.cancel();
    _retry?.cancel();
    _watchdog = _retry = null;
  }

  void setQuality(VideoTrack? q) {
    quality = q;
    player.setVideoTrack(q ?? VideoTrack.auto());
    notifyListeners();
  }

  void setMini(bool v) {
    mini = v && channel != null;
    notifyListeners();
  }

  void close() {
    _stopTimers();
    channel = null;
    mini = false;
    player.stop();
    notifyListeners();
  }
}

final playback = Playback();

/// Counts open pop-ups (bottom sheets, dialogs, menus) so the mini player, which
/// floats above every page, can step aside instead of covering them.
class PopupObserver extends NavigatorObserver {
  final open = ValueNotifier(0);
  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) {
    if (route is PopupRoute) open.value++;
  }

  @override
  void didPop(Route<dynamic> route, Route<dynamic>? previousRoute) {
    if (route is PopupRoute) open.value--;
  }

  @override
  void didRemove(Route<dynamic> route, Route<dynamic>? previousRoute) {
    if (route is PopupRoute) open.value--;
  }
}

final popupObserver = PopupObserver();

/// Opens the watch page for [c], starting it unless it's already playing.
/// [from] is the on-screen rect of what was tapped (a card); the page grows
/// out of it. Without it, the page grows out of the mini player.
/// [among] is the list it was picked from, for channel up/down.
void openChannel(Channel c, {Rect? from, List<Channel>? among}) {
  if (among != null) playback.lineup = among;
  if (playback.channel?.key != c.key) playback.play(c);
  playback.setMini(false);
  navigatorKey.currentState!.push(_GrowRoute(from));
}

const _miniMargin = 12.0, _miniBarHeight = 48.0;

/// Where the mini player sits: bottom right, above the bottom bar when there is one.
Rect miniRect(BuildContext context) {
  final mq = MediaQuery.of(context);
  final w = min(mq.size.width * 0.6, 360.0);
  final h = w * 9 / 16 + _miniBarHeight;
  final bottom = _miniMargin + max(bottomBarHeight(context), mq.padding.bottom);
  return Rect.fromLTWH(mq.size.width - _miniMargin - w, mq.size.height - bottom - h, w, h);
}

/// YouTube-style watch page route: grows out of [from] (or the mini player)
/// and always shrinks back into the mini player, video corner pinned to
/// the target's corner so the video visibly becomes the mini player.
/// TVs: the watch page is up and has finished growing, so the picture may use the whole screen.
final tvFullScreen = ValueNotifier(false);

class _GrowRoute extends PageRoute<void> {
  final Rect? from;
  _GrowRoute(this.from);

  @override
  void install() {
    super.install();
    if (isTv) animation!.addStatusListener((s) => tvFullScreen.value = s == AnimationStatus.completed);
  }

  @override
  Color? get barrierColor => null;
  @override
  String? get barrierLabel => null;
  @override
  bool get maintainState => true;
  @override
  Duration get transitionDuration => Durations.medium4; // growing: 400 ms
  @override
  Duration get reverseTransitionDuration => Durations.medium2; // shrinking: 300 ms

  @override
  Widget buildPage(BuildContext context, Animation<double> animation, Animation<double> secondaryAnimation) => const PlayerPage();

  @override
  Widget buildTransitions(BuildContext context, Animation<double> animation, Animation<double> secondaryAnimation, Widget child) {
    if (MediaQuery.maybeDisableAnimationsOf(context) == true) return child;
    final curved = CurvedAnimation(parent: animation, curve: Easing.emphasizedDecelerate, reverseCurve: Easing.emphasizedAccelerate);
    return AnimatedBuilder(
      animation: curved,
      child: child,
      builder: (context, child) {
        final mq = MediaQuery.of(context);
        final shrinking = animation.status == AnimationStatus.reverse;
        final target = shrinking || from == null ? miniRect(context) : from!;
        final t = curved.value;
        final s0 = (target.width / mq.size.width).clamp(0.05, 0.95);
        final scale = s0 + (1 - s0) * t;
        // the page's video starts at (0, top inset); at t=0 that corner sits on the target's corner
        final start = target.topLeft - Offset(0, s0 * mq.padding.top);
        final shift = start * (1 - t);
        return Transform(
          transform: Matrix4.translationValues(shift.dx, shift.dy, 0)..multiply(Matrix4.diagonal3Values(scale, scale, 1)),
          child: Opacity(
            opacity: (t / 0.35).clamp(0.0, 1.0), // invisible while tiny, so the card/mini player reads as the source
            child: ClipRRect(borderRadius: BorderRadius.circular(12 * (1 - t)), child: child),
          ),
        );
      },
    );
  }
}

/// Leaves the watch page; playback continues in the mini player.
void minimize(BuildContext pageContext) => Navigator.of(pageContext).maybePop();

/// The tally light and "Live", or how far behind the broadcast the picture is.
class LiveBadge extends StatelessWidget {
  final Duration? behind; // null = live
  const LiveBadge({super.key, this.behind});
  @override
  Widget build(BuildContext context) {
    const style = TextStyle(fontSize: 13, fontWeight: FontWeight.w500, color: text, fontFeatures: tabular);
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 8),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Tally(on: behind == null),
          const SizedBox(width: 8),
          Text(behind == null ? 'Live' : 'Go live', style: style),
          if (behind case final b?) ...[const SizedBox(width: 8), Text(behindLabel(b), style: style.copyWith(color: text2))],
        ],
      ),
    );
  }
}

/// Live TV's seek bar, as on a YouTube live stream: the live badge, and once there is
/// something to rewind into, a bar from the oldest picture still on this device to now.
/// Behind the broadcast the light goes grey, the delay shows, and a tap catches up.
class DvrBar extends StatefulWidget {
  const DvrBar({super.key});
  @override
  State<DvrBar> createState() => _DvrBarState();
}

class _DvrBarState extends State<DvrBar> {
  // the delay grows while paused, when the player reports nothing: tick on our own
  late final Timer _tick = Timer.periodic(const Duration(milliseconds: 500), (_) => setState(() {}));
  double? _drag; // 0..1 while the thumb is held

  @override
  void initState() {
    super.initState();
    _tick;
  }

  @override
  void dispose() {
    _tick.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final start = playback.rewindStart, edge = playback.liveEdge;
    final span = (edge - start).inMilliseconds;
    final usable = playback.status == PlayStatus.playing && span >= 10000;
    Duration at(double v) => start + Duration(milliseconds: (span * v).round());
    final value = _drag ?? (usable ? ((playback.player.state.position - start).inMilliseconds / span).clamp(0.0, 1.0) : 1.0);
    final behind = _drag == null ? playback.behind : edge - at(_drag!);
    final live = !usable || (_drag == null ? playback.atLive : _drag! >= 1);
    return Row(
      children: [
        if (live)
          const LiveBadge()
        else
          Semantics(
            button: true,
            label: 'Go to live, ${behind.inSeconds} seconds behind',
            excludeSemantics: true,
            child: InkWell(
              onTap: playback.goLive,
              borderRadius: BorderRadius.circular(radiusS),
              child: LiveBadge(behind: behind),
            ),
          ),
        Expanded(
          child: !usable
              ? const SizedBox.shrink()
              // keyboard and remotes seek with the arrow keys (10 s steps), not by focusing the bar
              : ExcludeFocus(
                  child: SliderTheme(
                    data: SliderThemeData(
                      trackHeight: 3,
                      activeTrackColor: live ? onAir : text,
                      inactiveTrackColor: Colors.white24,
                      thumbColor: live ? onAir : text,
                      overlayColor: Colors.white24,
                      thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 6),
                      overlayShape: const RoundSliderOverlayShape(overlayRadius: 14),
                    ),
                    child: Slider(
                      value: value,
                      semanticFormatterCallback: (v) => v >= 1 ? 'Live' : '${(edge - at(v)).inSeconds} seconds behind live',
                      onChangeStart: (v) => setState(() => _drag = v),
                      onChanged: (v) => setState(() => _drag = v),
                      onChangeEnd: (v) {
                        playback.seekTo(at(v));
                        setState(() => _drag = null);
                      },
                    ),
                  ),
                ),
        ),
      ],
    );
  }
}

void showQualitySheet() {
  showModalBottomSheet(
    context: navigatorKey.currentContext!,
    showDragHandle: true,
    builder: (sheet) => ListenableBuilder(
      listenable: playback,
      builder: (_, _) {
        Widget option(String label, VideoTrack? q) => ListTile(
          leading: Icon(playback.quality == q ? Icons.check : null, size: 18),
          minLeadingWidth: 18,
          title: Text(label),
          onTap: () {
            playback.setQuality(q);
            Navigator.pop(sheet);
          },
        );
        return SafeArea(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const SheetTitle('Quality'),
              option('Auto', null),
              for (final q in playback.qualities) option('${q.h}p', q),
              if (playback.qualities.length < 2)
                const Padding(
                  padding: EdgeInsets.fromLTRB(16, 4, 16, 16),
                  child: Text('This stream has only one quality', style: meta),
                ),
            ],
          ),
        );
      },
    ),
  );
}

/// YouTube-style watch page: video on top (theater width), details below.
class PlayerPage extends StatefulWidget {
  const PlayerPage({super.key});
  @override
  State<PlayerPage> createState() => _PlayerPageState();
}

class _PlayerPageState extends State<PlayerPage> {
  final _videoKey = GlobalKey<VideoState>();

  @override
  Widget build(BuildContext context) {
    return PopScope(
      // any way of leaving (back button, chevron, i key) shrinks to the mini player
      onPopInvokedWithResult: (didPop, _) => didPop ? playback.setMini(true) : null,
      child: Scaffold(
        backgroundColor: deep,
        body: SafeArea(
          child: ListenableBuilder(
            listenable: Listenable.merge([playback, theater]),
            builder: (context, _) {
              final c = playback.channel;
              if (c == null) return const SizedBox.shrink();
              return LayoutBuilder(builder: (context, box) => _layout(context, c, box.maxWidth, box.maxHeight));
            },
          ),
        ),
      ),
    );
  }

  /// Wide (laptop, tablet, phone sideways): video + info on the left, schedule panel on the
  /// right; the left side always fits and never scrolls. Theater: video full width on top.
  /// Portrait: video pinned on top, info + schedule scroll underneath.
  Widget _layout(BuildContext context, Channel c, double w, double h) {
    final wide = w >= 600 && w > h;
    final tall = h >= 520; // room for info under the video (not a phone held sideways)
    final canTheater = wide && tall;
    if (isTv) return SizedBox.expand(child: _video(context, c, canTheater: false)); // the rest is a press of Down away
    final video = AspectRatio(
      aspectRatio: 16 / 9,
      child: _video(context, c, canTheater: canTheater),
    );
    if (!wide) {
      return Column(
        children: [
          video,
          Expanded(
            child: ListView(
              padding: const EdgeInsets.only(bottom: 24),
              children: [
                _info(c),
                Padding(padding: const EdgeInsets.symmetric(horizontal: 12), child: SchedulePanel(c, stream: c.streams.elementAtOrNull(playback.streamIndex), embedded: true)),
              ],
            ),
          ),
        ],
      );
    }
    final panelWidth = (w * 0.3).clamp(300.0, 420.0);
    final panel = Padding(padding: const EdgeInsets.fromLTRB(0, 12, 12, 12), child: SchedulePanel(c, stream: c.streams.elementAtOrNull(playback.streamIndex)));
    if (canTheater && theater.value) {
      final videoHeight = min(w * 9 / 16, h - 170); // leave room for compact info + a few schedule rows
      return Column(
        children: [
          SizedBox(
            height: videoHeight,
            child: Center(child: video),
          ),
          Expanded(
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Expanded(child: SingleChildScrollView(child: _info(c, compact: true))), // scrolls only if the window is tiny
                SizedBox(width: panelWidth, child: panel),
              ],
            ),
          ),
        ],
      );
    }
    if (!tall) {
      // phone held sideways: video uses the full height; info moves into the side panel
      return Row(
        children: [
          Expanded(child: Center(child: video)),
          // one slim column: name + My List, then the schedule, no floating cards
          Container(width: (w * 0.36).clamp(260.0, 340.0), color: card, child: _side(c)),
        ],
      );
    }
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Expanded(
          // info sits right under the video; the video shrinks only if the window is too short
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Flexible(child: video), // 16:9 box sizes itself: full width, or less if too tall
              _info(c),
            ],
          ),
        ),
        SizedBox(width: panelWidth, child: panel),
      ],
    );
  }

  /// Name, My List, sources and the schedule in one column.
  Widget _side(Channel c) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      Padding(
        padding: const EdgeInsets.fromLTRB(12, 8, 8, 8),
        child: Row(
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    c.name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w600),
                  ),
                  Text(
                    channelSubtitle(c),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontSize: 12, color: text2),
                  ),
                ],
              ),
            ),
            MyListButton(c, compact: !isTv, autofocus: isTv),
          ],
        ),
      ),
      if (c.streams.length > 1) _sources(c, dense: true),
      const Divider(),
      Expanded(child: SchedulePanel(c, stream: c.streams.elementAtOrNull(playback.streamIndex), compact: true)),
    ],
  );

  /// TVs: what other screens show around the video, over its right side. Back closes it.
  void _showTvPanel(BuildContext context) => showGeneralDialog<void>(
    context: context,
    barrierDismissible: true,
    barrierLabel: 'Close',
    barrierColor: Colors.transparent,
    transitionDuration: motion(context, Durations.short4),
    pageBuilder: (context, _, _) {
      final size = MediaQuery.sizeOf(context);
      return Align(
        alignment: Alignment.centerRight,
        child: Padding(
          padding: EdgeInsets.symmetric(horizontal: size.width * 0.05, vertical: size.height * 0.05),
          child: Material(
            color: card,
            clipBehavior: Clip.antiAlias,
            borderRadius: BorderRadius.circular(radiusM),
            child: SizedBox(
              width: 400,
              height: double.infinity,
              child: ListenableBuilder(listenable: playback, builder: (_, _) => playback.channel == null ? const SizedBox.shrink() : _side(playback.channel!)),
            ),
          ),
        ),
      );
    },
  );

  Widget _video(BuildContext context, Channel c, {required bool canTheater}) {
    final chevron = MaterialCustomButton(
      icon: const Icon(Icons.keyboard_arrow_down, semanticLabel: 'Minimize'),
      onPressed: () => minimize(context),
    );
    final gear = MaterialCustomButton(
      icon: const Icon(Icons.settings_outlined, semanticLabel: 'Quality'),
      onPressed: showQualitySheet,
    );
    final mobile = MaterialVideoControlsThemeData(
      displaySeekBar: false, // live TV: nothing to seek
      seekGesture: false,
      seekOnDoubleTap: false,
      speedUpOnLongPress: false,
      volumeGesture: false,
      brightnessGesture: false,
      automaticallyImplySkipNextButton: false,
      automaticallyImplySkipPreviousButton: false,
      topButtonBar: [chevron, const Spacer(), gear],
      primaryButtonBar: [
        const Spacer(flex: 2),
        if (playback.canStep)
          MaterialCustomButton(
            iconSize: 36,
            icon: const Icon(Icons.skip_previous, semanticLabel: 'Previous channel'),
            onPressed: () => playback.step(-1),
          ),
        const Spacer(),
        const MaterialPlayOrPauseButton(iconSize: 56),
        const Spacer(),
        if (playback.canStep)
          MaterialCustomButton(
            iconSize: 36,
            icon: const Icon(Icons.skip_next, semanticLabel: 'Next channel'),
            onPressed: () => playback.step(1),
          ),
        const Spacer(flex: 2),
      ],
      bottomButtonBar: [
        const Expanded(child: DvrBar()),
        if (canTheater) // tablets held sideways
          MaterialCustomButton(
            icon: Icon(theater.value ? Icons.width_normal_outlined : Icons.width_wide_outlined, semanticLabel: 'Theater mode'),
            onPressed: () => theater.value = !theater.value,
          ),
        const MaterialFullscreenButton(),
      ],
    );
    final mobileFull = mobile.copyWith(topButtonBar: [const Spacer(), gear], bottomButtonBar: const [Expanded(child: DvrBar()), MaterialFullscreenButton()]);

    final surf = [
      if (playback.canStep) ...[
        MaterialDesktopCustomButton(
          icon: const Icon(Icons.skip_previous, semanticLabel: 'Previous channel'),
          onPressed: () => playback.step(-1),
        ),
        MaterialDesktopCustomButton(
          icon: const Icon(Icons.skip_next, semanticLabel: 'Next channel'),
          onPressed: () => playback.step(1),
        ),
      ],
    ];
    final desktop = MaterialDesktopVideoControlsThemeData(
      displaySeekBar: false,
      automaticallyImplySkipNextButton: false,
      automaticallyImplySkipPreviousButton: false,
      topButtonBar: [
        MaterialDesktopCustomButton(
          icon: const Icon(Icons.keyboard_arrow_down, semanticLabel: 'Minimize'),
          onPressed: () => minimize(context),
        ),
      ],
      bottomButtonBar: [
        const MaterialDesktopPlayOrPauseButton(),
        ...surf,
        const MaterialDesktopVolumeButton(),
        const Expanded(child: DvrBar()),
        MaterialDesktopCustomButton(
          icon: const Icon(Icons.settings_outlined, semanticLabel: 'Quality'),
          onPressed: showQualitySheet,
        ),
        MaterialDesktopCustomButton(
          icon: const Icon(Icons.picture_in_picture_alt_outlined, semanticLabel: 'Mini player'),
          onPressed: () => minimize(context),
        ),
        if (canTheater)
          MaterialDesktopCustomButton(
            icon: Icon(theater.value ? Icons.width_normal_outlined : Icons.width_wide_outlined, semanticLabel: 'Theater mode'),
            onPressed: () => theater.value = !theater.value,
          ),
        const MaterialDesktopFullscreenButton(),
      ],
      // YouTube keys
      keyboardShortcuts: {
        // rewind / catch up in 10 s steps; End jumps to live
        for (final k in [LogicalKeyboardKey.arrowLeft, LogicalKeyboardKey.keyJ, LogicalKeyboardKey.mediaRewind]) SingleActivator(k): () => playback.seekBy(const Duration(seconds: -10)),
        for (final k in [LogicalKeyboardKey.arrowRight, LogicalKeyboardKey.keyL, LogicalKeyboardKey.mediaFastForward]) SingleActivator(k): () => playback.seekBy(const Duration(seconds: 10)),
        const SingleActivator(LogicalKeyboardKey.end): playback.goLive,
        const SingleActivator(LogicalKeyboardKey.space): () => playback.player.playOrPause(),
        const SingleActivator(LogicalKeyboardKey.keyK): () => playback.player.playOrPause(),
        const SingleActivator(LogicalKeyboardKey.mediaPlayPause): () => playback.player.playOrPause(),
        // TV remotes: centre/Select and the dedicated play/pause buttons
        const SingleActivator(LogicalKeyboardKey.select): () => playback.player.playOrPause(),
        const SingleActivator(LogicalKeyboardKey.mediaPlay): () => playback.player.play(),
        const SingleActivator(LogicalKeyboardKey.mediaPause): () => playback.player.pause(),
        // channel up/down: TV remotes' CH+/CH- and next/previous, Page Up/Down on keyboards
        for (final k in [LogicalKeyboardKey.channelUp, LogicalKeyboardKey.mediaTrackNext, LogicalKeyboardKey.pageUp]) SingleActivator(k): () => playback.step(1),
        for (final k in [LogicalKeyboardKey.channelDown, LogicalKeyboardKey.mediaTrackPrevious, LogicalKeyboardKey.pageDown]) SingleActivator(k): () => playback.step(-1),
        const SingleActivator(LogicalKeyboardKey.keyM): () => playback.player.setVolume(playback.player.state.volume > 0 ? 0 : 100),
        const SingleActivator(LogicalKeyboardKey.arrowUp): () => playback.player.setVolume(min(100, playback.player.state.volume + 5)),
        // a TV's volume is on its remote; Down brings up the schedule, sources and My List instead
        const SingleActivator(LogicalKeyboardKey.arrowDown): () => isTv ? _showTvPanel(context) : playback.player.setVolume(max(0, playback.player.state.volume - 5)),
        const SingleActivator(LogicalKeyboardKey.keyF): () => _videoKey.currentState?.toggleFullscreen(),
        const SingleActivator(LogicalKeyboardKey.escape): () => _videoKey.currentState?.exitFullscreen(),
        const SingleActivator(LogicalKeyboardKey.keyT): () {
          if (canTheater && !(_videoKey.currentState?.isFullscreen() ?? false)) theater.value = !theater.value;
        },
        const SingleActivator(LogicalKeyboardKey.keyI): () {
          if (_videoKey.currentState?.isFullscreen() ?? false) return;
          minimize(context);
        },
      },
    );
    final desktopFull = desktop.copyWith(
      topButtonBar: const [],
      // fullscreen: no theater/mini-player buttons
      bottomButtonBar: [
        const MaterialDesktopPlayOrPauseButton(),
        ...surf,
        const MaterialDesktopVolumeButton(),
        const Expanded(child: DvrBar()),
        const MaterialDesktopFullscreenButton(),
      ],
    );

    return MaterialVideoControlsTheme(
      normal: mobile,
      fullscreen: mobileFull,
      child: MaterialDesktopVideoControlsTheme(
        normal: desktop,
        fullscreen: desktopFull,
        child: Stack(
          fit: StackFit.expand,
          children: [
            // pausing on leaving the app is ours to decide (Background play setting), not the widget's
            Video(
              key: _videoKey,
              controller: playback.video,
              pauseUponEnteringBackgroundMode: false,
              // TVs have a remote, not a touchscreen: use the keyboard-driven controls
              controls: isTv ? MaterialDesktopVideoControls : AdaptiveVideoControls,
            ),
            StatusOverlay(c),
            if (isTv) const ChannelBanner(),
          ],
        ),
      ),
    );
  }

  /// A row of source chips (shown when a channel has several streams).
  Widget _sources(Channel c, {bool dense = false}) => SingleChildScrollView(
    scrollDirection: Axis.horizontal,
    padding: dense ? const EdgeInsets.fromLTRB(12, 0, 12, 8) : EdgeInsets.zero,
    child: Row(
      children: [
        for (var i = 0; i < c.streams.length; i++)
          Padding(
            padding: const EdgeInsets.only(right: 8),
            child: ChoiceChip(
              visualDensity: dense ? VisualDensity.compact : null,
              label: Text(['Source ${i + 1}', ?c.streams[i].quality, ...c.streams[i].labels].join(' · '), style: dense ? const TextStyle(fontSize: 12) : null),
              selected: playback.streamIndex == i,
              onSelected: (_) => playback.playSource(i),
            ),
          ),
      ],
    ),
  );

  /// Logo, name, network and country, My List, and source chips. [compact]: closer to the
  /// edges, under a theater video.
  Widget _info(Channel c, {bool compact = false}) {
    return Padding(
      padding: EdgeInsets.fromLTRB(16, compact ? 12 : 16, 16, 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              ClipRRect(
                borderRadius: BorderRadius.circular(radiusS),
                child: SizedBox(width: 80, height: 45, child: LogoTile(c, pad: 6)),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(c.name, maxLines: 1, overflow: TextOverflow.ellipsis, style: pageTitle),
                    const SizedBox(height: 2),
                    Text(
                      [if (c.network != c.name) ?c.network, channelSubtitle(c)].where((s) => s.isNotEmpty).join(' · '),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: meta,
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 12),
              MyListButton(c),
            ],
          ),
          if (c.streams.length > 1) ...[const SizedBox(height: 12), _sources(c)],
        ],
      ),
    );
  }
}

/// Over the video: a small note while reconnecting; a message + Try again once
/// every source has failed every attempt.
class StatusOverlay extends StatelessWidget {
  final Channel c;
  const StatusOverlay(this.c, {super.key});
  @override
  Widget build(BuildContext context) {
    switch (playback.status) {
      case PlayStatus.noStreams:
        return const IgnorePointer(
          child: ColoredBox(
            color: Colors.black87,
            child: Center(child: Text('No streams for this channel')),
          ),
        );
      case PlayStatus.failed:
        final n = c.streams.length;
        return ColoredBox(
          color: Colors.black87,
          child: Center(
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Text("This channel isn't responding right now", textAlign: TextAlign.center, style: sectionTitle),
                  const SizedBox(height: 4),
                  Text(
                    'Tried ${n == 1 ? 'its source' : 'all $n sources'}, ${Failover.attemptsPerSource} times each',
                    textAlign: TextAlign.center,
                    style: meta,
                  ),
                  const SizedBox(height: 16),
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      FilledButton(onPressed: () => playback.play(c), child: const Text('Try again')),
                      if (playback.canStep) ...[
                        const SizedBox(width: 8),
                        TextButton(onPressed: () => playback.step(1), child: const Text('Next channel')),
                      ],
                    ],
                  ),
                ],
              ),
            ),
          ),
        );
      case PlayStatus.retrying:
        final n = c.streams.length;
        return IgnorePointer(
          child: Align(
            alignment: Alignment.topCenter,
            child: Container(
              margin: const EdgeInsets.only(top: 12),
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
              decoration: BoxDecoration(color: Colors.black87, borderRadius: BorderRadius.circular(radiusS)),
              child: Text(
                'Reconnecting… try ${playback.attempt} of ${Failover.attemptsPerSource}${n > 1 ? ' · source ${playback.sourceNumber} of $n' : ''}',
                style: const TextStyle(fontSize: 13),
              ),
            ),
          ),
        );
      case PlayStatus.connecting || PlayStatus.playing:
        return const SizedBox.shrink();
    }
  }
}

/// TVs only: the video's own controls appear for a mouse, never for a remote. So any
/// remote key (and every channel change) shows the channel and the live/rewind bar for a
/// few seconds, like a TV's info banner.
class ChannelBanner extends StatefulWidget {
  const ChannelBanner({super.key});
  @override
  State<ChannelBanner> createState() => _ChannelBannerState();
}

class _ChannelBannerState extends State<ChannelBanner> {
  Timer? _hide;
  bool _show = false;
  String? _key;

  @override
  void initState() {
    super.initState();
    _key = playback.channel?.key;
    playback.addListener(_onPlayback);
    HardwareKeyboard.instance.addHandler(_onKey);
    _flash();
  }

  @override
  void dispose() {
    _hide?.cancel();
    playback.removeListener(_onPlayback);
    HardwareKeyboard.instance.removeHandler(_onKey);
    super.dispose();
  }

  void _onPlayback() {
    if (playback.channel?.key == _key) return;
    _key = playback.channel?.key;
    _flash();
  }

  bool _onKey(KeyEvent e) {
    // not while a sheet (quality, picker) is on top of the watch page
    if (e is KeyDownEvent && mounted && (ModalRoute.of(context)?.isCurrent ?? false)) _flash();
    return false; // the key still does its job
  }

  void _flash() {
    _hide?.cancel();
    if (!_show) setState(() => _show = true);
    _hide = Timer(const Duration(seconds: 4), () => mounted ? setState(() => _show = false) : null);
  }

  @override
  Widget build(BuildContext context) {
    final c = playback.channel;
    if (c == null) return const SizedBox.shrink();
    return IgnorePointer(
      child: AnimatedSwitcher(
        duration: motion(context, Durations.medium1),
        // gone, not just invisible: the bar would otherwise keep ticking under the picture
        child: !_show || !(ModalRoute.of(context)?.isCurrent ?? true) // nor behind the panel or a sheet
            ? const SizedBox.shrink()
            : Align(
                alignment: Alignment.bottomCenter,
                child: DecoratedBox(
                  decoration: const BoxDecoration(
                    gradient: LinearGradient(begin: Alignment.topCenter, end: Alignment.bottomCenter, colors: [Colors.transparent, Color(0xD9000000), Color(0xF2000000)], stops: [0, 0.35, 1]), // readable over any picture
                  ),
                  child: Padding(
                    // the picture fills the screen; words stay out of the edge a TV may crop
                    padding: EdgeInsets.fromLTRB(MediaQuery.sizeOf(context).width * 0.05, 48, MediaQuery.sizeOf(context).width * 0.05, MediaQuery.sizeOf(context).height * 0.05),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            ClipRRect(
                              borderRadius: BorderRadius.circular(radiusS),
                              child: SizedBox(width: 96, height: 54, child: LogoTile(c, pad: 8)),
                            ),
                            const SizedBox(width: 16),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(c.name, maxLines: 1, overflow: TextOverflow.ellipsis, style: pageTitle),
                                  const SizedBox(height: 4),
                                  OnNow(
                                    c,
                                    stream: c.streams.elementAtOrNull(playback.streamIndex),
                                    builder: (_, now) => Text(
                                      now?.title ?? channelSubtitle(c),
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: const TextStyle(fontSize: 16, color: text),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                            const Icon(Icons.keyboard_arrow_down, size: 20, color: text2),
                            const SizedBox(width: 4),
                            const Text('Schedule and My List', style: TextStyle(fontSize: 13, color: text)),
                          ],
                        ),
                        const SizedBox(height: 8),
                        const ExcludeFocus(child: DvrBar()),
                      ],
                    ),
                  ),
                ),
              ),
      ),
    );
  }
}

/// The video alone, for Android's picture-in-picture window.
class PipVideo extends StatelessWidget {
  const PipVideo({super.key});
  @override
  Widget build(BuildContext context) => Video(controller: playback.video, controls: NoVideoControls, pauseUponEnteringBackgroundMode: false);
}

/// Floating player shown above every screen while a channel is minimized.
class MiniPlayer extends StatelessWidget {
  const MiniPlayer({super.key});
  @override
  Widget build(BuildContext context) {
    final r = miniRect(context);
    return Positioned(
      left: r.left,
      top: r.top,
      width: r.width,
      child: ListenableBuilder(
        listenable: Listenable.merge([playback, popupObserver.open]),
        builder: (context, _) {
          final c = playback.channel;
          final show = playback.mini && c != null && popupObserver.open.value == 0;
          // a plain fade: the watch page itself shrinks into / grows out of this spot
          return AnimatedSwitcher(
            duration: motion(context, Durations.short4),
            switchInCurve: Easing.emphasizedDecelerate,
            switchOutCurve: Easing.emphasizedAccelerate,
            child: show ? _MiniCard(c, key: const ValueKey('mini')) : const SizedBox.shrink(key: ValueKey('none')),
          );
        },
      ),
    );
  }
}

class _MiniCard extends StatelessWidget {
  final Channel c;
  const _MiniCard(this.c, {super.key});
  @override
  Widget build(BuildContext context) {
    return Material(
      color: raised,
      elevation: 12,
      borderRadius: BorderRadius.circular(radiusM),
      clipBehavior: Clip.antiAlias,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          GestureDetector(
            onTap: () => openChannel(c),
            child: AspectRatio(
              aspectRatio: 16 / 9,
              child: Video(controller: playback.video, controls: NoVideoControls, pauseUponEnteringBackgroundMode: false),
            ),
          ),
          // fixed height so miniRect (the shrink animation's target) matches on every screen density
          SizedBox(
            height: _miniBarHeight,
            child: Row(
              children: [
                const SizedBox(width: 12),
                Expanded(
                  child: GestureDetector(
                    onTap: () => openChannel(c),
                    child: Text(
                      c.name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w500),
                    ),
                  ),
                ),
                StreamBuilder<bool>(
                  stream: playback.player.stream.playing,
                  initialData: playback.player.state.playing,
                  // no tooltips here: the mini player sits outside the Navigator, so there is no Overlay for them
                  builder: (_, snap) => IconButton(
                    icon: Icon(snap.data! ? Icons.pause : Icons.play_arrow, semanticLabel: snap.data! ? 'Pause' : 'Play'),
                    onPressed: playback.player.playOrPause,
                  ),
                ),
                IconButton(
                  icon: const Icon(Icons.close, semanticLabel: 'Close'),
                  onPressed: playback.close,
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
