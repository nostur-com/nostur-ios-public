#!/usr/bin/env python3
"""Install the isolated recorder or transfer its last ZIP."""
import argparse
import os
from pathlib import Path
import subprocess
import sys
import json
from run import output, NONINTERACTIVE, local_config, select_phone, opening_fixture

def launch_environment(config):
    preset = {key: config[key] for key in ("post", "label") if key in config}
    if "relays" in config:
        preset["relays"] = "\n".join(config["relays"])
    return json.dumps({"NOSTUR_RECORDER_PRESET": json.dumps(preset)})


def main():
    os.chdir(Path(__file__).resolve().parents[2])
    parser = argparse.ArgumentParser(description=__doc__)
    action = parser.add_mutually_exclusive_group()
    action.add_argument("--pull", action="store_true", help="Save the last recording on this Mac")
    action.add_argument("--restart", action="store_true", help="Start a fresh session without rebuilding")
    args = parser.parse_args()
    config = local_config()
    phone = select_phone("recorderDevice", config)["identifier"]
    if args.pull:
        opening_fixture(phone, "recorder")
        return
    bundle = "nostur.com.NosturPerf"
    cli = ["xcrun", "devicectl", "--timeout", "60", "device"]
    if not args.restart:
        build = ["xcodebuild", "-project", "Nostur.xcodeproj", "-scheme", "NosturPerf",
                 "-configuration", "Release", "-destination", f"platform=iOS,id={phone}",
                 "-disableAutomaticPackageResolution",
                 "SWIFT_ACTIVE_COMPILATION_CONDITIONS=$(inherited) NOSTUR_PERF NOSTUR_RECORD",
                 "ASSETCATALOG_COMPILER_APPICON_NAME=Recorder",
                 "INFOPLIST_KEY_CFBundleDisplayName=Nostur Recorder"]
        subprocess.run([*build, "-quiet", "build"], check=True, **NONINTERACTIVE)
        targets = json.loads(output(*build, "-showBuildSettings", "-json"))
        settings = next(t["buildSettings"] for t in targets if t["target"] == "NosturPerf")
        app = Path(settings["TARGET_BUILD_DIR"]) / settings["FULL_PRODUCT_NAME"]
        if settings["PRODUCT_BUNDLE_IDENTIFIER"] != bundle or b"OpeningRecorder" not in (app / "NosturPerf").read_bytes():
            sys.exit("Unexpected app or recording configuration. Installation cancelled.")
        print(output(*cli, "install", "app", "--device", phone, str(app)))
    print(output(*cli, "process", "launch", "--terminate-existing", "--device", phone,
                 "--environment-variables", launch_environment(config), bundle))

if __name__ == "__main__":
    try:
        main()
    except (ValueError, OSError, subprocess.SubprocessError) as error:
        sys.exit(f"Recorder failed: {error}")
