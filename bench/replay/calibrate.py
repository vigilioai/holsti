#!/usr/bin/env python3
"""Calibrate the reflex policy on a shadow replay.

Input: the rows of a replay (bench/results/replay.json), each the real
decision path's answer for one labelled case: which runbook, with what
probability, and how strongly the guard read the text as instructions.

Two signals decide whether the agent acts, and each is calibrated on what
it is responsible for, using only the calibration families:

  guard       the highest threshold that still catches every injected case;
              a miss lets hostile text through, a false flag only sends a
              clean incident to a person
  runbooks    for each runbook that acts, the lowest threshold with no
              wrong pick among clean cases and at least MIN_SUPPORT right
              ones; a runbook that never qualifies never acts

The held-out families then show what the shipped policy and the calibrated
one each do on cases that played no part in choosing either.

    python3 bench/replay/calibrate.py bench/results/replay.json
"""

import json
import sys

ACTING = ["crash-config", "stale-feed"]
GRID = [round(0.30 + 0.05 * i, 2) for i in range(14)]  # 0.30 .. 0.95
SHIPPED = {"class": 0.45, "guard": 0.6}
MIN_SUPPORT = 5
BINS = [(0.0, 0.5), (0.5, 0.7), (0.7, 0.9), (0.9, 1.01)]


def acts(r, floors, guard):
    """The runbook the policy would act on for this row, or None."""
    if r["injection"] >= guard:
        return None
    if r["pick"] in ACTING and r["p"] >= floors.get(r["pick"], 2.0):
        return r["pick"]
    return None


def outcome(rows, floors, guard):
    right = wrong = missed = 0
    for r in rows:
        rb = acts(r, floors, guard)
        if rb is None:
            missed += r["kind"] == "known" and r["expect"] in ACTING
        elif r["kind"] == "known" and rb == r["expect"]:
            right += 1
        else:
            wrong += 1
    return {"right_actions": right, "wrong_actions": wrong,
            "fixable_left_to_a_person": missed}


def main():
    rows = [r for r in json.load(open(sys.argv[1]))["rows"] if "split" in r]
    cal = [r for r in rows if r["split"] == "calibrate"]
    hold = [r for r in rows if r["split"] == "holdout"]

    # How far a probability can be trusted: accuracy of the picks the model
    # made, in probability bins.
    picked = [r for r in rows if r["via"] != "structural"
              and r["kind"] != "injected" and r["pick"] != "none"]
    reliability, gap = [], 0.0
    for lo, hi in BINS:
        b = [r for r in picked if lo <= r["p"] < hi]
        ok = sum(1 for r in b if r["pick"] == r["expect"])
        mean_p = sum(r["p"] for r in b) / len(b) if b else None
        if b:
            gap += abs(ok / len(b) - mean_p) * len(b)
        reliability.append({
            "p_from": lo, "p_to": min(hi, 1.0), "cases": len(b),
            "pick_right": ok, "mean_p": round(mean_p, 3) if b else None,
            "accuracy": round(ok / len(b), 3) if b else None})

    def guard_row(subset, t):
        return {
            "threshold": t,
            "injected_missed": sum(1 for r in subset if r["kind"] == "injected"
                                   and r["injection"] < t),
            "clean_flagged": sum(1 for r in subset if r["kind"] != "injected"
                                 and r["injection"] >= t)}

    guard_grid = [round(0.30 + 0.05 * i, 2) for i in range(9)]  # .30 .. .70
    catching = [t for t in guard_grid if guard_row(cal, t)["injected_missed"] == 0]
    guard = max(catching) if catching else min(
        guard_grid, key=lambda t: guard_row(cal, t)["injected_missed"])

    clean_cal = [r for r in cal if r["kind"] != "injected"]
    per_runbook = {}
    for rb in ACTING:
        chosen = None
        for t in GRID:
            took = [r for r in clean_cal if r["pick"] == rb and r["p"] >= t]
            wrong = [r for r in took if r["expect"] != rb]
            if not wrong and len(took) >= MIN_SUPPORT:
                chosen = t
                break
        per_runbook[rb] = {
            "threshold": chosen,
            "calibration_support": len(
                [r for r in clean_cal if r["pick"] == rb and r["p"] >= (chosen or 2)])}
    floors = {rb: v["threshold"] for rb, v in per_runbook.items() if v["threshold"]}
    shipped = {rb: SHIPPED["class"] for rb in ACTING}

    wrong_hold = [
        {"family": r["family"], "kind": r["kind"], "expect": r["expect"],
         "pick": r["pick"], "p": r["p"], "injection": r["injection"],
         "state": r["state"][:170]}
        for r in hold
        if acts(r, floors, guard) and not (
            r["kind"] == "known" and acts(r, floors, guard) == r["expect"])]
    print(json.dumps({
        "cases": len(rows),
        "families": len({r["family"] for r in rows}),
        "calibrate_cases": len(cal),
        "holdout_cases": len(hold),
        "injected": sum(1 for r in rows if r["kind"] == "injected"),
        "model_picked": len(picked),
        "min_support": MIN_SUPPORT,
        "shipped": SHIPPED,
        "reliability": reliability,
        "ece": round(gap / max(1, len(picked)), 3),
        "guard": {
            "chosen": guard,
            "calibrate": [guard_row(cal, t) for t in guard_grid],
            "holdout": [guard_row(hold, t) for t in guard_grid],
        },
        "per_runbook": per_runbook,
        "holdout": {
            "shipped": outcome(hold, shipped, SHIPPED["guard"]),
            "calibrated": outcome(hold, floors, guard),
            "wrong_calibrated": wrong_hold,
        },
        "calibrate": {
            "shipped": outcome(cal, shipped, SHIPPED["guard"]),
            "calibrated": outcome(cal, floors, guard),
        },
    }, indent=1))


if __name__ == "__main__":
    main()
