import json
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

import run


class RunnerTests(unittest.TestCase):
    def test_only_reviewed_unread_workload_is_compatible(self):
        old = dict(scenario="unread", device="phone", workload="1c3c8970af66dad6cb1db3fc1ccaf6c739a7f716b9f8c40ab80de3bae72e5548")
        new = dict(old, workload=run.workload_id())
        self.assertTrue(run.comparable(new, old))
        self.assertFalse(run.comparable(dict(new, device="other"), old))
        self.assertFalse(run.comparable(dict(new, workload="changed"), old))
        self.assertFalse(run.comparable(dict(new, scenario="media"), dict(old, scenario="media")))

    def test_no_build_only_runs_tests(self):
        with tempfile.TemporaryDirectory() as root:
            record = Path(root) / "release-build.json"
            record.write_text(json.dumps({"version": "same"}))
            with patch.object(run, "RESULTS", Path(root)), patch.object(run, "BUILD_RECORD", record), \
                    patch.object(run, "device_id", return_value="phone"), \
                    patch.object(run, "source_version", return_value="same"), \
                    patch.object(run, "build_record", return_value={"version": "same"}) as fingerprint, \
                    patch.object(run, "build_and_test", side_effect=InterruptedError) as execute, \
                    patch("sys.argv", ["run.py", "--scenario", "media", "--no-build"]):
                with self.assertRaises(InterruptedError):
                    run.main()
                execute.assert_called_once()
                command = execute.call_args.args[0]
                self.assertEqual(command[:2], ["xcodebuild", "test-without-building"])
                self.assertTrue(command[-1].endswith("/testMediaDuringImports"))
                fingerprint.return_value = {"version": "different"}
                with self.assertRaisesRegex(ValueError, "stale"):
                    run.main()
                execute.assert_called_once()

    def test_reject_incomplete_samples(self):
        metric = dict(displayName="Hitches", unitOfMeasurement="hitches", measurements=[0] * 4)
        with self.assertRaisesRegex(ValueError, "5 sample"):
            run.extract_metrics([{"testRuns": [{"metrics": [metric]}]}])

    def test_suite_builds_once_and_writes_one_line_per_result_with_paths(self):
        def measured(phone, scenario, no_build, replace):
            return dict(run="sample", environment=dict(scenario=scenario), metrics={}), None

        for flags in ([], ["--no-build"]):
            with tempfile.TemporaryDirectory() as root, patch.object(run, "RESULTS", Path(root)), \
                    patch.object(run, "device_id", return_value="phone"), \
                    patch.object(run, "run_scenario", side_effect=measured) as execute, \
                    patch("sys.argv", ["run.py", "--suite", *flags]):
                run.main()
                self.assertEqual([call.args for call in execute.call_args_list],
                                 [("phone", name, bool(flags) or i > 0, False)
                                  for i, name in enumerate(run.SCENARIOS)])
                report = (Path(root) / "latest-suite.txt").read_text()
                for name in run.SCENARIOS:
                    self.assertIn(f"{name}/sample/summary.txt", report)

    def test_compact_summary_flags_occasional_hitches(self):
        metric = dict(name="Number of Hitches", unit="hitches", median=0, low=0, high=2)
        report = dict(environment=dict(scenario="mixed"), metrics={"Hitch-NosturPerf.number": metric})
        self.assertIn("max 2", run.compact(report, None))

    def test_quick_is_default_and_has_separate_timing_report(self):
        for flags in ([], ["--quick"], ["--scenario", "quick"]):
            with tempfile.TemporaryDirectory() as root, patch.object(run, "RESULTS", Path(root)), \
                    patch.object(run, "device_id", return_value="phone"), \
                    patch.object(run, "run_scenario") as execute, \
                    patch("sys.argv", ["run.py", "--no-build", *flags]):
                directory = Path(root) / "quick" / "sample"
                directory.mkdir(parents=True)
                execute.return_value = (dict(run="sample", environment=dict(scenario="quick"), metrics={}), None)
                run.main()
                execute.assert_called_once_with("phone", "quick", True, False)
                self.assertIn("Elapsed (no build)", (directory / "summary.txt").read_text())
                self.assertIn("quick/sample", (Path(root) / "latest-quick.txt").read_text())
                self.assertFalse((Path(root) / "latest-suite.txt").exists())
        self.assertNotIn("quick", run.SCENARIOS)

    def test_quick_requires_both_signposts_and_hitches(self):
        metrics = [dict(identifier=key, displayName=key, unitOfMeasurement="s", measurements=[0.4])
                   for key in ("NextUnread.duration", "Scroll_DraggingAndDeceleration.duration",
                               "Hitch-NosturPerf.number", "animation.hitch.number")]
        tests = [{"testRuns": [{"metrics": metrics}]}]
        self.assertEqual(len(run.extract_metrics(tests, quick=True)), 4)
        with self.assertRaises(ValueError):
            run.extract_metrics(tests)
        metrics.pop(0)
        with self.assertRaisesRegex(ValueError, "NextUnread"):
            run.extract_metrics(tests, quick=True)

    def test_quick_never_compares_with_full_or_modified_workload(self):
        quick = dict(scenario="quick", workload=run.workload_id("quick"))
        self.assertTrue(run.comparable(quick, quick))
        self.assertFalse(run.comparable(quick, dict(quick, scenario="mixed")))
        self.assertFalse(run.comparable(quick, dict(quick, workload="other")))
