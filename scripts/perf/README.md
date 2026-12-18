# Following benchmarks

From the repository root, connect one paired, unlocked iPhone 13 Pro Max with Developer Mode enabled. Use a cool phone with Low Power Mode off. Signing and package access must already work in Xcode.

## Quick check (default)

```sh
scripts/perf/start.sh
scripts/perf/start.sh --no-build
```

The first command builds and tests. The second runs the same check without compiling. You can also specify `--quick`. Leave the phone awake and untouched.

Quick mode runs one measured sample after XCTest warm-up. In one app session it restores two unread posts, jumps to the next unread post, checks its ID and remaining count, then performs four faster drags through the mixed feed. It checks all six content types across the session and verifies the 48 signed imports triggered by the first drag. App-wide metrics span navigation and scrolling.

The first successful run creates `perf-results/quick/baseline.json`. Read `perf-results/latest-quick.txt` for the latest successful comparison and elapsed time including device discovery, optional compilation and result export. One sample can flag a problem but cannot establish a trend. Confirm it with a full scenario.

## Full measurements

```sh
scripts/perf/start.sh --suite
scripts/perf/start.sh --suite --no-build
```

The suite runs the four original five-sample scenarios, reusing one build. The suite prints a short comparison and saves it to `perf-results/latest-suite.txt` with paths to the detailed results. Progress goes to `perf-results/latest-suite.log`. A failed scenario stops the suite. Check the log and retry that scenario separately.

- Run only mixed scrolling with `scripts/perf/start.sh --scenario mixed --no-build`.
- Run only unread navigation with `scripts/perf/start.sh --scenario unread --no-build`.

Run without `--no-build` after source, product or toolchain changes or when migrating from a log-only build. The runner closes stdin and disables Git prompts. It exits if Xcode reports a locked destination.

Each scenario gets its own first successful reference in `perf-results/<scenario>/baseline.json`. Use `--baseline` only for intentional replacement. Inspect the five-sample ranges, individual measurements in `metrics.json`, and hitch counts even when the median is zero. Repeat noisy results before keeping a change. Revert changes that introduce hitches or consistently worsen duration or resource use. A hitch-free run does not rule out hangs elsewhere.

- **unread** starts with 20 unread posts and verifies eight consecutive landings. NextUnread measures the app's navigation interval, excluding XCTest input overhead.
- **scroll** verifies eight drags and 48 signed text events replayed in six-event bursts every 250 ms.
- **media** uses the same gestures with JPEG URLs in three quarters of posts and updates. Six events arrive every 800 ms for 6.4 seconds. The image loader receives local JPEGs at three aspect ratios with fresh URL keys per launch. At least four distinct post images must reach the decoded image state after dragging starts before verification.
- **mixed** repeats single-photo, link preview, quoted note, video, kind 6 repost and four-photo posts. It verifies all six after scrolling starts, including the link card image, the MP4 first frame, four decodes from one grid and resolved embedded posts. It uses the same burst cadence as media. The bundled 640×360 H.264 test clip was generated with `ffmpeg -nostdin -f lavfi -i testsrc2=size=640x360:rate=24 -t 3 -c:v libx264 -crf 30 -movflags +faststart ride.mp4`. Video playback and remote range requests are outside this test.

Replay enters the real parser and importer without a WebSocket. The images exercise loading, decoding, resizing and layout without internet latency. Import completion is checked after measurement, so the scroll metrics do not measure end-to-end import latency.

Run offline runner checks with `python3 -B -m unittest discover -s scripts/perf`.
