"""analyze_ab.py <summary.csv>: per group and phase, each arm's mean and min to max over reps, and B against A."""
import csv, sys
from collections import defaultdict

rows = list(csv.DictReader(open(sys.argv[1])))
by = defaultdict(list)
for r in rows:
    by[(r["group"], r["phase"], r["arm"])].append(r)
METRICS = [("ops_per_s", "ops/s"), ("cpu_us_per_op", "CPU us/op"), ("cores", "cores"), ("p50_us", "p50 us"), ("p99_us", "p99 us"),
           ("switches_per_op", "switches/op"), ("faults_per_op", "faults/op")]
print("group,phase,metric,A_mean,A_min,A_max,B_mean,B_min,B_max,B_minus_A,B_vs_A_pct,errors_A,errors_B")
for (g, ph, arm) in sorted({(k[0], k[1], "A") for k in by}):
    a, b = by[(g, ph, "A")], by.get((g, ph, "B"), [])
    if not b:
        continue
    for key, name in METRICS:
        av = [float(r[key]) for r in a]; bv = [float(r[key]) for r in b]
        am, bm = sum(av) / len(av), sum(bv) / len(bv)
        pct = (bm - am) / am * 100 if am else 0.0
        print(f"{g},{ph},{name},{am:.1f},{min(av):.1f},{max(av):.1f},{bm:.1f},{min(bv):.1f},{max(bv):.1f},{bm - am:.1f},{pct:.1f},"
              f"{sum(int(r['errors']) for r in a)},{sum(int(r['errors']) for r in b)}")
