#!/usr/bin/env python3
"""Install the instrumented Nostur app or restore a normal Release build."""
import argparse
import json
from pathlib import Path
import subprocess
import sys
import os

from run import device_id, output, NONINTERACTIVE


def main():
    os.chdir(Path(__file__).resolve().parents[2])
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--restore", action="store_true", help="Install ordinary Nostur without recorder hooks")
    args = parser.parse_args()
    phone = device_id()
    build = ["xcodebuild", "-project", "Nostur.xcodeproj", "-scheme", "Nostur", "-configuration", "Release",
             "-destination", f"platform=iOS,id={phone}", "-disableAutomaticPackageResolution"]
    if not args.restore:
        build.append("SWIFT_ACTIVE_COMPILATION_CONDITIONS=$(inherited) NOSTUR_RECORD")
    subprocess.run([*build, "-quiet", "build"], check=True, **NONINTERACTIVE)
    targets = json.loads(output(*build, "-showBuildSettings", "-json"))
    settings = next(t["buildSettings"] for t in targets if t["target"] == "Nostur")
    app = Path(settings["TARGET_BUILD_DIR"]) / settings["FULL_PRODUCT_NAME"]
    bundle = settings["PRODUCT_BUNDLE_IDENTIFIER"]
    if bundle != "nostur.com.Nostur" or (b"OpeningRecorder" in (app / "Nostur").read_bytes()) == args.restore:
        sys.exit("Unexpected app or recording configuration. Installation cancelled.")
    cli = ["xcrun", "devicectl", "--timeout", "60", "device"]
    print(output(*cli, "install", "app", "--device", phone, str(app)))
    print(output(*cli, "process", "launch", "--terminate-existing", "--device", phone, bundle))


if __name__ == "__main__":
    main()
