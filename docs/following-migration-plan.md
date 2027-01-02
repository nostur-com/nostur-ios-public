# Following, private lists and recovery

## Current plan

The three steps below supersede the old phase sequence. Keep the phase notes as a record of shipped formats, experiments and safety checks. Do not start Phase 8 automatically.

### A. Make everyday following reliable

- Keep the last accepted membership visible while a changed iCloud account is checked. Use the same people and hashtags for feeds, profiles, buttons and notifications. Keep unverified data out of signing. Respect private exclusions immediately.
- Select the last verified list at launch for migrated accounts. Preserve the difference between an unknown list and a confirmed empty list. Keep the compatibility copy for old installations.
- Save deliberate edits locally, update the UI and queue publication. A second tap must work while the first is pending. Separate unrelated iCloud imports and backup maintenance from editing. Retry unsent changes safely after restart. Never publish from an incomplete list.
- Check normal use on Mac and iPhone before proceeding. Revisit the 908 → 907 → 905 stale account case and verify an unfollow stays removed after restart.

**Step A progress** — While checking a changed account, use the accepted list for display and keep new private exclusions. At launch a local recovery revision confirmed in the protected history can supply that display before the relay answers. It grants no permission to publish. With an established account, ordinary edits can save and queue during an unrelated import. Delivery waits for the existing safety checks. Still verify the ordinary Mac and iPhone flow, including restart with an unsent change. A newly installed device without local evidence still needs to establish its list.

### B. Simplify recovery

Keep Guardian, cumulative wipe detection, private lists, quiet removal notices, grouped edits and three recent plus one stable recovery copy. Replace automatic reconstruction of competing histories with a short review of the affected people when intent is ambiguous. Retain the last trustworthy list until resolved. A suspicious replacement needs explicit approval before removing anyone. Keep existing copies readable and preserve pending edits before retiring old code.

**Step B implementation** — A newer verified list on the same history can still advance without a prompt. When independent changes would require combining two lists, the device that can verify both shows **Review changes** in Notifications. Review shows the people and hashtags that differ. Closing it leaves the list unchanged. **Apply changes** checks the account, event and exact proposal again before saving. Applying the review does not itself publish a new kind 3.

Keep the existing history reader and validation for previously saved records. An optional approval flag in the existing payload lets the app recognize a reviewed result when a relay repeats an old list. No new CloudKit fields. Incomplete evidence or incompatible edits stay protected. A pending review blocks public edits for that account until resolved. There is no separate admin screen or backup chooser.

### C. Verify the product

Use ordinary profile and post menus. Follow five people, unfollow five, switch devices, restart, edit offline and reconnect. Verify quiet recovery and Refollow, an upgrade, a new empty account and private membership. Simulate a 1,000-person wipe only with disposable data and verify full recovery. Record device results separately from simulator tests. Hold release until these pass.

## What users should experience

- Follow and Following are the only button states. Tapping Following unfollows. Add to list stays independent, including for people already followed.
- Following someone keeps the current feed in place. New posts arrive normally. Older posts can appear on intentional refresh. Unfollowing removes posts that no longer qualify without moving the reader to the top.
- Existing silent follows move to an editable feed called **Private Follows**, pinned in Home for the originating account. Only affected accounts get a notification with **View list**. No public follows change as a result.
- Routine external unfollows appear quietly in Notifications. Tap to see the people, follow individually or confirm **Refollow all**. Potential wipes still require a decision. No push, backup settings or database management UI.

## 1. Establish the safety boundary

**Phase 1 implementation and simulator checks** — Branch `feature/following-phase-1` includes both original PR heads. FollowingStore tracks session evidence and immutable changes over existing CloudAccount storage. Guardian checks imported events, account identity and pending decisions. The send queue checks current membership before sending, including when backgrounding. No migration or schema change has run.

The final serial run on iPhone 18 Pro Max, iOS 27.3 passed 60 XCTest cases and 5 Swift Testing cases. Build `cf9c3f4f` installed and launched on the simulator. The XCTest device inventory was unchanged.

- `FollowListProtectionTests.testThousandFollowWipeAndRestoreThroughImporter` starts with 1,000 public follows, one silent follow and a hashtag. A signed replacement with one stranger prompts for the exact 1,000 missing keys. No publication is queued while the decision is pending. Restore queues a valid signature over precisely 1,001 public keys with both hashtags and preserved relay content. Replaying a stale removal cannot change it.
- Additional tests cover local Ignore and Remove, conflicting duplicates, in-place changes to cloud-backed fields, incomplete imports, signed relay discovery, account switches, tag preservation and simulated signer responses. The tests inspect queued events without publishing a real wipe.
- **Before release** verify with a disposable account on iPhone and Mac Catalyst. Check first login, an unavailable relay returning, a delayed real signer, backgrounding with a queued edit and live iCloud delivery between devices. The simulator had no signed-in iCloud account. The legacy relay editor remains active-account only. Discovery checks up to 12 additional advertised secure write relays with Autopilot enabled. Incomplete checks leave first-list creation blocked. Independent durable recovery across reinstalls belongs to phases 3–5.

Start from Jozef Koval's original commits in [#97](https://github.com/nostur-com/nostur-ios-public/pull/97) and [#99](https://github.com/nostur-com/nostur-ios-public/pull/99). The second includes the first. Preserve their Git ancestry when integrating. The imported branch is a starting point for the following checks, not a release candidate.

| Step | Scope | Required evidence |
| --- | --- | --- |
| 1A | Run ContactListSearchTests and FollowListProtectionTests against the integrated changes. Extend with the failure cases below. | Stub relays, use synthetic accounts and inspect queued events without sending them. |
| 1B | Move account readiness into FollowingStore. Only a genuinely new key can skip discovery. | Imported, returning Nostur-created, inactive and switched accounts cannot borrow another account's permission. Test equal-sized lists with different members. |
| 1C | Guard every mutation and final send. Merge saved contact lists before enabling edits. | A duplicate arriving during parsing, failed save or old event cannot unlock an incomplete list. Maintain per-account operation in the multi-account sheet. |
| 1D | Resolve [#95](https://github.com/nostur-com/nostur-ios-public/issues/95). Check local and iCloud recovery, configured read/write relays and advertised write relays. | Discover missing relays within network preferences, retry transient failures and explain incomplete checks. Confirm first-list creation and check again. A timeout alone never grants permission. |
| 1E | Preserve explicit edits across imports, the publication queue and asynchronous signing. | Test wrong signer, stale same-key signatures, new remote additions during a pending unfollow, silent follow or hashtag removal, and an account switch with work in flight. |

Build regression fixtures first using synthetic keys. Record expected public keys, silent keys, hashtags and publish attempts per account. Include an older populated store, duplicate accounts, missing profiles, overlapping public/private keys, an empty account and 1,000+ follows.

Introduce FollowingStore keyed by account pubkey, initially backed by the existing fields. Expose immutable snapshots and changes containing the account, revision, additions, removals and origin. Keep the raw public set separate from UI filters such as self, blocks and private membership. Reuse LoggedInAccount's fast snapshots. Perform storage work on the owning context and send immutable results to the main actor.

Route all writers and kind 3 publication paths through the same checks. Audit LoggedInAccount, MultiFollowSheet, follow packs, onboarding, FollowingGuardian, account creation/editing, hashtags, FeedSettings, AccountManager, LegacyRelayEditor, remote signing and queued retries. Audit duplicate reconciliation and maintenance before they can alter migration inputs.

- Distinguish unknown, loading, confirmed empty and populated per account. Preserve retry, read-only accounts and intentional new-account onboarding. Recheck readiness after account switches and before sending delayed signatures.
- A relay kind 3 describes the public list seen on the network. It cannot by itself authorize replacing a protected list. Keep the original signed event and preserve unrelated tags, relay content and metadata when editing.
- Never publish from migration, startup, an import or a retry of migration. Defer user publications while the baseline is unresolved. Preserve pending user edits and rebase them before signing. An unresolved Guardian decision must not be bypassed by following someone or editing relays.
- Keep an explicit distinction between a user requesting a public follow and adding a private list member. Never infer public intent from private membership.

**Gate** — Run the same fixtures through every writer, including an inactive account in MultiFollowSheet. Verify no partial or cross-account publish, and no change to existing Restore, Ignore and Remove behavior.

## 2. Update feeds in place

Commit `9fa127682` updates mounted columns for people changes. The focused simulator run passed 121 tests. Physical installation and launch succeeded. Manual import, viewport and second-device checks remain open.

Separate membership changes from structural configuration in CloudAccountFeedChangeToken, NXColumnConfig, MainFeedsScreen, PhoneViewIsh and NXColumnView. Keep real account switches and feed settings changes working. Reuse NXColumnViewModel's realtime subscription path and OutboxLoader. Scope changes by account and feed source, coalesce rapid edits and ignore unchanged sets.

- Update Following and follow-based Picture, Yak and Vine subscriptions without setting loading or reinitializing the view model. Leave unrelated lists, relay and discovery feeds alone. Check large-author relay limits and cover changes during subscription replacement.
- Keep visible row identities, reading position, pagination and existing unread state. Remove only ineligible rows, clean their unread and held IDs and reject stale in-flight results. Preserve posts still eligible through hashtags or reposts. If the anchor disappears, hold the nearest surviving row at its prior position.
- Avoid historical inserts on follow. Explicit refresh can fetch history. Handle first follow from empty, last unfollow and changes arriving while a feed is hidden.

**Gate** — Test viewport and unread behavior, including follow packs and a second device. On iPhone during imports check feed switching, sparse pagination, tab switches, opening a notification post and returning, tap latency and sustained CPU/heat. Compare to the current build.

## 3. Add protected storage and copy in parallel

### 3A. Offline preflight prototype

`CloudAccountBgFetchRequest` captures the original rows for each duplicate account on their owning context. The local journal must save and reopen the capture before cleanup. Only matching, valid public, silent and hashtag sets may be deduplicated. Preserve the survivor’s original follow fields and merge only unrelated account metadata. Defer cleanup when the journal fails, the account has pending edits, an import is active or a fresh fetch no longer matches. Missing or invalid owner keys cannot be safely filed and are left in place. Never use cached getters for this capture because they discard malformed keys. The raw capture includes silent keys and must stay local. Only the public revision is eligible for the future Cloud store.

- Defer missing public fields, invalid keys, public/private overlap, conflicting duplicate rows and changes during verification. A stored empty string represents an empty set. Missing data cannot establish that the account follows nobody.
- The 1,000-key fixture uses 32,000 bytes for the packed keys and 64,999 bytes for the legacy string. Local keyed archives of the same prototype CKRecord measured about 35 KB and 68 KB respectively. Measure actual mirrored records in Development before deciding the representation.
- Phase 3A made no schema changes. Recheck all source rows before advancing. Test interruptions and concurrent writers before expanding beyond the enrolled writer.

### 3B. Storage and verification

#### Recovery policy (approved)

- Apply follows and unfollows immediately, including the existing kind 3 publication flow. Group recovery writes per account. Persist the pending public membership locally on each accepted change. A follow pack is one edit. Identical membership and changes that cancel within a batch need no new revision.
- Finalize after **60 seconds without another edit**, at most **5 minutes from the first edit**, or when the app backgrounds. Resume pending work on launch. Clock time controls batching and the daily checkpoint only. Revision ancestry determines edit order.
- Keep **3 ordinary revisions** per account, both locally and in iCloud. Keep current, previous and the last trusted state from a prior UTC day. Until there is a prior day, keep the initial verified state. Rotate the daily slot on the first finalized edit of a new day. Slots may refer to the same revision. Never create an extra snapshot just because midnight passed.
- Keep **1 temporary protected copy** of the last trusted membership, including pending edits, when Guardian suspects a wipe. Repeated suspicious updates cannot replace it. Freeze rotation until the matching review resolves. A rejected or ignored list cannot become trusted through a timer.
- Prune only after confirming the replacement and retained revisions in iCloud. Local saves, successful export events without record identity and elapsed time are insufficient. Hold unresolved branches, unsynced copies, raw migration evidence and revisions required by an open recovery notice until safe. The 3 + 1 target may be exceeded temporarily. No permanent edit archive or backup UI.

**Tests** — Exercise burst edits, sustained edits, a pack, cancellation, backgrounding and restart, a day boundary, repeat wipe attempts, delayed acknowledgement and conflicting device histories.

#### Implementation status

**Production and Development schemas verified.** The Development export for `iCloud.com.nostur.data` after import preserved all 11 existing record types and added exactly two. Model 31 places both entities in the Cloud configuration. `CD_CloudFollowingList` identifies the owner and current revision. `CD_CloudFollowingRevision` stores a versioned binary payload with the packed public keys and hashtags. Core Data can use the companion asset fields for large values. Raw source rows and silent keys stay local. After Fabian promoted the schema, fresh Production and Development exports matched byte for byte across all 13 record types. Only the two following types were added to Production.

**Original test order.** Both signed iPhone and Mac Catalyst Debug builds use the Production CloudKit environment. Keep general rollout and automatic pruning disabled. Exercise the copy path first with a disposable account on one device, verify independent import on the other and test restore in an isolated installation. Require these checks before general activation.

`CloudFollowingStorage.copyInitial` is only used by isolated tests. It saves the first head and revision together and compares both against the source in a fresh context. It rejects a competing head, missing counterpart or changed source. It does not publish or resolve conflicts. `verifyInitialImport` checks the receiving store on a fresh context without writing or publishing. Compare its returned UUID to the sender’s independently recorded UUID. A match in a single store cannot prove delivery. The synthetic transport check below passed. A fresh diagnostic store exercises a cold import. A real reinstall remains unverified.

**Synthetic Production sync verified.** A Debug Mac Catalyst writer and an iPhone reader used independent, fresh SQLite stores and the Production private database. The test bypassed normal startup, the relay client and the live account stores. It created only a synthetic head and revision using the same initial insertion and payload verification as the migration. The Mac reopened its local copy and fetched both server records by mirrored ID. The iPhone independently matched the revision ID, all 1,000 packed keys and both hashtags. The cold import took about 15 minutes wall time including reader interruptions and relaunches. This is not a steady-state latency measurement. Never infer an empty list from a timeout.

The Mac rechecked the exact server payload before deleting the pair. Both server lookups returned unknown item and the phone observed both rows disappear. The two isolated caches were removed. Normal startup does not enter the test. The diagnostic requires an explicit Debug launch with `--following-sync-test <mode> <fresh UUID>`. Use one `write` device and a separate `read` device with the same UUID. On the writer, use `read` with `--check-server` for direct verification, then `cleanup` with `--check-server` after the receiving device matches. Keep the receiver open until both deletions arrive. Use `discard` on each device only after confirmed cleanup.

**Disposable account drill.** Add `--disposable` to the Debug writer. It generates an ephemeral signing key, saves a local CloudAccount with 1,000 public follows, two hashtags and one silent follow, then captures and verifies the initial revision. It replaces the legacy public list with a signed one-key list, reopens the protected copy and signs a restore with 1,001 distinct public follows and three hashtags. The silent key stays local. Only the initial head and revision are copied into the mirrored store. For the reader, server check and cleanup, append `--disposable <revision UUID> <public owner>` from the writer receipt. Use `write` with `--local-only` for a separate offline run that checks the journal, review history and signed restore without touching CloudKit.

The Mac verified the signed restore and read both original records directly from Production. After about ten minutes of cold import the iPhone matched the exact revision and reconstructed 1,001 public follows and three hashtags from the initial copy and one local addition. Its silent follow was seeded locally and remained private. Both deletions were verified on the server and receiver and both test caches were removed. A separate local Mac run saved and reopened the protected review. The simulator also exercised the importer and Guardian with a signed replacement after the test explicitly reloaded the protected membership. Guardian blocked publication until Restore, which queued one signed event. The test removed it before delivery. No test sends events to public relays.

**Phase 3B checkpoint.** All 56 focused simulator tests passed. Simulator build `89350a2b` launched successfully. The physical drill supplied the expected identity and revision and combined the recovered set with a known addition. Automatic migration, recovery and pruning were disabled at this checkpoint.

**Phase 3B startup assessment in isolation.** `CloudFollowingStorage.assessStartup` reads one pinned generation. It compares persisted legacy fields with an initial pair or a known local history, validates any supplied signed kind 3 against the account and returns a decision without mutating or publishing. Missing records wait. Competing heads, mismatched histories, private overlap and reappearing known removals block recovery. Pending local edits can be identified while the server copy lags. A fresh store can assess an initial pair or a complete chain of grouped revisions. A fresh reader can also verify gaps covered by a retention checkpoint.

The simulator importer test starts with one public key on the damaged account. The Debug Guardian handoff binds review to the event and exact legacy row. A stale row blocks the handoff or resolution. Explicit Restore queues one signed list with 1,001 distinct public keys, both hashtags and no silent key. A separate reopened receiver with no local journal identifies 999 missing keys when the replacement keeps one original key. Both exercises use isolated SQLite stores. The earlier physical iCloud drill predates this assessment.

**Isolated startup integration.** Only the Debug test registers a `FollowingStartupCheck` for a disposable account before login. Guardian checks it before editing or starting a list, and the send queue checks it before releasing a signed event. Login, incoming kind 3 and store changes trigger reassessment. Approval rechecks the local journal, history, cloud head, event, active account, raw row and outstanding edits. A competing head invalidates the displayed review even if the original head later becomes unique again. The test removes the signed restore from the queue before delivery.

Startup opens saved history without flushing timers. A missing per-account directory on a fresh install differs from a damaged buffer, incomplete journal or inaccessible storage. Each of the latter cases blocks publication. Pending review IDs survive reopening. Reviews without a matching signed event remain blocked. New history files retain the initial revision ID so the original journal can still be checked after pruning. A fresh reader needs either the complete chain or a verified checkpoint and all subsequent revisions.

**Durable decisions in isolation.** Before presenting a review, the startup check saves its protected revision and the incoming event ID. A matching event can reopen the review with a fresh approval ID. The checksummed history records the choice, event ID and resulting revision together before changing the account. An approved removal survives restart. A delayed client publishing an older membership with a newer timestamp cannot re-add a removed person before the assessment. Restore and Ignore can finish an interrupted local repair without signing on restart. A restore already queued by the approving session can pass the send check for that exact event. With the old relay list still visible after restart, the check blocks publication. Retry UX for a lost outgoing restore and reconciliation of later divergent events remain open.

All 61 focused simulator tests passed, including Guardian, the three choices, an interruption before the legacy save and a stale client. Simulator build `6604ede3` launched. The simulator had no iCloud account.

**Physical restart verified.** Mac Catalyst and iPhone independently completed three local-only process launches with separate disposable accounts. The first launch saved a pending review after the one-key wipe. The second reopened it and recorded a simulated Restore. The third repaired the legacy store and verified exactly 1,001 public follows, one silent follow and three hashtags. Only the first process held the signing key. Both isolated caches were removed. This test bypassed the normal UI, public relays and iCloud.

To repeat, use the same fresh run UUID on each launch of one device. Pass `--following-sync-test write <UUID> --local-only --pause-review`, then `--following-sync-test read <UUID> --local-only --simulate-restore`, then `--following-sync-test read <UUID> --local-only`. Verify the status after each launch and remove that run with `--following-sync-test discard <UUID>`.

**Comparing branches in isolation.** The Debug edit test coalesces rapid changes from one account and simulates handoff of the final queued signature. The buffer verifies the signed kind 3 against the owner, source membership and exact approved edits. Only grouped revisions carrying those edits use payload version 3 inside the existing binary field. They retain the event IDs and public changes needed to replay the group. Older versions can supply a shared baseline but cannot authorize divergent changes on their own. No production transport hook or CloudKit schema change was added.

Startup can compare a local branch with one complete incoming branch. It checks a shared revision, replays both sequences and compares the signed candidate with a known tip. Disjoint edits yield a proposal containing the merged public keys and hashtags. Missing ancestry, competing heads, unsupported edits, private overlap and conflicting changes defer resolution. A remove and re-add in one group still conflicts with a removal on the other branch. A proposal leaves the account and both histories untouched and keeps publication blocked.

All 63 focused simulator tests passed. Build `f0937e5c` launched. The tests used local SQLite and separate history directories, with no simulator iCloud account. Real dispatch, relay acceptance and physical cross-device reconciliation remain unverified.

**Applying a proposal in an isolated store.** The Debug writer refuses a mirrored container. It rechecks the signed event, both parents, legacy membership and silent keys in a fresh context. One SQLite transaction inserts the merged revision, moves the head and updates the legacy account. Version 4 keeps the primary parent, common base, second parent ID, the second branch’s approved public edits and the event used for the decision. No private membership is serialized into the revision. Replaying the two branches must produce the exact saved membership and hashtags. No new CloudKit fields are needed.

The writer verifies the transaction on a second context before advancing the local history file. After an interruption either parent can recognize the committed result. Startup can finish the local step without another database write, signature or publication. A stale local writer cannot replace the updated file. Tests cover a competing head, a changed event, a private-only edit, an interrupted save, repeated catch-up and a fresh reader. With only the older signed list available, publication remains blocked.

**Four-record diagnostic.** Use `--following-sync-test write <fresh UUID> --merge-test` on the Mac. Only a disposable head and three revisions leave the isolated store. Use `read` with the same run UUID and `--merge-test <public owner> <head UUID> <digest>` on a fresh receiver. The receiver derives the expected test membership and verifies the digest, both branches and the resulting list. The Mac uses the same arguments with `--check-server` for direct lookup. Use `cleanup` on the writer after independent verification. Require the exact contents before deletion, four unknown-item responses from iCloud and an empty receiver before discarding both caches.

**Production merge transport verified.** Mac Catalyst generated two signed branches locally for a disposable 1,000-follow account. The branches removed two different people, added one person, removed one hashtag and added another. The Mac committed the merge in an isolated store. Only the head and three public revisions were copied into private Production iCloud. No private key, account row or silent membership was exported, and no relay event was sent.

The Mac fetched all four server records and verified their digest. An iPhone cold import took about nine minutes. The phone verified the exact head, replayed both branches and matched all 999 public follows and both hashtags. The Mac rechecked the server payloads before deletion. All four server lookups returned unknown item, the phone saw the rows disappear, and both local caches were discarded. This covers transfer and independent validation. Both branches originated on the Mac. Independent simultaneous writers and live account activation still need verification.

All 66 focused simulator tests passed and simulator build `891a7385` launched. The simulator used isolated stores without an iCloud account. The physical run supplied the iCloud evidence.

**Retention checkpoint in isolation.** Before deleting confirmed, unneeded revisions, verify the current legacy membership, the stored history and the local buffer. Keep the current, previous and daily copies plus explicitly required revisions. A pending review or unfinished edit pauses cleanup. The original isolated implementation saved version 5 metadata and removed obsolete rows together. The server confirmation step below supersedes that write path. The metadata preserves the original bytes and records the retained IDs in order with a checksum of their IDs and payloads. No CloudKit schema change is needed.

A fresh reader verifies the retained set and replays edits and merges after that checkpoint. Missing copies and unexplained gaps wait. Damaged checksums and competing branches block recovery. An interrupted cleanup can retry against the exact saved result. The checksum detects corruption. Server receipt requires separate verification.

The isolated SQLite regression rotates history twice, releases a pinned copy, retries after an interrupted save and removes the original migration revision. A fresh reader then handles a signed replacement list containing one new person. After review and restart, the proposed restore contains all 1,000 missing people and the new person, both hashtags and no silent follow. No event is published.

All 67 focused simulator tests passed. Build `c2554656` launched on the iPhone 18 Pro Max simulator. The physical test below covers transport of the retained set.

**Retention transport verified in private Production iCloud.** On a disposable account, Mac Catalyst rotated history twice in isolated SQLite, removed the original migration revision and exported only the head and three retained revisions. The private key, legacy account and silent follow stayed local. Both the Mac and iPhone 18 Pro Max fetched the four exact server records and verified the digest. The iPhone also independently imported them through Core Data and validated the checkpoint, 1,000 public follows and two hashtags. Direct reads did not populate the mirrored store. The first import started before export completed. The successful import followed a fresh test cache and a relaunch, so this run does not establish a sync latency guarantee.

The Mac rechecked the four records against the receipt before cleanup. Private iCloud confirmed all four deletions. The iPhone observed all four disappear from its local store. Both disposable caches were removed. All 13 focused storage tests passed and simulator build `d2402f8d` launched. The physical run exercised an already pruned set. It did not delete intermediate revisions from live history or exercise concurrent edits during pruning.

**Server confirmation before pruning.** Stage a version 6 checkpoint without deleting anything. Include checksums for the exact older rows that may still arrive while deletions are in transit. A reader accepts only those matching rows alongside the retained set. Version 5 checkpoints remain readable. The new metadata uses the existing payload field.

Fetch the private CloudKit records mapped from the local object IDs in batches of at most 100. Verify each record ID, type, owner, revision ID and exact revision bytes, including the checkpoint and the candidates for deletion. Missing mappings, missing records, duplicate responses, stale payloads and network failures leave the older copies in place. Retry on a subsequent invocation using the same staged bytes. An export notification alone cannot authorize pruning.

Allow follow edits and new reviews during verification. Before deleting, recheck the saved buffer, legacy membership, head, object IDs, revision bytes and retained order. Reopen the store and verify the resulting history before trimming the local buffer. Keep the migration journal separate. Pending edits, reviews and a merge at the head pause cleanup.

All 69 focused simulator tests passed and build `1cf92fc7` launched. The simulator used isolated stores and simulated CloudKit responses. The tests covered interrupted cleanup, offline and incomplete responses, stale checkpoint bytes, duplicate records, wrong owners, changed heads, a concurrent review, a changed legacy account and a successful retry. No live CloudKit pruning has been tested.

**Two-step pruning verified against private Production iCloud.** The Mac staged a version 6 checkpoint for a disposable 1,000-follow account. Only the head and six public revisions entered the mirrored store. Both devices fetched and validated all seven server records. After reopening, the Mac rechecked the server and local history, pruned three obsolete revisions and reopened the retained history. Both devices verified the exact four surviving server records, including the three retained copies and two hashtags. After cleanup both devices confirmed no test records remained. Both temporary caches were removed.

The iPhone verified the sequence through direct CloudKit reads. Its cold Core Data import had not reached the test records before cleanup, so this run did not verify local deletion propagation on the phone. All 15 focused storage tests passed and simulator build `7426bc57` launched.

**Platform rollout.** iPhone, iPad and Mac Catalyst use the same migration, follow controls and recovery logic. The first real-account verification enrolled one Mac through the shared Debug launch argument `--following-parallel-copy`. Enrollment is local to that installation. It is a temporary test setting, not a Mac dependency. An iPhone or iPad can be the first writer without a Mac. Before general rollout, make startup automatic on all three platforms, adopt matching imported histories and test simultaneous first copies. Keep CloudAccount authoritative on all devices through Phase 4.

**Phase 3B scope agreed December 29.** Start with one enrolled installation. CloudAccount remains authoritative for reading, publishing and Guardian. The parallel writer copies eligible accounts, tracks approved changes, and compares public membership and hashtags exactly on a fresh context. Keep silent follows and the raw journal local to this recovery path. Never sign, publish, prune or write back to CloudAccount during migration. Defer missing fields, malformed values, duplicates, reviews and unexplained differences without blocking other accounts.

The explicit copy command uses the existing store without launching the relay client. It enables the parallel writer on that installation after a successful local comparison and checks the corresponding private server records separately. Normal startup and foreground refresh retry comparisons. Accepted edits go to the local group immediately. An actual dispatch can attach its verified signed event ID and explicit edits. Dispatch does not prove relay acceptance. A timer or background transition flushes grouped changes. The writer compares the persisted account again before advancing the recovery head. A late legacy replacement alone cannot authorize a removal.

**Phase 3B complete for the enrolled Mac.** The first attempt deferred during an active import. Once it settled, every eligible list matched on a fresh context and all corresponding private CloudKit records verified. Reopening the Mac copy mode repeated both checks successfully. A missing public field was skipped and stays eligible for a later retry. The run did not publish events, edit the original fields or prune data. Real account totals stay out of source control. The simulator covered accepted edits, dispatch evidence, restart and a later one-person replacement against a 1,000-follow account. All 71 focused tests passed and simulator build `8ca56bb5` launched.

**Phase 4 handoff.** Keep Guardian, public reads and legacy writes unchanged. Leave automatic pruning off. Move the remaining distributed sync and recovery stress tests to the Phase 5 gate. Keep the original raw journal until the migration and rollback checks pass.

**Local capture active.** Duplicate cleanup uses the capture step of `FollowingRecoveryJournal`. It saves the complete source before parsing, a separate public revision, then a verification receipt after reopening both and fetching every matching CloudAccount on a fresh context. The source fingerprint identifies a repeat of identical input, including private fields and row identities. It cannot establish edit order or parentage. The journal keeps conflicting inputs and older copies. A verified receipt only attests to that local comparison. Recheck the live source before any subsequent action.

The local files are excluded from device backup. iOS uses complete file protection. On Mac Catalyst the journal write failed with Cocoa error 513 under that setting. The Mac uses owner-only directories inside the app sandbox and owner-only journal files. If the device is locked or storage is unavailable, defer and retry. Never sync the raw journal or use a local receipt as evidence of a CloudKit export. Only the enrolled installation writes the parallel history.

Keep the existing fields authoritative for this compatibility release. Add a dedicated CloudFollowingList per account in the Cloud store for the protected public set and hashtags. Prototype packed 32-byte keys, verify exact round trips and measure real record sizes before committing to the representation. Use separate immutable recovery revisions so overwriting a current record cannot destroy the previous list. Keep a durable local copy for offline use.

- Record revision, parent revision, account, accepted relay event identity and explicit edits. Track Nostur publications by event ID across devices. Do not rely on device time, record arrival order, largest list or blind union to resolve conflicts.
- Capture legacy values before deduplication. Retain the original bytes if decoding fails. Preserve all conflicting candidates and pause that account on ambiguous membership, especially public/private overlap. Never silently discard malformed entries or turn a silent follow into a public follow.
- Copy public keys and hashtags independently of silent follows. Save, reopen on a fresh context and compare exact sets and account ownership. Recheck the source revision before marking verified. Replay intervening edits and repeat verification. Use durable per-account progress so interruption at any step is safe.
- Keep legacy data intact. Continue mirroring authorized changes during mixed-version use. Treat late legacy writes as reconciliation inputs. Merge independent edits from a common revision. Keep deliberate removals from being resurrected by old snapshots. Preserve both versions and defer conflicting removals when ancestry is unknown.
- A local save does not prove iCloud delivery. Verify CloudKit Development schema, export, independent-device import and restore after reinstall. Test iCloud disabled, delayed, unavailable and quota failures. Allow offline reading from known-good storage. Never infer an empty backup from a timeout.

**Gate** — Verify exact equality for each copied account, preserve any deferred source and confirm that migration publishes nothing. Recheck schema parity if the model changes.

## 4. Move silent follows and simplify the controls

### 4A. Direct unfollow and a verified private copy

Use the shared follow button to unfollow public accounts in one tap. Stop creating new silent follows. Preserve the existing privacy indicator and legacy reads for people already followed silently until their private list is ready. Test copying into a normal CloudFeed on isolated stores without changing any CloudAccount fields. The reserved feed ID comes from the owner key. A separate account-scoped CloudTask receipt stores a fingerprint of the original set, so a retry does not overwrite edits or recreate a deleted list. No new schema is needed.

**4A verification.** All 74 focused simulator tests passed, including a direct unfollow and refollow, a 1,000-person private copy, retry after list edits and deletion, empty input, and conflicting destinations. Simulator build `eed8deec` launched and the Mac Catalyst build succeeded. The copy has no live startup hook yet. No real silent follows were moved.

### 4B. Account visibility, notification and activation

**4B visibility.** Home, saved columns, list settings and pickers, background refresh and Outbox use the same owner check. A custom UUIDv8 marker identifies migrated lists even when an import lacks the owner field. This replaces the isolated 4A test identifier before rollout. Ordinary lists with the same name keep their existing behavior. An inaccessible Home selection falls back to Following. A saved column keeps its configuration while the list is hidden. Generic duplicate cleanup leaves conflicting private copies intact for reconciliation.

**4B visibility checks.** All 81 focused simulator tests passed, including owner mismatch, conflicting copies, an unrelated list with the same name, background refresh and the 1,000-follow wipe and restore. Simulator build `85ffcfd3` launched and Mac Catalyst built. Manual account switching and cross-device behavior remain unverified. Automatic migration is off.

**4B reconciliation in isolated stores.** The receipt now holds a sorted set of owner-specific SHA-256 fingerprints, one per copied key, with a checksum. This replaces the single fingerprint used only in 4A tests. It grows by about 43 KB per 1,000 people in CloudTask. A retry adds only previously unseen legacy members to the current private feed. Removing someone from the feed, renaming it and unpinning it survive retries. A missing feed with an existing receipt stays missing. New additions in that case remain in legacy storage for later reconciliation. A receipt alone is not proof that this device can switch to public-only Following.

Matching private copies keep the earliest record and combine read progress. Matching receipts also keep the earliest record. Ambiguous creation dates, divergent edits, invalid receipts or conflicting ownership defer migration. No device-local Core Data IDs decide which record survives.

**4B reconciliation checks.** All 84 focused simulator tests passed. New coverage includes matching and conflicting copies, a late addition after manual removals, a damaged receipt and a missing list. Simulator build `58bcbaac` launched and Mac Catalyst built. No real accounts were migrated.

**4B migration notice.** Notifications on the active account and its desktop column show one quiet notice for a verified migration receipt and a single available owner-matched private feed. The count comes from the receipt, so subsequent membership edits do not change it. **View list** pushes the current feed in the same stack, including renamed and unpinned feeds. Dismiss or open to acknowledge. A separate account-scoped CloudTask read marker wins over duplicate or late receipts. This keeps read state independent of later migrations without adding a schema field. No push or unread badge. Hide the notice while the feed is missing or ambiguous. An already open destination becomes unavailable if the account changes or the feed disappears.

**4B notice checks.** 105 XCTest and 7 Swift Testing cases passed, including verified counts after list edits, damaged receipts, ownership, missing lists and read state after duplicate delivery and late additions. Simulator build `21d233d1` launched and Mac Catalyst built. Automatic migration remains off.

**4B physical check.** After the Mac import settled, the same active account and legacy membership matched on Mac Catalyst and iPhone. The Mac copied the private list once. Fresh contexts on both devices verified exact membership, privacy, pin state, one receipt and the unchanged legacy fingerprint. The owner confirmed the notice count and opened Private Follows on iPhone. The Mac then received the read marker and suppressed the notice. This was an explicit one-account test. Leave those records in place. The profile button still displayed legacy silent membership during the test.

**Profile follow control.** The shared button checks the active account, private feed and per-person receipt before displaying Follow for a legacy silent contact. An explicit public follow removes just that person's legacy silent flag. The separate private feed stays intact during public follow and unfollow. Bulk edits retain the existing privacy guard. All 61 migration and protection tests passed. Simulator build `a6becd3d` launched and the updated app launched on both Mac Catalyst and iPhone. The owner confirmed the corrected Follow label on iPhone. No real public follow action was used to test this.

**4B activation.** iPhone, iPad and Mac Catalyst now run the same automatic copy when an affected account becomes active. Inactive accounts consume verified copies without creating a list. Account loading, foreground and store changes request another check. The worker waits for imports and skips writes over pending edits. It is independent of the public recovery writer. Until the private receipt and matching local list are available, the old silent membership remains accessible.

The per-account snapshot excludes verified people from Following and its media sources, search, mention suggestions, browser trust and background account data. DM recipient and notification checks already use public follows. Mounted columns get a membership update without a public edit. Guardian, relay merge and signing retain the original private exclusion set. A deliberate single-person Follow can promote that person publicly while leaving the private list alone. Bulk actions cannot. Deleting the private list records an account-scoped deletion marker in the same save. New legacy additions after a deletion stay accessible through the old path. Conflicting copies remain intact for reconciliation.

**Activation verification.** The final focused simulator run passed 140 XCTest and 13 Swift Testing cases. Coverage includes automatic preparation, inactive accounts, unsaved edits, missing or late records, intentional deletion, per-person activation, hidden media columns, bulk actions, account isolation, search, browser permissions, notifications and wipe protection. No model or CloudKit schema changes.

**4B device result.** Simulator build `a55ea885` launched. The normal iPhone and Mac Catalyst app launches independently reported the expected migrated count and exact equality between public follows plus self and each of the UI snapshot, background snapshot and Following author filter. No silent keys remained in the derived account data. The original CloudAccount fields stay available for recovery and Guardian. The automatic creation path for a previously unmigrated account and delayed deletion races were covered in isolated stores. Real device verification used the already copied account. Interactive feed stress during imports and a physical iPad remain unverified.

Use a normal private CloudFeed of type pubkeys with sharing off and no public list identifier. Scope ownership and visibility to the originating account, checking list pickers and desktop columns too. Pin it initially. Give migration a stable account-specific identity independent of the display name. Never merge by name or reuse a public list.

1. For a nonempty silent set, copy every pubkey, including blocked contacts and those without profile metadata. Save and reopen to verify exact membership and privacy. Leave the legacy source intact on failure.
2. Persist completion separately from the list so retry, rename, unpin or intentional deletion cannot recreate it. Reconcile concurrent creations and late additions from older clients without undoing later user edits. Until verified, preserve legacy access and prevent unsafe public actions.
3. Switch verified accounts to public-only Following and two-state controls. Remove silent membership from derived follow checks, including media feeds, search, DM filtering, composer, browser, notifications and trust calculations. Keep ordinary private-list access. Verify that migration alone emits no public event.
4. Build the shared notice identity and read-state handling here, then reuse it in phase 6. Show one quiet, localized notification per affected account with the count and **View list**. For example, “Your 23 silent follows moved to a private list. Their posts now appear there. Your public follows haven't changed.” Handle a subsequently deleted list gracefully.

**Gate** — Public keys and hashtags unchanged. Every original silent key accounted for privately. No duplicate list or notice on restart or sync. No list, notice or new tab for accounts without silent follows. Test switching accounts and viewing the list on another device.

## 5. Switch public reads and writes to protected storage

### 5A. Return verified public membership

Return the owner, revision ID, public keys and hashtags from the same pinned store generation that passed the startup assessment. Only a current head or a resolution matching the stored head exposes a read. Guardian can honor a durable user decision that matches the signed list while the protected head is still catching up. Missing data, local edits awaiting sync, recovery reviews and conflicts stay distinct from an intentionally empty list. Recheck the account and membership when applying an asynchronous result. This comparison does not authorize publication. Production reads and writes still use CloudAccount and Guardian.

Verification so far covers 85 passing simulator tests, including a 1,000-to-one replacement and restart after an accepted removal. Simulator build `1af048d9` launched and Mac Catalyst Debug built successfully. Physical-device comparisons are still pending.

### 5B. Exercise competing and delayed changes

Two independent SQLite stores now simulate first copies made offline. Tests deliver heads and revisions in opposite orders, reopen both stores halfway through import and replay duplicate records. Both stores must retain the original bytes, including when one device has 1,000 follows and the other has one.

Reconcile complete first copies for reading only. Verify each stored copy against the legacy membership, any local evidence and the signed event when present. Use the lowest revision UUID as the shared read identity, retain the other IDs as aliases and read membership from the verified revision. Repeated payloads for a single ID must match byte for byte. This also covers a duplicate revision arriving before a duplicate head. Incomplete evidence, differing membership, pending edits or edited branches cannot qualify through this path.

The Guardian test pauses after a real SQLite read, switches accounts, then repeats with an unsaved hashtag edit. A second coordinator delivers a duplicate revision and a simulated remote-change notification while an older read is pending. The older result must never overwrite the new assessment or unblock signing or sending.

Phase 5B passed 89 focused simulator tests. The delayed import test also passed a separate rerun with a changed payload under the same revision ID. Simulator build `380e1ecd` launched and Mac Catalyst Debug built successfully. The remote-change notification was simulated. Live iCloud comparisons remain in 5C.

### 5C. Verify and select protected reads

The Debug launch argument `--following-compare` opens the existing local Cloud store read-only without migration, mirroring, enrollment, account startup or relay connections. Quit the normal app first. Compare each non-guest account's public keys and hashtags with its protected read. Only aggregate outcomes leave the diagnostic. A missing public field is distinct from an intentionally empty list. Matching duplicate roots remain a separate result and cannot authorize publication.

Core Data attempts a metadata write when it pins a query generation. Only the standalone read-only container skips that operation. Run this diagnostic without concurrent writers. It checks local snapshots independently on each device and cannot establish server freshness or equality between devices.

**First device comparison.** All populated public lists matched on Mac Catalyst and iPhone. Both reported missing legacy data separately, with no pending, conflicting or unreadable results. Leave missing lists untouched. Normal Nostur was relaunched on both devices. All 91 focused simulator tests passed, then both diagnostic tests passed again after separating missing legacy fields from delayed records. Simulator build `bcf0cd8e` launched successfully. Keep account totals out of source control.

**Fresh installation and restarts.** Installed Debug build `4134983b` on an existing iOS 27.2 simulator without Nostur. The local diagnostic used one new SQLite store, no recovery journal and no saved edit history. Four separate launches with just a synthetic account or its head withheld the protected read. Delivering the revision produced exactly 1,000 public keys and two hashtags. Two more process restarts matched. Discarded the diagnostic cache. The SQLite regression tests also cover the opposite delivery order. These tests simulate delivery and do not require iCloud.

To repeat with a new run UUID, launch `--following-sync-test read <UUID> --cold-read <stage>` once per stage in order. Use `account`, `restart`, `head`, `restart`, `revision`, `restart`, `restart`. Use `--following-sync-test discard <UUID>` in a separate launch to remove only that run's cache. The independent `--following-compare-cache <UUID>` diagnostic reads a previously imported CloudKit probe store without starting mirroring.

**Delayed private iCloud import on Mac Catalyst.** A new diagnostic cache initially had no accounts. Interrupting the import and reopening that cache still showed no accounts. After the resumed import completed (about seven and a half minutes in this run), two separate launches with mirroring disabled matched every populated list and its hashtags without the installation's journal or saved edit history. The missing public field remained missing. The test cache was discarded and normal Nostur reopened. No synthetic server records were needed. The Mac used a fresh mirror, not a reinstall of the user's normal app.

An empty cache during import is inconclusive. Keep the legacy path available and retry after import completion or a later store change. Never rely on a fixed delay or treat missing data as a verified empty list.

**Comparison-only diagnostic.** Launch Debug with `--following-live-compare`. The app continues using CloudAccount and its existing sync settings. A separate observer captures each loaded account's public keys, hashtags and private exclusions on the view context. It compares those values with protected reads in background contexts. It discards stale results if the active account or snapshots change or an import intervenes. Account loading, activation, membership changes, foreground refresh and import events schedule a new comparison with one follow-up after 15 seconds. The observer never enrolls a writer, publishes, restores or edits account data.

Only aggregate counts and an active-account match flag appear in the diagnostic log. On iOS the latest timestamped result also replaces `Library/Caches/FollowingLive.txt` for retrieval with devicectl. Relaunch without the flag to stop diagnostic logging and restore normal selection. Empty account sets produce no successful report.

**Live comparison results.** Normal Mac Catalyst and iPhone launches both matched the active account and every populated list on repeated checks. The missing public field remained separate. No differences, conflicts, duplicates, pending edits or unreadable records were reported. No real follows were edited for the test. The simulator tests cover unsaved edits and discarding stale reports. All 93 focused tests passed, then all 23 storage tests passed again after making the test model explicit. Simulator build `a3f29e76` launched successfully.

**Onboarding and physical reinstall.** After uninstalling and reinstalling Nostur on the offline iPhone 13 Pro Max, the normal welcome screen and offline cover appeared on both first launch and restart. Neither launch found a returning account or signed anyone in. The iPhone 18 Pro Max was left untouched. Simulator build `204ad9cf` displayed the normal welcome screen with all three choices.

All 102 focused simulator tests passed. The onboarding tests now supply signed disposable lists through the tracker, verify the active account and feed snapshots, then check persistence from a fresh context. They cover cached profiles, delayed kind 3, guest prefetch, retry exhaustion and manual retry with a signed empty list. A cached list alone cannot authorize publication. These tests do not exercise live relay login or iCloud recovery on the reinstalled phone.

The iPhone 13 Pro Max is permanently offline. Its offline reinstall and restart checks are complete. Preserve the existing installation and accounts on the iPhone 18 Pro Max. Use isolated Mac caches for live iCloud recovery and simulator fixtures for delivery order and restart tests. Online recovery after a physical reinstall remains untested and is not required to continue Phase 5C.

**Shared membership reads.** The logged-in account, sidebar count, Following and media feed loads, relay requests, profile prefetch, background notification account data and background Web of Trust refresh use the same membership value. Public counts exclude private follows. Feed authors include the owner and any silent follows still waiting for private migration. Incremental feed changes use the edit's own snapshot. No new feed reload is triggered.

**Default selection on iOS and Mac Catalyst.** Debug and Release compare existing revisions after a two-second quiet period following activation, account changes, local revision saves and iCloud imports. This includes the end of a grouped edit. Old candidates are cleared before comparison. Only a current, unique revision matching the view snapshot qualifies. Recheck the public field, owner, public keys, hashtags and private overlap on the consuming context. Use the current CloudAccount values immediately during verification or on missing, conflicting or mismatched data. No recovery writer is enrolled by this change.

In Debug, `--following-protected-reads` adds aggregate diagnostics and a second sample after 15 seconds. The `protectedActive` flag confirms actual selection for the active account. Ordinary launches do not write comparison reports.

**First opt-in selection.** Two Mac Catalyst checks 15 seconds apart confirmed the active account selected a protected revision and all populated lists matched. The missing public field stayed separate. No phone was changed in this run. Simulator build `03352c0c` launched and 115 XCTest cases plus six Swift Testing cases passed, including background reads, stale comparisons, private overlap, relay author limits and edits before save.

**Account switches and delayed revisions.** An isolated two-account SQLite test exercises the default shared reader. Switch to an account before its first copy arrives, deliver that copy, swap one of 1,000 people on the other account and switch back. The edited account immediately falls back to its current list during grouping and while the finalized revision is missing from the mirror. The other account stays eligible. A fresh background context checks the exact set and revision after delivery. This simulates delivery order without editing a real account.

The parsed public and private key caches now check their source fields on every read. A direct Core Data field change or rollback can bypass the convenience setters. A stale public set or missed private overlap must never qualify a revision. Profile mutuals, recipient and Year Review searches, browser author checks, composer and live chat mentions, and foreground Web of Trust startup now use the shared membership. Public-only searches still exclude silent follows.

Simulator build `5dc9e45b` launched. All 142 XCTest and seven Swift Testing cases passed, including direct field changes, private overlap and rollback. Mac Catalyst compiled. Neither physical phone was used for this check.

**Remaining consumers migrated.** Follows-only DM alerts check the recipient account’s public follows and recheck the active account after resolving the sender name. A single filter routes pending and saved own posts using the column’s public follows plus its owner. Web of Trust snapshots the main and active accounts on the main actor. Only the main account’s public graph supplies authors for expansion. The active account’s additional public follows are trusted directly.

Maintenance deletion exclusions, account ranking, signing, editing, Guardian and recovery inputs continue reading raw account data. The read switch cannot authorize a removal, restoration or publication. Keep the compatibility mirror in place through 5D.

**Default reader checks.** All 152 focused XCTest and 11 Swift Testing cases passed. Tests exercised the shared reader across a 1,000-person edit and account switch, follows-only DM eligibility, pending and saved post routing, and the separation between direct trust and graph expansion. Simulator Debug build `171d2e05` launched. The iOS simulator Release build also succeeded. Two Mac Catalyst diagnostic samples confirmed active protected selection, matches for all populated lists and no conflicts. Relaunched the Mac app without diagnostic arguments. Physical phones were left untouched. Live DM delivery, interactive posting and switching accounts in the running UI remain manual checks.

### 5D. Move edits and publication

Duplicate records remain intact and block publication. Before allowing edits on those accounts, establish a single writable lineage and verify that both devices can still recover their original copies. A shared read identity alone cannot authorize a write or deletion.

Persist accepted changes to protected storage before publication. Keep the compatibility mirror and Guardian checks, including a final check for a changed owner, revision, review or queued signature. Test crashes on either side of each save and dispatch. A retry must never sign or publish twice.

**5D first step — protected edit storage.** Require exactly one live CloudAccount at the final send check, even when two rows currently agree. Leave the queued item and both accounts intact. This check also applies to legacy relay edits.

The new storage path takes explicit additions and removals, an expected revision ID and the original raw CloudAccount row. Compare the row, including its identity and private fields, against a fresh store generation. Require a single verified lineage, reject pending review or concurrent history changes, and apply the operations to the protected revision. Persist the grouped local edit atomically and reopen it before returning its ID. A successful save alone grants no permission to sign or publish. Private-to-public promotion needs its own explicit authorization.

**Verification.** All 98 focused simulator tests passed. A disposable SQLite fixture changed one of 1,000 people and replaced a hashtag. Reopening the recovery buffer before the mirror save preserved both versions and blocked replay. The test then updated the mirror explicitly, reopened the buffer and verified the next grouped edit. A separate queued-send test blocked a matching duplicate arriving after signing. Simulator build `db358490` launched and Mac Catalyst compiled. No physical device or live publication was used for these tests.

**Live follow and unfollow actions.** The app projects the latest taps for the button while the writer checks the saved account. A migrated account uses its existing local history or adopts one verified imported chain. A missing head with orphan revisions, a conflicting branch, a pending review or damaged evidence stops the change. Accounts with no local history, verified journal or imported records keep the compatibility path. This lookup does not enable bulk migration.

For a protected edit, save and reopen the new revision first. Compare the original raw CloudAccount row in a private writing context, save its compatibility fields with conflict detection, and recheck the revision and the live account before signing. An explicit public Follow can promote a previously migrated private member. Bulk changes cannot promote private members. Rapid edits share a single pending request. Reject superseded remote signatures and check the saved revision again before queueing.

The send timer, background flush and Send Now leave the protected entry cancellable while verifying storage. Recheck the queue ID, account row, Guardian and event membership, then claim the item once at relay handoff. A handoff is not a relay acknowledgment. Do not retry an uncertain send automatically.

**Live path verification.** All 115 focused simulator tests passed. The 1,000-person SQLite fixture used the app’s actual follow and unfollow entry points, local signature and queue. It checked rapid reversal, grouped edits, private exclusions, stale remote-signature callbacks, duplicate heads and one simulated handoff across two attempts. Simulator build `e2bbfa04` launched and Mac Catalyst compiled. No real signer service, relay publication, physical phone or production iCloud write was used for this test.

**Interrupted edits on iOS and Mac.** Save the exact previous CloudAccount row, the target revision ID, the intended private exclusions and the explicit changes in the same checksummed local file as the protected edit. Keep these recovery fields local. Clear the previous row only after verifying the saved mirror against the protected tip.

At startup, hold cached and incoming lists for that account until the local check finishes. Complete a missing compatibility save only when the original row, including its identity and private fields, still matches and the stored lineage is unambiguous. Verify a save that already landed without repeating it. If the rows or histories disagree, preserve both, block publication and check again on refresh. Close an interrupted edit group before the next deliberate action so its publication can be attributed separately.

Never recreate a signing request or queue item after restart. Before a known handoff, protect the explicit changes against older lists until a matching list arrives. After a recorded handoff, use the event timestamp and ID to recognize stale replies. A matching list can establish ordering without proving Nostur sent it. A saved local edit can remain unpublished after an interruption.

**Restart verification.** All 117 focused simulator tests passed. SQLite reopened with 1,000 follows on both sides of the mirror save. The tests covered changed private fields, duplicate heads and a second restart. Simulated interruptions covered an outstanding signature, a queued event, a handoff without a receipt and a recorded handoff. Late callbacks and queue retries sent nothing. An older list preserved the edit, a matching list cleared the guard, and a fresh tap got its own publication record. Simulator build `b18e5310` launched and Mac Catalyst compiled. Physical devices, production iCloud timing, a real remote signer and public relay publication remain untested for this step.

**Physical restart and sync verification.** Three separate Mac Catalyst launches used one disposable account and isolated SQLite. The first stopped after saving a protected unfollow and hashtag removal. The second repaired the old CloudAccount, then saved a different follow and hashtag to both stores and stopped before verification. The third verified that completed save and the original and intermediate revisions. Neither repair produced publication evidence.

Only the resulting head and three revisions entered private Production iCloud. The Mac and iPhone 18 Pro Max independently checked the four exact server records. After about nine minutes the phone imported and verified the revision chain, exact membership (1,000 → 999 → 1,000) and both final hashtags. The private key, legacy row and silent membership stayed off iCloud. No event was sent to relays. The Mac verified the records again before deleting them. Private iCloud confirmed all four deletions, the iPhone observed all four disappear and both test caches were discarded. Simulator build `d03e6862` launched.

This verifies restart on the Mac and transfer of the recovered history to the phone. The interruptions took place before export. Concurrent iCloud updates during recovery, a physical interruption on iOS and live remote signing remain untested.

**Concurrent iCloud change during recovery.** The Mac interrupted a protected unfollow and hashtag addition before the CloudAccount save. After a restart a Debug-only pause held that disposable writer inside recovery, just before it rechecked the history. The physical iPhone 18 Pro Max imported the original 1,000 follows, removed a different person, added a new one and changed the hashtags. It advanced the shared head by two revisions through private Production iCloud.

The Mac imported the phone's exact three-revision history while recovery was paused. Recovery refused the conflicting write on resume and again on retry. The original CloudAccount row, pending Mac edit and phone history were all preserved. This verifies conflict detection before the mirror transaction. It does not merge the two edits or test an import after the transaction has already taken its snapshot.

The Mac verified all four records against the phone's digest before cleanup. Private iCloud confirmed all four deletions, the iPhone observed them disappear locally and both isolated caches were removed. The legacy rows and private exclusions stayed local. No relay event was sent. All 27 focused simulator tests passed and simulator build `fb6c2479` launched.

### 5D.1. Guardian recovery and legacy relay editing

On a migrated account, keep the live Guardian review open while verifying the original account row and protected history. Guardian may already have merged a new contact or hashtag. Require the signed list to support those additions and preserve every protected member before applying the user's choice. Recheck the review ID, active account and source event after preparing the decision. Persist the decision locally, reopen it, verify the compatibility save and append the finalized history to the local CloudKit store before signing. An account with no protected history or migration evidence keeps its compatibility flow.

Restore queues a single checked kind 3 event. Ignore preserves the combined membership locally. Accept removes only reviewed people and preserves the complete pre-removal revision. Neither Ignore nor Accept publishes. A newer list supersedes a queued Restore. An echo of the same source leaves it intact. Recheck the account and protected revision after remote signing and at handoff.

Legacy relay editing pins the original account row, latest event and protected revision across signing. Recheck the newest cached event and protected storage before immediate handoff. Preserve all contact tags and avoid creating a follow revision for a relay-content change.

**Verification.** All 123 focused XCTest cases and two relay-configuration tests passed. A disposable SQLite account started with 1,000 public follows and one private exclusion. After a signed one-person replacement, Restore handed off all 1,001 once to the test receiver. Ignore and Accept sent nothing and retained recovery history. Other tests covered superseded decisions, account switching, duplicate heads, stale queued restores and relay editing with disconnected relays. Simulator build `d7077ae5` launched and Mac Catalyst compiled. This step did not exercise a physical device, a real remote signer, public relay delivery or Production iCloud sync.

### Phase 5D.2 — Concurrent edits and duplicate histories

**Fast verification during development.** Use the simulator by default. For competing edits, run `CloudFollowingStorageTests/testCompetingExportsReconcileAutomaticallyWithEitherDeviceSelected` and `testCompetingExportsKeepBothChildrenAndBlockWritesForEitherHead`. They generate both devices’ edits in independent local stores and exercise both possible winners without waiting for iCloud. Run the full `CloudFollowingStorageTests` and `FollowingRecoveryHistoryTests` together at checkpoints. Reuse an unchanged test build with `test-without-building` for repeat runs.

Batch real Mac and iPhone checks for changes to CloudKit transport, schema, delivery or deletion, or for release verification. Reuse the verified competing export result below while that path is unchanged. Local tests cannot establish server delivery or deletion. Keep server confirmation mandatory for pruning and test cleanup.

Before Guardian adds people from an incoming kind 3, check for a competing protected history on the account. A cached event can seed the display after a read-only check. Only a live, signed list can establish agreement for a new writer. Hold ambiguous incoming lists, block publication and retry after import or foreground refresh. A newer event supersedes an older pending check.

**Independent edits.** Require a common revision, replayable approved edits on both branches, a signed event bound to a branch tip and a single unchanged account matching one tip. Preserve private exclusions. If the device is simply behind the signed and mirrored descendant, advance its local file without writing a new revision. For compatible branches, save the combined public membership, merge evidence and new head together, then independently reopen the store before advancing the local file. Either parent can resume after interruption. Keep stale parent events out of Guardian, including after reinstall. Later unrelated lists still go through normal wipe protection. Reconciliation never signs or republishes.

**Duplicate first copies.** Require distinct original IDs, one head per original, identical public membership and hashtags, matching journal evidence and a signed list matching the account and selected tip. Only the lowest original UUID can advance. Retain all original records and recheck the other heads and payloads before writes. Disable pruning for these histories. Repeated IDs, incomplete or divergent copies, conflicting operations and unknown branches stay blocked. These checks use existing records and a local history field. No schema change is needed.

**Local verification.** All 130 focused XCTest cases and two relay-configuration tests passed. Disposable SQLite stores covered compatible edits, catching up without a redundant revision, both stale parents, fresh import, matching originals in opposite arrival orders and damaged evidence. Guardian blocked a repeated head ID and resumed after its removal with 1,000 public follows and the private exclusion intact. Simulator build `d7186c40` launched and Mac Catalyst compiled.

**Independent device edits verified.** Mac Catalyst and iPhone 18 Pro Max verified the same 1,000-follow base in private Production iCloud. The two devices independently signed local edits starting about 0.94 seconds apart. Each removed a different person. The Mac added one person and removed a hashtag. The phone added a hashtag. The phone exported its branch first while the Mac held its own locally. The live writer reconciled both on the Mac and the phone imported the result. Both verified the same revision and history digest, the exact 999 public follows, two hashtags and one unchanged private exclusion. Each held its own stale parent event and accepted a matching signed list. Direct server checks verified all four records before cleanup and confirmed all four deletions. Reopening the phone cache in read-only mode confirmed the same history and then all four deletions. Both diagnostic caches were discarded and normal Nostur reopened on both devices.

**Scope.** The Debug diagnostic uses a disposable, reproducible signing fixture. No key, private membership or account row is synced. The phone simulates delivery of the matching legacy row locally after validating the imported merge. No relay or real signer is involved. This exercises concurrent edits with ordered exports. Duplicate first copies on physical devices and mixed-version clients remain separate cases. Keep the compatibility mirror in place.

**Competing export diagnostic.** Use the same fresh run UUID for both devices. Seed the Mac with `write <run> --concurrent seed` and check `write <run> --concurrent ready` on the phone. Start `write <run> --competing-exports --concurrent <unix time>` on both devices. Each app submits its own signed revision and the same head to Core Data without waiting for the peer. CloudKit controls delivery timing. Resume an interrupted check with `resume` in place of the timestamp after the local append has completed.

Require one original, two distinct children and exactly one combined revision. Verify each signed local child and the checksum of the secondary child. The device whose revision was displaced runs the automatic writer. The other device waits for the combined revision before applying the matching legacy values to its isolated local account. Require the exact 999 follows, two hashtags, unchanged private exclusion, no pending review and a writable history on both devices.

Compare both receipts and verify all five records with `read <run> --merge-test <owner> <head> <digest> --five --check-server`. Use the same arguments with `cleanup` in place of `read` on one device. Require all five server deletions and use `read <run> --merge-test <owner> <head> <digest> --five --await-deletion` on the receiver to confirm local removal. Discard only this run's caches.

**Competing export result.** The Mac and iPhone 18 Pro Max started their independent edits about 1.15 seconds apart by device clocks. Both submitted updates to the same head without waiting for the peer. The phone used the earlier writer during submission after a build replacement. The updated diagnostic reopened the existing phone history for verification without repeating the edit. CloudKit delivery was asynchronous. The exact server write times are unknown.

Both devices and the private Production server agreed on the iPhone revision as the current head. All three revisions survived with identical checksums across devices. The original had 1,000 follows. The Mac removed one person, added one and removed a hashtag. The phone removed a different person and added a hashtag. Both devices retained their own local history and private exclusion, blocked publication verification and refused a further edit. The unresolved sibling still needs reconciliation. Selecting the phone revision alone would lose the Mac edit. Private iCloud and the iPhone confirmed deletion of all four disposable records. Both test caches were discarded and normal Nostur reopened on both devices. All 33 focused storage and history tests passed, including both choices of current head and rejection of an invalid cleanup receipt.

**Automatic reconciliation of two exported edits.** When two devices export edits from the same revision, let the device whose revision was displaced create the combined revision. The device whose revision iCloud selected waits for that result. Check again when a signed list arrives, the mirrored account changes, or iCloud delivers history separately. The active device needs a signed list from this session that matches one of the two edits. If the displaced device is offline, keep both edits and wait.

Replay both sets of explicit approvals. Require one account matching a branch, a complete common history, the exact locally approved child, compatible changes to people and hashtags, and no private overlap. Verify the same evidence in the saving context. Save one combined revision and update the compatibility mirror and head together. Preserve both original children and bind the secondary payload to the merge with its checksum. Reopen independently before advancing local history. A restart can adopt the proven result from either parent.

Use the combined membership directly. Keep each signed parent only as ordering and relay-content evidence. Skip the removal prompt and never publish as a side effect of reconciliation. A later explicit follow or unfollow uses the combined list. Preserve the existing Guardian flow for unrelated relay changes. Unknown or contradictory edits, extra branches and incomplete imports remain protected. Defer pruning these histories until the retention receipt also covers the secondary record.

**Local verification.** All 132 focused XCTest cases and two relay-configuration tests passed. SQLite fixtures exercised both selected heads, rejected unsigned and superseded attempts, reopened the merge from both parents and a fresh directory, blocked verification after loss of the secondary record and saved another follow against the combined revision. Guardian accepted the result without a prompt, signing request or queued publication. Simulator build `ddd3fe40` launched and Mac Catalyst compiled.

**Five-record diagnostic verification.** All 34 focused storage and history tests passed, including round trips with either parent selected and refusal to delete records given the wrong checksum. Simulator build `037761f8` launched and Mac Catalyst compiled.

**Automatic reconciliation verified on Mac Catalyst and iPhone 18 Pro Max.** Both devices started from the same 1,000 public follows and two hashtags. Local submissions were about 17 milliseconds apart by device clocks. CloudKit controlled delivery and the exact server write times are unknown. The phone saw its revision selected and waited. The Mac automatically combined both edits. Both devices verified the same combined revision and checksum, both original children and the common base, the exact 999 public follows, two hashtags, unchanged private exclusion and a writable history with no pending review. Direct lookup in private Production iCloud matched all five records.

**Scope and cleanup.** The diagnostics resumed from the saved edits after relaunch. Only the protected records synced. The receiving phone applied the matching compatibility row locally after validating the combined history. This verifies the reconciliation writer and real iCloud transport. The no-prompt and no-publication Guardian checks ran on the simulator. No public event was sent. The Mac rechecked the receipt before cleanup and private iCloud confirmed all five deletions. The first phone deletion check returned an error. Reopening the same cache confirmed all five records absent. Both test caches were discarded and normal Nostur reopened on both devices.

**Delayed parent replay after another edit.** Check the exact signed IDs of both parents of an exported merge even after a subsequent follow advances the head. Keep the newer verified membership. If a delayed CloudAccount row matches the stale event instead, hold it until the mirror agrees. A different signed event with identical membership still goes through Guardian. All 34 focused storage and history tests passed, including returning and fresh local readers. Simulator build `3a511d50` launched. This test simulated delayed delivery in SQLite.

**Mixed versions and legacy writes.** An older installation can change CloudAccount without advancing the protected head. Compare that row with verified history even on cold start. Require a live, signed kind 3 matching the exact public membership and hashtags before accepting additions. Group successive additions within the existing 60-second window. Keep the original revision and never attribute an older client's signature to the local publisher.

When people are missing, preserve them and the protected hashtags alongside the incoming additions. Use the existing Guardian review, including for a single removal until Phase 6 changes that policy. Only an explicit Restore may publish. A newer signature alone cannot establish that an older client meant to bring back a previously removed person. Keep conflicting copies, private overlap and unmatched rows held for reconciliation. A held change blocks publication and does not erase the protected copy.

**Hashtags and delayed fields.** When every protected person remains, accept hashtag changes only when the legacy row and a live signed kind 3 agree on the entire public list. An explicit empty string can clear the last hashtag. Missing or whitespace-only data cannot. Recheck a held list when matching account fields arrive, including updates during the check itself. Use the latest pending membership for protection during the 60-second group. Do not infer publication or queue a new signature. Ambiguous changes wait for corrected evidence without asking the user to choose a history.

**Mixed-version verification.** All 89 focused simulator tests passed. Local SQLite fixtures exercised a legacy row arriving before the matching signed list, two grouped additions, reopening the result, cold-start review of one removal and a 1,000-to-one replacement, and a delayed re-add after an approved removal. The private exclusion survived and no publication was queued in these cases. Simulator build `8d23e589` launched. Actual older binaries and cross-device delivery remain release checks.

**Phase 5D.2 implementation complete.** All 92 focused simulator tests passed. Additional cases covered clearing the final hashtag, mixed tag edits, late fields, public/private overlap and a one-person replacement during an open group. Guardian protected all 1,001 existing people including the pending addition. Ignore kept them and the newcomer without publishing. Simulator build `9f8ac2c1` launched. The additional tests used local SQLite fixtures. Keep the compatibility mirror and the release checks below.

### Release checks

Before switching, test concurrent first migration, independent offline edits, mixed client versions, duplicate records, interrupted restores and restarts at save boundaries. Verify a real reinstall and delayed, unavailable or quota-limited iCloud, including local deletion propagation. Recheck competing writes between server confirmation and cleanup. Resolve all unexplained differences per account before switching it. Never republish automatically on retry.

Enable per account only after verified migration. Use the protected list for startup, feeds, background tasks, publishing and Guardian. Audit remaining CloudAccount readers, cached AccountData, web of trust, background notifications, DMs and maintenance. Keep the legacy compatibility path until older writers and delayed imports have been tested.

On reinstall, reconcile iCloud recovery data with relay events before authorizing removals or publishing. Treat relay-only results as provisional while recovery is pending. A user with no available prior copy cannot recover missing keys from a wiped relay list alone. Preserve the existing recovery and retry path. If recovery is unavailable, offer an explicit choice to use the retrieved list with a warning before the first write. Never claim a successful restore without a verified copy.

**Gate** — Simulate a 1,000-person protected list and a newer relay list containing one stranger. Even if the relay arrives first, preserve the original 1,000 and the addition. Restore must publish all 1,001 once. Ignore must publish nothing. Explicit acceptance must remain recoverable. Repeat after reinstall and account switching.

## 6. Build recovery in Notifications before relaxing Guardian

### 6A. Save recovery information for accepted external removals

Start with the existing Guardian decision to accept removals from a verified kind 3. Preserve the precise pre-removal revision, including incoming additions. Stage a receipt with the decision in the local recovery file and reopen it before changing CloudAccount. Save the receipt and account change in the same Cloud store transaction. Verify the receipt from an independent context before clearing the pending operation. An interruption can resume from the local file. Restore, Ignore, ordinary local actions and known publication echoes do not generate external removal receipts.

Use the existing CloudTask entity with type `FOLLOWING_REMOVAL_V1`. Record the owner, signed event ID and timestamp, pre-removal revision ID and packed removed public keys. Keep profile information, private follows and relay content out of the receipt. Use the account and event ID for identity, independent of local revision UUIDs. Collapse equivalent deliveries, withhold contradictory or corrupt records and keep the existing read marker separate. No schema promotion is needed.

**6A verification.** The 116-test simulator run and five focused follow-up tests passed. SQLite fixtures covered 1,000 removed people, a damaged receipt blocking acceptance, interruption before the mirror transaction, two restarts, duplicate delivery, account isolation, read state and suppression of a known publication. Simulator build `89a23cf6` launched. Actual CloudKit delivery remains unverified. No notification UI or automatic removal policy is enabled by this step.

### 6B. Show grouped notices and the people removed

Persist removed pubkeys, account, source event IDs, time and pre-change revision before applying any automatic removal. Keep recovery data independent of profile caches and notification cleanup. Existing PersistentNotification rows are local. Use a synced recovery record with stable IDs to render or recreate each notice and reconcile read state across devices. Deduplicate migration notices the same way.

Group related external removals per account. Show names and avatars when available, otherwise shortened public keys. Use neutral copy such as “Jim, John and 48 others were removed from Following.” Avoid attributing changes to another app without evidence. Suppress duplicate reports for known Nostur actions and echoes. Start with external removals only.

Open the full removed list with current Follow or Following state. Define a bounded recovery period and test expiry independently from notification cleanup before rollout.

**6B implementation.** Show the newest unread group on the active account’s Notifications screen and main desktop column. Keep read and unread groups in chronological order among new follower notices under Followers. Start each 60-second window at its newest signed event and count each removed public key once. Use cached names and pictures when available, with shortened keys as the fallback. No profile lookup is required to recover a key.

Pass the account and exact event IDs through navigation. Resolve that selection again on opening, then mark only those events read in one transaction. A late delivery remains unread even if it changes the grouping. The detail view uses the existing profile and follow actions, bound to the original account. It cannot start a replacement follow list. An account switch hides the previous account’s detail.

**6B verification.** All 26 focused simulator tests passed, including the 60-second boundary, overlapping removals, read markers after late delivery, account isolation and navigation to and from the registered detail on both stacks. After the final timeline and recovery-button safeguards, simulator build `749f71f4` installed and launched. The populated list and individual follow taps still need manual verification. No physical iCloud run was performed.

### 6C. Refollow from Notifications

**Refollow all** confirms how many people will be followed publicly. Recheck the exact selected keys, account, receipt IDs and protected revision before saving one edit. Exclude current public follows, private follows and the account itself. A changed selection needs fresh confirmation. A signing failure or a 60-second remote signer timeout offers Retry against the same saved revision. Recheck the account, list and publication queue before retrying.

**Gate** — Test after profile cache cleanup, restart, duplicate delivery, later follows and unfollows, account switching and offline recovery. A failed recovery write must leave the protected list untouched.

## 7. Enable the revised Guardian policy

Apply only to validated, newer, external events for a known baseline. Ignore stale events and duplicates. Resolve same-time versions consistently. Match known Nostur edits and pending changes before computing differences. Compare actual missing keys, including when the total count stays the same. Never infer removals from a missing response.

Use these rules for an active account with a verified protected list, a matching prior signed event and a newer signed replacement. A missing baseline, conflicting history, uncertain save or pending local publication keeps Guardian review in place. A cumulative wipe overrides routine handling.

| Change | Result |
| --- | --- |
| Additions only | Merge quietly |
| One removal, including 1 to 0 | Quiet recoverable notification |
| Empty after 2 or more follows | Guardian |
| More than 30 missing and fewer than 10 remain | Guardian |
| At least 10 missing and at least half the protected set missing | Guardian |
| Other removals, including 300 to 250 | Quiet recoverable notification |

Evaluate the same rules against a recent protected baseline to catch successive small wipes. Use a rolling 24-hour window measured from the time of automatic acceptance in the recovery receipt. Reading a notice does not reset this window. Exclude confirmed removals and explicit Nostur actions. Retain the pre-loss set for recovery, including earlier automatic removals. Test the window against legitimate cleanup before release.

For suspicious changes keep new additions and hold removals. Bind the decision to account and revision. **Restore** republishes the protected set plus additions. **Ignore** keeps it without publishing. **Accept removals** applies only the reviewed difference after saving recovery data. Re-evaluate if newer changes arrived while the dialog was open.

**Gate** — Cover 1→0, 5→4, 5→0, 100→97, 300→250, 1,000→800, 40→5, 1,000→1, 100→100 with 90 replacements, exact threshold boundaries and gradual loss. Test delayed own-event sync, stale relays and multiple devices processing the same event.

**6C and 7 verification.** All 124 focused simulator tests passed. A 1,000-person list dropped to 800, then 600, then 500 with one additional follow. Guardian held the final change and Restore queued all 1,001 public follows, preserving hashtags and excluding the private follow. Replacing 250 people twice also triggered review despite an unchanged total. Tests covered stale delivery after restart, the 24-hour cutoff, duplicate delivery, changed confirmation and a failed signature followed by Retry.

**Physical verification.** Using a disposable account in private Production iCloud, the Mac accepted a signed change from 1,000 to 997 public follows. The iPhone 18 Pro Max verified the unread notice and its three exact keys, marked it read, restored all three through protected storage and signed locally. The Mac verified the read marker, recovered 1,000 keys, both hashtags and the signed edit. CloudKit confirmed deletion of all six test records. The phone observed deletion and both diagnostic caches were removed. No event was sent to relays.

The diagnostic exercised data and recovery operations programmatically. Manual taps on the populated notice and Refollow all, offline remote signing and simultaneous processing of the same removal remain separate checks. Simulator build `acb373a5` launched after rebasing.

For repeat tests, launch Catalyst using `open` through Launch Services so the system can schedule CloudKit imports. The debug `--notice-drill --existing-mirror` option reuses the app’s CloudKit cache to avoid an initial import. The disposable legacy account remains in the run-specific cache.

### 7B. Automatic migration for TestFlight

The normal app now schedules migration for saved full accounts on iPhone, iPad and Mac. It no longer needs the Debug enrollment flag. Coalesce account loading, foreground, completed iCloud imports and revision saves. Check interrupted writes first. Skip guests, duplicates, pending reviews, outstanding signatures and queued changes. Recheck the exact legacy fields in a fresh context. A missing public field is different from a deliberately empty list.

Resume an interrupted capture only if the original input still matches. If either a head or a payload has already arrived, wait for a complete matching chain. Never create a competing root to fill a gap. A device with an earlier revision can follow a continuous chain of approved edits and receipt-backed removals when the signed list and the account agree. A missing receipt holds the change. Migration itself never signs or publishes. Keep the compatibility fields for older releases.

### 7C. Retention and beta rollout

Run retention outside the user edit queue. Recheck eligibility after server verification, including any Guardian review that opened during the request. Retry a staged checkpoint once after a minute, then on a later refresh. Leave uncertain history intact when iCloud is unavailable or the records disagree. Defer pruning during the cumulative loss window and while a write, review or competing history remains unresolved. The notice holds its own recoverable keys.

**Candidate verification.** The serial simulator run passed 153 XCTest cases and 3 Swift Testing cases. This includes an interrupted capture with a later one-person replacement, both partial delivery orders, a delayed removal receipt on a previously migrated device, and a review opening during server verification. Simulator build `45468a30` launched and stayed running. The simulator had no signed-in iCloud account. The earlier physical drill exercised recovery explicitly. It did not test automatic migration or retention on an upgrade.

**Suggested TestFlight notes**

- Following or unfollowing someone should keep your place in the feed.
- If you used silent follows, look for **Private Follows** in Home and a notice that opens the list. Tapping **Follow** on a profile follows that person publicly.
- Recent unfollows from another app can appear in Notifications. Open a notice to follow someone again or review the count before using **Refollow all**. Large unexpected changes still trigger Guardian.

**Internal beta checks before widening distribution**

1. Upgrade over the previous release. Check the public follow count, hashtags and private list before and after restart on both devices. Do not delete the primary account.
2. With a disposable account, load the same list on two devices. Unfollow three people in another client. Check the notice, individual profiles, read status, confirmation count and recovery on both devices. Repeat with the older app on one device.
3. Delay iCloud delivery, then restore connectivity. Exercise an unavailable remote signer and Retry. Expect one publication for the final approved list and none from migration.
4. On a disposable account simulate a replacement of 1,000 people with a stranger. Verify Restore preserves all 1,001 people. Check Ignore separately. Stop rollout for missing follows, private exposure, duplicate publication or a list that remains unavailable after sync settles.

## 8. Retire legacy use gradually

Stop writing large legacy strings only after a supported upgrade path exists for older clients. Keep schema attributes compatible. Do not clear legacy values while an older client could interpret them as an empty list and publish it. If that cannot be guaranteed, retain them. Remove obsolete caches, union-based deduplication and change tokens only after the final reader is migrated.

Apply the Phase 3B retention policy to local and cloud copies. Never prune the last verified copy, unresolved revisions or data required by a recoverable notice. Avoid collecting raw pubkeys or contact lists in diagnostics.

**Rollback at any phase** — Disable automatic removals first, retain all copies and pending edits, and return to explicit Guardian review. Fall back only to a verified current revision. Never downgrade to stale legacy data or republish during rollback. Stop rollout on any missing key, private exposure, duplicate publication or failed recovery drill.

## Verification workflow

Extend FollowingPublicKeysSnapshotTests, LoginFeedStateTests, CloudAccountLogoutTests, LegacyRelayConfigurationTests, FollowPackSelectionTests, NXFeedViewportTests and ReadStateSyncTests where relevant. Add isolated migration, reconciliation, publication and Guardian tests with a recording publisher and injected storage failures. Run focused simulator tests serially and follow AGENTS.md for clone tracking and build IDs. Record simulator, physical device, real iCloud and manual UI evidence separately for each release gate.
