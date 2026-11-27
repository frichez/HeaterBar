#!/usr/bin/env python3
"""How long the oil boiler ran each day, from HeaterBar's minute logs.

The Nest (Living room card) calls the boiler for the whole house. For each
day this prints the minutes it called for heat, the living room and outdoor
averages, and the minutes per degree of indoor-outdoor difference, which is
what to compare between days of different weather (only for whole days).

While the Mac sleeps HeaterBar reads the Nest only every 15 minutes or so, so
a stretch between two reads that disagree is uncertain: it counts half in
the estimate and is given as a range. Stretches with no read for over 30
minutes (the app quit, the Mac off) are not counted and show as "unseen".

    python3 scripts/boiler_days.py [first-day]        e.g. 2026-11-26
"""
import csv
import glob
import os
import sys
from collections import defaultdict
from datetime import datetime, timedelta

LOGS = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "logs", "minutes")
# The schedule with the night setback (17 from 22:30, 20 from 06:00) began
# on the night of 2026-11-26.
SETBACK_FROM = "2026-11-27"


def read():
    nest, outdoor = [], {}
    for path in sorted(glob.glob(os.path.join(LOGS, "*.csv"))):
        with open(path, newline="") as f:
            for row in csv.DictReader(f):
                t = datetime.strptime(row["time"], "%Y-%m-%d %H:%M")
                if row.get("outdoor"):
                    outdoor[t] = float(row["outdoor"])
                if row["heater"] == "Living room" and row.get("heating") != "" and row.get("room"):
                    nest.append((t, row["heating"] == "1", float(row["room"]), float(row["target"] or 0)))
    nest.sort()
    return nest, outdoor


def split(start, end):
    """(day, minutes) pieces of [start, end) across midnights."""
    while start < end:
        midnight = datetime(start.year, start.month, start.day) + timedelta(days=1)
        stop = min(end, midnight)
        yield start.strftime("%Y-%m-%d"), (stop - start).total_seconds() / 60
        start = stop


def main():
    first = sys.argv[1] if len(sys.argv) > 1 else "0000"
    nest, outdoor = read()
    days = defaultdict(lambda: defaultdict(float))
    for (t0, h0, r0, g0), (t1, h1, r1, g1) in zip(nest, nest[1:]):
        gap = (t1 - t0).total_seconds() / 60
        # A long gap still counts as off when the room stayed well above the
        # target at both ends: the Nest had no reason to heat.
        surely_off = not h0 and not h1 and r0 > g0 + 0.5 and r1 > g1 + 0.5
        for day, minutes in split(t0, t1):
            d = days[day]
            if gap > 30 and not surely_off:
                d["unseen"] += minutes
                continue
            d["seen"] += minutes
            d["room"] += minutes * (r0 + r1) / 2
            if h0 and h1:
                d["low"] += minutes
                d["high"] += minutes
            elif h0 or h1:
                d["high"] += minutes
    for t, value in outdoor.items():
        d = days[t.strftime("%Y-%m-%d")]
        d["out"] += value
        d["outn"] += 1

    print(f"{'day':<11} {'boiler min':>14} {'room':>5} {'out':>5} {'diff':>5} {'min/°':>6}  note")
    for day in sorted(days):
        d = days[day]
        if day < first or d["seen"] < 60:
            continue
        mid = (d["low"] + d["high"]) / 2
        room = d["room"] / d["seen"]
        out = d["out"] / d["outn"] if d["outn"] else None
        notes = []
        if d["unseen"] >= 30:
            notes.append(f"unseen {d['unseen'] / 60:.1f} h")
        if d["seen"] + d["unseen"] < 1380 and day != datetime.now().strftime("%Y-%m-%d"):
            notes.append("partial day")
        if day == datetime.now().strftime("%Y-%m-%d"):
            notes.append("today, so far")
        notes.append("setback" if day >= SETBACK_FROM else "old schedule")
        # Scaled to a whole day, so a day with unseen hours still compares.
        scale = 1440 / d["seen"] if d["seen"] else 1
        whole = "partial day" not in notes and "today, so far" not in notes and d["unseen"] < 120
        per_degree = mid * scale / (room - out) if whole and out is not None and room > out else None
        span = f"{mid:.0f} ({d['low']:.0f}-{d['high']:.0f})" if d["high"] - d["low"] >= 5 else f"{mid:.0f}"
        print(f"{day:<11} {span:>14} {room:5.1f} {out if out is None else round(out, 1):>5} "
              f"{'' if out is None else round(room - out, 1):>5} {'' if per_degree is None else round(per_degree, 1):>6}  "
              + ", ".join(notes))


if __name__ == "__main__":
    main()
