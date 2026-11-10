import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

import 'catalog.dart';
import 'platform.dart';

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
      final etag = _readMeta()['etag'] as String?;
      String? newEtag;
      for (final f in ['streams', ...apiFiles.where((f) => f != 'streams')]) {
        final req = http.Request('GET', Uri.parse('$apiBase/$f.json'));
        if (f == 'streams' && etag != null && catalog.value != null) req.headers['If-None-Match'] = etag;
        final res = await client.send(req).timeout(const Duration(seconds: 30));
        if (res.statusCode == 304) {
          _writeMeta(etag); // iptv-org hasn't published anything new; check again tomorrow
          return;
        }
        if (res.statusCode != 200) throw HttpException('$f.json: HTTP ${res.statusCode}');
        if (f == 'streams') newEtag = res.headers['etag'];
        await _download(res, File('${raw.path}/$f.json'));
      }
      catalog.value = await compute(_buildAndSave, _dir.path);
      _writeMeta(newEtag);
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

/// Channel logos on disk, so they are downloaded once instead of on every launch.
/// A logo is fetched again after [_keep]; "Clear cache" removes them all.
class LogoCache {
  static const _keep = Duration(days: 30), _maxBytes = 2 << 20;
  final _files = <String, File>{}; // on disk, known this session
  final _pending = <String, Future<File?>>{};
  Directory? _dir;

  /// The logo's file if this session already knows it's on disk (no waiting, no flicker).
  File? known(String url) => _files[url];

  /// The logo's file, downloading it first if needed; null if it can't be had.
  /// A failure is not retried until the next launch.
  Future<File?> get(String url) => _pending[url] ??= _get(url);

  Future<File?> _get(String url) async {
    try {
      final dir = _dir ??= Directory('${(await cacheRoot()).path}/logos')..createSync(recursive: true);
      final file = File('${dir.path}/${logoFileName(url)}');
      if (!file.existsSync()) {
        final res = await http.get(Uri.parse(url)).timeout(const Duration(seconds: 20));
        if (res.statusCode != 200 || res.bodyBytes.isEmpty || res.bodyBytes.length > _maxBytes) return null;
        // write whole, then rename: a half-written file is never taken for a logo
        File('${file.path}.tmp')
          ..writeAsBytesSync(res.bodyBytes)
          ..renameSync(file.path);
      }
      return _files[url] = file;
    } catch (_) {
      return null;
    }
  }

  /// Deletes logos older than [_keep] (called at start-up), or all of them.
  Future<void> cleanUp({bool all = false}) async {
    final dir = Directory('${(await cacheRoot()).path}/logos');
    if (!dir.existsSync()) return;
    if (all) {
      _files.clear();
      _pending.clear();
      return dir.deleteSync(recursive: true);
    }
    final cutoff = DateTime.now().subtract(_keep);
    await for (final f in dir.list()) {
      if (f is File && (await f.lastModified()).isBefore(cutoff)) await f.delete();
    }
  }
}

final logos = LogoCache();

Catalog _load(String path) => Catalog.fromJsonString(File(path).readAsStringSync());

/// Runs in a background isolate: joins the raw files, saves the compact catalog
/// atomically (write temp, then rename) and returns it.
Catalog _buildAndSave(String dir) {
  final cat = buildCatalog((name) => File('$dir/raw/$name.json').readAsStringSync());
  File('$dir/catalog.json.tmp')
    ..writeAsStringSync(cat.toJsonString())
    ..renameSync('$dir/catalog.json');
  return cat;
}
