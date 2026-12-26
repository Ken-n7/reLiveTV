import 'dart:convert';
import 'dart:io';

import 'catalog.dart' show Channel, StreamSource, cleanText;
import 'data.dart' show cacheRoot, httpClient;
import 'failover.dart' show orderSources;
import 'settings.dart';

/// Published twice a day by .github/workflows/schedules.yml (iptv-org's grabber).
const scheduleBase = String.fromEnvironment('SCHEDULE_BASE', defaultValue: 'https://ken-n7.github.io/reLiveTV/schedules'); // overridable for tests
final _safeId = RegExp(r'^[A-Za-z0-9][A-Za-z0-9._-]{0,99}$');

class Programme {
  final DateTime start, stop; // UTC
  final String title;
  const Programme(this.start, this.stop, this.title);

  /// 0 at the start, 1 at the end.
  double progressAt(DateTime t) => (t.difference(start).inSeconds / stop.difference(start).inSeconds).clamp(0.0, 1.0);
}

/// One channel's schedule file → programmes, sorted. Malformed entries are skipped.
List<Programme> parseSchedule(String text) {
  final out = <Programme>[];
  final j = jsonDecode(text);
  final list = j is Map ? j['p'] : null;
  if (list is! List) return out;
  for (final p in list) {
    if (p is! List || p.length < 3 || p[0] is! int || p[1] is! int) continue;
    final title = cleanText(p[2], 120);
    if (title == null || (p[1] as int) <= (p[0] as int)) continue;
    out.add(
      Programme(
        DateTime.fromMillisecondsSinceEpoch((p[0] as int) * 1000, isUtc: true),
        DateTime.fromMillisecondsSinceEpoch((p[1] as int) * 1000, isUtc: true),
        title,
      ),
    );
  }
  return out..sort((a, b) => a.start.compareTo(b.start));
}

/// What's on at [t], what's next, and a few after that.
({Programme? now, Programme? next, List<Programme> later}) nowNext(List<Programme> ps, DateTime t, {int later = 4}) {
  final upcoming = ps.where((p) => p.stop.isAfter(t)).toList();
  final now = upcoming.isNotEmpty && !upcoming.first.start.isAfter(t) ? upcoming.first : null;
  final rest = now == null ? upcoming : upcoming.skip(1).toList();
  return (now: now, next: rest.firstOrNull, later: rest.skip(1).take(later).toList());
}

/// Wall-clock time of [utc] in a zone [offsetMinutes] from UTC; null = this device's zone.
DateTime wallClock(DateTime utc, int? offsetMinutes) => offsetMinutes == null ? utc.toLocal() : utc.toUtc().add(Duration(minutes: offsetMinutes));

/// Which zone schedule times are shown in: 'local' (device), 'channel', or an IANA id.
String get scheduleZone => prefs.getString('scheduleZone') ?? 'local';
set scheduleZone(String v) => prefs.setString('scheduleZone', v);

/// A channel's schedule in one language, plus the languages it is available in.
class ScheduleData {
  final List<Programme> programmes;
  final String? lang;
  final List<String> langs;
  final Map<String, String> streams; // streams whose listings differ ([streamKeys]) -> their file
  const ScheduleData(this.programmes, {this.lang, this.langs = const [], this.streams = const {}});
  static const empty = ScheduleData([]);
}

final _langCode = RegExp(r'^[a-z]{2,3}$');
final _fileName = RegExp(r'^[A-Za-z0-9-]{1,60}$');

/// One schedule file → [ScheduleData]. Older files have no "lang"/"langs" fields.
ScheduleData parseScheduleFile(String text) {
  final j = jsonDecode(text);
  final lang = j is Map && j['lang'] is String && _langCode.hasMatch(j['lang'] as String) ? j['lang'] as String : null;
  final langs = j is Map && j['langs'] is List
      ? [
          for (final l in j['langs'] as List)
            if (l is String && _langCode.hasMatch(l)) l,
        ]
      : <String>[];
  final streams = {
    if (j is Map && j['streams'] is Map)
      for (final MapEntry(:key, :value) in (j['streams'] as Map).entries)
        if (key is String && value is String && _fileName.hasMatch(value)) key: value,
  };
  return ScheduleData(parseSchedule(text), lang: lang, langs: langs, streams: streams);
}

/// Language the viewer picked for schedules (null = each channel's default). Saved on the device.
String? get scheduleLang => prefs.getString('scheduleLang');
set scheduleLang(String? v) => v == null ? prefs.remove('scheduleLang') : prefs.setString('scheduleLang', v);

/// Which language file to fetch besides the default, if any: the viewer's choice
/// when this channel offers it and it isn't already the default.
String? extraLanguage(ScheduleData def, String? preferred) => preferred != null && preferred != def.lang && def.langs.contains(preferred) ? preferred : null;

/// Channels whose schedule was matched by the stream's own id, with its language; and the place of
/// the best known channels, 0 the best known.
typedef ScheduleIndex = ({Map<String, String> exact, Map<String, int> known});
const ScheduleIndex emptyIndex = (exact: {}, known: {});

final _plutoId = RegExp(r'//jmp2\.uk/plu-([0-9a-f]{24})\b');

/// What a schedule file may call [s], best first: Pluto's id in the address, or the version it plays.
List<String> streamKeys(StreamSource s) {
  final id = _plutoId.firstMatch(s.url)?.group(1);
  return [if (id != null) 'plu-$id' else 'f-${s.feed ?? ''}'];
}

/// Fetches a channel's schedule only when it's watched or shown, and keeps it on the device.
/// It is looked up again after [_recheck], as listings change and are published twice a day;
/// until then, or while offline, the kept one is used.
class ScheduleStore {
  final _memory = <String, ({ScheduleData data, DateTime until})>{};
  final _loading = <String, Future<ScheduleData>>{}; // a channel can be on screen twice (Recently watched and My List)
  static const _recheck = Duration(hours: 6), _retry = Duration(minutes: 10), _maxBytes = 256 << 10;

  Future<Directory> _dir() async => Directory('${(await cacheRoot()).path}/schedules')..createSync(recursive: true);

  /// Something to show; a main file may also only name the files of single streams.
  bool _useful(ScheduleData d) => _running(d) || (d.programmes.isEmpty && d.streams.isNotEmpty);

  bool _running(ScheduleData d) => d.programmes.isNotEmpty && d.programmes.last.stop.isAfter(DateTime.now().toUtc());

  /// The schedule of [stream], by default the one [c] would start with: its own listings when
  /// they differ from the channel's, else the viewer's preferred language when available.
  Future<ScheduleData> load(Channel c, [StreamSource? stream]) async {
    final id = c.id;
    if (id == null || !_safeId.hasMatch(id)) return ScheduleData.empty;
    final def = await _fetch('$id.json');
    if (def.streams.isNotEmpty && c.streams.isNotEmpty) {
      final s = stream ?? c.streams[orderSources(c.streams, recentlyFailed()).first];
      final own = [for (final k in streamKeys(s)) ?def.streams[k]].firstOrNull;
      if (own != null) {
        // in the stream's language only, and rather nothing than another version's
        final data = own == def.lang ? def : await _fetch('$id.$own.json');
        return ScheduleData(data.programmes, lang: data.lang);
      }
    }
    final extra = extraLanguage(def, scheduleLang);
    if (extra == null) return def;
    final alt = await _fetch('$id.$extra.json');
    return alt.programmes.isEmpty ? def : alt;
  }

  Future<ScheduleData> _fetch(String name) {
    final mem = _memory[name];
    if (mem != null && DateTime.now().isBefore(mem.until) && (mem.data.programmes.isEmpty || _running(mem.data))) return Future.value(mem.data);
    return _loading[name] ??= _fetchNow(name).whenComplete(() {
      _loading.remove(name);
    });
  }

  ScheduleData _keep(String name, ScheduleData d, Duration time) {
    _memory[name] = (data: d, until: DateTime.now().add(time));
    return d;
  }

  Future<ScheduleData> _fetchNow(String name) async {
    final file = File('${(await _dir()).path}/$name');
    ScheduleData? kept;
    if (file.existsSync()) {
      try {
        final d = parseScheduleFile(file.readAsStringSync());
        if (_useful(d)) {
          kept = d;
          final left = _recheck - DateTime.now().difference(file.lastModifiedSync());
          if (left > Duration.zero) return _keep(name, d, left);
        }
      } catch (_) {}
    }
    try {
      // nobody should wait long for a newer copy of what is already here
      final res = await httpClient.get(Uri.parse('$scheduleBase/$name')).timeout(Duration(seconds: kept == null ? 10 : 3));
      if (res.statusCode == 200 && res.bodyBytes.length <= _maxBytes) {
        final body = utf8.decode(res.bodyBytes);
        final d = parseScheduleFile(body);
        if (_useful(d)) {
          file.writeAsStringSync(body);
          return _keep(name, d, _recheck);
        }
      } else if (res.statusCode == 404) {
        if (kept != null) file.deleteSync(); // withdrawn, e.g. it was for another version of the channel
        return _keep(name, ScheduleData.empty, _recheck);
      }
    } catch (_) {
      // offline or slow: what is here, else no schedule this time
      return kept == null ? ScheduleData.empty : _keep(name, kept, _retry);
    }
    return _keep(name, kept ?? ScheduleData.empty, kept == null ? const Duration(hours: 1) : _retry);
  }

  Future<ScheduleIndex>? _index;
  DateTime _indexAt = DateTime(0);

  /// What is known about all channels. Empty when offline on a first launch.
  Future<ScheduleIndex> index() {
    if (_index != null && DateTime.now().difference(_indexAt) < _recheck) return _index!;
    _indexAt = DateTime.now();
    return _index = _loadIndex().then((i) {
      if (i.exact.isEmpty) _index = null; // ask again next time
      return i;
    });
  }

  Future<ScheduleIndex> _loadIndex() async {
    ScheduleIndex parse(String text) {
      final j = jsonDecode(text);
      return (
        exact: {
          if (j case {'exact': final Map ids})
            for (final MapEntry(:key, :value) in ids.entries)
              if (key is String && value is String) key: value,
        },
        known: {
          if (j case {'known': final List ids})
            for (final (i, id) in ids.indexed)
              if (id is String) id: i,
        },
      );
    }

    final file = File('${(await _dir()).path}/index.json');
    try {
      final here = file.existsSync() ? file.readAsStringSync() : null;
      if (here != null && DateTime.now().difference(file.lastModifiedSync()) < _recheck) return parse(here);
      try {
        final res = await httpClient.get(Uri.parse('$scheduleBase/index.json')).timeout(const Duration(seconds: 10));
        if (res.statusCode == 200) {
          final i = parse(res.body);
          file.writeAsStringSync(res.body);
          return i;
        }
      } catch (_) {}
      return here == null ? emptyIndex : parse(here);
    } catch (_) {
      return emptyIndex;
    }
  }

  /// Deletes schedules that have run out (called at start-up). They cover two days, so the
  /// file's age says it without reading them all.
  Future<void> cleanUp() async {
    final cutoff = DateTime.now().subtract(const Duration(days: 3));
    await for (final f in (await _dir()).list()) {
      if (f is File && (await f.lastModified()).isBefore(cutoff)) await f.delete();
    }
  }
}

final schedules = ScheduleStore();

/// Language names in their own language, for the schedule's language menu.
const _languageNames = {
  'en': 'English',
  'es': 'Español',
  'fr': 'Français',
  'de': 'Deutsch',
  'it': 'Italiano',
  'pt': 'Português',
  'ru': 'Русский',
  'uk': 'Українська',
  'pl': 'Polski',
  'nl': 'Nederlands',
  'ro': 'Română',
  'cs': 'Čeština',
  'sk': 'Slovenčina',
  'hu': 'Magyar',
  'el': 'Ελληνικά',
  'tr': 'Türkçe',
  'ar': 'العربية',
  'he': 'עברית',
  'fa': 'فارسی',
  'hi': 'हिन्दी',
  'bn': 'বাংলা',
  'ta': 'தமிழ்',
  'te': 'తెలుగు',
  'zh': '中文',
  'ja': '日本語',
  'ko': '한국어',
  'th': 'ไทย',
  'vi': 'Tiếng Việt',
  'id': 'Bahasa Indonesia',
  'ms': 'Bahasa Melayu',
  'tl': 'Filipino',
  'sv': 'Svenska',
  'da': 'Dansk',
  'no': 'Norsk',
  'fi': 'Suomi',
  'hr': 'Hrvatski',
  'sr': 'Српски',
  'bs': 'Bosanski',
  'sl': 'Slovenščina',
  'bg': 'Български',
  'sq': 'Shqip',
  'mk': 'Македонски',
  'lt': 'Lietuvių',
  'lv': 'Latviešu',
  'et': 'Eesti',
  'ka': 'ქართული',
  'hy': 'Հայերեն',
  'az': 'Azərbaycanca',
  'kk': 'Қазақ',
  'ca': 'Català',
};

String languageName(String code) => _languageNames[code] ?? code.toUpperCase();
