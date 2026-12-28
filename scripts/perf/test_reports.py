import json
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

import run


def result(index, gaps, source="build", metric="slow"):
    return dict(run=f"20261227-{index:06d}-{source}",
                environment=dict(scenario="auto-stress", device="phone", workload="fixture"),
                metrics={metric: dict(name=metric, unit="count", median=gaps)})


class ReportTests(unittest.TestCase):
    def test_baseline_and_noise(self):
        self.assertIn("Baseline saved", run.compact(result(1, 0), None))
        self.assertIn("Good", run.compact(result(2, 2), result(1, 0)))
        self.assertIn("Good", run.compact(result(2, 242), result(1, 234)))
        self.assertIn("Long pause", run.compact(result(2, 1, metric="stalls"), result(1, 0, metric="stalls")))

    def test_stress_warning_and_repeat_command(self):
        recent = [result(i, v, "older") for i, v in enumerate([257, 260, 277, 238, 264])]
        text = run.compact(result(9, 280), result(0, 234), recent)
        self.assertIn("Worth investigating", text)
        self.assertIn("recent median 260", text)
        self.assertIn("--stress --no-build", text)
        self.assertNotIn("--suite", text)

    def test_only_repeated_slowdowns_on_this_build_are_regressions(self):
        current, baseline = result(9, 130), result(0, 100)
        for previous in [result(7, 130, "different"), result(7, 100)]:
            self.assertNotIn("Likely regression", run.compact(current, baseline, [result(8, 130), previous]))
        self.assertIn("Likely regression", run.compact(current, baseline, [result(8, 120), result(7, 120)]))
        self.assertIn("Worth investigating", run.compact(result(9, 100), baseline, [result(i, 70) for i in range(3)]))

    def test_higher_rates_are_better(self):
        self.assertIn("Good", run.compact(result(2, 100, metric="callback.rate"), result(1, 60, metric="callback.rate")))
        self.assertIn("Worth investigating", run.compact(result(2, 40, metric="callback.rate"), result(1, 60, metric="callback.rate")))

    def test_recent_skips_incomplete_incompatible_and_future_runs(self):
        with tempfile.TemporaryDirectory() as root:
            for i in range(14):
                r = result(i, i)
                folder = Path(root) / r["run"]
                folder.mkdir()
                if i == 8:
                    r["environment"]["device"] = "other"
                if i == 9:
                    r["metrics"]["slow"]["unit"] = "ms"
                if i != 10:
                    (folder / "summary.txt").write_text("ok")
                (folder / "report.json").write_text("{" if i == 11 else json.dumps(r))
            current = result(12, 12)
            history = run.recent_runs(Path(root) / current["run"], current)
            self.assertEqual([r["metrics"]["slow"]["median"] for r in history], [7, 6, 5, 4, 3])

    def test_publish_keeps_raw_report_and_details(self):
        with tempfile.TemporaryDirectory() as root, patch.object(run, "RESULTS", Path(root)):
            for r in (result(1, 234), result(2, 280)):
                folder = Path(root) / "auto-stress" / r["run"]
                folder.mkdir(parents=True)
                baseline = run.save_report(folder, r, False)
                run.publish_summary(folder, r, baseline, "Elapsed (no build): 134s")
            latest = (Path(root) / "latest-auto-stress.txt").read_text()
            self.assertIn("Worth investigating", latest)
            self.assertIn("Elapsed (no build)", latest)
            self.assertIn("change +46", (folder / "details.txt").read_text())
            self.assertEqual(json.loads((folder / "report.json").read_text()), r)
            self.assertEqual(json.loads((folder.parent / "baseline-default.json").read_text()), result(1, 234))
