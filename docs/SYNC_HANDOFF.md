# Cloud sync — handoff

_Snapshot as of 2026-12-26, branch `feat/sync-foundation`, draft
[PR #51](https://github.com/moisesvargasjr/golf-caddie/pull/51). The format and
conflict rules are specified in [`SYNC_FORMAT.md`](SYNC_FORMAT.md); this note
covers where the work stands and what comes next._

## Where it stands

**Goal:** finished rounds, clubs and bag, and captured tee/green anchors follow
the golfer between devices. Later, not now: a web app where people can view
their golf data.

| Step | State |
|---|---|
| PR 1: change tracking, JSON format, conflict rules | built, draft PR #51, not merged |
| PR 2: iCloud connection + Settings status | not started |
| iCloud container on the developer account | not created; Moises hasn't approved this yet |

**Nothing leaves the phone today**, and no app code calls `SyncStore` yet. The
only thing PR 1 changes at runtime is migration v12 and its triggers.

**Checked:** full unit suite on the iPhone 18 Pro simulator (iOS 27.2), 755 run,
0 failures, 1 skipped (opt-in snapshot render).
**Not checked:** UI tests, a real device, and the migration on a real logbook.

## Decisions made

| Decision | Why |
|---|---|
| Private iCloud database through `CKSyncEngine` | No server or login to run. CloudKit JS can read a signed-in user's private data, which leaves room for the web app |
| Not SQLiteData (Point-Free) | It rejects unique constraints, which active club short names use, and wants different ID columns |
| A round syncs whole; newer edit wins | Shot edits renumber their neighbours, so a row-level merge could scramble a hole |
| Finished rounds only | At launch the app resumes any un-ended round, so a second phone would take over a live one |
| Clubs + bag are one document | Two clubs trading short names would collide if sent one at a time |
| Plain versioned JSON, `SyncStore` free of iCloud | A real backend can plug in later (non-Apple users, share links, server features) |

Moises chose the direction (iCloud, finished rounds, web app later). The
clubs-as-one-document rule and the first-sync bag rule came out of the build and
are described in the PR.

## Code map

All in `GolfCaddie/Sync/`:

- `SyncSchema`: the `syncState` table, triggers, and seeding of existing data
- `SyncDocuments`: JSON types, dates, version checks
- `SyncMapping`: field-by-field model ⇄ document conversions
- `SyncPacking`: rows ⇄ documents, and validation
- `SyncStore`: the surface a transport uses

Tests: `GolfCaddieTests/SyncStoreTests.swift` (two in-memory "phones").

## Before merging PR 1

1. In Settings, export a backup from the real phone.
2. Install over the existing logbook. `scripts/release.sh alpha` works from a
   pushed branch ([`RELEASING.md`](RELEASING.md)).
3. Check rounds, bag, and a round left active across the update.

## PR 2: what to build

**Setup**
- Create the iCloud container and enable CloudKit and push for the app ID.
- Add the entitlements and the `remote-notification` background mode in
  `project.yml`, then run `xcodegen generate`. Don't edit the project by hand.
- Deploy the CloudKit schema to production before any TestFlight build.

**Transport**
- One CloudKit record per `SyncRecord`, holding `modifiedAt` and the JSON. Put
  the trail in a `CKAsset`; it can be thousands of points.
- Send deletions as records marked deleted, **not** as CloudKit deletions, which
  carry no `modifiedAt` for the conflict rule.
- Persist the engine's state serialization, as Apple requires, and each record's
  CloudKit system fields, needed to save over an existing record. Neither has a
  home yet; expect a v13 migration.
- On `serverRecordChanged`: `apply` the server's copy. If the result is
  `.keptLocal` or `.merged`, resend on top of the server's record.
- Call `markSynced` with the `changeCount` that was sent, not the current one.

**App**
- Refresh `ClubCatalog` and `ClubAverages` (`invalidate()`) after `apply`.
  Screens holding a round, the round list or the bag in memory need a reload too.
- Settings row: last sync, waiting count, and errors such as signed out of
  iCloud or storage full.

## Traps

- **GRDB's synchronous calls trap in async contexts.** `CKSyncEngine`'s delegate
  is async and `SyncStore` is synchronous. See
  `CourseDataRepository.allCoursesFromAsyncContext`.
- **Documents from a newer app** throw `unsupportedVersion`. The engine won't
  offer them again by itself, so keep them or refetch after an app update.
- **Changing iCloud accounts.** `syncedCount` describes one account. Nothing
  resets it yet, and one person's rounds must not upload to another's account
  without asking.
- **New columns** on synced tables aren't picked up automatically. Add them to
  the documents and `SyncMapping`. A new enum case needs a version bump.
- **First sync order.** A phone that has never synced its bag takes iCloud's, so
  the main phone should sync first.
- **Clock skew.** "Newer" trusts each phone's clock.
- **Friends are on the beta channel.** Merging and cutting a beta gives them sync
  too, so check the privacy text first.
- **Watch plan.** PR #26 reserves migrations v10–v12, which are now taken, so its
  migrations need new names. Its handoff at round end fits finished-rounds-only.

## Open questions for Moises

1. OK to create the iCloud container on the developer account?
2. Is an iPad one of the devices? The app is iPhone-only today.
3. Should sync be on by default, or a switch in Settings?

## Testing PR 2

Unit tests can cover the transport with fake records. The real test needs two
devices on the same Apple ID: a new round, an edit on each side while offline, a
delete, a bag change, and a fresh install that restores everything.

Unit suite (one simulator at a time; the Mac has 16 GB and other sessions use it):

```sh
xcodebuild test -project GolfCaddie.xcodeproj -scheme GolfCaddie \
  -destination 'platform=iOS Simulator,name=iPhone 18 Pro,OS=27.2' \
  -derivedDataPath .dd -parallel-testing-enabled NO -only-testing:GolfCaddieTests
```
