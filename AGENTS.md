# Nostur

Nostr client for iPhone, iPad and Mac Catalyst. SwiftUI, Combine, MVVM, Core Data and CloudKit.
Keep changes scoped, preserve unrelated edits, and extend existing flows and caches.

## Code map

Paths relative to `Nostur/`. Swift filenames omit `.swift`.

- Startup and injection — `NosturApp`, `AppView`, `AppEnvironment`. Account state and timers in `AppState`, preferences in `Screens/Settings/SettingsStore`.
- Tabs — `Screens/MainTabs/{MainTabs,MainTabsDesktop}`, `Home/HomeTab` (HomeNavigationStack), `Notifications/NotificationsViewModel`, `DMs/MainDMs`. Destinations in `Utils/View+withNavigationDestinations`.
- Feeds — `Columns/NXColumnView`, `NXColumnConfig`, `NXColumnViewModel` and `NXColumnViewModelInner`. See `NXPostsFeed`, `NXListRow`, `NXPostsFeedPrefetcher`, `NXGapFiller`, `LocalFeedState` and `NXUnreadCounterView`.
- Posts — `Post/NR/{NRPost,NRContact}` observable models, `Post/ContentRenderer`, `Post/PostDetail/PostDetailView`. Profiles in `Profiles/{ProfileView,ProfileViewModel}`.
- Protocol — `Nostr/Nostr` defines `NEventKind` and parsing. For new kinds update both, feature handling and relay requests as needed.
- Networking — `Nostr/FastLoader` (Backlog, ReqTask), `Relays/Network/{ConnectionPool,RelayConnection,OutboxLoader,DMDeliveryQueue}`, `Nostr/Importer`.
- Storage — `CoreData/DataProvider` and entities under `CoreData/`. Reuse `Utils/Cache` (EventCache) and `Utils/LRUCache2`.
- Shared UI in `ViewFragments/`, helpers in `Utils/`, previews in `Playground/`. Follow `Screens/Layout/NosturStyles` and theme assets. Check `NOSTUR_IS_DESKTOP` for non-App Store features.

## Workspace and builds

- Xcode 27.x, `Nostur.xcodeproj`, SwiftPM. Use `DEVELOPER_DIR` to override `xcode-select`. Keep default shared DerivedData.
- Never read `Config.xcconfig` (secrets) unless explicitly asked. Copy it unchanged into new worktrees. For fresh setup use `Config.xcconfig.dist`.
- Exclude `Nostur/Nostr/DummyData/DummyEvents.swift` from searches. Avoid build products, archives, logs and dumps unless requested or needed for verification.
- After code changes run `./scripts/run-sim.sh` to build, install and launch. Report the printed `TEST_BUILD_ID` and what is ready to test. Use `--no-build` only to reinstall an already built app.
- Default iPhone 18 Pro Max. For Duo work run `./scripts/run-sim.sh "iPhone Duo"`. Exact names select the newest available iOS runtime. Pass a UDID to pin a device. List via `xcrun simctl list devices available`.
- Let the script open the selected Xcode’s Device Hub. `--no-ui` skips opening it. CLI builds, installs, launches and `xcrun simctl io <UDID> screenshot <path>` capture and inspection are allowed.
- The user handles Device Hub selection, poses and interactive testing. Never use Computer Use, cua or UI automation to inspect/control Device Hub or Simulator, or request permission for it, unless explicitly requested this task. Report untested behavior.
- For physical builds use `xcodebuild -scheme Nostur -destination 'platform=iOS,id=<UDID>' build`.

## Tests

- Run focused tests from `NosturTests/` on an existing simulator. Always disable parallel testing for both `test` and `test-without-building`. Avoid repeated full suites, new devices and isolated DerivedData.
  ```sh
  xcodebuild -scheme Nostur -destination "platform=iOS Simulator,id=$UDID" -parallel-testing-enabled NO -only-testing:NosturTests/TestClass test
  ```
- Before and after each simulator test run (including failures), record UUIDs with `xcrun simctl --set ~/Library/Developer/XCTestDevices list devices`. Missing directory means empty.
- After exit delete only this run’s new, shut-down clones once verified unused by other runs. Use `xcrun simctl --set ~/Library/Developer/XCTestDevices delete <UUID>`. Never delete pre-existing devices, normal simulators or the directory. Check `du -sh ~/Library/Developer/XCTestDevices` if present and report leftovers or cleanup failures.
- Use an iPhone destination for ExecuteSnippet. Catalyst snippets can fail importing Playgrounds.

## Core Data and responsiveness

- Access objects on their owning context via `perform` or on `@MainActor` for main-context objects. Typically CloudAccount/CloudFeed use main, Event uses `bg()`. Never infer ownership from thread or queue. Give network, timer, Backlog and Combine callbacks an explicit executor, then enter the context.
- Cross queues with immutable snapshots or `NSManagedObjectID` and refetch. Never capture managed objects across queues or dereference NXColumnConfig’s CloudFeed/CloudAccount in background transforms.
- For schema changes (mirroring or direct records), check and verify Development first. Remind Fabian to promote changes before Production testing or release.
- Never block UI paths on Core Data, imports, feeds, relays or other queues. No `performAndWait`, queue sync, group or semaphore waits. Navigation, tabs, buttons and appearance must update immediately.
- Protect plain state with its own narrow lock, queue or actor. Never use a context for synchronization. Keep I/O, logging, callbacks and Core Data outside locks.
- Before changing Backlog, ReqTask, Importer, ConnectionPool, feed loading or Core Data scheduling, trace every caller for MainActor access. Async-to-sync changes require regression tests. Synchronization fixes must prove prompt UI completion with the background/import queue held or saturated.
- Keep post opening, parent resolution and notification detail independent of feed backfill/pagination. Load lazily and bound background relay fan-out and import volume.
- For feed/network performance changes smoke-test on physical iPhone during imports. Switch Following to another feed, reach a sparse feed’s end, switch tabs, open a notification post and return. Check pagination, tap latency and sustained CPU/heat. Report actual stress coverage and any unverified manual checks.

## Navigation and sharing

- When adding or moving sheets, popovers, full-screen covers or navigation destinations, audit all descendants’ `@EnvironmentObject` dependencies. Preserve explicit injections from the original presentation, especially `LoggedInAccount`. Never assume the new presentation inherits everything it needs.
- Shared post, profile, wallet and badge views depend on NBNavigationStack environment objects even at destination registration. Preserve AppEnvironment wrappers and explicit sheet injections. Home uses HomeNavigationStack in both modes. Use `.whenAvailable` for native navigation UI.
- Before switching shared stacks to plain NavigationStack audit descendants and test pushes, sheets and full-screen covers. After stack ownership changes verify native and legacy modes with HomeNavigationCompatibilityTests and ProfileNavigationTests.
- Follow comparable sheets. Use icon-only toolbar actions with specific localized accessibility labels. Commit via `checkmark` in `.confirmationAction`, close/cancel via `xmark` in `.cancellationAction` (including read-only and autosaving sheets), share via `square.and.arrow.up`.
- For multiple formats use a labeled picker. Derive QR, display, clipboard and system share from one selected value including URI prefix. Reset copy feedback on change and fix icon label size to prevent shifts.
- Sidebar uses CopyableTextView with shortened npub and Share icon. Name and npub open profile, only Share opens the sheet. Preserve typography, truncation, spacing and height without extra padding or a fixed 44-point icon frame.
