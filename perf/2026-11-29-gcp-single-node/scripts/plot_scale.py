#!/usr/bin/env python3
"""plot_scale.py <scale dir>: from summary.csv (scale.sh), means over runs per (mode, cores, size, phase) into
means.csv, and scaling.png: for each size, throughput against vCPUs (strong and weak, PUT and GET, with ideal linear
scaling from 1 vCPU dashed) and efficiency per physical core against vCPUs. A vCPU is a hyperthread and vCPUs come
in pairs on one core, so efficiency is X(n) / ((n / 2) X(2)), from one whole core (2 vCPUs) up."""
import csv, os, sys
from collections import defaultdict
import matplotlib; matplotlib.use("Agg"); import matplotlib.pyplot as plt
d = sys.argv[1]; rows = list(csv.DictReader(open(os.path.join(d, "summary.csv"))))
g = defaultdict(list)
for r in rows:
    g[(r["mode"], int(r["cores"]), int(r["size"]), r["phase"])].append(r)
num = lambda v: float(v) if v not in ("", None) else float("nan")
means = {}
with open(os.path.join(d, "means.csv"), "w", newline="") as f:
    w = csv.writer(f)
    w.writerow(["mode", "size", "phase", "cores", "clients", "runs", "ops_per_s", "ops_min", "ops_max", "p50_ms", "p99_ms",
                "server_cores", "server_nvme_pct", "client1_cores", "client2_cores", "errors", "speedup", "efficiency"])
    for k in sorted(g, key=lambda k: (k[0], k[2], k[3], k[1])):
        v = g[k]; ops = [num(r["ops_per_s"]) for r in v]; m = sum(ops) / len(ops)
        means[k] = m
        base = means.get((k[0], 1, k[2], k[3]))
        su = m / base if base else float("nan"); eff = su / k[1]
        avg = lambda c: round(sum(num(r[c]) for r in v) / len(v), 2)
        w.writerow([k[0], k[2], k[3], k[1], v[0]["clients"], len(v), round(m, 1), min(ops), max(ops),
                    round(avg("p50_us") / 1000, 2), round(avg("p99_us") / 1000, 2), avg("server_cores"), avg("server_nvme"),
                    avg("client1_cores"), avg("client2_cores"), sum(int(r["errors"]) for r in v), round(su, 2), round(eff, 2)])
COLOR = {("strong", "put"): "#2a78d6", ("strong", "get"): "#1baf7a", ("weak", "put"): "#eb6834", ("weak", "get"): "#8a5cd6"}
INK, MUTED, GRID = "#1f2328", "#5b636e", "#e3e6ea"
def style(ax):
    for s in ("top", "right"): ax.spines[s].set_visible(False)
    for s in ("left", "bottom"): ax.spines[s].set_color(GRID)
    ax.tick_params(colors=MUTED); ax.grid(axis="y", color=GRID, lw=0.8); ax.set_axisbelow(True)
sizes = sorted({k[2] for k in g}); cores = sorted({k[1] for k in g})
fig, axes = plt.subplots(len(sizes), 2, figsize=(12, 4.2 * len(sizes)), squeeze=False)
for i, size in enumerate(sizes):
    name = f"{size // 1024} KB" if size < 1 << 20 else f"{size >> 20} MB"
    a, b = axes[i]; style(a); style(b)
    for mode in ("strong", "weak"):
        for ph in ("put", "get"):
            xs = [c for c in cores if (mode, c, size, ph) in means]
            if not xs: continue
            ys = [means[(mode, c, size, ph)] for c in xs]
            col = COLOR[(mode, ph)]; lab = f"{mode} {ph.upper()}"
            a.plot(xs, ys, color=col, lw=2, marker="o", ms=8, label=lab)
            a.plot(xs, [ys[0] * c / xs[0] for c in xs], color=col, lw=1, ls="--", alpha=0.5)
            core = [(c, means[(mode, c, size, ph)]) for c in xs if c >= 2]
            if core:
                b.plot([c for c, _ in core], [y / (core[0][1] * c / core[0][0]) for c, y in core], color=col, lw=2, marker="o", ms=8, label=lab)
    for ax in (a, b):
        ax.set_xscale("log", base=2); ax.set_xticks(cores, [str(c) for c in cores]); ax.set_xlabel("vCPUs", color=MUTED)
    a.set_ylabel("ops/s", color=MUTED); a.set_ylim(0, None)
    a.set_title(f"{name}: throughput (dashed: linear from 1 vCPU)", color=INK, loc="left", fontsize=11)
    b.set_ylabel("efficiency per core  X(n) / ((n/2) X(2))", color=MUTED); b.set_ylim(0, 1.15); b.axhline(1, color=MUTED, lw=1)
    b.set_title(f"{name}: efficiency per physical core (2 vCPUs = 1 core)", color=INK, loc="left", fontsize=11)
    a.legend(frameon=False, fontsize=9, loc="upper left")
fig.suptitle("One node, #244 with the GET fix, n2-standard-8 pinned to n vCPUs", color=INK, x=0.01, ha="left")
fig.tight_layout(); fig.savefig(os.path.join(d, "scaling.png"), dpi=130)
