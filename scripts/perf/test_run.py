import base64
import json
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

import run
import recorder

PHONE = dict(identifier="phone", modelName="iPhone", modelCode="iPhoneX", available=True)


class RunnerTests(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        local = patch.object(run, "LOCAL_CONFIG", Path(folder.name) / "local.json")
        local.start()
        self.addCleanup(local.stop)

    def test_roles_match_exact_device_and_never_fall_back(self):
        phones = [PHONE, dict(PHONE, identifier="second")]
        config = dict(benchmarkDevice="phone", recorderDevice="second")
        with patch.object(run, "output", return_value=json.dumps(phones)):
            self.assertEqual(run.select_phone("recorderDevice", config), phones[1])
            self.assertEqual(run.select_phone("benchmarkDevice", config), PHONE)
            with self.assertRaises(ValueError):
                run.select_phone("benchmarkDevice", {})
        with patch.object(run, "output", return_value=json.dumps(phones[:1])):
            with self.assertRaises(ValueError):
                run.select_phone("recorderDevice", config)
            with self.assertRaises(ValueError):
                run.select_phone("recorderDevice", dict(benchmarkDevice="phone"))

    def test_auto_selection_ignores_simulator_unavailable_and_other_devices(self):
        devices = [PHONE, dict(PHONE, simulator=True), dict(PHONE, available=False),
                   dict(PHONE, modelCode="iPadX")]
        with patch.object(run, "output", return_value=json.dumps(devices)):
            self.assertEqual(run.select_phone("benchmarkDevice", run.local_config()), PHONE)

    def test_config_excludes_device_identifiers_from_launch(self):
        config = dict(benchmarkDevice="phone", recorderDevice="second", post="a" * 64,
                      label="Example", relays=["wss://one.example", "wss://two.example"])
        run.LOCAL_CONFIG.write_text(json.dumps(config))
        env = json.loads(recorder.launch_environment(run.local_config()))
        self.assertEqual(json.loads(env["NOSTUR_RECORDER_PRESET"]),
                         dict(post=config["post"], label="Example", relays="\n".join(config["relays"])))
        for invalid in [dict(typo="phone"), dict(relays=["http://example.org"]), dict(post=1)]:
            run.LOCAL_CONFIG.write_text(json.dumps(invalid))
            with self.assertRaises(ValueError):
                run.local_config()

    def test_recorder_changes_keep_same_recording_comparable_only(self):
        old = dict(scenario="opening-example", device="phone",
                   workload="f0ba04fa5b17e6ae3ad301aee3c2ac56b04e29ee74f0d71100ec1dd2dc6995c4")
        new = dict(old, workload=run.workload_id("opening-example"))
        self.assertTrue(run.comparable(new, old))
        for change in [dict(device="other"), dict(scenario="opening-other"), dict(workload="other")]:
            self.assertFalse(run.comparable(dict(new, **change), old))

    def test_replay_pulls_from_recorder_and_runs_on_benchmark_device(self):
        other = dict(PHONE, identifier="second")
        run.LOCAL_CONFIG.write_text(json.dumps(dict(benchmarkDevice="phone", recorderDevice="second")))
        fixture = (Path("digest.zip"), "a" * 64)
        with patch.object(run, "output", return_value=json.dumps([other, PHONE])), \
                patch.object(run, "opening_fixture", return_value=fixture) as pull, \
                patch.object(run, "run_scenario", side_effect=InterruptedError) as execute, \
                patch("sys.argv", ["run.py", "--no-build", "--replay-opening"]):
            with self.assertRaises(InterruptedError):
                run.main()
            pull.assert_called_once_with("second", "recorder")
            execute.assert_called_once_with(PHONE, "opening-digest", True, False, fixture)

    def test_opening_archive_identity_and_ordinary_snapshot_rejection(self):
        import zipfile
        with tempfile.TemporaryDirectory() as folder, patch.object(run, "RESULTS", Path(folder)):
            path = Path(folder) / "post.zip"
            def write(data):
                with zipfile.ZipFile(path, "w") as archive:
                    archive.writestr("snapshot.json", json.dumps(data))
            root = {"id": "a" * 64}
            write(dict(root=root))
            with self.assertRaisesRegex(ValueError, "Ordinary snapshots"):
                run.opening_fixture("phone", path)
            write(dict(root=root, opening=dict(duration=15000)))
            first, post = run.opening_fixture("phone", path)
            self.assertEqual(post, root["id"])
            self.assertEqual(first.read_bytes(), path.read_bytes())
            self.assertEqual(run.opening_fixture("phone", first)[0], first)
            write(dict(root=root, opening=dict(duration=14999)))
            self.assertNotEqual(run.opening_fixture("phone", path)[0], first)

    def test_opening_metrics_require_complete_timeline(self):
        raw = dict(samples=[[40000, 40000], [300000, 260000]], appeared=0.033,
                   durationMS=300, cpu=0.2, peak=1024, late=0.001)
        metrics = run.opening_metrics(raw)
        self.assertEqual(metrics["Display gaps over 33.3 ms"]["median"], 2)
        self.assertEqual(metrics["Display gaps over 250 ms"]["median"], 1)
        self.assertEqual(metrics["Detail appeared"]["median"], 33)
        with self.assertRaises(ValueError):
            run.opening_metrics(dict(raw, durationMS=301))

    def test_only_reviewed_unread_workload_is_compatible(self):
        old = dict(scenario="unread", device="phone", workload="1c3c8970af66dad6cb1db3fc1ccaf6c739a7f716b9f8c40ab80de3bae72e5548")
        new = dict(old, workload="4ba5234c9af10936882e8e5f9db600ed89afc4eaf5a7dc15e1a2033ab6f1ac29")
        self.assertFalse(run.comparable(dict(old, workload=run.workload_id()), old))
        self.assertTrue(run.comparable(new, old))
        self.assertFalse(run.comparable(dict(new, device="other"), old))
        self.assertFalse(run.comparable(dict(new, workload="changed"), old))
        self.assertFalse(run.comparable(dict(new, scenario="media"), dict(old, scenario="media")))

    def test_preserve_no_avatar_baselines(self):
        with tempfile.TemporaryDirectory() as root:
            directory = Path(root) / "trial"
            directory.mkdir()
            legacy = directory.parent / "baseline.json"
            legacy.write_text("original")
            social = directory.parent / "baseline-social.json"
            social.write_text("previous")
            report = dict(run="trial", environment=dict(scenario="auto-quick"), metrics={}, avatars=12)
            self.assertIsNone(run.save_report(directory, report, False))
            self.assertEqual(run.save_report(directory, report, False), report)
            self.assertEqual(social.read_text(), "previous")
            self.assertTrue((directory.parent / "baseline-default.json").exists())
            self.assertEqual(legacy.read_text(), "original")
            self.assertIn("12 distinct avatars", run.compact(report, None))

    def test_no_build_only_runs_tests(self):
        with tempfile.TemporaryDirectory() as root:
            record = Path(root) / "release-build.json"
            record.write_text(json.dumps({"version": "same"}))
            with patch.object(run, "RESULTS", Path(root)), patch.object(run, "BUILD_RECORD", record), \
                    patch.object(run, "select_phone", return_value=PHONE), \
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
                    patch.object(run, "select_phone", return_value=PHONE), \
                    patch.object(run, "run_scenario", side_effect=measured) as execute, \
                    patch("sys.argv", ["run.py", "--suite", *flags]):
                run.main()
                self.assertEqual([call.args for call in execute.call_args_list],
                                 [(PHONE, name, bool(flags) or i > 0, False)
                                  for i, name in enumerate(run.SCENARIOS)])
                report = (Path(root) / "latest-suite.txt").read_text()
                for name in run.SCENARIOS:
                    self.assertIn(f"{name}/sample/summary.txt", report)

    def test_compact_summary_flags_occasional_hitches(self):
        metric = dict(name="Number of Hitches", unit="hitches", median=0, low=0, high=2)
        report = dict(environment=dict(scenario="mixed"), metrics={"Hitch-NosturPerf.number": metric})
        self.assertIn("max 2", run.compact(report, None))

    def test_quick_is_default_and_has_separate_timing_report(self):
        for flags, mode in [([], "auto-quick"), (["--quick"], "auto-quick"), (["--stress"], "auto-stress"),
                            (["--gif-stress"], "gif-stress"), (["--xctest"], "quick"), (["--scenario", "quick"], "quick")]:
            with tempfile.TemporaryDirectory() as root, patch.object(run, "RESULTS", Path(root)), \
                    patch.object(run, "select_phone", return_value=PHONE), \
                    patch.object(run, "run_scenario") as execute, \
                    patch("sys.argv", ["run.py", "--no-build", *flags]):
                directory = Path(root) / mode / "sample"
                directory.mkdir(parents=True)
                execute.return_value = (dict(run="sample", environment=dict(scenario=mode), metrics={}), None)
                run.main()
                execute.assert_called_once_with(PHONE, mode, True, False)
                self.assertIn("Elapsed (no build)", (directory / "summary.txt").read_text())
                self.assertIn(f"{mode}/sample", (Path(root) / f"latest-{mode}.txt").read_text())
                self.assertFalse((Path(root) / "latest-suite.txt").exists())
        self.assertNotIn("quick", run.SCENARIOS)

    def test_autonomous_console_requires_complete_ordered_data(self):
        chunk = base64.b64encode(b'{"a":1}').decode()
        line = f"NOSTUR_DATA 0 {chunk}\n"
        self.assertEqual(run.decode_console(f"other\n{line}NOSTUR_END 7"), {"a": 1})
        for bad in [line, line + line, line + "NOSTUR_END 9", "NOSTUR_ERROR inactive"]:
            with self.assertRaises(ValueError):
                run.decode_console(bad)

    def test_autonomous_metrics_require_full_workload(self):
        raw = dict(stress=False, gifHeavy=False, gifPlayback=dict(avatar=0, post=1), avatars=12, socialViews=["likes", "replies", "sats", "nested"],
                   images=6, imports=48, jump=.4, cpu=2, peak=100000000,
                   phases=["unread", "scroll", "verify", "post", "back", "profile", "back", "note", "back"],
                   pushes=dict(post=.5, profile=.4, note=.3),
                   samples=[[i * 10000, 10000, 1, i * 14] for i in range(1, 801)] + [[8300000, 300000, 3, 0]])
        metrics = run.autonomous_metrics(raw, False)
        self.assertEqual(metrics["callback.rate"]["median"], 100)
        self.assertEqual(metrics["stalls"]["median"], 1)
        self.assertEqual(metrics["slow"]["median"], 0)
        for changes in [dict(gifHeavy=True), dict(gifPlayback={}), dict(gifPlayback=dict(avatar=0, post=0)),
                        dict(gifPlayback=dict(avatar=1, post=1)), dict(socialViews=["likes", "replies", "sats"]), dict(avatars=3), dict(avatars=13), dict(imports=47), dict(images=1), dict(samples=[]), dict(samples=[[0, 10000, 1, 0]] * 800),
                        dict(phases=[]), dict(jump=float("nan"))]:
            with self.assertRaises(ValueError):
                run.autonomous_metrics(dict(raw, **changes), False)
        with self.assertRaises(ValueError):
            run.autonomous_metrics(raw, True)

        heavy = dict(raw, stress=True, gifHeavy=True, imports=480, gifPlayback=dict(avatar=10, post=10),
                     samples=[[i * 10000, 10000, 1, i * 26] for i in range(1, 12001)])
        run.autonomous_metrics(heavy, True, True)
        with self.assertRaises(ValueError):
            run.autonomous_metrics(dict(heavy, gifPlayback=dict(avatar=9, post=10)), True, True)
        with self.assertRaises(ValueError):
            run.autonomous_metrics(heavy, True)

    def test_autonomous_no_build_skips_xcode_and_rejects_stale_binary(self):
        with tempfile.TemporaryDirectory() as root:
            path = Path(root) / "release-build.json"
            record = dict(version="same", products=root)
            path.write_text(json.dumps(record))
            with patch.object(run, "RESULTS", Path(root)), patch.object(run, "BUILD_RECORD", path), \
                    patch.object(run, "source_version", return_value="same"), \
                    patch.object(run, "fingerprint", return_value=record) as fingerprint, \
                    patch.object(run, "build_and_test") as build, patch.object(run, "run_autonomous") as launch:
                run.run_scenario(PHONE, "auto-quick", True, False)
                fingerprint.return_value = dict(record, version="different")
                with self.assertRaisesRegex(ValueError, "stale"):
                    run.run_scenario(PHONE, "auto-quick", True, False)
                launch.assert_called_once()
                build.assert_not_called()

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
