import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';

import 'catalog.dart';
import 'platform.dart';
import 'theme.dart';

/// For the many small files (logos, schedules): connections are reused, and a fast scroll
/// through Discover can't open dozens to one host at once.
final httpClient = IOClient(
  HttpClient()
    ..maxConnectionsPerHost = 8
    ..connectionTimeout = const Duration(seconds: 10),
);

/// The channel catalog on this device. Starts instantly from the saved compact copy;
/// re-downloads iptv-org's files at most once a day (they publish once a day).
class CatalogStore {
  final catalog = ValueNotifier<Catalog?>(null);
  final error = ValueNotifier<Object?>(null); // only when there is nothing to show yet

  static const maxAge = Duration(hours: 24);
  static const _maxFileBytes = 64 << 20; // largest iptv-org file today is ~8 MB
  late final Directory _dir;
  bool _refreshing = false;

  File get _saved => File('${_dir.path}/catalog.json');
  File get _meta => File('${_dir.path}/meta.json');

  Future<void> start() async {
    final sw = Stopwatch()..start();
    _dir = Directory('${(await cacheRoot()).path}/catalog')..createSync(recursive: true);
    if (_saved.existsSync()) {
      try {
        catalog.value = await compute(_load, _saved.path);
        debugPrint('catalog: loaded saved copy in ${sw.elapsedMilliseconds} ms');
      } catch (e) {
        debugPrint('saved catalog unreadable, rebuilding: $e');
      }
    }
    if (catalog.value == null) {
      await refresh();
      if (catalog.value != null) debugPrint('catalog: downloaded and built in ${sw.elapsedMilliseconds} ms');
    } else if (_age() > maxAge) {
      unawaited(refresh()); // quietly, while the saved copy is already on screen
    }
    // an app left open for days (a TV) still gets the daily list; a failed refresh is retried hourly
    Timer.periodic(const Duration(hours: 1), (_) => _age() > maxAge ? refresh() : null);
  }

  Map<String, dynamic> _readMeta() {
    try {
      return jsonDecode(_meta.readAsStringSync()) as Map<String, dynamic>;
    } catch (_) {
      return {};
    }
  }

  Duration _age() {
    final at = DateTime.tryParse(_readMeta()['fetchedAt'] as String? ?? '');
    return at == null ? const Duration(days: 999) : DateTime.now().toUtc().difference(at);
  }

  void _writeMeta(String? etag) => _meta.writeAsStringSync(jsonEncode({'fetchedAt': DateTime.now().toUtc().toIso8601String(), 'etag': etag}));

  /// Downloads iptv-org's files and rebuilds the catalog. One conditional request
  /// first: if streams.json hasn't changed since our copy, nothing else is fetched.
  Future<void> refresh() async {
    if (_refreshing) return;
    _refreshing = true;
    error.value = null;
    final client = http.Client();
    final raw = Directory('${_dir.path}/raw');
    try {
      raw.createSync(recursive: true);
      Future<http.StreamedResponse> request(String f, {String? unlessTag}) async {
        final req = http.Request('GET', Uri.parse('$apiBase/$f.json'));
        if (unlessTag != null) req.headers['If-None-Match'] = unlessTag;
        final res = await client.send(req).timeout(const Duration(seconds: 30));
        if (res.statusCode != 200 && res.statusCode != 304) throw HttpException('$f.json: HTTP ${res.statusCode}');
        return res;
      }

      final etag = _readMeta()['etag'] as String?;
      final streams = await request('streams', unlessTag: catalog.value == null ? null : etag);
      if (streams.statusCode == 304) {
        _writeMeta(etag); // iptv-org hasn't published anything new; check again tomorrow
        return;
      }
      File file(String f) => File('${raw.path}/$f.json');
      // all at once: the first launch waits for the slowest file, not for the sum of them
      await Future.wait([
        _download(streams, file('streams')),
        for (final f in apiFiles)
          if (f != 'streams') request(f).then((res) => _download(res, file(f))),
      ]);
      catalog.value = await compute(_buildAndSave, _dir.path);
      _writeMeta(streams.headers['etag']);
    } catch (e) {
      debugPrint('catalog refresh failed: $e');
      if (catalog.value == null) error.value = e; // otherwise keep showing the saved copy
    } finally {
      client.close();
      if (raw.existsSync()) raw.deleteSync(recursive: true);
      _refreshing = false;
    }
  }

  /// Streams a response to disk, refusing anything over the size cap.
  Future<void> _download(http.StreamedResponse res, File out) async {
    if ((res.contentLength ?? 0) > _maxFileBytes) throw const HttpException('file too large');
    final sink = out.openWrite();
    var bytes = 0;
    try {
      await for (final chunk in res.stream.timeout(const Duration(seconds: 30))) {
        bytes += chunk.length;
        if (bytes > _maxFileBytes) throw const HttpException('file too large');
        sink.add(chunk);
      }
    } finally {
      await sink.close();
    }
    // a cut-off download would otherwise fail later as broken JSON. Only comparable when
    // the body wasn't gzip-compressed: the client unpacks it, so sizes differ by design.
    final compressed = res.headers['content-encoding'] != null;
    if (!compressed && res.contentLength != null && bytes != res.contentLength) throw const HttpException('incomplete download');
  }

  /// Deletes the saved catalog; the next launch downloads everything again.
  Future<void> clear() async {
    for (final f in [_saved, _meta]) {
      if (f.existsSync()) f.deleteSync();
    }
  }
}

/// Folder for re-downloadable data: Android's app-private cache dir,
/// %LOCALAPPDATA%\\relivetv on Windows, else the XDG cache dir (~/.cache/relivetv on Linux).
Future<Directory> cacheRoot() async {
  if (Platform.isAndroid) return Directory((await platform.invokeMethod<String>('cacheDir'))!);
  final env = Platform.environment;
  if (Platform.isWindows) return Directory('${env['LOCALAPPDATA'] ?? Directory.systemTemp.path}\\relivetv');
  final base = env['XDG_CACHE_HOME'] ?? '${env['HOME'] ?? Directory.systemTemp.path}/.cache';
  return Directory('$base/relivetv');
}

/// File name for a logo URL: 64-bit FNV-1a, so two logos practically never share one.
String logoFileName(String url) {
  var h = 0xcbf29ce484222325;
  for (final u in url.codeUnits) {
    h = (h ^ u) * 0x100000001b3;
  }
  return h.toRadixString(16).replaceFirst('-', 'n');
}

/// A logo on disk and the colour of the tile to put it on.
typedef LogoFile = ({File file, ui.Color plate});

/// Channel logos on disk, so they are downloaded once instead of on every launch.
/// A logo is fetched again after [_keep]; "Clear cache" removes them all.
/// The tile colour is worked out once, at download, and kept in the file name.
class LogoCache {
  static const _keep = Duration(days: 30), _maxBytes = 2 << 20;
  static final _fileName = RegExp(r'^(n?[0-9a-f]+)-([0-9a-f]{8})$');
  final _ready = <String, LogoFile>{}; // by logoFileName
  final _pending = <String, Future<LogoFile?>>{};
  Future<Directory>? _opened;

  /// The logo if it's already on this device (no waiting, no flicker).
  LogoFile? known(String url) => _ready[logoFileName(url)];

  /// The logo, downloading it first if needed; null if it can't be had. A missing or broken
  /// logo isn't asked for again until the next launch; after a network failure or a busy server it is.
  Future<LogoFile?> get(String url) => _pending[url] ??= _get(url);

  Future<LogoFile?> _get(String url) async {
    try {
      final dir = await open();
      final name = logoFileName(url);
      if (_ready[name] case final hit?) return hit;
      final res = await _download(Uri.parse(url));
      final bytes = res.bodyBytes;
      if (res.statusCode == 429 || res.statusCode >= 500) throw const HttpException('busy'); // Wikimedia limits bursts
      if (res.statusCode != 200 || bytes.isEmpty || bytes.length > _maxBytes) return null;
      final ui.Color plate;
      try {
        plate = await _plateOf(bytes);
      } catch (_) {
        return null; // not an image Flutter can draw
      }
      // write whole, then rename: a half-written file is never taken for a logo
      final file = File('${dir.path}/$name-${plate.toARGB32().toRadixString(16).padLeft(8, '0')}');
      await File('${file.path}.tmp').writeAsBytes(bytes);
      await File('${file.path}.tmp').rename(file.path);
      return _ready[name] = (file: file, plate: plate);
    } catch (_) {
      _pending.remove(url); // offline or slow: worth another try when the card is next shown
      return null;
    }
  }

  // Wikimedia has most well-known channels' logos and turns bursts away: two at a time there
  final _lanes = [Future<void>.value(), Future<void>.value()];
  var _lane = 0;

  Future<http.Response> _download(Uri url) async {
    if (!url.host.endsWith('wikimedia.org')) return httpClient.get(url).timeout(const Duration(seconds: 20));
    final lane = _lane = (_lane + 1) % _lanes.length;
    final before = _lanes[lane], done = Completer<void>();
    _lanes[lane] = done.future;
    await before;
    try {
      var res = await httpClient.get(url).timeout(const Duration(seconds: 20));
      for (var wait = 1; res.statusCode == 429 && wait <= 4; wait *= 2) {
        await Future<void>.delayed(Duration(seconds: wait));
        res = await httpClient.get(url).timeout(const Duration(seconds: 20));
      }
      return res;
    } finally {
      done.complete();
    }
  }

  /// Lists what's on disk, once (called at start-up). Logos older than [_keep], leftovers and
  /// logos from before tile colours are deleted, never handed out.
  Future<Directory> open() => _opened ??= () async {
    final dir = Directory('${(await cacheRoot()).path}/logos')..createSync(recursive: true);
    final cutoff = DateTime.now().subtract(_keep);
    final files = await dir.list().where((f) => f is File).cast<File>().toList();
    await Future.wait(
      files.map((f) async {
        final m = _fileName.firstMatch(f.uri.pathSegments.last);
        try {
          if (m != null && (await f.lastModified()).isAfter(cutoff)) {
            _ready[m[1]!] = (file: f, plate: ui.Color(int.parse(m[2]!, radix: 16)));
          } else {
            await f.delete();
          }
        } catch (_) {} // already gone
      }),
    );
    return dir;
  }();

  Future<void> clear() async {
    final dir = await open();
    _ready.clear();
    _pending.clear();
    _opened = null;
    await dir.delete(recursive: true);
  }
}

Future<ui.Color> _plateOf(Uint8List bytes) async {
  final codec = await ui.instantiateImageCodec(bytes, targetWidth: 48); // enough to judge colours
  final image = (await codec.getNextFrame()).image;
  final rgba = (await image.toByteData(format: ui.ImageByteFormat.rawStraightRgba))!.buffer.asUint8List();
  final (w, h) = (image.width, image.height);
  image.dispose();
  codec.dispose();
  return plateFor(rgba, w, h);
}

/// The tile colour for a logo's pixels. A logo with its own solid background gives the tile
/// that colour, so it fills the tile edge to edge. Artwork on a transparent background gets
/// the dark or the light tile, whichever it reads better on (many logos are drawn for white pages).
ui.Color plateFor(Uint8List rgba, int w, int h) {
  int at(int x, int y) => (y * w + x) * 4;
  double linear(int v) => pow(v / 255, 2.2).toDouble();
  // how much of a shape is lost at this contrast: nothing from 2.2:1 up, everything at 1:1
  double lost(double a, double b) => max(0, log(2.2 * (min(a, b) + 0.05) / (max(a, b) + 0.05)));
  final dark = raised.computeLuminance(), light = lightPlate.computeLuminance();

  final drawn = <int>[];
  var left = w, top = h, right = -1, bottom = -1; // without transparent margins
  var lostOnDark = 0.0, lostOnLight = 0.0;
  for (var y = 0; y < h; y++) {
    for (var x = 0; x < w; x++) {
      final i = at(x, y);
      if (rgba[i + 3] < 128) continue;
      drawn.add(i);
      (left, right, top, bottom) = (min(left, x), max(right, x), min(top, y), max(bottom, y));
      final l = 0.2126 * linear(rgba[i]) + 0.7152 * linear(rgba[i + 1]) + 0.0722 * linear(rgba[i + 2]);
      lostOnDark += lost(l, dark);
      lostOnLight += lost(l, light);
    }
  }
  if (drawn.isEmpty) return raised;

  // its own background: filled, one colour along the edge (rounded corners are fine), and
  // something in it that stands out from that colour (not a frame or silhouette in one colour)
  final edge = [
    for (var x = left; x <= right; x++) ...[at(x, top), at(x, bottom)],
    for (var y = top; y <= bottom; y++) ...[at(left, y), at(right, y)],
  ].where((i) => rgba[i + 3] > 200).toList();
  final filled = drawn.length > (right - left + 1) * (bottom - top + 1) * 0.85;
  if (filled && edge.isNotEmpty) {
    int mean(int c) => edge.fold(0, (sum, i) => sum + rgba[i + c]) ~/ edge.length;
    final (r, g, b) = (mean(0), mean(1), mean(2));
    int off(int i) => (rgba[i] - r).abs() + (rgba[i + 1] - g).abs() + (rgba[i + 2] - b).abs();
    final uneven = edge.fold(0, (sum, i) => sum + off(i)) / edge.length;
    final standsOut = drawn.where((i) => off(i) > 90).length;
    if (uneven < 36 && standsOut > drawn.length * 0.02) return ui.Color.fromARGB(255, r, g, b);
  }
  return lostOnDark > lostOnLight ? lightPlate : raised;
}

final logos = LogoCache();

/// Builds every channel's search text here, off the UI thread: lazily, the first letter typed
/// in the search box would pay for all of them.
Catalog _searchable(Catalog cat) {
  for (final c in cat.channels) {
    c.searchText;
  }
  cat.byKey;
  return cat;
}

Catalog _load(String path) => _searchable(Catalog.fromJsonString(File(path).readAsStringSync()));

/// Runs in a background isolate: joins the raw files, saves the compact catalog
/// atomically (write temp, then rename) and returns it.
Catalog _buildAndSave(String dir) {
  final cat = buildCatalog((name) => File('$dir/raw/$name.json').readAsStringSync());
  File('$dir/catalog.json.tmp')
    ..writeAsStringSync(cat.toJsonString())
    ..renameSync('$dir/catalog.json');
  return _searchable(cat);
}
