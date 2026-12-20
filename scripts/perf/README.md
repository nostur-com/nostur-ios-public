# Following benchmarks

From the repository root, connect one paired, unlocked iPhone 13 Pro Max with Developer Mode enabled. Use a cool phone with Low Power Mode off. Signing and package access must already work in Xcode.

## What these numbers cover

Each scenario uses 12 signed author profiles with separate local URLs. Static pictures are 256, 512 or 768 pixel JPEGs. Mixed runs enable animated profile pictures in NosturPerf and use a looping 192×192 GIF for four profiles and a 480×300 GIF for one post per seven. GIF stress uses animated pictures for all profiles and GIFs for half the posts. Initial and incoming posts use the same mix. Each role reuses one synthetic 16-frame animation with a 60 ms frame delay. Encoding finishes before timing. The normal image pipelines handle fetching, decoding and caching. URLs change per launch and repeat within the run.

Runs require at least four distinct loaded profile URLs to appear. During mixed scrolling the benchmark samples the center pixel of each playing Gifu view's backing layer while its center is inside the window. Three different colors on one view verify playback. Each role must pass on at least one view, or ten per role in GIF stress. Autonomous reports count verified view instances, which can include repeat visits. This check cannot measure compositor frame delivery or smoothness throughout an entire animation.

Use `baseline-gif.json` for mixed workloads and `baseline-social.json` for the other scenarios. Previous references stay in place.

The initial store includes 120 signed reactions and 40 branching conversations with two direct replies and one nested reply each. Every third root has cached zap totals. Runs check that nonzero like, reply and sat amounts appeared. Autonomous runs also require a nested reply to appear in post detail. This is a rendering workload. It does not send money, verify zap receipts or test live engagement updates. Signed interactions are seeded before timing and are separate from the 48 or 480 incoming feed events.

| Area | Exercised | Outside this workload |
|---|---|---|
| Feed | Following, 240 initial posts, repeated authors and four short text templates | Long multilingual posts, large follow graphs, deep threads, inline Following replies, late parents, live footer count and reply-avatar updates |
| Images | Local JPEGs, GIF avatars and posts, link cards and a video first frame in mixed mode | Remote latency, failure and retry, streaming playback, many unique cold-cache authors |
| Incoming data | Signed frames through parser, importer, SQLite and feed updates | WebSocket connections, reconnects, multi-relay duplicates, large existing stores and CloudKit sync |
| Navigation | Unread landing, direct pushes and returns in autonomous mode | Destination content readiness, real tab switching, Notifications, composer and background activity |
| Timing | Display-link callback intervals during driven scrolling, separate XCTest drag metrics | Autonomous scrolling does not set UIKit finger tracking or deceleration flags. It cannot certify smooth real gestures. |

Setup and initial screen stabilization precede measurement. A successful image appearance can include a cache hit. Neither counts nor callback intervals measure first-pixel delivery. The standalone benchmark app does not load a personal account or a normal app session.

## Autonomous quick check (default)

```sh
scripts/perf/start.sh
scripts/perf/start.sh --no-build
```

Run the first command once after changes. It builds the Release app and validation target. The second verifies the receipt, reinstalls the app and runs it directly with CoreDevice. Both run without starting XCTest. Leave the phone awake and untouched. The benchmark disables auto-lock while running and exits after exporting data. A locked phone, pairing problem or iOS authorization prompt can still block remote launches.

- Default or `--quick` restores two unread posts, jumps once and scrolls the actual collection view for eight seconds with 48 signed imports.
- `scripts/perf/start.sh --stress --no-build` scrolls for 120 seconds, reversing at feed boundaries, with 480 signed imports in batches of six every 1.4 seconds.
- `scripts/perf/start.sh --gif-stress --no-build` runs the same two-minute stress schedule with the higher GIF density. Read `perf-results/latest-gif-stress.txt` for its separate comparison.

All three require the correct unread ID, alignment and count, sufficient movement, all seven mixed post types, image decodes, database imports and feed delivery. They then push a post, profile and imported note by ID and return to Following after each. Push times end when Following disappears. They do not measure destination content readiness or exercise the Notifications tab. Non-nominal thermal state, low power or inactivity during sampling invalidates the run.

Read `perf-results/latest-auto-quick.txt` or `perf-results/latest-auto-stress.txt` for the latest successful comparison and wall time. Each mode maintains its own baseline. The run folder includes a summary, report and `timeline.json`. Each sample records elapsed microseconds, callback interval in microseconds, phase index and vertical offset in points (zero outside scrolling). CPU covers the measured session and peak RSS covers the process lifetime. CADisplayLink gaps are signals of main-thread delays. Use XCTest to validate real gesture deceleration, rendered frame rate and hitch metrics. Never compare the two series directly.

## XCTest quick validation

```sh
scripts/perf/start.sh --xctest --no-build
```

The original `--scenario quick` selects this same validation. iOS may require on-device automation approval.

Quick mode runs one measured sample after XCTest warm-up. In one app session it restores two unread posts, jumps to the next unread post, checks its ID and remaining count, then performs four faster drags through the mixed feed. It checks all seven content types across the session and verifies the 48 signed imports triggered by the first drag. App-wide metrics span navigation and scrolling.

The first successful run creates `perf-results/quick/baseline-gif.json`. Read `perf-results/latest-quick.txt` for the latest successful comparison and elapsed time including device discovery, optional compilation and result export. One sample can flag a problem but cannot establish a trend. Confirm it with a full scenario.

## Full XCTest measurements

```sh
scripts/perf/start.sh --suite
scripts/perf/start.sh --suite --no-build
```

The suite runs the four original five-sample scenarios, reusing one build. The suite prints a short comparison and saves it to `perf-results/latest-suite.txt` with paths to the detailed results. Progress goes to `perf-results/latest-suite.log`. A failed scenario stops the suite. Check the log and retry that scenario separately.

- Run only mixed scrolling with `scripts/perf/start.sh --scenario mixed --no-build`.
- Run only unread navigation with `scripts/perf/start.sh --scenario unread --no-build`.

Run without `--no-build` after source, product or toolchain changes or when migrating from a log-only build. The runner closes stdin and disables Git prompts. It exits if Xcode reports a locked destination.

Each scenario gets its own first successful reference in `perf-results/<scenario>/`. Use `--baseline` only for intentional replacement. Inspect the five-sample ranges, individual measurements in `metrics.json`, and hitch counts even when the median is zero. Repeat noisy results before keeping a change. Revert changes that introduce hitches or consistently worsen duration or resource use. A hitch-free run does not rule out hangs elsewhere.

- **unread** starts with 20 unread posts and verifies eight consecutive landings. NextUnread measures the app's navigation interval, excluding XCTest input overhead.
- **scroll** verifies eight drags and 48 signed text events replayed in six-event bursts every 250 ms.
- **media** uses the same gestures with JPEG URLs in three quarters of posts and updates. Six events arrive every 800 ms for 6.4 seconds. The image loader receives local JPEGs at three aspect ratios with fresh URL keys per launch. At least four distinct post images must reach the decoded image state after dragging starts before verification.
- **mixed** repeats single-photo, link preview, quoted note, video, kind 6 repost, four-photo and animated GIF posts. It verifies all seven after scrolling starts, including the link card image, the MP4 first frame, four decodes from one grid and resolved embedded posts. It uses the same burst cadence as media. The bundled 640×360 H.264 test clip was generated with `ffmpeg -nostdin -f lavfi -i testsrc2=size=640x360:rate=24 -t 3 -c:v libx264 -crf 30 -movflags +faststart ride.mp4`. Video playback and remote range requests are outside this test.

Replay enters the real parser and importer without a WebSocket. The images exercise loading, decoding, resizing and layout without internet latency. Import completion is checked after measurement, so the scroll metrics do not measure end-to-end import latency.

Run offline runner checks with `python3 -B -m unittest discover -s scripts/perf`.

## Record and replay an opening

1. Run `python3 -B scripts/perf/recorder.py` to install the opt-in Release build on the iPhone 13 Pro Max. It replaces the regular Nostur executable in place and keeps the existing account and data. Only this build has recorder hooks. It checks for an active session even while idle.
2. In a list such as Bookmarks, tap **… → Record opening this post** on a public kind 1 post. The app reads available local thread data, closes the menu, starts the clock and opens the detail. Keep Nostur foregrounded there for 15 seconds, until **Saved recording** appears. A warm thread may receive few events. The recorder never clears your account or caches.
3. Run `./scripts/perf/start.sh --replay-opening` to copy the last successful recording, build NosturPerf and replay on the same phone. The command prints the root ID and the path of a local ZIP. Confirm the ID, particularly after a failed or cancelled recording. Gigi's post starts with `4ffbe3c06798`.
4. Repeat with `./scripts/perf/start.sh --replay-opening perf-results/openings/<digest>.zip --no-build` using the printed file name. Omitting the path reads the phone again. Omit `--no-build` after source changes. The first successful run creates a baseline per archive SHA-256. Use `--baseline` only to deliberately replace that recording's reference.
5. Run `python3 -B scripts/perf/recorder.py --restore` to rebuild and reinstall ordinary Nostur with all recording hooks compiled out. Replaying a saved ZIP only needs NosturPerf.

The recording is a snapshot version plus a standalone transfer copy at `Documents/LastOpening.zip` in Nostur. A successful new recording replaces that copy. Copies in NosturPerf and on the Mac are independent. Treat these files as personal data. They include public thread content, URLs, image data and timing information. Avoid committing or publishing them.

### What the measurement means

Replay seeds signed cached events and available contact data in a disposable account, follows thread authors and pushes the real detail view. It injects recorded deliveries, including repeats, through the message parser on a monotonic schedule. Each numbered source uses a separate simulated relay. This measures the recorded inbound workload even when a code change would issue different requests. It does not reproduce the original user's follow graph, entire database, unrelated traffic, network connections or scrolling gestures. A 500 ms tail allows UI updates after the final delivery.

The report includes time to SwiftUI detail appearance, display-link gaps, CPU, peak memory, worst scheduling delay, imported non-profile event count and distinct visible avatars. Appearance can precede fully rendered content. Compare coverage as well as timing. A recording with zero deliveries measures a cached opening only. Image replay approximates first-request cache state and delay using captured Nuke observations. A processed image may stand in for unavailable original bytes. Link pages, streams and video playback are outside this scenario.
