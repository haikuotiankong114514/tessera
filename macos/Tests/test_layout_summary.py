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
            self.assertNotIn("secret", json.dumps(result))

    def test_cli_does_not_echo_missing_filename(self):
        run = subprocess.run([sys.executable, "-B", str(TOOL), str(TOOL / "sensitive.json")],
                             capture_output=True, text=True)
        self.assertNotEqual(run.returncode, 0)
        self.assertNotIn("sensitive", run.stdout + run.stderr)


if __name__ == "__main__":
    unittest.main()
