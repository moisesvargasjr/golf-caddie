# Cloud sync format

What the app stores for each synced thing, so other phones (and, later, a web
app or a different backend) can read it. The Swift source is
`GolfCaddie/Sync/SyncDocuments.swift`; keep the two in step.

**Status:** the format, change tracking and conflict rules exist. Nothing is
sent anywhere yet; the iCloud transport is the next PR.

## Records

| Kind | Key | Content |
|---|---|---|
| `round` | round UUID | a round document, plus a separate trail document |
| `bag` | `bag` | all clubs and the bag order, as one document |
| `anchor` | `<courseId>\|<hole>` | captured tee and green for one hole |

Every record also has `modifiedAt` (integer ms since 1970, UTC). A deleted
round stays as a record marked deleted, so a stale copy can't bring it back.

Only **finished** rounds sync. The course catalog doesn't: it is already public.

## Documents

UTF-8 JSON. Each starts from `format` and `formatVersion` (all are 1 today).
Absent and "not known" are the same: optional fields are left out, never `null`.
Dates are UTC with milliseconds, `2026-12-26T18:04:05.123Z`.

- **`golfcaddie.round`**: `id`, `startedAt`, `endedAt`, `mode`, `startingHole`,
  `notes`, `course` (`id`, `name`, and the card: `number`, `par`, `yards`,
  `strokeIndex`), `clubs` (those the round refers to), `clubsLeftOut`, and
  `holes`, each with its `shots` and `penalties`.
- **`golfcaddie.trail`**: `roundID` and `points` (phone points have no
  `source`; watch points have `"watch"`; prefer the watch where both exist).
- **`golfcaddie.bag`**: `clubs` (archived included) and `bag` (ids in order).
- **`golfcaddie.anchor`**: `courseID`, `holeNumber`, `tee`, `green`, `capturedAt`.

**Scoring a hole** (same rule as `HoleScoring`): `scoreSource` `notPlayed` = no
score; `hand` = `handStrokes`; otherwise the shots without `excludedAt`, plus
the sum of penalty `strokes`.

**Versions.** A new optional field needs no bump. A rename, a changed meaning or
a new enum value does. A reader must refuse a version newer than it knows.

## Conflicts

- The newer `modifiedAt` wins, for the whole record. Two phones editing the same
  round offline keep only the newer edit. "Newer" trusts each phone's clock.
- **Bag:** until a phone has synced its bag once, the server's bag wins whatever
  its age, so a new phone adopts the bag instead of replacing it.
- **Anchors** merge: the newer tee and the newer green are both kept.
- A round being played on this phone ignores incoming copies until it ends.

## The course card

A received round keeps the card it came with (`receivedCourseCard`), because the
receiving phone's catalog may not have that course. Linking the round to another
course drops back to the catalog's card.

## Adding a transport

`SyncStore` is the whole surface: `pendingKeys()` → `outgoing(_:)` → send →
`markSynced(_:changeCount:)`, and `apply(_:)` for what arrives.
Triggers on the tables (`SyncSchema`) record changes, so new write paths are
covered, but a **new column** on a synced table must be added to the documents
and `SyncMapping` by hand.
