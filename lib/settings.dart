import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Everything reLiveTV remembers lives here, on this device only.
late final SharedPreferences prefs;

/// Keep playing (audio, picture-in-picture on Android) after leaving the app. Off by default.
final backgroundPlay = ValueNotifier(false);

/// Watch page in theater mode (video full width) on wide screens. Remembered, like YouTube.
final theater = ValueNotifier(false);

/// Keys of the channels opened last, newest first. Shown on Home; never leaves the device.
final recent = ValueNotifier<List<String>>(const []);

/// [list] with [key] moved to the front, at most [max] long.
List<String> pushRecent(List<String> list, String key, {int max = 12}) => [key, ...list.where((k) => k != key)].take(max).toList();

void rememberWatched(String key) {
  recent.value = pushRecent(recent.value, key);
  prefs.setStringList('recent', recent.value);
}

Future<void> initSettings() async {
  prefs = await SharedPreferences.getInstance();
  recent.value = prefs.getStringList('recent') ?? const [];
  backgroundPlay.value = prefs.getBool('backgroundPlay') ?? false;
  backgroundPlay.addListener(() => prefs.setBool('backgroundPlay', backgroundPlay.value));
  theater.value = prefs.getBool('theater') ?? false;
  theater.addListener(() => prefs.setBool('theater', theater.value));
}

/// Stream URLs that failed every attempt on this device, with when. Used only to
/// try them last for a day; never uploaded, never used to hide anything.
const _failedKey = 'failedStreams', _failedFor = Duration(hours: 24);

Set<String> recentlyFailed() {
  final cutoff = DateTime.now().subtract(_failedFor).millisecondsSinceEpoch;
  final kept = <String>[];
  final urls = <String>{};
  for (final entry in prefs.getStringList(_failedKey) ?? const <String>[]) {
    final i = entry.indexOf(' ');
    if (i < 0 || (int.tryParse(entry.substring(0, i)) ?? 0) < cutoff) continue; // expired
    kept.add(entry);
    urls.add(entry.substring(i + 1));
  }
  prefs.setStringList(_failedKey, kept);
  return urls;
}

void rememberFailed(String url) {
  final list = [...?prefs.getStringList(_failedKey), '${DateTime.now().millisecondsSinceEpoch} $url'];
  prefs.setStringList(_failedKey, list.length > 500 ? list.sublist(list.length - 500) : list);
}
