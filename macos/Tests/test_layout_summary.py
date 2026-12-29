"""Synthetic tests for the offline diagnostics reader. No scan or browser required."""

import json
import runpy
import subprocess
import sys
import unittest
from pathlib import Path

TOOL = Path(__file__).resolve().parents[1] / "Tools" / "summarize-layout.py"
summarize = runpy.run_path(str(TOOL))["summarize"]
WEB = dict(generation=8, id=1, view=5, width=700, height=450, force=True, status=200,
           outcome="applied", roundTripMs=30, decodedMs=1, applyMs=2)
NATIVE = dict(generation=8, id=1, view=5, width=700, height=450, force=True, status=200,
              queueMs=2, rustMs=3, copyMs=1, mainMs=4, finishMs=0, bytes=128)


def export(web, native):
    return {"generation": 8, "renderer": {"layoutTrace": web}, "nativeLayoutTrace": native}


class SummaryTests(unittest.TestCase):
    def test_cpu_time_is_optional_and_does_not_change_elapsed_remainder(self):
        data = export([dict(WEB, startMs=20), dict(WEB, id=2), dict(WEB, id=3)],
                      [dict(NATIVE, mainThreadCpuMs=6.5), dict(NATIVE, id=2),
                       dict(NATIVE, id=3, mainThreadCpuMs=True)])
        data["renderer"]["slowFrameTrace"] = [
            dict(phase="hover", startMs=5, endMs=40, intervalMs=35, previousDrawMs=2, layoutWorkMs=0)]
        result = summarize(data)
        group = result["groups"]["200 applied"]
        self.assertEqual(group["mainThreadCpuMs"], dict(n=1, p50=6.5, p95=6.5))
        self.assertEqual(group["unattributedMs"], dict(n=3, p50=20, p95=20))
        self.assertEqual(result["slowFrames"]["mainThreadCpuMs"], group["mainThreadCpuMs"])
        self.assertNotIn("mainThreadCpuMs", summarize(export([WEB], [NATIVE]))["groups"]["200 applied"])

    def test_pacing_preserves_full_session_and_discards_unknown_fields(self):
        data = export([], [])
        p = data["renderer"]["pacing"] = dict(
            intervals=9000, activeMs=150000, longestBurstMs=60000, windows=145,
            firstFps=60, lastFps=59, worstFps=46, over20ms=80, over25ms=45, over50ms=5,
            longestOver25ms=3, maxIntervalMs=401, p50ms=16.75, p95ms=17.5, p99ms=18,
            drawP95ms=2, drawP99ms=4, slowAfterHeavyDraw=1, beforeMaxDrawMs=1.7, path="private")
        result = summarize(data)["animationPacing"]
        self.assertEqual(result["activeFps"], 60)
        self.assertEqual(result["over25Percent"], 0.5)
        self.assertEqual(result["slowAfterHeavyDraw"], 1)
        self.assertEqual(result["worstFps"], 46)
        self.assertNotIn("path", result)
        self.assertNotIn("windowsBelow55", result)
        self.assertNotIn("first60Fps", result)
        p.update(windowsBelow55=15, longestBelow55=5, first60Fps=60, last60Fps=58.75)
        trend = summarize(data)["animationPacing"]
        self.assertEqual((trend["windowsBelow55"], trend["longestBelow55"]), (15, 5))
        self.assertEqual((trend["first60Fps"], trend["last60Fps"]), (60, 58.75))
        self.assertTrue(trend["nonOverlappingRanges"])
        p.update(windows=119, longestBelow55=16)
        trend = summarize(data)["animationPacing"]
        self.assertFalse(trend["nonOverlappingRanges"])
        self.assertNotIn("windowsBelow55", trend)
        p.update(windows=59)
        self.assertNotIn("first60Fps", summarize(data)["animationPacing"])
        p.update(windows=120, first60Fps=True)
        self.assertNotIn("first60Fps", summarize(data)["animationPacing"])
        p.update(windows=0, longestBurstMs=500)
        brief = summarize(data)["animationPacing"]
        self.assertFalse(brief["hasContinuousSecond"])
        self.assertNotIn("worstFps", brief)
        for bad in (True, 0, float("nan")):
            p.update(activeMs=bad)
            self.assertNotIn("animationPacing", summarize(data))

    def test_partial_native_motion_does_not_pass_as_a_full_run(self):
        r = dict(motion=dict(stage="interrupted", seconds=1800, foregroundSeconds=120,
                             revisions=24, rendererErrors=0, liveUpdates=True, path="private"),
                 pacing=dict(intervals=7200, activeMs=120000, longestBurstMs=120000, windows=120,
                             firstFps=60, lastFps=60, worstFps=60, over20ms=0, over25ms=0, over50ms=0,
                             longestOver25ms=0, maxIntervalMs=17, p50ms=16.75, p95ms=17, p99ms=17,
                             drawP95ms=2, drawP99ms=4))
        self.assertFalse(summarize(r)["motion"]["fullRun"])
        self.assertEqual(summarize(r)["motion"]["coveragePercent"], 6.67)
        r["motion"].update(stage="complete")
        self.assertFalse(summarize(r)["motion"]["fullRun"])
        r["motion"].update(seconds=120, firstLoad1m=3.125, peakLoad1m=8.5, lastLoad1m=4,
                           logicalCPUs=8, peakThermalState="fair", lowPowerModeSeen=False)
        summary = summarize(r)["motion"]
        self.assertTrue(summary["fullRun"])
        self.assertEqual(summary["peakLoad1m"], 8.5)
        self.assertEqual(summary["peakThermalState"], "fair")
        self.assertFalse(summary["lowPowerModeSeen"])
        r["motion"].update(peakThermalState="private", peakLoad1m=float("nan"), logicalCPUs=True)
        for k in ("peakThermalState", "peakLoad1m", "logicalCPUs"):
            self.assertNotIn(k, summarize(r)["motion"])
        self.assertNotIn("private", json.dumps(summarize(r)))
        r["motion"].update(stage="private")
        self.assertNotIn("motion", summarize(r))

    def test_slow_frames_correlate_only_overlapping_matched_round_trips(self):
        # A single request spans two slow gaps. Another ends exactly at the
        # first callback. The third overlaps but conflicts with native metadata.
        data = export([dict(WEB, startMs=130, roundTripMs=60), dict(WEB, id=2, startMs=70),
                       dict(WEB, id=3, startMs=212), dict(WEB, generation=7, startMs=212)],
                      [dict(NATIVE, id=2, mainMs=90), dict(NATIVE, id=3, width=9),
                       dict(NATIVE, generation=7), NATIVE])
        data["renderer"]["slowFrameTrace"] = [
            dict(phase="layout", startMs=100, endMs=160, intervalMs=35, previousDrawMs=18, layoutWorkMs=0),
            dict(phase="hover", startMs=160, endMs=200, intervalMs=40, previousDrawMs=1, layoutWorkMs=22),
            dict(phase="hover", startMs=210, endMs=241, intervalMs=31, previousDrawMs=2, layoutWorkMs=1),
        ]
        data["renderer"]["longTaskTrace"] = [
            dict(startMs=50, durationMs=50), dict(startMs=160, durationMs=50), dict(startMs=241, durationMs=51),
        ]
        trace = summarize(data)["slowFrames"]
        self.assertEqual(trace["byPreviousPhase"], {"layout": 1, "hover": 2})
        self.assertNotIn("byTrigger", trace)
        self.assertEqual(trace["callbackGapMs"], dict(n=3, p50=40, p95=60))
        self.assertEqual(trace["afterHeavyDraw"], 1)
        self.assertEqual(trace["withLayoutWork"], 2)
        self.assertEqual(trace["withHeavyLayoutWork"], 1)
        self.assertEqual(trace["withLongTask"], 1)
        self.assertEqual(trace["withMatchedRoundTrip"], 2)
        self.assertEqual(trace["matchedRequests"], 1)
        self.assertEqual(trace["nativeStagesMs"]["mainMs"], dict(n=1, p50=4, p95=4))

    def test_slow_frame_triggers_distinguish_continuations_from_missing_marks(self):
        row = dict(phase="hover", startMs=5, endMs=40, intervalMs=35, previousDrawMs=1, layoutWorkMs=0)
        trace = summarize({"slowFrameTrace": [
            row, dict(row, trigger="none", waitMs=9), dict(row, trigger="filter"),
            dict(row, trigger="layout", waitMs=0), dict(row, trigger="layout", waitMs=4),
            dict(row, trigger="layout", waitMs=True), dict(row, trigger="filter", waitMs=-1),
            dict(row, trigger="private"), dict(row, trigger=["private"]),
        ]})["slowFrames"]
        self.assertEqual(trace["byPreviousPhase"], {"hover": 9})
        self.assertEqual(trace["byTrigger"], {
            "none": {"rows": 1}, "filter": {"rows": 2, "waitMs": {"n": 0}},
            "layout": {"rows": 3, "waitMs": dict(n=2, p50=2, p95=4)},
        })
        self.assertNotIn("private", json.dumps(trace, allow_nan=False))

    def test_slow_frame_validation_and_missing_long_task_observations(self):
        data = export([WEB], [NATIVE])  # Legacy trace with no start time.
        self.assertNotIn("slowFrames", summarize(data))
        row = dict(phase="secret", startMs=2, endMs=37, intervalMs=35, previousDrawMs=0, layoutWorkMs=0)
        data["renderer"]["slowFrameTrace"] = [
            row, dict(row, intervalMs=25), dict(row, endMs=1), dict(row, startMs=True),
            dict(row, previousDrawMs=float("nan")), dict(row, layoutWorkMs=-1), None,
        ]
        trace = summarize(data)["slowFrames"]
        self.assertEqual(trace["rows"], 1)
        self.assertEqual(trace["skipped"], 6)
        self.assertEqual(trace["byPreviousPhase"], {"unknown": 1})
        self.assertNotIn("withLongTask", trace)
        self.assertEqual(trace["matchedRequests"], 0)
        self.assertNotIn("secret", json.dumps(trace, allow_nan=False))
        data["renderer"]["longTaskTrace"] = [None, dict(startMs=0, durationMs=float("inf"))]
        self.assertEqual(summarize(data)["slowFrames"]["withLongTask"], 0)

    def test_reordered_reused_ids_and_signed_per_request_residuals(self):
        web = [dict(WEB, nextFrameMs=9), dict(WEB, generation=7, roundTripMs=6)]
        native = [dict(NATIVE, generation=7, mainMs=5), NATIVE]
        result = summarize(export(web, native))
        self.assertEqual(result["matched"], 2)
        group = result["groups"]["200 applied"]
        self.assertEqual(group["nextFrameMs"], {"n": 1, "p50": 9, "p95": 9})
        self.assertEqual(group["unattributedMs"], {"n": 2, "p50": 7.5, "p95": 20})

    def test_separates_unchanged_responses_and_counts_non_successes(self):
        unchanged = dict(WEB, id=2, status=204, outcome="unchanged", force=False)
        web = [WEB, unchanged, dict(WEB, id=3, outcome="stale"), dict(WEB, id=4, outcome="error")]
        native = [dict(NATIVE, id=2, status=204, force=False, bytes=0), NATIVE]
        result = summarize(export(web, native), "force")
        self.assertEqual(result["outcomes"], dict(applied=1, unchanged=1, stale=1, error=1))
        group = result["groups"]["204 unchanged force=false"]
        self.assertEqual(group["bytes"]["p50"], 0)
        self.assertNotIn("decodedMs", group)
        self.assertNotIn("applyMs", group)
        self.assertIn("200 applied force=true", result["groups"])
        for split, label in [("view", "view=5"), ("size", "size=700x450")]:
            self.assertIn("200 applied " + label, summarize(export(web, native), split)["groups"])

    def test_refuses_incomplete_duplicate_and_conflicting_matches(self):
        for web, native in [
            ([WEB, WEB], [NATIVE]), ([WEB], [NATIVE, NATIVE]),
            ([dict(WEB, generation=None)], [NATIVE]), ([WEB], [dict(NATIVE, id=True)]),
            ([WEB], [dict(NATIVE, view=90)]), ([WEB], [dict(NATIVE, height=449)]),
            ([WEB], [dict(NATIVE, status=204)]), ([WEB], [dict(NATIVE, force=1)]),
        ]:
            result = summarize(export(web, native))
            self.assertEqual(result["matched"], 0)
            self.assertNotIn("rustMs", result["groups"]["200 applied"])

    def test_skips_bad_timings_without_inventing_zeroes_or_echoing_raw_errors(self):
        web = [dict(WEB, applyMs=float("inf"), decodedMs=-1), {"outcome": "/private/file"}, None]
        result = summarize(export(web, [dict(NATIVE, finishMs=None, rustMs=False)]))
        group = result["groups"]["200 applied"]
        self.assertEqual(result["outcomes"]["invalid"], 2)
        self.assertEqual(group["queueMs"]["n"], 1)
        for name in ("applyMs", "decodedMs", "finishMs", "rustMs", "unattributedMs"):
            self.assertNotIn(name, group)
        self.assertNotIn("/private/file", json.dumps(result, allow_nan=False))

    def test_legacy_and_nearest_rank(self):
        old = {"roundTripMs": list(range(1, 21)) + [float("nan"), True, None], "errors": ["secret"]}
        for data in (old, {"renderer": old, "nativeLayoutTrace": [NATIVE]}):
            result = summarize(data)
            self.assertEqual(result["legacyRoundTripMs"], {"n": 20, "p50": 10.5, "p95": 19})
            self.assertEqual(result["matched"], 0)
            self.assertNotIn("engineFrames", result)
            self.assertNotIn("secret", json.dumps(result))

    def test_engine_intervals_exclude_idle_waits_and_preserve_long_gaps(self):
        data = export([WEB], [NATIVE])
        data["renderer"]["frameTrace"] = [
            dict(phase="hover", waitMs=50), dict(phase="hover", intervalMs=25),
            dict(phase="hover", intervalMs=31, waitMs=0), dict(phase="resize", waitMs=12),
            dict(phase="layout", intervalMs=16), dict(phase="filter", intervalMs=8),
            dict(phase="selection", waitMs=3),
        ]
        summary = summarize(data, "size")
        self.assertEqual(summary["matched"], 1)
        counts = summary["engineFrames"]
        self.assertEqual(counts["rows"], 7)
        self.assertEqual(counts["skipped"], 0)
        hover = counts["byPhase"]["hover"]
        self.assertEqual(hover["intervalMs"], dict(n=2, p50=28, p95=31, max=31, over25ms=1))
        self.assertEqual(hover["waitMs"], dict(n=2, p50=25, p95=50, max=50, over25ms=1))
        self.assertNotIn("intervalMs", counts["byPhase"]["resize"])

    def test_ignores_unknown_phases_and_invalid_frame_values(self):
        summary = summarize({"renderer": {"frameTrace": [
            {"phase": "/secret/path", "waitMs": 1}, None, {"phase": ["secret"]},
            {"phase": "layout", "waitMs": True, "intervalMs": float("inf")},
            {"phase": "hover", "intervalMs": 0}, {"phase": "resize", "waitMs": -1},
        ]}})
        self.assertEqual(summary["engineFrames"], dict(rows=0, skipped=6, byPhase={}))
        self.assertNotIn("secret", json.dumps(summary, allow_nan=False))
        self.assertNotIn("legacyRoundTripMs", summary)

    def test_cli_does_not_echo_missing_filename(self):
        run = subprocess.run([sys.executable, "-B", str(TOOL), str(TOOL / "sensitive.json")],
                             capture_output=True, text=True)
        self.assertNotEqual(run.returncode, 0)
        self.assertNotIn("sensitive", run.stdout + run.stderr)


if __name__ == "__main__":
    unittest.main()
