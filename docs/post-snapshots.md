# Post snapshots

Choose **Snapshot** in a public or restricted post menu. **This post only** saves a point-in-time copy of the signed post, embedded posts, available profiles, and media. **This post and interactions** also collects replies, quotes, reposts, reactions and zap receipts. The capture continues if you close the menu. Keep the app in the foreground until saving finishes. **Off** stops a pending capture and keeps completed copies. Use **Save another snapshot** to capture another version.

Choose **View all snapshots** from the same menu or **Snapshots** in the sidebar. **Import ZIP archive** validates and saves a separate local version. Tap a saved row to read it. The reader’s info button shows capture details, unavailable items, and warnings. The library’s info button links to [NID-05, the portable snapshot format](https://github.com/nostur-com/nids/blob/main/05.md).

Use the menu beside a saved version to download it again or delete that version. Files are local to the app installation and visible across accounts on that installation. Keep a ZIP elsewhere before uninstalling. A ZIP is unencrypted and can contain URLs with query strings.

## Restricted posts and private replies

A signed restricted post can be saved in either mode. Nostur uses local events for these captures, including signed restricted replies. Media downloads can still contact media hosts. Restricted snapshots have no ZIP export.

**Include private replies** starts off. Turn it on before choosing **This post and interactions** or saving another version in that mode. It resets after each save. Only replies already decrypted on this device with this account as sender or sole recipient qualify. Nostur follows up to four levels of private replies (up to 500 replies and 4 MiB of text). It does not fetch private media or profiles, or include direct messages.

The snapshot library remains shared across accounts. Private reply text, author, timestamp and thread identifiers live in a separate file with iOS complete file protection, excluded from backups. The reader loads it only for the capturing account. The copy survives deletion of the original reply until the snapshot is deleted. ZIPs never include this file.

## Reading a saved thread

The reader places links, media and quotes in the order they appear in the signed text. Two levels of quotes expand inline. Tap a deeper quote to read it separately. Tap a mention to see its archived profile or a hashtag to find related posts in this snapshot. Capture looks up authors first, then up to 500 additional mentioned profiles within the archive limits. Missing names fall back to shortened public keys.

The reader applies the current viewer’s block list, muted words and Web of Trust when opening a snapshot. **Show more** reveals additional conversations outside the Web of Trust. Filtering leaves the archive unchanged, so a recipient with different settings can see different replies.

Tap a thread line to collapse that reply and its descendants. Tap **Show thread** to expand it again.

Interaction totals come from visible saved events. A reply to another reply counts under its immediate parent. The info screen lists visible interactions across the thread. Opening a snapshot does not request current web previews. Tapping a web link opens the original site.

## Local storage

Under Application Support, each version has its own `PostSnapshots/<post ID>/<UUID>/` directory with `record.json` and `snapshot.json`. Opening the library migrates older UUID-only folders, preserving their IDs. If migration fails, the original stays available for a later retry.

Captures and ZIP imports share `PostSnapshots/Media/`. Identical bytes use the same SHA-256 file even across posts and different URLs. Changed bytes at the same URL create a new file. Deleting a version checks its filenames against all remaining manifests before removing unused media. If a manifest cannot be read, cleanup conservatively retains the files.

Each downloaded ZIP includes its own manifest and all referenced media. It can be opened in an empty library even after every original snapshot has been deleted.

## Collection boundaries

- Capture reads the local database and up to eight connected read relays, respecting account exclusions and disabled relays. It never deletes live posts, marks them read or imports archive events into a feed. Portable snapshots exclude private messages, unsigned rumors and restricted events.
- Retrieval is best effort. Relays may omit events or cap results. Root references are supplemented by up to four rounds of direct references to child replies. Embedded posts can span six levels. The limits are 5,000 additional events, 3,000 media URLs, 250 MiB per file, 1 GiB of files and a 32 MiB manifest. The viewer lists missing URLs and collection warnings. No claim of completeness or zap settlement is made.
- Capturing downloads images, profile pictures and linked audio/video files, including from other authors. It prefers cached image bytes and uses HTTPS or verified Blossom downloads. It does not record streaming playlists or entire linked websites. Viewing relies only on the saved copy.
- Account keys, private notes and local relay configuration are not exported. Public event tags may themselves identify relays. Treat names without signed profile metadata, archive associations and attached files as data supplied by the creator.

## Version 1

The ZIP contains a flat `snapshot.json` manifest and media files named by SHA-256 digest and extension. Signed events use Nostr wire fields. Dates use Foundation's default Codable date encoding. Import checks signatures, file names, byte limits, CRCs and media digests. ZIP paths are never used to extract an arbitrary directory tree.

Optional `linkPreviews` maps original HTTPS URLs to cached preview fields (`title`, `fallback_title`, `description`, `image`). The image URL references the normal media map. Capture includes up to 250 cached previews and skips fields larger than 2,048 UTF-8 bytes. These fields are unsigned. Without preview data, the card displays the URL alone.

Optional `deliveries` preserve successful snapshot-request responses for included events, including duplicates. Each has a numbered source, event ID and elapsed milliseconds from capture start to relay inbox arrival before decoding. The first 25,000 valid ID arrivals are considered. No timings are invented for local hits. These are capture timings, not a recording of opening a live detail screen. Benchmark replay is separate.

### Optional opening recording

The [opt-in recorder](../scripts/perf/README.md#record-and-replay-an-opening) adds an `opening` object to a version 1 snapshot. It uses elapsed milliseconds from just before detail navigation. The `seed` IDs identify local events available before navigation. `requests` records a numbered source, send time, first matching filter subset and optional end condition. `arrivals` refers to request indices and signed event IDs, including repeated deliveries. `extraProfiles` preserves additional signed metadata versions. `images` holds relevant image task start, end and outcome observations. The recorder ignores wallet and remote-signing sockets. It only includes recognized requests and validated public thread events, so unrecognized subscriptions and events outside the recording window can be missing. Ordinary snapshots do not contain this timeline.
