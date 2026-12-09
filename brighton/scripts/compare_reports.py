#!/usr/bin/env python3
"""Compare two developer reports (the csv files next to the txt) side by side, for before and after a change.

By default it prints the figures that matter for speed and drawing: how fast the ios ran, how busy the host was, how
many frames reached the screen, what the driver and the translator cost. --all lists every counter, --only keeps the
counters whose name starts with a prefix. A total is compared as a rate per second of the run, a level as its mean.
"""
import argparse
import csv
import sys

LEVEL_PREFIX = ("engine.panel_lit", "gl.contexts_live", "gl.contexts_peak", "display.swap_max_ns", "app.java_heap_kb",
                "app.native_heap_kb", "app.tick_max_ns", "app.input_queue_peak")


def load(path):
    with open(path, newline="") as handle:
        rows = list(csv.DictReader(handle))
    if len(rows) < 2:
        sys.exit(f"{path}: needs at least two samples")
    return rows


def number(row, name):
    try:
        return float(row.get(name, 0) or 0)
    except ValueError:
        return 0.0


def total(rows, name):
    return number(rows[-1], name) - number(rows[0], name)


def span(rows):
    return max(number(rows[-1], "seconds") - number(rows[0], "seconds"), 1e-3)


def mean(rows, name):
    return sum(number(row, name) for row in rows) / len(rows)


def derived(rows):
    """The headline figures, each as (label, value, unit, higher is better or None)."""
    wall = span(rows)
    idle = total(rows, "engine.idle_ns") / 1e9
    busy = max(wall - idle, 1e-3)
    clock = number(rows[-1], "ios_clock_hz") or 192_000_000
    frames = total(rows, "display.draws") + total(rows, "display.cpu_frames")
    swaps = total(rows, "display.swaps")
    figures = [
        ("ios seconds per phone second", total(rows, "engine.virtual_time") / clock / wall, "x", True),
        ("instructions per busy second", total(rows, "engine.retired") / busy / 1e6, "M/s", True),
        ("engine idle", idle / wall * 100, "%", None),
        ("host cpu", total(rows, "cpu_ms") / 10 / wall, "% of a core", False),
        ("frames drawn on screen", frames / wall, "/s", True),
        ("translation share of busy time", total(rows, "engine.translate_ns") / 1e9 / busy * 100, "%", False),
        ("in place interpreter share of busy time", total(rows, "engine.interpreted_ns") / 1e9 / busy * 100, "%", False),
        ("translation cache flushes", total(rows, "engine.flushes"), "", False),
        ("blocks translated again", total(rows, "engine.retranslated"), "", False),
        ("gl calls", total(rows, "gl.calls") / wall, "/s", None),
        ("time inside the gl driver", total(rows, "gl.ns") / 1e9 / wall * 100, "% of the run", False),
        ("swap time per frame", total(rows, "display.swap_ns") / max(swaps, 1) / 1e6, "ms", False),
        ("longest swap", number(rows[-1], "display.swap_max_ns") / 1e6, "ms", False),
        ("acquire stale", total(rows, "gl.acquire_stale") / wall, "/s", False),
        ("window failures in the ios", total(rows, "hook.window_failures"), "", False),
        ("unsupported gl calls", total(rows, "gl.unsupported"), "", False),
        ("tick time (mean)", total(rows, "app.tick_ns") / max(total(rows, "app.ticks"), 1) / 1e6, "ms", False),
        ("resident memory (last)", number(rows[-1], "resident_kb") / 1024, "MB", False),
    ]
    return figures


def counters(rows, only):
    wall = span(rows)
    skip = {"seconds", "cpu_ms", "resident_kb", "thermal", "headroom", "battery_tenths", "battery_percent", "tick_ns", "ticks", "ios_rate", "ios_clock_hz"}
    result = {}
    for name in rows[0]:
        if name in skip or (only and not name.startswith(only)):
            continue
        level = name in LEVEL_PREFIX
        result[name] = (mean(rows, name) if level else total(rows, name) / wall, level)
    return result


def change(before, after):
    if before == 0:
        return "" if after == 0 else "new"
    return f"{(after - before) / abs(before) * 100:+.1f}%"


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("before")
    parser.add_argument("after")
    parser.add_argument("--all", action="store_true", help="every counter, not only the headline figures")
    parser.add_argument("--only", default="", help="keep the counters whose name starts with this")
    arguments = parser.parse_args()
    before, after = load(arguments.before), load(arguments.after)
    print(f"{'':44}{'before':>14}{'after':>14}{'change':>10}")
    for (label, old, unit, better), (_, new, _, _) in zip(derived(before), derived(after)):
        mark = ""
        if better is not None and old != 0 and abs(new - old) / abs(old) > 0.03:
            mark = "  better" if (new > old) == better else "  worse"
        print(f"{label:44}{old:14.2f}{new:14.2f}{change(old, new):>10}{mark}  {unit}")
    if arguments.all or arguments.only:
        print()
        old, new = counters(before, arguments.only), counters(after, arguments.only)
        for name in sorted(set(old) | set(new)):
            first, level = old.get(name, (0, False))
            second, _ = new.get(name, (0, level))
            print(f"{name:44}{first:14.1f}{second:14.1f}{change(first, second):>10}  {'mean' if level else 'per second'}")


if __name__ == "__main__":
    main()
