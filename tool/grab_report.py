"""Sums up iptv-org's grabber log per listing site, as a Markdown table, worst first.

Usage: python3 tool/grab_report.py grab.log
"""
import re
import sys
from collections import Counter, defaultdict

LINE = re.compile(r"\[\d+/\d+\] (\S+) \(\w+\) - .*\((\d+) programs?\)")


def report(lines):
    """Pure: [(site, requests, empty, programmes, most common error)], emptiest first."""
    requests, empty, programmes, errors = Counter(), Counter(), Counter(), defaultdict(Counter)
    site = None
    for line in lines:
        if m := LINE.search(line):
            site, n = m[1], int(m[2])
            requests[site] += 1
            empty[site] += n == 0
            programmes[site] += n
        elif "ERR:" in line and site:  # belongs to the request above it
            errors[site][re.sub(r"[0-9A-F]{12,}", "…", line.split("ERR:")[1].strip())[:80]] += 1
    rows = [(s, requests[s], empty[s], programmes[s], (errors[s].most_common(1) or [("", 0)])[0][0]) for s in requests]
    return sorted(rows, key=lambda r: (-r[2] / r[1], r[0]))


if __name__ == "__main__":
    with open(sys.argv[1], encoding="utf-8", errors="replace") as f:
        rows = report(f)
    print("| Site | Requests | Empty | Programmes | Most common error |\n|---|--:|--:|--:|---|")
    for site, n, none, progs, err in rows:
        print(f"| {'**' + site + '** (nothing)' if none == n else site} | {n} | {none} | {progs} | {err.replace('|', '/')} |")
