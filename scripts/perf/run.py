"""Run the signed Following benchmark on the reference iPhone."""
import argparse
import base64
import contextlib
import datetime
import hashlib
import json
import math
import os
import signal
import shutil
from pathlib import Path
import statistics
import subprocess
import sys
import tempfile
import threading
import time
import zipfile

RESULTS = Path("perf-results")
NONINTERACTIVE = {"stdin": subprocess.DEVNULL, "start_new_session": True}
SCENARIOS = {"mixed": "testMixedDuringImports", "unread": "testNextUnread",
             "media": "testMediaDuringImports", "scroll": "testFollowingDuringImports"}
AUTO = ("auto-quick", "auto-stress", "gif-stress")
MIXED = ("mixed", "quick", *AUTO)
TESTS = {**SCENARIOS, "quick": "testQuick"}
BUILD_RECORD = RESULTS / "release-build.json"
os.environ.update(GIT_TERMINAL_PROMPT="0", GIT_SSH_COMMAND="ssh -o BatchMode=yes",
                  GIT_ASKPASS="/usr/bin/false", SSH_ASKPASS="/usr/bin/false")


def output(*args):
    return subprocess.check_output(args, text=True, timeout=120, **NONINTERACTIVE).strip()


LOCAL_CONFIG = Path(__file__).with_name("local.json")


def local_config():
    if not LOCAL_CONFIG.exists():
        return {}
    config = json.loads(LOCAL_CONFIG.read_text())
    fields = {"benchmarkDevice", "recorderDevice", "post", "label", "relays"}
    if not isinstance(config, dict) or set(config) - fields:
        raise ValueError("Check the fields in scripts/perf/local.json")
    for key, value in config.items():
        if key == "relays":
            if not isinstance(value, list) or not 1 <= len(value) <= 8 or not all(
                    isinstance(url, str) and url.startswith("wss://") and len(url.split()) == 1 for url in value):
                raise ValueError("Set relays to an array of one to eight wss:// URLs.")
        elif not isinstance(value, str) or not value.strip():
            raise ValueError(f"Expected a non-empty string for {key} in scripts/perf/local.json")
    return config


def select_phone(role, config):
    devices = json.loads(output("xcrun", "xcdevice", "list", "--timeout", "2"))
    phones = [d for d in devices if not d.get("simulator") and d.get("available")
              and d.get("modelCode", "").startswith("iPhone")]
    target = config.get(role)
    if target:
        phones = [d for d in phones if d["identifier"] == target]
    elif config.get("benchmarkDevice") or config.get("recorderDevice"):
        raise ValueError(f"Set {role} in scripts/perf/local.json before using this role.")
    if len(phones) != 1:
        raise ValueError(f"Connect and unlock the intended iPhone. Check {role} in scripts/perf/local.json "
                         "or connect only one available iPhone without a configured ID.")
    return phones[0]


def source_version():
    commit = output("git", "rev-parse", "--short=12", "HEAD")
    paths = ("Nostur", "Libraries", "NosturPerf", "NosturPerfUITests", "Nostur.xcodeproj/project.pbxproj",
             "Nostur.xcodeproj/xcshareddata/xcschemes/NosturPerf.xcscheme",
             "Nostur.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved",
             "Assets.xcassets", "Themes.xcassets")
    diff = subprocess.check_output(["git", "diff", "HEAD", "--", *paths], **NONINTERACTIVE)
    changes = hashlib.sha256(diff)
    untracked = output("git", "ls-files", "--others", "--exclude-standard", "--", *paths)
    for name in untracked.splitlines():
        changes.update(name.encode())
        changes.update(Path(name).read_bytes())
    return commit + ("-dirty-" + changes.hexdigest()[:10] if diff or untracked else "")


def extract_metrics(tests, quick=False):
    samples = 1 if quick else 5
    metrics = {}
    for test in tests:
        for run in test["testRuns"]:
            for metric in run["metrics"]:
                name = metric["displayName"]
                unit = metric["unitOfMeasurement"]
                key = metric.get("identifier") or name
                values = metric["measurements"]
                if not values:
                    continue
                if len(values) != samples or not all(math.isfinite(x) for x in values):
                    raise ValueError(f"Expected {samples} sample(s) of {name}, got {values}")
                if key in metrics:
                    raise ValueError(f"Duplicate metric {key}")
                metrics[key] = dict(name=name, unit=unit, median=statistics.median(values),
                                    low=min(values), high=max(values))
    if not any("hitch" in (key + m["name"]).lower() for key, m in metrics.items()):
        raise ValueError("No hitch measurements. Inspect metrics.json and results.xcresult.")
    if quick:
        for suffix in ("NextUnread.duration", "Scroll_DraggingAndDeceleration.duration",
                       "Hitch-NosturPerf.number", "animation.hitch.number"):
            if not any(key.endswith(suffix) for key in metrics):
                raise ValueError(f"Missing quick measurement: {suffix}")
    return metrics


def render(report, baseline):
    opening = report.get("opening")
    quick = bool(opening) or report["environment"]["scenario"] in (*AUTO, "quick")
    lines = [report["run"], "Single sample. Repeat the same scenario to confirm changes." if quick else
             "Five samples per metric. Median [min, max]."]
    if opening:
        lines[1] = (f"Opening {opening['root'][:12]} · {opening['sources']} sources, "
                    f"{opening['requests']} requests, {opening['deliveries']} deliveries "
                    f"({opening['unique']} unique), {opening['imports']}/{opening['expected']} new non-profile events stored, "
                    f"{opening['media']} image files for {opening['images']} image observations")
        if not opening["deliveries"]:
            lines.append("Cached opening only. No live deliveries.")
    if "avatars" in report:
        lines.append(f'Distinct profile images shown: {report["avatars"]}')
    if "gifPlayback" in report:
        gifs = report["gifPlayback"]
        lines.append(f'Animated GIF views: {gifs["avatar"]} avatars, {gifs["post"]} posts')
    if "socialViews" in report:
        lines.append("Appeared: " + ", ".join(report["socialViews"]))
    if baseline:
        lines.append("Compared with " + baseline["run"])
        if not comparable(report["environment"], baseline["environment"]):
            raise ValueError("Device, OS, Xcode or workload changed. Use --baseline to start a new series.")
        if report["environment"] != baseline["environment"]:
            lines.append("Comparing the unchanged scenario across reviewed harness extensions.")
        if report["metrics"].keys() != baseline["metrics"].keys():
            raise ValueError("Metric set changed. Inspect metrics.json before updating the baseline.")
    else:
        lines.append("New baseline")
    for key, metric in report["metrics"].items():
        value = metric["median"]
        line = f'{metric["name"]} ({metric["unit"]}): {value:.5g}'
        if not quick:
            line += f' [{metric["low"]:.5g}, {metric["high"]:.5g}]'
        if baseline:
            old = baseline["metrics"][key]
            if old["unit"] != metric["unit"]:
                raise ValueError("Measurement units changed for " + key)
            delta = value - old["median"]
            line += f'   baseline {old["median"]:.5g}, change {delta:+.5g}'
            if old["median"]:
                line += f' ({delta / old["median"]:+.1%})'
            if not quick and ("hitch" in (key + metric["name"]).lower() or key.endswith(".duration")):
                if metric["low"] > old["high"]:
                    line += "   WORSE"
                elif metric["high"] < old["low"]:
                    line += "   BETTER"
                else:
                    line += "   ranges overlap"
        lines.append(line)
    return "\n".join(lines)


def save_report(directory, report, replace):
    # Earlier baseline.json runs used solid fallback circles. Preserve them.
    scenario = report["environment"]["scenario"]
    name = "baseline-default.json" if scenario in MIXED else "baseline-social.json"
    if scenario == "gif-stress":
        name = "baseline-gif.json"
    if "opening" in report:
        name = "baseline.json"
    reference = directory.parent / name
    baseline = None
    if reference.exists() and not replace:
        baseline = json.loads(reference.read_text())
    payload = json.dumps(report, indent=2) + "\n"
    (directory / "report.json").write_text(payload)
    details = render(report, baseline)
    (directory / "details.txt").write_text(details + "\n")
    if baseline is None:
        with tempfile.NamedTemporaryFile(mode="w", dir=directory.parent, delete=False) as temp:
            temp.write(payload)
        Path(temp.name).replace(reference)
    return baseline


def build_record(version, settings):
    targets = json.loads(output("xcodebuild", *settings, "-showBuildSettings", "-json"))
    products = Path(next(t["buildSettings"]["BUILT_PRODUCTS_DIR"] for t in targets if t["target"] == "NosturPerf"))
    return fingerprint(version, products)


def fingerprint(version, products):
    binaries = ("NosturPerf.app/NosturPerf",
                "NosturPerfUITests-Runner.app/PlugIns/NosturPerfUITests.xctest/NosturPerfUITests")
    return dict(version=version, products=str(products), xcode=output("xcodebuild", "-version"),
                binaries={name: hashlib.sha256((products / name).read_bytes()).hexdigest() for name in binaries})


def workload_id(scenario="unread"):
    workload = hashlib.sha256()
    for path in sorted([*Path("NosturPerf").glob("*.swift"), *Path("NosturPerfUITests").glob("*.swift")]):
        workload.update(path.read_bytes())
    if scenario in MIXED:
        workload.update(Path("NosturPerf/ride.mp4").read_bytes())
    return workload.hexdigest()


def comparable(current, reference):
    if current == reference:
        return True
    # Recorder preferences and device selection do not change playback.
    # Restrict compatibility to reviewed builds and the exact same device,
    # OS, toolchain and scenario (including the recording's digest).
    scenario = current["scenario"]
    if scenario in (*TESTS, *AUTO) or scenario.startswith("opening-"):
        compatible = ({
            "ff23ea7b92dcbf26f4154d061141e56862cc14ef1689f32291e474b6ffd5d699",
            "46a5da7a0d7ce44a8f67b5eca99e1e515149090e295871d0eb64c887886ee11e",
        } if scenario in MIXED else {
            "f0ba04fa5b17e6ae3ad301aee3c2ac56b04e29ee74f0d71100ec1dd2dc6995c4",
            "fdf6c98c2bea40a7e82de160081ab23c69deeaf4b37235bf86d025986a6bb923",
            # Avatar defaults changed only for mixed feeds. Opening replay retains its override.
            "4661ac60da9d95b5e7b2519b065efa28d8516423db0d6bdfb834ab489de7dc09",
        })
        if not scenario.startswith("opening-"):
            # Earlier feed builds before the opening-only route was added.
            compatible.add("f366b3ba649410384c236155df5cc110c1b158486c705cb0faa939b201a5d312"
                           if scenario in MIXED else
                           "924b80cbb3b1c0a5ef52b674167350e678ae0023e95bc8fa51090d847fc892c2")
        if {current["workload"], reference["workload"]} <= compatible:
            return dict(current, workload=reference["workload"]) == reference
    # Earlier reviewed harness extensions preserve only the XCTest scenarios.
    plain = {
        "4ba5234c9af10936882e8e5f9db600ed89afc4eaf5a7dc15e1a2033ab6f1ac29",
        "b59181c2a84504e2e0e073138a639671dc4b948cadc9800be6f5e6fef50755ca",
        "0be134fdd163ea651e6467f99d7c5dd4de90d924cee152322cdb5d5043d0fdc0",
    }
    reviewed = {
        "unread": plain | {
            "1c3c8970af66dad6cb1db3fc1ccaf6c739a7f716b9f8c40ab80de3bae72e5548",
            "7550a8e737605cc443a3629f1145e05d5eb0c26a10e46aa050891f115b8392a6",
        },
        "scroll": plain,
        "media": plain,
        "quick": {
            "676eb9c57bb262c38706a7c8406c8416853045d1a61042bcea47cb87a1ba4943",
            "d3e3c2237706636afb1a08cf4c10f0dcf694828bf22d8070131cff2d3cf9b72b",
        },
        "mixed": {
            "d3e3c2237706636afb1a08cf4c10f0dcf694828bf22d8070131cff2d3cf9b72b",
            "e9ab8de86e2e929f17daea8e6a0cfdc4ac642f9c09fc4722a8984c1303904c59",
            "676eb9c57bb262c38706a7c8406c8416853045d1a61042bcea47cb87a1ba4943",
        },
    }
    return ({current["workload"], reference["workload"]} <= reviewed.get(current["scenario"], set())
            and dict(current, workload=reference["workload"]) == reference)


def run_xcode(command, directory):
    started = time.monotonic()
    finished = threading.Event()
    phase = "Preparing existing build" if "test-without-building" in command else "Preparing build"
    failed_at = None

    def stop_group():
        if proc.poll() is not None:
            return
        try:
            os.killpg(proc.pid, signal.SIGTERM)
            proc.wait(timeout=5)
        except subprocess.TimeoutExpired:
            os.killpg(proc.pid, signal.SIGKILL)
        except ProcessLookupError:
            pass

    def show_progress():
        while not finished.wait(20):
            elapsed = int(time.monotonic() - started)
            if elapsed >= 1200:
                print("Xcode timed out. Stopping this run.", flush=True)
                stop_group()
                return
            if failed_at is not None and time.monotonic() - failed_at >= 30:
                print("Xcode did not finish after failure. Stopping this run.", flush=True)
                stop_group()
                return
            print(f"[{elapsed // 60}:{elapsed % 60:02}] {phase}…", flush=True)

    stages = {
        "Resolve Package Graph": "Resolving packages",
        "Prepare packages": "Preparing dependencies",
        "GatherProvisioningInputs": "Checking signing",
        "SwiftDriver NosturPerf ": "Checking app build",
        "SwiftCompile normal arm64 Compiling": "Compiling optimized Swift (can take several minutes)",
        "SwiftDriver NosturPerfUITests ": "Compiling UI tests",
        "Test Suite ": "Running tests on iPhone",
        "Testing started": "Running tests on iPhone",
    }
    with (directory / "run.log").open("w", buffering=1) as log:
        with subprocess.Popen(command, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, **NONINTERACTIVE) as proc:
            heartbeat = threading.Thread(target=show_progress, daemon=True)
            heartbeat.start()
            try:
                for line in proc.stdout:
                    log.write(line)
                    if "device is locked" in line.lower() or "Waiting for the destination to become ready" in line:
                        raise ValueError("Device unavailable. Unlock the iPhone and retry.")
                    if line.startswith("Ld ") and "/NosturPerf.app/NosturPerf " in line:
                        phase = "Linking Nostur Perf"
                    if line.startswith("CodeSign ") and "/NosturPerfUITests-Runner.app " in line:
                        phase = "Signing test runner"
                    for prefix, stage in stages.items():
                        if line.startswith(prefix) and phase != stage:
                            phase = stage
                            break
                    if line.startswith("Test Suite 'All tests' failed"):
                        phase = "Finishing failed test"
                        failed_at = time.monotonic()
                    if "error:" in line or line.startswith("** TEST EXECUTE FAILED"):
                        print(line.rstrip(), flush=True)
            except BaseException:
                stop_group()
                raise
            finally:
                finished.set()
                heartbeat.join()
    return proc.returncode


def build_and_test(command, directory):
    bundle = directory / "results.xcresult"
    log = directory / "run.log"
    for attempt in range(2):
        if run_xcode([*command, "-resultBundlePath", str(bundle)], directory) == 0:
            return bundle
        with log.open() as stream:
            missing_profile = any("Build input file cannot be found:" in line and
                                  ".mobileprovision" in line for line in stream)
        if attempt or not missing_profile:
            raise ValueError(f"Build or test failed. See {log}")
        # Xcode can refresh a wildcard profile while another target still
        # references its old UUID. A new invocation resolves signing again.
        log.rename(directory / "signing-attempt.log")
        if bundle.exists():
            bundle.rename(directory / "signing-attempt.xcresult")
        print("Missing provisioning profile. Retrying automatic signing once…", flush=True)


def decode_console(console):
    data = bytearray()
    size = None
    for line in console.splitlines():
        if line.startswith("NOSTUR_ERROR "):
            raise ValueError(line)
        if line.startswith("NOSTUR_DATA "):
            _, offset, chunk = line.split()
            if int(offset) != len(data):
                raise ValueError("Missing or duplicate benchmark data")
            data.extend(base64.b64decode(chunk, validate=True))
        if line.startswith("NOSTUR_END "):
            size = int(line.split()[1])
    if not data or len(data) != size:
        raise ValueError("No complete benchmark result")
    return json.loads(data)


def autonomous_metrics(raw, stress, gif_heavy=False):
    playback = raw.get("gifPlayback", {})
    avatar, post = playback.get("avatar"), playback.get("post")
    if (raw.get("gifHeavy") is not gif_heavy or type(avatar) is not int or type(post) is not int
            or (avatar < 10 or post < 10 if gif_heavy else avatar != 0 or post < 1)):
        raise ValueError("Wrong GIF workload or incomplete on-screen playback")
    if not 4 <= raw.get("avatars", 0) <= 12:
        raise ValueError("Missing or incomplete profile image coverage")
    if not {"likes", "replies", "sats", "nested"}.issubset(raw.get("socialViews", [])):
        raise ValueError("Missing engagement counts or nested reply")
    if raw["stress"] != stress or raw["imports"] != (480 if stress else 48) or raw["images"] < 4:
        raise ValueError("Wrong or incomplete replay")
    phases = raw["phases"]
    if phases != ["unread", "scroll", "verify", "post", "back", "profile", "back", "note", "back"]:
        raise ValueError("Incomplete navigation")
    scroll = [row for row in raw["samples"] if phases[row[2]] == "scroll"]
    # Imports and estimated row heights can rebase contentOffset by thousands
    # of points. Require sustained movement within the driver's 50 ms step cap.
    max_step = (2600 if stress else 1400) * .05 + 1
    steps = [abs(a[3] - b[3]) for a, b in zip(scroll, scroll[1:])]
    if sum(step for step in steps if step <= max_step) < (120 if stress else 8) * 900:
        raise ValueError("Insufficient continuous scroll movement")
    gaps = [row[1] / 1000 for row in scroll]
    if not gaps or sum(gaps) < (119000 if stress else 7500):
        raise ValueError("Incomplete scroll")
    metrics = {}

    def add(key, name, unit, value):
        if not math.isfinite(value) or value < 0:
            raise ValueError("Invalid measurement " + key)
        metrics[key] = dict(name=name, unit=unit, median=value, low=value, high=value)

    add("NextUnread.duration", "Unread landing", "s", raw["jump"])
    add("callback.rate", "Scroll callbacks", "Hz", 1000 * len(gaps) / sum(gaps))
    add("p95", "95% of gaps under", "ms", sorted(gaps)[math.ceil(len(gaps) * .95) - 1])
    add("worst", "Longest scroll gap", "ms", max(gaps))
    add("slow", "Scroll gaps over 33.3 ms", "count", sum(x > 33.3 for x in gaps))
    add("stalls", "Session gaps over 250 ms", "count", sum(row[1] > 250000 for row in raw["samples"]))
    for route in ("post", "profile", "note"):
        add(route, route.capitalize() + " push to feed disappearance", "s", raw["pushes"][route])
    add("NosturPerf.time", "CPU", "s", raw["cpu"])
    add("physical_peak", "Peak RSS", "kB", raw["peak"] / 1000)
    return metrics


def opening_fixture(udid, source):
    folder = RESULTS / "openings"
    folder.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=folder) as temp:
        path = Path(temp).resolve() / "opening.zip"
        if source in ("device", "recorder"):
            bundle = "nostur.com.NosturPerf" if source == "recorder" else "nostur.com.Nostur"
            print("Reading the last saved opening…", flush=True)
            copy = subprocess.run(
                ["xcrun", "devicectl", "--timeout", "90", "device", "copy", "from", "--device", udid,
                 "--domain-type", "appDataContainer", "--domain-identifier", bundle,
                 "--source", "Documents/LastOpening.zip", "--destination", str(path)],
                text=True, capture_output=True, timeout=100, **NONINTERACTIVE)
            if copy.returncode:
                if "7005" in copy.stderr or "No such file" in copy.stderr:
                    raise ValueError("No recording saved. In Nostur Recorder, "
                                     "tap Start recording and wait for Saved recording.")
                raise ValueError("Could not copy the opening. " + copy.stderr[:300])
        else:
            shutil.copyfile(source, path)
        try:
            with zipfile.ZipFile(path) as archive:
                if archive.getinfo("snapshot.json").file_size > 32 * 1024 * 1024:
                    raise ValueError("Opening manifest too large")
                manifest = json.loads(archive.read("snapshot.json"))
        except zipfile.BadZipFile as error:
            raise ValueError("Invalid opening archive") from error
        if not manifest.get("opening"):
            raise ValueError("Use Record opening this post. Ordinary snapshots have no opening timeline.")
        root = manifest["root"]["id"]
        if len(root) != 64 or any(c not in "0123456789abcdef" for c in root):
            raise ValueError("Invalid post ID")
        digest = hashlib.sha256()
        with path.open("rb") as stream:
            for chunk in iter(lambda: stream.read(1024 * 1024), b""):
                digest.update(chunk)
        target = folder.resolve() / (digest.hexdigest() + ".zip")
        path.replace(target)
        mode = manifest["opening"].get("mode", "existing")
        if mode not in ("cold", "root", "existing"):
            raise ValueError("Unrecognized opening mode")
        return target, root


def opening_metrics(raw):
    gaps = [sample[1] / 1000 for sample in raw["samples"]]
    if not gaps or raw["appeared"] < 0 or raw["samples"][-1][0] < raw["durationMS"] * 1000:
        raise ValueError("Incomplete opening measurement")
    values = [
        ("Detail appeared", "ms", raw["appeared"] * 1000),
        ("Display gaps over 33.3 ms", "count", sum(x > 33.333 for x in gaps)),
        ("Display gaps over 250 ms", "count", sum(x > 250 for x in gaps)),
        ("Worst display gap", "ms", max(gaps)),
        ("CPU", "s", raw["cpu"]), ("Peak memory", "MiB", raw["peak"] / 2**20),
        ("Worst delivery scheduling delay", "ms", raw["late"] * 1000)]
    return {name: dict(name=name, unit=unit, median=value) for name, unit, value in values}


def run_autonomous(phone, scenario, record, directory, replace, opening=None):
    udid = phone["identifier"]
    stress = scenario in ("auto-stress", "gif-stress")
    gif_heavy = scenario == "gif-stress"
    app = Path(record["products"]) / "NosturPerf.app"
    log = directory / "device.log"

    def device(command, timeout, arguments=()):
        result = subprocess.run(["xcrun", "devicectl", "--timeout", str(timeout), "device",
                                 *command, "--device", udid, *arguments], capture_output=True, text=True,
                                errors="replace", timeout=timeout + 5, **NONINTERACTIVE)
        with log.open("a") as stream:
            stream.write(result.stdout + result.stderr)
        if result.returncode:
            error = next((line for line in result.stdout.splitlines() if "NOSTUR_ERROR" in line), "")
            raise ValueError(f"{error or result.stderr[-500:]} See {log}")
        return result.stdout

    device(["install", "app", str(app)], 45)
    # Separate app flags with -- so devicectl cannot parse them as short options.
    args = ["-benchmarkAuto", "-benchmarkQuick", "-benchmarkMixed", "-benchmarkUnread"]
    if opening:
        device(["copy", "to"], 90, ["--domain-type", "appDataContainer",
                                    "--domain-identifier", "nostur.com.NosturPerf",
                                    "--source", str(opening[0]), "--destination", "Documents/Opening.zip"])
        args = ["-benchmarkAuto", "-benchmarkOpening", opening[0].stem]
    if stress:
        args.append("-benchmarkStress")
    if gif_heavy:
        args.append("-benchmarkGIFStress")
    console = device(["process", "launch", "--terminate-existing", "--console"], 190 if stress or opening else 55,
                     ["nostur.com.NosturPerf", "--", *args])
    try:
        raw = decode_console(console)
    except ValueError as error:
        raise ValueError(f"{error}. See {log}") from error
    (directory / "timeline.json").write_text(json.dumps(raw) + "\n")
    metrics = opening_metrics(raw) if opening else autonomous_metrics(raw, stress, gif_heavy)
    if source_version() != record["version"]:
        raise ValueError("Sources changed during measurement. Retry.")
    environment = dict(scenario=scenario, device=udid, model=phone["modelName"], os=raw["os"],
                       xcode=record["xcode"], workload=workload_id(scenario))
    if opening:
        details = {key: raw[key] for key in ("sources", "requests", "deliveries", "unique", "imports", "expected", "images", "media")}
        report = dict(run=directory.name, environment=environment, metrics=metrics, avatars=raw["avatars"], opening=dict(details, root=opening[1]))
        return report, save_report(directory, report, replace)
    report = dict(run=directory.name, environment=environment, metrics=metrics,
                  imports=raw["imports"], images=raw["images"], avatars=raw["avatars"],
                  gifPlayback=raw["gifPlayback"], socialViews=raw["socialViews"], distance=raw["distance"])
    return report, save_report(directory, report, replace)


def run_scenario(phone, scenario, no_build, replace, opening=None):
    udid = phone["identifier"]
    version = source_version()
    settings = ["-project", "Nostur.xcodeproj", "-scheme", "NosturPerf",
                "-configuration", "Release", "-destination", f"platform=iOS,id={udid}",
                "-disableAutomaticPackageResolution"]
    if no_build:
        record = json.loads(BUILD_RECORD.read_text()) if BUILD_RECORD.exists() else {}
        if scenario in AUTO or opening:
            valid = "products" in record and record == fingerprint(version, Path(record["products"]))
        else:
            valid = record and record == build_record(version, settings)
        if not valid:
            raise ValueError("Missing or stale Release build. Run without --no-build first.")
    stamp = datetime.datetime.now().strftime("%Y%m%d-%H%M%S")
    directory = RESULTS / scenario / f"{stamp}-{version}"
    directory.mkdir(parents=True)
    if not no_build:
        build = directory / "build"
        build.mkdir()
        build_and_test(["xcodebuild", "build-for-testing", *settings, "-enableCodeCoverage", "NO"], build)
        if source_version() != version:
            raise ValueError("Sources changed during build. Retry.")
        record = build_record(version, settings)
        BUILD_RECORD.write_text(json.dumps(record, indent=2))
    if scenario in AUTO or opening:
        return run_autonomous(phone, scenario, record, directory, replace, opening)
    command = ["xcodebuild", "test-without-building", *settings,
               "-parallel-testing-enabled", "NO", "-enableCodeCoverage", "NO",
               "-collect-test-diagnostics", "never", "-enablePerformanceTestsDiagnostics", "NO",
               "-only-testing:NosturPerfUITests/FollowingPerformanceTests/" + TESTS[scenario]]
    bundle = build_and_test(command, directory)
    def export(kind):
        raw = output("xcrun", "xcresulttool", "get", "test-results", kind, "--path", str(bundle))
        (directory / (kind + ".json")).write_text(raw + "\n")
        return json.loads(raw)
    summary = export("summary")
    tests = export("metrics")
    if summary["passedTests"] != 1 or summary["failedTests"] or summary["skippedTests"]:
        raise ValueError("Expected one successful performance test.")
    configurations = summary["devicesAndConfigurations"]
    if isinstance(configurations, list):
        configurations, = configurations
    device = configurations["device"]
    if source_version() != version:
        raise ValueError("Sources changed during measurement. Retry.")
    environment = dict(scenario=scenario, device=udid, model=device["modelName"], os=device["osVersion"],
                       build=device.get("osBuildNumber"), xcode=output("xcodebuild", "-version"),
                       workload=workload_id(scenario))
    report = dict(run=directory.name, environment=environment, metrics=extract_metrics(tests, quick=scenario == "quick"))
    baseline = save_report(directory, report, replace)
    return report, baseline


# Suffix, label, display scale, unit, minimum meaningful change in display units.
# A negative minimum indicates a rate where higher is better.
SUMMARY_FIELDS = [
    ("slow", "Scroll gaps >33.3 ms", 1, "", 3),
    ("p95", "95% of gaps under", 1, "ms", 2),
    ("worst", "Longest scroll gap", 1, "ms", 10),
    ("stalls", "Pauses >250 ms", 1, "", 1),
    ("callback.rate", "Scroll callbacks", 1, "Hz", -2),
    ("animation.frame.rate", "Scroll frame rate", 1, "fps", -2),
    ("animation.hitch.number", "Scroll hitches", 1, "", 1),
    ("Hitch-NosturPerf.number", "App hitches", 1, "", 1),
    ("Hitch-NosturPerf.time.ratio", "Hitch time", 1, "ms/s", 1),
    ("Display gaps over 250 ms", "Pauses >250 ms", 1, "", 1),
    ("Display gaps over 33.3 ms", "Display gaps >33.3 ms", 1, "", 3),
    ("Worst display gap", "Longest display gap", 1, "ms", 10),
    ("Detail appeared", "Post appeared", 1, "ms", 30),
    ("Worst delivery scheduling delay", "Relay replay delay", 1, "ms", 10),
    ("NextUnread.duration", "Unread jump", 1000, "ms", 30),
    ("post", "Leave feed for post", 1000, "ms", 30),
    ("profile", "Leave for profile", 1000, "ms", 30),
    ("note", "Leave for note", 1000, "ms", 30),
    ("NosturPerf.time", "CPU time", 1, "s", 0.1),
    ("CPU", "CPU time", 1, "s", 0.1),
    ("physical_peak", "Peak memory", 0.001, "MB", 5),
    ("Peak memory", "Peak memory", 1, "MiB", 5),
]


def recent_runs(directory, report):
    history = []
    for path in sorted(directory.parent.glob("*/report.json"), reverse=True):
        if path.parent.name >= directory.name or not path.with_name("summary.txt").is_file():
            continue
        try:
            old = json.loads(path.read_text())
            if old["run"] != path.parent.name or not comparable(report["environment"], old["environment"]):
                continue
            if old["metrics"].keys() != report["metrics"].keys():
                continue
            if not all(old["metrics"][key]["unit"] == metric["unit"]
                       and math.isfinite(old["metrics"][key]["median"])
                       for key, metric in report["metrics"].items()):
                continue
        except (ValueError, KeyError, TypeError, OSError, AttributeError):
            continue
        history.append(old)
        if len(history) == 5:
            break
    return history


def compact(report, baseline, history=()):
    scenario = report["environment"]["scenario"]
    title = {"auto-quick": "Quick scroll", "auto-stress": "Mixed feed stress",
             "gif-stress": "GIF stress", "quick": "XCTest quick"}.get(scenario, scenario.title())
    if "opening" in report:
        title = "Recorded post opening"
    rows = []
    warnings = []
    repeated = []
    pauses = False
    highlight = None
    source = report.get("run", "")[16:]  # YYYYMMDD-HHMMSS- followed by the source fingerprint
    for suffix, label, scale, unit, minimum in SUMMARY_FIELDS:
        key = next((k for k in report["metrics"] if k.endswith(suffix)), None)
        if key is None:
            continue
        metric = report["metrics"][key]
        value = metric["median"] * scale
        old = baseline["metrics"][key]["median"] * scale if baseline else None
        prior = [r["metrics"][key]["median"] * scale for r in history]
        recent = statistics.median(prior) if prior else None

        def display(number):
            if number is None:
                return "—"
            return f"{number:.4g}{unit}"

        def worse(current, reference):
            if reference is None:
                return False
            delta = reference - current if minimum < 0 else current - reference
            return delta >= max(abs(minimum), abs(reference) * .10)

        status = "⚪" if old is None else "🟢"
        if label == "Pauses >250 ms" and value > 0:
            pauses = True
            status = "🔴"
        elif old is not None and (worse(value, old) or (len(prior) >= 3 and worse(value, recent))):
            if (source and worse(value, old) and len(prior) >= 2
                    and all(r["run"][16:] == source and worse(v, old)
                            for r, v in zip(history[:2], prior[:2]))):
                repeated.append(label)
                status = "🔴"
            else:
                warnings.append(label)
                status = "🟠"
            if highlight is None:
                highlight = f"{label} went from {display(old)} at baseline to {display(value)}"
                if recent is not None:
                    highlight += f" (recent median {display(recent)})"
                highlight += "."
        extra = ""
        if suffix.endswith(".number") and metric["high"] > metric["median"]:
            extra = f' (max {metric["high"]:.4g})'
        rows.append(f"{status} {label:<21} {display(value):>10} {display(old):>10} {display(recent):>10}{extra}")

    if pauses:
        verdict = "🔴 Long pause detected"
        advice = "Check the timeline for pauses over 250 ms and repeat this test."
    elif repeated:
        verdict = "🔴 Likely regression"
        advice = "Worse than baseline on three runs of this build — " + ", ".join(repeated) + ". Investigate before keeping the change."
    elif warnings:
        verdict = "🟠 Worth investigating"
        advice = highlight + " Repeat to see if the change holds."
    elif baseline is None:
        verdict = "⚪ Baseline saved"
        advice = "Run again to compare with this result."
    else:
        verdict = "🟢 Good"
        advice = "No slowdown crossed the warning thresholds. No repeat needed."

    lines = [f"{verdict} — {title}", advice]
    if (warnings or pauses) and "opening" in report:
        lines.append("Use the same recording with --replay-opening and --no-build.")
    elif (warnings or pauses) and scenario in SCENARIOS:
        lines.append(f"Repeat with ./scripts/perf/start.sh --scenario {scenario} --no-build")
    elif (warnings or pauses) and scenario in (*AUTO, "quick"):
        flag = {"auto-stress": "--stress ", "gif-stress": "--gif-stress ", "quick": "--xctest "}.get(scenario, "")
        lines.append(f"Repeat with ./scripts/perf/start.sh {flag}--no-build")
    lines.extend(["", f"   {'Measurement':<21} {'This run':>10} {'Baseline':>10} {'Recent':>10}", *rows])
    if history:
        noun = "run" if len(history) == 1 else "runs"
        lines.append(f"Recent = median of {len(history)} previous comparable {noun}.")
    else:
        lines.append("No comparable earlier runs yet.")
    if scenario in AUTO or "opening" in report:
        lines.append("Gaps measure app callbacks. Visible hitches may differ.")
    if "opening" in report:
        opening = report["opening"]
        lines.append(f'{opening["imports"]}/{opening["expected"]} events imported from {opening["sources"]} sources.')
    elif "avatars" in report:
        coverage = [f'{report["avatars"]} distinct avatars']
        if "imports" in report:
            coverage.append(f'{report["imports"]} imports')
        if "gifPlayback" in report:
            gifs = report["gifPlayback"]
            if scenario == "gif-stress":
                coverage.append(f'GIFs playing in {gifs["avatar"]} avatars and {gifs["post"]} posts')
            else:
                coverage.append(f'Static avatars · GIFs playing in {gifs["post"]} posts')
        lines.append(" · ".join(coverage))
    return "\n".join(lines)


def publish_summary(directory, report, baseline, timing=None):
    scenario = report["environment"]["scenario"]
    summary = compact(report, baseline, recent_runs(directory, report))
    if timing:
        summary += "\n" + timing
    path = directory / "summary.txt"
    directory.mkdir(parents=True, exist_ok=True)
    path.write_text(summary + "\n")
    output = f"{summary}\n{path.relative_to(RESULTS)} · details.txt in the same folder\n"
    latest = "opening" if "opening" in report else scenario
    (RESULTS / f"latest-{latest}.txt").write_text(output)
    print(summary, flush=True)
    return output


def main():
    started = time.monotonic()
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--baseline", action="store_true", help="Replace the reference after a successful run")
    parser.add_argument("--no-build", action="store_true",
                        help="Run the last matching Release build without compiling")
    selection = parser.add_mutually_exclusive_group()
    selection.add_argument("--replay-opening", nargs="?", const="recorder", metavar="ZIP",
                           help="Replay the last recorder capture or a saved ZIP on the benchmark iPhone")
    selection.add_argument("--suite", action="store_true", help="Run all scenarios with one build and a short report")
    selection.add_argument("--quick", dest="scenario", action="store_const", const="auto-quick",
                           help="One measured unread jump and mixed scroll with imports (default)")
    selection.add_argument("--stress", dest="scenario", action="store_const", const="auto-stress",
                           help="Autonomous two-minute mixed scroll with 480 imports")
    selection.add_argument("--gif-stress", dest="scenario", action="store_const", const="gif-stress",
                           help="Two minutes with all GIF avatars, half GIF posts and 480 imports")
    selection.add_argument("--xctest", dest="scenario", action="store_const", const="quick",
                           help="Validate quick mode with XCTest gestures and hitch metrics")
    selection.add_argument("--scenario", choices=TESTS, help="Run an individual XCTest benchmark")
    parser.set_defaults(scenario="auto-quick")
    args = parser.parse_args()
    if args.suite and args.baseline:
        parser.error("Replace references one scenario at a time with --scenario NAME --baseline.")
    config = local_config()
    phone = select_phone("benchmarkDevice", config)
    if not args.suite:
        name = "post replay" if args.replay_opening else args.scenario.removeprefix("auto-")
        print(f"Running {name} on {phone['modelName']}…", flush=True)
        opening = None
        if args.replay_opening:
            source = select_phone("recorderDevice", config) if args.replay_opening == "recorder" else phone
            opening = opening_fixture(source["identifier"], args.replay_opening)
        if opening:
            args.scenario = "opening-" + opening[0].stem
            report, baseline = run_scenario(phone, args.scenario, args.no_build, args.baseline, opening)
        else:
            report, baseline = run_scenario(phone, args.scenario, args.no_build, args.baseline)
        elapsed = time.monotonic() - started
        label = "no build" if args.no_build else "including build"
        timing = f"Elapsed ({label}): {elapsed:.1f}s"
        directory = RESULTS / args.scenario / report["run"]
        publish_summary(directory, report, baseline, timing)
        return
    RESULTS.mkdir(exist_ok=True)
    latest = RESULTS / "latest-suite.txt"
    print(f"Running suite on {phone['modelName']}…", flush=True)
    with latest.open("w") as summary, (RESULTS / "latest-suite.log").open("w") as log:
        for index, scenario in enumerate(SCENARIOS):
            print(f"Running {scenario}…", flush=True)
            try:
                with contextlib.redirect_stdout(log):
                    report, baseline = run_scenario(phone, scenario, args.no_build or index > 0, False)
            except (Exception, KeyboardInterrupt) as error:
                print(f"{scenario} incomplete: {error}", file=summary, flush=True)
                raise
            directory = RESULTS / scenario / report["run"]
            print(publish_summary(directory, report, baseline), file=summary, flush=True)


if __name__ == "__main__":
    try:
        main()
    except KeyboardInterrupt:
        sys.exit("Benchmark cancelled.")
    except (ValueError, KeyError, OSError, subprocess.SubprocessError, StopIteration) as error:
        sys.exit(f"Benchmark failed: {error}")
