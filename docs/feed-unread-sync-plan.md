# Feed unread sync handoff

Status as of December 10, 2026: the client is implemented and the CloudKit
schema is verified in production. The iPhone test build is installed. Live
sync and scroll performance across the three devices still need verification.

## Expected behavior

When a post was already read on the office Mac, it may still be visible in the
feed restored on the laptop or iPhone. Once that read is known locally, the
post must contribute nothing to the unread badge and must never be the target
of a normal unread-button tap. If there is a genuinely unread post farther
up, the button should take the user there using the existing navigation order.

Apply the read-history filter only to unread counts and unread navigation.
Receiving a read update must leave row IDs, order, thread content, restored
reading position, and scroll offset intact. Dragging, deceleration, opening
detail, and returning from detail must not trigger row removal, trimming,
remounting, or scroll correction as a result of a synced read. Users can still
scroll to restored posts or use the explicit **Show again** action. Showing a
known-read post again does not make it an unread target.

## Platform and rollout

| Runtime | Read history transport |
| --- | --- |
| iOS/iPadOS 15.5–16 and older supported Mac runtimes | Keep the current `CloudFeed.lastRead_` writer, reader and Core Data mirroring. |
| iOS/iPadOS 17+ and eligible Macs | Use a dedicated private CloudKit zone and `CKSyncEngine` for durable feed read history. Enable only where the SDK supports the actual app target and runtime, including checking Catalyst separately. |

Keep the deployment targets. Check the effective entitlements and CloudKit
environment on signed iOS and Mac builds. Deploy and verify the additive schema
before enabling the modern path in production. Apple documents availability and
the explicit [send](https://developer.apple.com/documentation/cloudkit/cksyncengine-5sie5/sendchanges(_:))
and [fetch](https://developer.apple.com/documentation/cloudkit/cksyncengine-5sie5/fetchchanges(_:)) operations.

The development schema for `iCloud.com.nostur.data` adds `FeedReadBatch` with
one custom field, `payload` (`BYTES`), containing a timestamp and full post IDs.
Read history is shared across Nostr profiles and feeds on the same iCloud
account. Earlier test payloads carrying a profile key can still be imported.
The app creates the private `FeedReadHistory` zone for each iCloud user.
The production schema export matched development after promotion. The addition
preserves existing record types, fields, grants, and indexes. Production builds
keep reads in the local outbox when a send fails and continue writing the legacy
projection.

## Implementation

1. **Separate unread eligibility from the rendered feed.** In
   `NXColumnViewModelInner.swift`, publish one effective unread snapshot used by
   the badge and by `scrollToFirstUnread` in `NXPostsFeed.swift`. Preserve the
   underlying unread bookkeeping so importing, expiring, or disabling synced
   history does not masquerade as a local read action. Apply the same eligibility
   rule at restore, when new or held rows become eligible, and when read history
   arrives. Use the existing row/anchor and held-prepend rules to locate the next
   target and revalidate it by ID before starting a queued scroll. If all
   remaining candidates are known read, clear the effective count without
   jumping to one or invoking **Show again**. Keep explicit reveal and
   scroll-to-top controls available independently of this filtering.

   Keep explicit local mark-read actions operating on the underlying state.
   The badge reaching zero solely through imported reads must not write new
   read receipts, move the saved anchor, or trigger local scroll-to-top work.

2. **Trace and split the existing inputs.** `NXColumnViewModel.swift` restores
   unread rows from the saved anchor, and `NXPostsFeed.swift` has a second
   restore helper. `Deduplicator` currently puts imported legacy IDs into the
   app-wide seen set, and the column can use those IDs for feed filtering and
   anchored row removal. Route imported read history to unread eligibility
   instead, separating it from ordinary local visibility, same-device feed
   behavior, and post insertion. Audit all `feed.lastRead` merges and the
   `cloudSeenInsertedSubject` call sites so an ID arriving through either sync
   transport cannot enter structural cleanup indirectly. Scope the UI rule to
   imported read history on both runtime paths; preserve legacy storage and
   transport. A truly unread reply keeps its target even if a displayed parent
   was read. A known-read leaf contributes zero. Preserve existing repost
   matching against the original post using the full ID where available.

3. **Record durable reads on modern runtimes.** Feed the service full Nostr
   event IDs from the existing mark-read actions, including the IDs those
   actions already mark in bulk. Skip temporary posts and keep import-driven
   badge updates out of the writer. Scope the store to the iCloud identity and
   share it across Nostr profiles. Preserve the existing opt-in gates. Write the
   local read history and pending upload in one background transaction. Update
   the UI from an in-memory lookup and use short bounded batches with a maximum
   flush delay during continuous reading. Flush local work when backgrounding
   if time permits. Retain the outbox across restarts and retry failures.

4. **Sync additive records.** Seal immutable batches with stable unique record
   IDs so a retry uploads the same record and one device cannot replace another
   device's reads. Import by union, with duplicate and out-of-order delivery
   safe. Persist `CKSyncEngine` state and pending work durably. Acknowledge a
   batch only after server confirmation, and only checkpoint imports after
   their history is committed. Isolate engine state and the outbox on iCloud
   account changes. Use automatic sync and coalesced, nonblocking catch-up on
   foreground, with bounded retries and backoff. Never wait on iCloud to restore
   a feed or handle an unread tap. Log counts and timestamps at local commit,
   upload, import, and unread application so three-device tests can distinguish
   delivery delay from UI behavior.

5. **Bridge mixed versions.** Modern builds continue writing reads through the
   existing per-feed legacy path so older devices can receive them. Modern
   builds consume legacy snapshots as additive compatibility input. A legacy
   reset, a missing ID, or a stale snapshot cannot delete modern history. Keep
   legacy eight-character prefixes separate from exact IDs. Never expand a
   prefix into a guessed full ID or echo imported reads into either writer.
   Since legacy IDs lack per-read timestamps, date them on first observation
   for compatibility retention and do not refresh that age on repeated imports.
   Preserve the legacy path if the modern engine is unavailable. The legacy
   limit and overwrite behavior still constrain delivery to older devices.

6. **Bound history by age.** Use 30 days since read as a starting retention
   policy, subject to device testing. Specify record-size and batch limits,
   prune acknowledged history and expired cloud batches, and ignore expired
   batches replayed by an offline device. Keep pending writes until confirmed
   or past the same documented retention window. Feed reload, Remember off,
   app restart, and tab switches never reset the modern journal.

7. **Align the settings copy.** Keep the existing iCloud opt-in and update its
   label to describe syncing unread status across devices. The separate local
   setting for hiding already-seen posts continues to describe local behavior.

## Acceptance checks

- Restore a feed with read and unread rows above the anchor. Verify the same
  rows, thread content, order, and reading position are restored. An imported
  read drops out of both the badge and the target sequence. If all remaining
  rows are read, the unread button does not jump to or reveal one.
- Import during a drag, restore, pending unread scroll, and while detail is
  open. Check that the update never edits the list or moves the viewport.
  Verify the next tap after returning skips the read row. Exercise reposts,
  partially read threads, held prepends, and explicit **Show again**.
- Test three independent stores with overlapping and disjoint reads, offline
  catch-up, duplicate imports, restarts before upload and import checkpoint,
  iCloud account switching, switching between Nostr profiles with shared reads,
  expiry, and retryable CloudKit failures. Hold the storage
  or import queue and verify feed navigation and unread taps still respond.
- Run mixed-version checks in both directions. Verify old builds can receive
  the legacy projection and modern builds retain their full history after a
  legacy overwrite or reset. Smoke-test iOS 15.5 fallback and an iOS 17+ build.
- On the office Mac, laptop, and iPhone, read different posts before the other
  devices fetch, then reopen the feed on each. Check the badge, actual unread
  destinations, scroll stability, and delays for commit, upload, and import.
  Repeat with the phone locked soon after reading. Use these measurements to
  tune batching and foreground fetch timing before rollout.
