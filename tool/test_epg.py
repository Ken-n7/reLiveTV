"""Self-check for the schedule tools: python3 tool/test_epg.py"""
import os
import sys
import tempfile

sys.path.insert(0, os.path.dirname(__file__))
from epg_channels import build, well_known  # noqa: E402
from grab_report import report  # noqa: E402
from split_epg import parse_time, publish, split  # noqa: E402
import json  # noqa: E402
from pathlib import Path  # noqa: E402


def test_build():
    lines, *_ = build(
        sites=["first.com", "second.com"],
        streams=[{"channel": c, "url": "https://x/" + c} for c in ("A.ph", "B.us", "Old.us", "Blocked.us")]
        + [{"channel": "Rtmp.us", "url": "rtmp://x"}],
        channels=[{"id": "Old.us", "closed": "2020-01-01"}],
        blocklist=[{"channel": "Blocked.us"}],
        guides=[
            {"channel": "A.ph", "feed": "HD", "site": "second.com", "site_id": "a2", "site_name": "A", "lang": "fil"},
            {"channel": "A.ph", "feed": None, "site": "first.com", "site_id": "a1", "site_name": "A & Co", "lang": "fil"},
            {"channel": "B.us", "feed": None, "site": "other.com", "site_id": "b", "site_name": "B"},
            {"channel": "Old.us", "site": "first.com", "site_id": "o"},
            {"channel": "Blocked.us", "site": "first.com", "site_id": "x"},
            {"channel": "Rtmp.us", "site": "first.com", "site_id": "r"},
            {"channel": "Gone.us", "site": "first.com", "site_id": "g"},  # no stream
        ],
    )
    assert len(lines) == 1, lines  # both A.ph sources are Filipino: first.com wins; other.com is not a chosen site
    assert 'site="first.com"' in lines[0] and 'xmltv_id="A.ph"' in lines[0] and "A &amp; Co" in lines[0]


def test_languages():
    guides = [
        {"channel": "CN.us", "site": "ru-site.com", "site_id": "1", "lang": "ru"},
        {"channel": "CN.us", "site": "mx-site.com", "site_id": "6", "lang": "es"},
        {"channel": "CN.us", "site": "us-site.com", "site_id": "2", "lang": "en"},
        {"channel": "CN.us", "site": "other-en.com", "site_id": "7", "lang": "en"},  # same language, lower priority
        {"channel": "Canal.mx", "site": "ru-site.com", "site_id": "3", "lang": "ru"},
        {"channel": "Canal.mx", "site": "us-site.com", "site_id": "4", "lang": "en"},
        {"channel": "Canal.mx", "site": "mx-site.com", "site_id": "5", "lang": "es"},
    ]
    feeds = [
        {"channel": "CN.us", "is_main": False, "languages": ["spa"]},  # Spanish audio feed
        {"channel": "CN.us", "is_main": True, "languages": ["eng", "spa"]},
        {"channel": "Canal.mx", "is_main": True, "languages": ["spa"]},
    ]
    streams = [{"channel": c, "url": "https://x/" + c} for c in ("CN.us", "Canal.mx")]
    sites = ["ru-site.com", "mx-site.com", "us-site.com", "other-en.com"]
    lines, order, *_ = build(sites, streams, [], [], guides, feeds)
    assert len(lines) == 6, lines  # every language once per channel
    assert not any("other-en.com" in l for l in lines), "one site per channel and language"
    assert order["CN.us"] == ["en", "es", "ru"], order  # main language, then other spoken, then the rest
    assert order["Canal.mx"] == ["es", "en", "ru"], order
    _, order, *_ = build(sites[:3], streams[:1], [], [], guides[:3], [])
    assert order["CN.us"][0] == "en", "without language info, English first"


def test_versions():
    """Listings must be for the version of the channel that a stream plays."""
    us, uk, br = "a" * 24, "b" * 24, "c" * 24
    streams = [
        {"channel": "Fast.us", "feed": "US", "url": f"https://jmp2.uk/plu-{us}.m3u8"},
        {"channel": "Fast.us", "feed": "Brazil", "url": f"https://jmp2.uk/plu-{br}.m3u8"},
        {"channel": "Mixed.us", "feed": "US", "url": f"https://jmp2.uk/plu-{uk}.m3u8"},
        {"channel": "Mixed.us", "feed": "US", "url": "https://x/1"},
        {"channel": "Mixed.us", "feed": "US", "url": "https://x/2"},
        {"channel": "Movies.uk", "feed": None, "url": "https://x/3"},
        {"channel": "Show.us", "feed": "Canada", "url": "https://x/4"},
        {"channel": "Odd.us", "feed": "East", "url": "https://x/5"},
        {"channel": "Late.uk", "feed": "Plus1", "url": "https://x/6"},
        {"channel": "Lone.us", "feed": "US", "url": f"https://jmp2.uk/plu-{'d' * 24}.m3u8"},
    ]
    feeds = [
        {"channel": "Fast.us", "id": "US", "is_main": True, "languages": ["eng"], "timezones": ["America/New_York"]},
        {"channel": "Movies.uk", "id": "SD", "is_main": True, "timezones": ["Europe/London"]},
        {"channel": "Movies.uk", "id": "HD", "timezones": ["Europe/London"]},
        {"channel": "Movies.uk", "id": "Plus1", "timezones": ["Europe/London"]},
        {"channel": "Show.us", "id": "Canada", "is_main": True, "timezones": ["America/Toronto"]},
        {"channel": "Show.us", "id": "Germany", "timezones": ["Europe/Berlin"]},
        {"channel": "Odd.us", "id": "East", "is_main": True, "timezones": ["Not/AZone"]},
    ]
    guides = [
        {"channel": "Fast.us", "feed": "US", "site": "first.com", "site_id": "f1", "lang": "en"},
        {"channel": "Elsewhere.us", "feed": "US", "site": "pluto.tv", "site_id": us, "lang": "en"},  # filed under another channel
        {"channel": "Fast.us", "feed": "Brazil", "site": "pluto.tv", "site_id": br, "lang": "pt"},
        {"channel": "Mixed.us", "feed": "US", "site": "pluto.tv", "site_id": uk, "lang": "en"},
        {"channel": "Mixed.us", "feed": "US", "site": "first.com", "site_id": "m1", "lang": "en"},
        {"channel": "Movies.uk", "feed": "Plus1", "site": "first.com", "site_id": "plus1", "lang": "en"},
        {"channel": "Movies.uk", "feed": "HD", "site": "second.com", "site_id": "hd", "lang": "en"},
        {"channel": "Show.us", "feed": "Germany", "site": "first.com", "site_id": "de", "lang": "de"},
        {"channel": "Late.uk", "feed": "SD", "site": "first.com", "site_id": "early", "lang": "en"},
        {"channel": "Lone.us", "feed": "US", "site": "pluto.tv", "site_id": "e" * 24, "lang": "en"},
        {"channel": "Lone.us", "feed": "US", "site": "first.com", "site_id": "PlutoTV/uk#" + "e" * 24, "lang": "en"},
        {"channel": "Odd.us", "feed": "West", "site": "first.com", "site_id": "odd", "lang": "en"},
    ]
    lines, order, own, exact = build(["first.com", "second.com", "pluto.tv"], streams, [], [], guides, feeds)
    text = "\n".join(lines)
    assert f'xmltv_id="Fast.us" site_id="{us}"' in text and '"f1"' not in text, "the stream's own Pluto id wins"
    assert order["Fast.us"] == ["en", "pt"], order
    assert own["Fast.us"] == {f"plu-{us}": "en", f"plu-{br}": "pt"}, "each stream is told its file"
    assert exact == ["Fast.us"], exact
    assert own["Mixed.us"] == {f"plu-{uk}": f"plu-{uk}"}, "Pluto's stream keeps its own listing"
    assert '"m1"' in text and f'xmltv_id="Mixed.us" site_id="{uk}"' not in text, "mostly other streams: Pluto's listing doesn't jump the queue"
    assert '"hd"' in text and "plus1" not in text, "a +1 feed is an hour late"
    assert "Show.us" not in order, "another time zone: better no schedule than a wrong one"
    assert "Late.uk" not in order, "only a +1 stream: the normal listing is an hour early"
    assert "Lone.us" not in order, "another country's Pluto id"
    assert '"odd"' in text, "unknown time zones are kept"


def test_well_known():
    guides = [{"channel": c, "site": s} for c, n in (("Few.us", 2), ("Many.us", 5), ("Some.us", 3), ("Dead.us", 9)) for s in "abcdefghi"[:n]]
    guides += [{"channel": None, "site": s} for s in "abcd"]
    assert well_known(guides + guides, {None, "Few.us", "Many.us", "Some.us"}) == ["Many.us", "Some.us"]


def test_publish():
    progs = [[100, 200, "Show"]]
    by_lang = {"ru": {"CN.us": progs, "CN.us~f-West": progs}, "en": {"CN.us": progs, "B.uk": progs, "Solo.us~plu-9": progs}}
    plan = {
        "langs": {"CN.us": ["en", "es", "ru"], "B.uk": ["en"], "Gone.uk": ["en"]},
        "streams": {"CN.us": {"plu-1": "ru", "plu-2": "es", "f-West": "f-West", "f-North": "f-North"}, "Solo.us": {"plu-9": "plu-9"}},
        "exact": ["B.uk", "Gone.uk"],
    }
    with tempfile.TemporaryDirectory() as d:
        n = publish(by_lang, plan, Path(d), now=50)
        assert n == 3
        default = json.loads((Path(d) / "CN.us.json").read_text())
        assert default["lang"] == "en" and default["langs"] == ["en", "ru"], default  # es had no listings
        assert json.loads((Path(d) / "CN.us.ru.json").read_text())["lang"] == "ru"
        assert json.loads((Path(d) / "B.uk.json").read_text())["langs"] == ["en"]
        assert json.loads((Path(d) / "index.json").read_text())["channels"] == ["B.uk", "CN.us", "Solo.us"]
        assert json.loads((Path(d) / "index.json").read_text())["exact"] == {"B.uk": "en"}
        assert default["streams"] == plan["streams"]["CN.us"], "also the ones that could not be grabbed"
        assert json.loads((Path(d) / "Solo.us.json").read_text())["streams"] == {"plu-9": "plu-9"}, "main listing failed, the stream's own is still found"
        assert (Path(d) / "Solo.us.plu-9.json").exists()
        assert json.loads((Path(d) / "CN.us.f-West.json").read_text())["p"] == progs


def test_split():
    now = parse_time("20261102100000 +0000")
    assert parse_time("20261102180000 +0800") == now, "offsets become UTC"
    assert parse_time("20261102100000") == now, "no offset = UTC"
    xml = """<tv>
  <programme channel="A.ph@HD" start="20261102090000 +0000" stop="20261102095900 +0000"><title>Over</title></programme>
  <programme channel="A.ph@HD" start="20261102100000 +0000" stop="20261102110000 +0000"><title>Now
 news </title></programme>
  <programme channel="A.ph@HD" start="20261102110000 +0000" stop="20261102120000 +0000"><title>Next</title><sub-title>Part 2</sub-title></programme>
  <programme channel="A.ph@SD" start="20261102100000 +0000" stop="20261102120000 +0000"><title>Thin feed</title></programme>
  <programme channel="A.ph@HD" start="20261105100000 +0000" stop="20261105110000 +0000"><title>Too far</title></programme>
  <programme channel="../evil" start="20261102100000 +0000" stop="20261102110000 +0000"><title>x</title></programme>
  <programme channel="P.us" start="20261102100000 +0000" stop="20261102110000 +0000"><title>Real: The End</title><sub-title>the end</sub-title></programme>
  <programme channel="P.us" start="20261102110000 +0000" stop="20261105110000 +0000"><title>P Channel</title></programme>
  <programme channel="Loop.us" start="20261102090000 +0000" stop="20261103090000 +0000"><title>All day</title></programme>
  <programme channel="B.us" start="bad" stop="20261102110000 +0000"><title>x</title></programme>
</tv>"""
    with tempfile.NamedTemporaryFile("w", suffix=".xml", delete=False) as f:
        f.write(xml)
    try:
        out = split(f.name, now, hours=48)
    finally:
        os.unlink(f.name)
    assert [p[2] for p in out.pop("P.us")] == ["Real: The End"], "the block after the last real programme is filler"
    assert [p[2] for p in out.pop("Loop.us")] == ["All day"], "a channel's only programme stays"
    assert list(out) == ["A.ph"], out  # feeds merge to the channel id; unsafe/bad dropped
    assert [p[2] for p in out["A.ph"]] == ["Now news", "Next: Part 2"], out  # fullest feed, cleaned, finished/far dropped


def test_report():
    rows = report([
        "[info]   [1/3] good.com (en) - A.us@SD - Dec 22, 2026 (12 programs)",
        "[info]   [2/3] dead.com (pl) - B.pl@SD - Dec 22, 2026 (0 programs)",
        "[info]     ERR: Request failed with status code 403",
        "    timeout: 20000,",
        "[info]   [3/3] good.com (en) - A.us@SD - Dec 23, 2026 (1 program)",
    ])
    assert rows == [("dead.com", 1, 1, 0, "Request failed with status code 403"), ("good.com", 2, 0, 13, "")], rows


if __name__ == "__main__":
    test_report()
    test_build()
    test_languages()
    test_versions()
    test_well_known()
    test_publish()
    test_split()
    print("ok")
