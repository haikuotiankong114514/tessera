#!/usr/bin/env python3
"""Summarize one local Tessera --diagnostics JSON export without printing raw records."""

import argparse
import json
import math
import statistics
from collections import Counter, defaultdict
from pathlib import Path

STAGES = ("queueMs", "rustMs", "copyMs", "mainMs", "finishMs")
PHASES = ("resize", "hover", "selection", "filter", "layout")
LIMIT = 2**53 - 1  # JavaScript safe integer range


def number(x):
    # Also reject booleans, NaN and infinities.
    return type(x) in (int, float) and 0 <= x <= LIMIT


def integer(x):
    return type(x) is int and 0 <= x <= LIMIT


def percentiles(values):
    ordered = sorted(values)
    n = len(ordered)
    if not n:
        return {"n": 0}
    return {"n": n, "p50": round(statistics.median(ordered), 4),
            "p95": round(ordered[math.ceil(n * .95) - 1], 4)}


def rows(obj, field):
    data = obj.get(field)
    return data if isinstance(data, list) else []


def key(row):
    if isinstance(row, dict) and integer(row.get("generation")) and integer(row.get("id")):
        return row["generation"], row["id"]
    return None


def dimensions(row):
    w, h = row.get("width"), row.get("height")
    if number(w) and number(h) and w > 0 and h > 0:
        return w, h
    return None


def metadata(row):
    size = dimensions(row)
    if size and integer(row.get("view")) and type(row.get("force")) is bool and integer(row.get("status")):
        return row["view"], size, row["force"], row["status"]
    return None


def group_label(row, split):
    label = f'{row["status"]} {row["outcome"]}'
    if not split:
        return label
    value = "unknown"
    if split == "force" and type(row.get("force")) is bool:
        value = str(row["force"]).lower()
    elif split == "view" and integer(row.get("view")):
        value = str(row["view"])
    elif split == "size" and dimensions(row):
        value = f'{row["width"]}x{row["height"]}'
    return f"{label} {split}={value}"


def engine_frames(records):
    # The phase is the first trigger for a frame, inherited during animation.
    # Allow only known labels; never include strings taken from arbitrary input.
    buckets = defaultdict(lambda: defaultdict(list))
    used = 0
    for row in records:
        if not isinstance(row, dict) or row.get("phase") not in PHASES:
            continue
        wait, gap = row.get("waitMs"), row.get("intervalMs")
        if number(wait):
            buckets[row["phase"]]["waitMs"].append(wait)
        if number(gap) and gap > 0:
            buckets[row["phase"]]["intervalMs"].append(gap)
        if number(wait) or (number(gap) and gap > 0):
            used += 1

    def distribution(xs):
        return {**percentiles(xs), "max": round(max(xs), 4), "over25ms": sum(x > 25 for x in xs)}

    return {
        "rows": used, "skipped": len(records) - used,
        "byPhase": {phase: {field: distribution(xs) for field, xs in metrics.items()}
                    for phase, metrics in buckets.items()},
    }


def animation_pacing(data):
    counts = ("intervals", "windows", "over20ms", "over25ms", "over50ms", "longestOver25ms")
    times = ("activeMs", "longestBurstMs", "p50ms", "p95ms", "p99ms", "maxIntervalMs",
             "drawP95ms", "drawP99ms", "firstFps", "lastFps", "worstFps")
    if (not isinstance(data, dict) or not all(integer(data.get(k)) for k in counts)
            or not all(number(data.get(k)) for k in times)):
        return None
    n, active = data["intervals"], data["activeMs"]
    if (not (data["over50ms"] <= data["over25ms"] <= data["over20ms"] <= n)
            or data["longestOver25ms"] > data["over25ms"]
            or data["windows"] > n or not (data["p50ms"] <= data["p95ms"] <= data["p99ms"])
            or data["longestBurstMs"] > active or (n and active < 0.001)):
        return None
    result = {k: data[k] for k in counts + times}
    result["hasContinuousSecond"] = data["windows"] > 0
    if n:
        result["activeFps"] = round(1000 * n / active, 2)
        result["over25Percent"] = round(100 * data["over25ms"] / n, 4)
    if not data["windows"]:
        for k in ("firstFps", "lastFps", "worstFps"):
            result.pop(k)
    if integer(data.get("slowAfterHeavyDraw")) and data["slowAfterHeavyDraw"] <= data["over25ms"]:
        result["slowAfterHeavyDraw"] = data["slowAfterHeavyDraw"]
    if number(data.get("beforeMaxDrawMs")):
        result["beforeMaxDrawMs"] = data["beforeMaxDrawMs"]
    return result


def summarize(data, split=None):
    renderer = data.get("renderer", data)
    if not isinstance(renderer, dict):
        raise ValueError
    web = rows(renderer, "layoutTrace")
    native = rows(data, "nativeLayoutTrace")
    # Traces are bounded separately. Missing, repeated or conflicting IDs
    # must never be joined by position, even if both arrays have equal length.
    web_counts = Counter(map(key, web))
    unique = {}
    for row in native:
        k = key(row)
        if k is not None:
            unique[k] = None if k in unique else row

    outcomes, samples, pairs = Counter(), Counter(), Counter()
    groups = defaultdict(lambda: defaultdict(list))
    for row in web:
        outcome = row.get("outcome") if isinstance(row, dict) else None
        if outcome in ("stale", "error"):
            outcomes[outcome] += 1
            continue
        if (outcome not in ("applied", "unchanged") or not integer(row.get("status"))
                or row["status"] != (200 if outcome == "applied" else 204)):
            outcomes["invalid"] += 1
            continue
        outcomes[outcome] += 1
        group = group_label(row, split)
        samples[group] += 1
        values = groups[group]
        fields = ("roundTripMs", "decodedMs", "applyMs", "nextFrameMs") if outcome == "applied" else ("roundTripMs",)
        for field in fields:
            if number(row.get(field)):
                values[field].append(row[field])

        k = key(row)
        peer = unique.get(k)
        if not peer or web_counts[k] != 1 or not metadata(row) or metadata(row) != metadata(peer):
            continue
        pairs[group] += 1
        for field in STAGES:
            if number(peer.get(field)):
                values[field].append(peer[field])
        if integer(peer.get("bytes")):
            values["bytes"].append(peer["bytes"])
        if number(row.get("roundTripMs")) and all(number(peer.get(f)) for f in STAGES):
            # Subtract per request before aggregation. Clock precision can give negative residuals.
            values["unattributedMs"].append(row["roundTripMs"] - sum(peer[f] for f in STAGES))

    result = {
        "rendererRows": len(web), "nativeRows": len(native), "matched": sum(pairs.values()),
        "outcomes": dict(outcomes),
        "groups": {label: {"rows": samples[label], "matched": pairs[label],
                           **{name: percentiles(xs) for name, xs in values.items()}}
                   for label, values in groups.items()},
        "notes": [
            "P50 is the median. P95 uses nearest rank and equals the maximum for n < 20.",
            "Only unique generation/id pairs with matching metadata contribute native metrics.",
            "unattributedMs is the signed round trip minus native stages, not a WebKit cost.",
            "nextFrameMs runs from apply completion to the next callback. No presentation timing or FPS.",
        ],
    }
    if "pacing" in renderer:
        pacing = animation_pacing(renderer["pacing"])
        if pacing is None:
            result["notes"].append("Skipped malformed session pacing data.")
        else:
            result["animationPacing"] = pacing
            result["notes"].append(
                "Session callback intervals exclude idle gaps. FPS describes callbacks, not presentation. "
                "Percentiles round up to 0.25 ms bins capped at 250 ms.")
            if not pacing["hasContinuousSecond"]:
                result["notes"].append("No full second of continuous animation was recorded.")
    if "frameTrace" in renderer:
        result["engineFrames"] = engine_frames(rows(renderer, "frameTrace"))
        result["notes"].extend([
            "waitMs runs from a frame's first tracked trigger to its animation callback timestamp.",
            "intervalMs compares adjacent callbacks only when the engine scheduled a continuation.",
            "over25ms is a count above 25 ms, not a count of dropped frames.",
        ])
    if not web and "roundTripMs" in renderer:
        result["legacyRoundTripMs"] = percentiles(x for x in rows(renderer, "roundTripMs") if number(x))
        result["notes"].append("No renderer trace. Aggregate round trips cannot be paired or split by status.")
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("file", type=Path)
    parser.add_argument("--group-by", choices=("force", "view", "size"))
    args = parser.parse_args()
    try:
        with args.file.open(encoding="utf-8") as stream:
            data = json.load(stream)
        if not isinstance(data, dict):
            raise ValueError
        result = summarize(data, args.group_by)
    except (OSError, ValueError, RecursionError):
        parser.error("Cannot read a local diagnostics JSON object.")
    print(json.dumps(result, indent=2, allow_nan=False))


if __name__ == "__main__":
    main()
