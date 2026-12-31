# Round replay

Plays a finished round back on the satellite map: numbered shots, their lines and the ball in the air,
alone or against another of your rounds on the same course. Opened from the card's or a hole review's
menu ("Replay round"). It only reads; nothing is written to the database.

## Pieces (`GolfCaddie/Views/Replay/`)

| File | Job |
| --- | --- |
| `ReplayModel` | A golfer's holes as events: full shots with a start and an end, then the putts as one event. |
| `ReplayTimeline` | Steps (who moves when), the clock, speeds, order. Pure values. |
| `ReplayFraming` | What the camera shows: the hole or the green. |
| `ReplayController` | State behind the screen: play, step, jump, hole, compare. |
| `ReplayLoader` | Reads rounds. Scores come from `ScorecardModel`, so they are the card's. |
| `ReplayMap…` | Read-only MapKit view. Finished lines are overlays; the balls are drawn above the map every frame. |
| `ReplayScreen`, `ReplayTitleBar`, `ReplayPanel`, `ReplayText` | The screen and its words. |

## Rules

- A shot ends where the next one was hit from. The last full shot ends at the first placed putt, or else
  at the green, dashed and with "~" because that end is a guess.
- A penalty follows its shot (`PenaltyPlacement`). When the golfer has put it on the map, that shot flies to
  the spot and the next one starts from the drop; otherwise it is only in the list.
- One step is 1.7 s at 1×, the ball moving for the first 65%. A finished hole is held for 1.8 s.
- Auto goes to the green once every ball about to move starts within 36 yd of it.
- When the camera moves by itself the clock waits. Panning or pinching keeps your view until the next hole
  or a tap on Auto, Hole or Green.
- Golfer A is `#FFA03A`, B is `#5FDCFF`; markers carry the letter too, so colour is never the only cue.
- Reduce Motion: no ball flight and no animated camera.

## Trying it

`-DebugOpen replay -DebugSeedBag 1 -DebugFreshRound 1` opens a made-up round.
Add `-DebugReviewHole N`, `-DebugReplayCompare 1` or `-DebugReplayPlay 1`.
This repo is public: never commit a real backup, a player's name or real GPS points.
