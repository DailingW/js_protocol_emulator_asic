#!/usr/bin/env python3
# Adapted from Ken Pettit's PRISM tools/straddle.py and tools/drt_status.py
# (Apache-2.0). Use the run's own macro geometry and reports.
"""Inspect global-routing guides and detailed-routing markers in a local run or GDS_logs artifact."""

import argparse
import json
import re
from collections import Counter, defaultdict
from pathlib import Path


def macro_walls(config):
    origins = {
        tuple(map(float, instance["location"])): name
        for macro in config["MACROS"].values()
        for name, instance in macro["instances"].items()
    }
    walls = []
    for obstruction in config["ROUTING_OBSTRUCTIONS"]:
        layer, *coords = obstruction.split() if isinstance(obstruction, str) else obstruction
        if layer != "Metal4":
            continue
        rect = tuple(map(float, coords))
        if rect[:2] in origins:
            walls.append((origins[rect[:2]], rect))
    if not walls:
        raise ValueError("No SRAM Metal4 routing walls found in resolved.json")
    return walls


def step_number(path):
    return int(path.name.split("-", 1)[0])


def report_guides(run, walls):
    steps = sorted((p for p in run.iterdir() if p.is_dir() and re.match(r"\d+-", p.name)), key=step_number)
    guides = [path for step in steps for path in sorted(step.rglob("after_grt.guide"))]
    if not guides:
        print("No global-routing guide written yet.")
        return
    guide = guides[-1]
    crossings = defaultdict(set)
    net = None
    for line in guide.read_text().splitlines():
        fields = line.split()
        if len(fields) == 1 and fields[0] not in ("(", ")"):
            net = fields[0]
        elif len(fields) == 5 and fields[-1] in ("Metal2", "Metal3", "Metal4"):
            x0, y0, x1, y1 = (float(v) / 1000.0 for v in fields[:4])
            for name, (wx0, wy0, wx1, wy1) in walls:
                # Prism's straddle screen ignores the edge gcell (8 um) and
                # counts guides extending more than 40 um into a SRAM wall.
                ix = min(x1, wx1 - 8) - max(x0, wx0 + 8)
                iy = min(y1, wy1 - 8) - max(y0, wy0 + 8)
                if ix > 0 and iy > 40:
                    crossings[net].add((name, fields[-1]))
    print(f"\nGuide: {guide.relative_to(run)}")
    print(f"Nets crossing SRAM routing walls: {len(crossings)}")
    for (name, layer), count in sorted(Counter(pair for pairs in crossings.values() for pair in pairs).items()):
        print(f"  {name} {layer}: {count}")
    if crossings:
        print("  Example nets:", ", ".join(sorted(crossings)[:10]))


def report_drc(run, walls):
    steps = sorted(run.glob("*-openroad-detailedrouting*"), key=step_number)
    if not steps:
        return
    step = steps[-1]
    log = step / "openroad-detailedrouting.log"
    if log.is_file():
        trail = re.findall(r"Number of violations = (\d+)", log.read_text())
        if trail:
            print("\nDRT violation trail:", " ".join(trail))
    passes = sorted(step.glob("drt-run-*"), key=lambda path: int(path.name.rsplit("-", 1)[1]))
    directory = passes[-1] if passes else step
    reports = sorted(directory.glob("*.drc"))
    if not reports:
        reports = sorted(directory.glob("*.drc-*.rpt"), key=lambda path: int(path.stem.rsplit("-", 1)[1]))
    if not reports:
        print("No detailed-routing marker report written yet.")
        return
    report = reports[-1]
    layers = Counter()
    regions = Counter()
    bins = Counter()
    nets = Counter()
    power_shorts = 0
    for record in re.split(r"(?=violation type:)", report.read_text()):
        kind = re.search(r"violation type:\s*(.+)", record)
        box = re.search(r"bbox = \(\s*([-\d.]+),\s*([-\d.]+)\s*\)\s*-\s*\(\s*([-\d.]+),\s*([-\d.]+)\s*\)\s*on Layer\s*(\S+)", record)
        if not kind or not box:
            continue
        violation, layer = kind[1].strip(), box[5]
        x, y = (float(box[1]) + float(box[3])) / 2, (float(box[2]) + float(box[4])) / 2
        layers[layer, violation] += 1
        region = next((name for name, (a, b, c, d) in walls if a <= x <= c and b <= y <= d), "Outside SRAM footprints")
        regions[region] += 1
        bins[int(x // 40) * 40, int(y // 40) * 40] += 1
        sources = re.search(r"srcs:\s*(.*)", record)
        names = re.findall(r"net:(\S+)", sources[1]) if sources else []
        nets.update(names)
        if violation == "Short" and any(name in ("VPWR", "VGND") for name in names):
            power_shorts += 1
    print(f"\nDRC report: {report.relative_to(run)} ({sum(layers.values())} markers)")
    for (layer, violation), count in layers.most_common():
        print(f"  {layer:8s} {violation:15s} {count:5d}")
    print(f"Shorts explicitly involving VPWR or VGND: {power_shorts}")
    print("Markers by macro footprint:")
    for name, count in regions.most_common():
        print(f"  {name}: {count}")
    print("Densest 40 um marker bins (lower-left coordinates):")
    for (x, y), count in bins.most_common(5):
        print(f"  ({x}, {y}): {count}")
    print("Most frequent nets:", ", ".join(f"{name} ({count})" for name, count in nets.most_common(8)))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("run", type=Path, help="LibreLane run directory, e.g. GDS_logs/runs/wokwi")
    args = parser.parse_args()
    config = json.loads((args.run / "resolved.json").read_text())
    walls = macro_walls(config)
    report_guides(args.run, walls)
    report_drc(args.run, walls)


if __name__ == "__main__":
    main()
