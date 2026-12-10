#!/usr/bin/env python3
# SPDX-License-Identifier: AGPL-3.0-only
"""Summarizes the bench runs under a folder (tools/video-bench/run.sh): per run and link phase, the received size and
frame rate, the encoder's QP (average, the largest of any frame, the share of frames above 37 where H.264 blocks show),
freezes per minute, the blockiness of the received picture and the bitrate; then, for the last phase, how long the
picture took to come back to 1080p. Writes summary.json and summary.md into the folder and prints the table.

    python3 summarize.py <folder>
"""
import csv
import json
import math
import sys
from pathlib import Path

BLOCKY_QP = 37


def num(v):
    try:
        x = float(v)
    except (TypeError, ValueError):
        return None
    return None if math.isnan(x) else x


def mean(xs):
    xs = [x for x in xs if x is not None]
    return sum(xs) / len(xs) if xs else None


def phase_summary(rows, minutes):
    qps = [num(r["enc_qp"]) for r in rows]
    qps = [q for q in qps if q is not None]
    freezes = num(rows[-1]["freezes"]) - num(rows[0]["freezes"]) if len(rows) > 1 else 0
    frozen = num(rows[-1]["frozen_s"]) - num(rows[0]["frozen_s"]) if len(rows) > 1 else 0
    drops = num(rows[-1]["encoder_drops"]) - num(rows[0]["encoder_drops"]) if len(rows) > 1 else 0
    return {
        "seconds": len(rows),
        "link_kbps": num(rows[0]["link_kbps"]),
        "recv_height": mean(num(r["recv_h"]) for r in rows),
        "recv_fps": mean(num(r["recv_fps"]) for r in rows),
        "qp_avg": mean(qps),
        "qp_max_frame": max((num(r.get("qp_max")) or 0) for r in rows),
        "frames_qp_over_37_pct": 100 * sum(num(r.get("frames_qp_over_37")) or 0 for r in rows)
        / max(1, sum(num(r.get("frames")) or 0 for r in rows)),
        "key_kb": sum(num(r.get("key_kb")) or 0 for r in rows),
        "qp_worst_second": max(qps) if qps else None,
        "seconds_qp_over_37": sum(1 for q in qps if q > BLOCKY_QP),
        "freezes_per_min": freezes / minutes if minutes else None,
        "frozen_seconds": frozen,
        "encoder_drops": drops,
        "blockiness": mean(num(r["blockiness"]) for r in rows),
        "blockiness_worst": max((num(r["blockiness"]) or 0) for r in rows),
        "sent_kbps": mean(num(r["sent_kbps"]) for r in rows),
        "lost_pct": mean(num(r["lost_pct"]) for r in rows),
    }


def summarize(run):
    rows = list(csv.DictReader(open(run / "stats.csv")))
    phases = {}
    for r in rows:
        phases.setdefault(int(r["phase"]), []).append(r)
    out = {"codec": rows[-1]["codec"] if rows else "", "phases": {}}
    for p, rs in sorted(phases.items()):
        out["phases"][p] = phase_summary(rs, len(rs) / 60)
    out["all"] = phase_summary(rows, len(rows) / 60)
    last = phases[max(phases)]
    start = num(last[0]["t"])
    back = next((num(r["t"]) - start for r in last if (num(r["recv_h"]) or 0) >= 1080), None)
    out["seconds_back_to_1080p"] = back
    return out


def fmt(x, digits=1):
    return "–" if x is None else f"{x:.{digits}f}"


def main():
    root = Path(sys.argv[1])
    runs = {d.name: summarize(d) for d in sorted(root.iterdir()) if (d / "stats.csv").exists()}
    json.dump(runs, open(root / "summary.json", "w"), indent=2)
    lines = [
        "| run | phase | link kbit/s | height | fps | QP avg | QP max frame | frames QP>37 % | freezes/min "
        "| blockiness | sent kbit/s |",
        "|---|---|---|---|---|---|---|---|---|---|---|",
    ]
    for name, s in runs.items():
        for p, ph in list(s["phases"].items()) + [("all", s["all"])]:
            lines.append(
                f"| {name} | {p} | {fmt(ph['link_kbps'], 0)} | {fmt(ph['recv_height'], 0)} | {fmt(ph['recv_fps'])} | "
                f"{fmt(ph['qp_avg'])} | {fmt(ph['qp_max_frame'], 0)} | {fmt(ph['frames_qp_over_37_pct'], 0)} | "
                f"{fmt(ph['freezes_per_min'])} | {fmt(ph['blockiness'], 3)} | {fmt(ph['sent_kbps'], 0)} |")
        lines.append(f"| {name} | back to 1080p after the dip, s | {fmt(s['seconds_back_to_1080p'], 0)} |||||||||")
    text = "\n".join(lines) + "\n"
    (root / "summary.md").write_text(text)
    print(text)


if __name__ == "__main__":
    main()
