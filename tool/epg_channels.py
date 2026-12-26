"""Builds the channel list for iptv-org's schedule grabber: every channel reLiveTV
can play that has a schedule on one of the sites in tool/epg_sites.txt, in every
language those sites offer (one site per channel and language), plus each channel's
language order (best first), the streams with a listing of their own and the exactly
matched channels, for the splitter. Listings must be for a version (feed) of
the channel that a stream plays: Pluto streams are matched by the id in their address,
the rest by feed, then by time zone; a listing from another time zone is left out.

Usage: python3 tool/epg_channels.py tool/epg_sites.txt channels.xml channel_langs.json
"""
import json
import re
import sys
import urllib.request
from datetime import datetime, timezone
from xml.sax.saxutils import escape, quoteattr
from zoneinfo import ZoneInfo

API = "https://iptv-org.github.io/api"


def get(name):
    with urllib.request.urlopen(f"{API}/{name}.json", timeout=120) as r:
        return json.load(r)


# feeds.json uses ISO 639-3 ("eng"), guides.json uses ISO 639-1 ("en")
ISO3_TO_1 = {
    "eng": "en", "spa": "es", "fra": "fr", "por": "pt", "deu": "de", "ita": "it", "rus": "ru", "ara": "ar",
    "zho": "zh", "cmn": "zh", "yue": "zh", "hin": "hi", "tur": "tr", "pol": "pl", "nld": "nl", "ron": "ro",
    "ces": "cs", "slk": "sk", "ell": "el", "hun": "hu", "swe": "sv", "dan": "da", "nor": "no", "nob": "no",
    "fin": "fi", "hrv": "hr", "srp": "sr", "bos": "bs", "slv": "sl", "bul": "bg", "ukr": "uk", "bel": "be",
    "sqi": "sq", "mkd": "mk", "lit": "lt", "lav": "lv", "est": "et", "kor": "ko", "jpn": "ja", "ind": "id",
    "msa": "ms", "zsm": "ms", "tha": "th", "vie": "vi", "fil": "tl", "tgl": "tl", "heb": "he", "fas": "fa",
    "pes": "fa", "urd": "ur", "ben": "bn", "tam": "ta", "tel": "te", "mar": "mr", "guj": "gu", "kan": "kn",
    "mal": "ml", "pan": "pa", "cat": "ca", "glg": "gl", "eus": "eu", "isl": "is", "gle": "ga", "kat": "ka",
    "hye": "hy", "aze": "az", "kaz": "kk", "uzb": "uz", "mon": "mn", "swa": "sw", "afr": "af", "amh": "am",
}

PLUTO = re.compile(r"//jmp2\.uk/plu-([0-9a-f]{24})\b")  # Pluto's own channel id
TIMESHIFT = re.compile(r"plus\d", re.I)  # "Plus1" feeds: same time zone, an hour later
SAFE_FEED = re.compile(r"^[A-Za-z0-9]{1,40}$")  # becomes part of a file name


def offsets(feed, at):
    """UTC offsets a feed is broadcast in; empty when unknown."""
    out = set()
    for z in (feed or {}).get("timezones") or ():
        try:
            out.add(at.astimezone(ZoneInfo(z)).utcoffset())
        except (KeyError, ValueError, OSError):
            pass
    return out


def build(sites, streams, channels, blocklist, guides, feeds=()):
    """Pure: returns (<channel> lines, {channel: [languages, best first]},
    {channel: {stream: file}}, [channels matched by Pluto id]). A stream is "plu-<Pluto id>"
    or "f-<feed>", its file the language or the stream's own name.
    One guide source per channel and language (first site in `sites` wins). Language
    order: the channel's main language, its other languages, English, then the rest
    (a US channel listed by a Russian site must not default to Russian listings)."""
    hidden = {b.get("channel") for b in blocklist}
    hidden |= {c["id"] for c in channels if c.get("closed") or c.get("is_nsfw")}
    playable = {
        s["channel"] for s in streams
        if s.get("channel") and str(s.get("url", "")).startswith(("http://", "https://"))
    } - hidden
    rank = {s: i for i, s in enumerate(sites)}
    main_lang, spoken = {}, {}  # channel -> main language / all its languages, as ISO 639-1
    for f in sorted(feeds, key=lambda f: not f.get("is_main")):  # main feed first
        langs = [ISO3_TO_1[c] for c in f.get("languages") or () if c in ISO3_TO_1]
        if langs:
            main_lang.setdefault(f.get("channel"), langs[0])
            spoken.setdefault(f.get("channel"), set()).update(langs)

    def fit(ch, lang):
        if lang == main_lang.get(ch):
            return 0  # the channel's main language
        if lang in spoken.get(ch, ()):
            return 1  # another language it broadcasts in (e.g. a second audio track)
        return 2 if lang == "en" else 3

    by_channel, main_feed = {}, {}  # channel -> {feed id: feed} / its main feed's id
    for f in feeds:
        by_channel.setdefault(f.get("channel"), {})[f.get("id")] = f
        if f.get("is_main"):
            main_feed[f.get("channel")] = f.get("id")
    other_feeds = {}  # channel -> feeds played by streams that aren't Pluto's
    played, pluto, total = {}, {}, {}  # channel -> feeds its streams play / Pluto ids, main feed first / stream count
    for s in sorted(streams, key=lambda s: s.get("feed") not in (None, main_feed.get(s.get("channel")))):
        ch, url = s.get("channel"), str(s.get("url", ""))
        if ch not in playable or not url.startswith(("http://", "https://")):
            continue
        played.setdefault(ch, set()).add(s.get("feed") or main_feed.get(ch))
        total[ch] = total.get(ch, 0) + 1
        if m := PLUTO.search(url):
            pluto.setdefault(ch, []).append(m[1])
        elif feed := s.get("feed") or main_feed.get(ch):
            other_feeds.setdefault(ch, set()).add(feed)

    at = datetime.now(timezone.utc)

    def match(ch, feed):
        """0: a stream plays this feed, 1: same time zone (or unknown), None: another schedule."""
        feed, known = feed or main_feed.get(ch), by_channel.get(ch, {})
        if feed in played[ch]:
            return 0
        if TIMESHIFT.search(feed or ""):
            return None
        mine, theirs = offsets(known.get(feed), at), [
            offsets(known.get(p), at) for p in played[ch] if not TIMESHIFT.search(p or "")
        ]
        return 1 if any(not mine or not t or mine & t for t in theirs) else None

    best = {}  # (channel, lang) -> (score, guide entry), lowest score wins

    def offer(ch, lang, score, e):
        if (ch, lang) not in best or score < best[(ch, lang)][0]:
            best[(ch, lang)] = (score, e)

    by_id = {e["site_id"]: e for e in guides if e.get("site") == "pluto.tv" and e.get("site_id")}
    for ch, ids in pluto.items() if "pluto.tv" in rank else ():
        mostly = 2 * len(ids) >= total[ch]  # otherwise the stream that plays is probably not Pluto's
        for i, pid in enumerate(ids):
            if e := by_id.get(pid):
                offer(ch, e.get("lang") or "en", (-1 if mostly else 0, rank["pluto.tv"], i), {**e, "channel": ch, "feed": None})
    for e in guides:
        ch, site = e.get("channel"), e.get("site")
        if ch not in playable or site not in rank or not e.get("site_id"):
            continue
        if ch in pluto and (site == "pluto.tv" or e["site_id"].startswith("PlutoTV/")) and e["site_id"].split("#")[-1] not in pluto[ch]:
            continue  # Pluto's version for another country
        fits = match(ch, e.get("feed"))
        if fits is not None:
            offer(ch, e.get("lang") or "en", (fits, rank[site], 0), e)
    lines, order, own, exact = [], {}, {}, []

    def line(xmltv_id, lang, e):
        lines.append(
            f'  <channel site={quoteattr(e["site"])} lang={quoteattr(lang)} '
            f'xmltv_id={quoteattr(xmltv_id)} site_id={quoteattr(e["site_id"])}>{escape(e.get("site_name") or e["channel"])}</channel>'
        )

    for (ch, lang), (_, e) in sorted(best.items(), key=lambda kv: kv[0]):
        line(ch + (f"@{e['feed']}" if e.get("feed") else ""), lang, e)
        order.setdefault(ch, []).append(lang)

    def same_programmes(ch, a, b):  # SD and HD, not East and West, nor +1
        if [m and m[0].lower() for m in map(TIMESHIFT.search, (a or "", b or ""))].count(None) == 1:
            return False
        a, b = (by_channel.get(ch, {}).get(f, {}) for f in (a, b))
        return all(a.get(k) == b.get(k) for k in ("timezones", "broadcast_area", "languages"))

    per_feed = {}  # (channel, feed) -> its listings
    for e in guides:
        ch, site = e.get("channel"), e.get("site")
        if ch in order and site in rank and site != "pluto.tv" and e.get("site_id") and not e["site_id"].startswith("PlutoTV/"):
            per_feed.setdefault((ch, e.get("feed") or main_feed.get(ch)), []).append(e)
    for ch, langs in order.items():
        langs.sort(key=lambda l: (best[(ch, l)][0][0] >= 0, fit(ch, l), best[(ch, l)][0]))  # the stream's own Pluto listing first
        default = best[(ch, langs[0])][1]
        if default["site"] == "pluto.tv" and default["site_id"] in pluto.get(ch, ()):
            exact.append(ch)
        files = {}
        for pid in dict.fromkeys(pluto.get(ch, ())):
            if e := by_id.get(pid):
                lang = e.get("lang") or "en"
                shared = best.get((ch, lang), (0, {}))[1].get("site_id") == pid
                files[f"plu-{pid}"] = lang if shared else f"plu-{pid}"
                if not shared:
                    line(f"{ch}@~plu-{pid}", lang, {**e, "channel": ch})
        for feed in sorted(other_feeds.get(ch, ())):
            if not SAFE_FEED.match(feed) or (default["site"] != "pluto.tv" and same_programmes(ch, feed, default.get("feed") or main_feed.get(ch))):
                continue
            if found := per_feed.get((ch, feed)):
                e = min(found, key=lambda e: (fit(ch, e.get("lang") or "en"), rank[e["site"]]))
                lang = e.get("lang") or "en"
                shared = best.get((ch, lang), (0, {}))[1] is e
                files[f"f-{feed}"] = lang if shared else f"f-{feed}"
                if not shared:
                    line(f"{ch}@~f-{feed}", lang, e)
        if f := files.get(f"f-{main_feed.get(ch)}"):
            files["f-"] = f  # streams that don't say which feed they play
        # the channel's main file is the default, except for Pluto: its streams are always named, so
        # that a language the viewer prefers can't bring up another country's version
        files = {k: v for k, v in files.items() if v != langs[0] or k.startswith("plu-")}
        if files:
            own[ch] = files
    return lines, order, own, exact


def well_known(guides, order, least=3):
    """Channels many listing sites carry, most first: the best sign there is of what people know."""
    sites = {}
    for e in guides:
        if e.get("channel") and e["channel"] in order:  # both lists have entries without one
            sites.setdefault(e["channel"], set()).add(e.get("site"))
    return sorted((c for c, s in sites.items() if len(s) >= least), key=lambda c: (-len(sites[c]), c))


def main(sites_file, out, langs_out):
    sites = [l.strip() for l in open(sites_file) if l.strip() and not l.lstrip().startswith("#")]
    lines, order, own, exact = build(sites, streams := get("streams"), get("channels"), get("blocklist"), guides := get("guides"), get("feeds"))
    with open(out, "w", encoding="utf-8") as f:
        f.write('<?xml version="1.0" encoding="UTF-8"?>\n<channels>\n' + "\n".join(lines) + "\n</channels>\n")
    with open(langs_out, "w", encoding="utf-8") as f:
        json.dump({"langs": order, "streams": own, "exact": exact, "known": well_known(guides, {s.get("channel") for s in streams})}, f, separators=(",", ":"))
    print(f"{len(order)} channels, {len(lines)} channel-language sources from {len(sites)} sites; "
          f"{sum(map(len, own.values()))} streams with their own, {len(exact)} channels matched exactly")


if __name__ == "__main__":
    main(*sys.argv[1:4])
