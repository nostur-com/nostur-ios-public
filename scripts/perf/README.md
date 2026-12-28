# Following benchmarks

From the repository root, connect one paired, unlocked iPhone with Developer Mode enabled. Use a cool phone with Low Power Mode off. Signing and package access must already work in Xcode.

## Local devices and recorder preset

With no configuration, the scripts select the only available physical iPhone. They stop if the choice is ambiguous. For two phones, find their identifiers with `xcrun xcdevice list --timeout 2` and create the ignored file `scripts/perf/local.json` using the following structure.

```json
{
  "benchmarkDevice": "<offline iPhone identifier>",
  "recorderDevice": "<online iPhone identifier>",
  "post": "<public post ID, note1 or nevent1>",
  "label": "Example thread",
  "relays": ["wss://relay.example.org"]
}
```

Replace the placeholders before running. Omit the post, label or relays to use the standard recorder UI and relay list. If either device is pinned, each role you use needs its own explicit identifier. A missing phone never falls back to another one. One phone can serve both roles, but installing one build replaces the other since both use the same sandbox. Pull the ZIP before switching builds.

The recorder script passes only the preset to the recorder app. The recorder remembers the last post and relays used to start a recording across launches. A changed preset takes effect on the next scripted launch, including `--restart`. With a configured post, **Change → Use configured post** returns to that post and its relays. Keep local settings and all files under `perf-results/` private.

## Reading the results

The first line in Terminal gives the verdict. The same report is saved in the run’s `summary.txt` and in `perf-results/latest-<scenario>.txt`. Recorded posts use `latest-opening.txt`. The table compares this run with the saved baseline and the median of up to five earlier successful runs with compatible device, OS, Xcode, workload and units. Different recordings are kept separate. Recent runs can include experimental builds.

- 🟢 Good means no warning threshold was crossed.
- 🟠 Worth investigating means a measurement worsened by at least 10% against the baseline or recent median. The recent comparison requires at least three earlier runs. Small changes below the per-metric minimum in `SUMMARY_FIELDS` are ignored, including fewer than three extra slow callbacks. Repeat the same scenario using the command shown.
- 🔴 Likely regression means the same measurement crossed the baseline threshold on three successive comparable runs with the same source fingerprint. Any callback gap over 250 ms also gets a red warning immediately.
- ⚪ Baseline saved means there is no previous reference for this comparison.

These are screening rules. They cannot establish a cause or prove a visible hitch. Check `details.txt` for exact baseline changes and XCTest ranges. Machine-readable measurements remain in `report.json`. Existing baselines are only replaced with `--baseline`.

## What these numbers cover

Each scenario uses 12 signed author profiles with separate local URLs. Static pictures are 256, 512 or 768 pixel JPEGs. Quick and mixed runs use the app default of static avatars. Four profiles still supply 192×192 GIFs to exercise first-frame rendering. One post per seven plays a 480×300 GIF. GIF stress uses animated pictures for all profiles and GIFs for half the posts. Initial and incoming posts use the same mix. Each role reuses one synthetic 16-frame animation with a 60 ms frame delay. Encoding finishes before timing. The normal image pipelines handle fetching, decoding and caching. URLs change per launch and repeat within the run.

Runs require at least four distinct loaded profile URLs to appear. During mixed scrolling the benchmark samples the center pixel of each playing Gifu view's backing layer while its center is inside the window. Three different colors on one view verify playback. Quick and mixed runs require at least one animated post and zero animated avatars. GIF stress requires ten of each. Autonomous reports count verified view instances, which can include repeat visits. This check cannot measure compositor frame delivery or smoothness throughout an entire animation.

Use `baseline-default.json` for quick and mixed workloads, `baseline-gif.json` for GIF stress and `baseline-social.json` for the other scenarios. Previous references stay in place.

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

The first successful run creates `perf-results/quick/baseline-default.json`. Read `perf-results/latest-quick.txt` for the latest successful comparison and elapsed time including device discovery, optional compilation and result export. One sample can flag a problem but cannot establish a trend. Confirm it with a full scenario.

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

1. Connect the online recorder iPhone. Run `python3 -B scripts/perf/recorder.py`. This installs Nostur Recorder using the NosturPerf sandbox on that phone. It leaves the daily Nostur installation alone. Only this special build contains the recording hooks.
2. Enter a public kind 1 ID, note1 or nevent1 with an optional nostr prefix. Edit read relays under **Advanced** if needed. The disposable reader has no personal account, keys, private relays or CloudKit sync.
3. Choose **Nothing** to start timing before the ID request. **Just the post** resolves and verifies the signed root before timing, without fetching dependencies. **Saved copy** uses the newest saved recorder snapshot for that post, including available images. You can import a snapshot ZIP. This approximates a warm start without reading the daily app’s data. Each run uses a fresh process, isolated database and recorder image caches.
4. Tap **Start recording**. Keep the post open until **Saved recording** appears, about 15 seconds after resolution. For another session, quit and reopen the recorder or run `python3 -B scripts/perf/recorder.py --restart`. Each success replaces the transfer copy at `Documents/LastOpening.zip`. Older versions remain in the recorder’s snapshot library.
5. Connect both phones via USB. Run `./scripts/perf/start.sh --replay-opening` to copy the latest successful recording from the recorder and replay on the benchmark phone. Check the printed ID and mode. Alternatively use `python3 -B scripts/perf/recorder.py --pull` with only the recorder attached, then `./scripts/perf/start.sh --replay-opening /path/to/recording.zip` with only the benchmark phone attached.
6. Repeat with `--no-build` on a matching benchmark build. Rebuilding the recorder can replace the Mac’s benchmark product, so build the benchmark again afterward. The first successful run creates a baseline per ZIP digest. Keep recordings private. They include thread content, URLs, image data and timing information.

### What the measurement means

Replay seeds signed cached events and available contact data in a disposable account, follows thread authors and pushes the real detail view. It injects recorded deliveries, including repeats, through the message parser on a monotonic schedule. Each numbered source uses a separate simulated relay. This measures the recorded inbound workload even when a code change would issue different requests. It does not reproduce the original user's follow graph, entire database, unrelated traffic, network connections or scrolling gestures. A 500 ms tail allows UI updates after the final delivery.

The report includes time to SwiftUI detail appearance, display-link gaps, CPU, peak memory, worst scheduling delay, imported non-profile event count and distinct loaded avatar URLs. The avatar counter includes mounted views outside clipped areas. Appearance can precede fully rendered content. Compare coverage as well as timing. A recording with zero deliveries measures a cached opening only. Image replay approximates first-request cache state and delay using captured Nuke observations. A processed image may stand in for unavailable original bytes. Link pages, streams and video playback are outside this scenario.
