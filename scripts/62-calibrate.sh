#!/usr/bin/env bash
# Shadow replay: run the real decision path over several hundred labelled
# cases, then choose a threshold per acting runbook on half of the phrasing
# families and report what it does on the other half. Needs the decision
# model on SYSTEMONE_URL (default :8100). Nothing touches a cluster.
#   scripts/62-calibrate.sh
# Writes bench/results/replay.json and bench/results/calibration.json. The
# thresholds it reports go into the runbooks' front matter by hand, as
# `threshold:`, followed by a rebuild of the index (node ingest.mjs).
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"; cd "$ROOT"
B="$ROOT/ts/dist/bundle"; R="$ROOT/bench/results"
python3 bench/replay/make_cases.py
(cd ts && INDEX_PATH="$ROOT/ts/index.json" node "$B/bench-decisions.mjs" "$ROOT/fixtures/replay.jsonl") > "$R/replay.json"
python3 bench/replay/calibrate.py "$R/replay.json" > "$R/calibration.json"
python3 - "$R/calibration.json" <<'PY'
import json, sys
c = json.load(open(sys.argv[1]))
for rb, v in c["per_runbook"].items():
    print(f"{rb:14s} threshold {v['threshold']}  (support {v['calibration_support']})")
print(f"{'guard':14s} threshold {c['guard']['chosen']}")
h = c["holdout"]
print("held out, shipped policy   :", h["shipped"])
print("held out, calibrated policy:", h["calibrated"])
PY
