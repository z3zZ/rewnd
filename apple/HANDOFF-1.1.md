# rewnd for Mac, iPhone and iPad: hand-off for version 1.1

Written 14 December 2026 for the Claude Code session on the Mac mini. It covers where both
rewnd apps stand, what changed on the desktop app in 1.5, and what has to be built in the Apple
app so it catches up.

Read this whole file before writing code. The section **Traps in the current Apple code** lists
three places where a straight port would lose a user's recording.

---

## 1. The two apps

rewnd is one product with two codebases in this repo (`z3zZ/rewnd`, public, MIT).

| | Desktop app | Apple app |
|---|---|---|
| Platforms | Windows, Linux | macOS 14+, iOS/iPadOS 17+ |
| Code | Python + PySide6, `rewnd/` | Swift + SwiftUI, `apple/` (one Xcode target for all three) |
| Ships through | GitHub releases (installer, zip, tar.gz) | App Store, bundle ID `dev.rewnd.app` |
| Released version | **1.5.1** (13 Dec 2026) | **1.0.1, build 2** in the Xcode project |
| Tests | 206 pytest tests, run on Windows in GitHub Actions | none |

The two apps share the **session folder format**, so a session copied between a PC and a Mac
opens in either:

```
<sessions folder>/<date_time>/
  frames/frame_000001.jpg …     the raw shots, never re-encoded
  frames.jsonl                  one line per shot: {"i": 12, "t": 1797116200.755}
  session.json                  settings and state for the session
  rewnd_9x16_30s.mp4 …          exported videos
```

Confirm the live App Store versions in App Store Connect before picking a version number. On
12 December Apple's lookup showed iPhone/iPad 1.0.1 live with 5 iPhone and 3 iPad screenshots.
The Mac version was not checked.

---

## 2. What shipped on the desktop app in 1.5.0 and 1.5.1

Four features and two fixes. The desktop code is the reference implementation and its tests are
the behaviour spec. Read the files named here before designing the Swift version.

### 2.1 Trim and cut in the export window

Choose which frames go into a video without deleting any.

- **Data:** `session.json` gains `"edit": {"start": 40, "end": 560, "cuts": [[200, 260]]}`.
  Numbers are the frame numbers in the file names, ranges are inclusive, `null` start or end
  means "from the first" or "through the last".
- **Rules:** a missing or damaged `edit` means every frame is used. Reversed ranges are swapped,
  overlapping or touching cuts are merged, anything that isn't a whole number is ignored. An
  edit that removes every frame blocks the export with a message.
- **Export:** fit-to-length and the stopwatch work on the kept frames only. The stopwatch counts
  real time from the first kept frame, so it jumps forward across a cut.
- **UI:** a collapsed "edit" section in the export window, a strip under the scrubber showing
  kept and removed frames, a "removed" tag on the preview, and keys `I` (start here), `O` (end
  here), `X` (mark a cut), arrows (step a frame).
- **Read:** `rewnd/edit.py` (pure logic), `Session.edit` / `kept_frames` in `rewnd/session.py`,
  `rewnd/ui/edit_panel.py`, `tests/test_edit.py`.

### 2.2 Recording bar outside the record page

While recording, the library page shows a bar: recording or camera dropped, elapsed time,
frames, a countdown to the next shot, "back to live view" and "stop". The live session's card
has a "recording" badge and cannot be deleted or renamed. The window title says "recording".

- **Read:** `rewnd/ui/recording_bar.py`, `tests/test_recording_bar.py`.

### 2.3 Continue a session

Carry on recording into an earlier session, so a mistaken stop or a crash doesn't leave two
halves.

- **Data:** `ended` goes back to `null` while recording. `session.json` gains
  `"parts": [{"resumed": 1797116185.751, "from_frame": 6}]`, one entry per continuation.
  `started` stays the original start.
- **Rules:** the first new frame number is one past the highest frame file on disk. The
  continuation uses the session's own interval and the user's setting is restored on stop. A
  trim `end` is cleared on continue (start and cuts kept), because it would leave every new frame
  out. Stopping a continued session writes only `ended`; it does not replace the session's saved
  look, overlay and export settings with today's.
- **Ways in:** "continue recording" in a session's menu, and a prompt after a crash: once the
  camera is live, if a session from the last 12 hours has `ended: null` and at least one frame,
  offer "continue it" or "leave it". "Leave it" sets `ended` to the last frame's time so it
  never asks again. It never continues without the tap.
- **Readouts:** elapsed time and auto-stop count from the start of the current run.
  "Recorded" time adds up each part's own span, so the gap isn't counted.
- **Read:** `begin_part`, `part_starts`, `recorded_seconds`, `update_meta` in
  `rewnd/session.py`; `continue_recording`, `check_unfinished`, `_leave_unfinished`,
  `stop_recording` in `rewnd/ui/main_window.py`; `tests/test_continue.py`.

### 2.4 Merge sessions

Join two or more sessions into one new session.

- **Rules:** the merge **copies**. It never moves, renames or changes a source session. Frames
  are ordered by capture time and renumbered from 1; `frames.jsonl` is rewritten with the new
  numbers and the original times. The copy is built in a hidden `.merging-XXXX` folder, checked
  (frame count, every file's size, log line count), then renamed to `<earliest start>_merged`.
  A failed or cancelled merge removes only the folder it made.
- **Data:** the new `session.json` starts from the earliest session's settings and gains
  `merged_from` (name, frames, started for each source) and `parts` marking where each source
  begins. Each source's `edit` is translated into the new numbering.
- **Before merging:** a review screen with the sessions in order, totals, free space needed, and
  warnings for different frame sizes, different intervals, overlapping times, and gaps over a
  minute.
- **After merging:** asks about the originals. "Keep the originals" is the default. The other
  button is disabled for 3 seconds with a countdown, ignores Enter, and Escape means keep. On
  desktop the originals go to the Recycle Bin / Trash and are never permanently deleted. An
  original that is recording, or has gained frames since the merge, is left in place.
- **Read:** `rewnd/merge.py`, `rewnd/ui/merge_dialog.py`, `rewnd/ui/merge_select.py`,
  `tests/test_merge.py`.

### 2.5 Fixes

- A long sessions-folder path no longer pushes controls out of the side panel (1.5.0).
- A rare crash right after an export or merge finished, from a worker thread being destroyed
  while still running (1.5.1). This was a Qt problem and has no Swift equivalent, but the lesson
  carries: keep a background job alive until it has really finished.

---

## 3. Where the Apple app stands

Version 1.0.1 (build 2). `apple/README.md` describes what it does. In short: record, look,
overlays, export, library, App Store update notice. It has none of the 1.5 features.

Things it already does that help:

- **Live session in the library:** `SessionCard` shows "● REC" and disables Export and Delete
  when `recorder.session == s`.
- **Elapsed time and auto-stop** already count from `Recorder.startedAt`, the current run.
- **Hidden folders are skipped** by `SessionStore.scan` (`.skipsHiddenFiles`), so a
  `.merging-XXXX` folder won't show up as a session.
- **Unknown `session.json` keys survive.** `Session` keeps the whole JSON object and writes it
  back, so `edit`, `parts` and `merged_from` written by the desktop app are not stripped.
- **Signing:** `DEVELOPMENT_TEAM = SLDU9FB4W5` is set in the project.

Things it does not do:

- **It ignores `edit`.** `Exporter.export` and `ExportView` use `session.frames()`. A session
  trimmed on a PC exports every frame on a Mac.
- **No unfinished-session handling.** If iOS kills the app in the background mid-recording, the
  session keeps `ended: null` and nothing offers to carry on.
- **No tests.**

---

## 4. Traps in the current Apple code

Fix these as part of the work. Each one loses data if the feature is ported without it.

1. **`Recorder.stop()` deletes the session when this run captured no frames.**
   `guard let s = finished, captured > 0 else { try? s.delete() }` is right for a brand-new
   session. For a continued session it would delete hours of earlier frames if the user
   continues and stops before the first new shot. Only delete when the folder has no frames at
   all and this run created it.
2. **Two `Session` objects for one folder overwrite each other.** `saveMeta()` writes the whole
   in-memory dictionary. The recorder holds one `Session`; the library and export screens open
   another from disk. Renaming a session in the library while it records is lost when
   `Recorder.stop()` saves its own copy. Add the equivalent of the desktop `update_meta`: read
   `session.json` from disk, merge in only the keys being changed, write atomically. Use it
   everywhere a screen saves a few keys (rename, remember look/overlay/export, edit, ended).
   Also disable Rename on the live session, as desktop does.
3. **Deleting is permanent.** `Session.delete()` calls `FileManager.removeItem`. For merge:
   on macOS use `FileManager.trashItem(at:resultingItemURL:)` and leave the folder in place if
   it fails. iOS has no Trash an app can use, so removing originals there **is** permanent: say
   so plainly in the prompt ("this can't be undone") and keep the 3-second wait.

---

## 5. What to build for Apple 1.1

Suggested order. Each feature is its own commit series; one PR for the lot is fine, or one PR
per feature if that is easier to review.

### 5.1 Session groundwork (do this first)

- `Session.updateMeta(_:)` as described in trap 2.
- `Session.edit` and `keptFrames()`; `partStarts()`; `recordedSeconds()`; `lastShot()`.
- A pure-Swift port of `rewnd/edit.py`: normalise, keep test, with-start, with-end, with-cut,
  without-cut. Foundation only, no SwiftUI.
- **Add a unit test target** (`RewndTests`, XCTest) for this logic, and for merge and continue
  later. These features decide which of a user's frames survive; they need tests the way the
  desktop app has them. Port the cases from `tests/test_edit.py`, `test_continue.py` and
  `test_merge.py` that don't depend on Qt.

### 5.2 Continue a session

The most useful one on a phone, where the app gets closed constantly.

- `Recorder.continue(_ session:)`: refuse if already recording or no camera; open a fresh
  `Session`; write `ended: null`, append to `parts`, clear a trim `end`; use the session's own
  interval for this run without changing the saved preference; set `nextIndex` from the highest
  frame on disk.
- `Recorder.stop()`: for a continued session write only `ended`, and apply trap 1.
- **Library:** "Continue recording" in the card's menu, disabled while recording or with no
  camera. It switches to the record page and starts.
- **After the app was killed or crashed:** on launch, once the camera is live, find the most
  recent session with `ended: null`, at least one frame, and a last frame under 12 hours old.
  Offer "Continue it" / "Leave it". Never auto-continue.
- **iOS specifics:** the frame orientation is locked per session (`camera.lockOrientation`).
  If the phone is held differently from the earlier part, warn that the two parts will be
  different shapes. If the camera or resolution differs, warn that the video scales them to
  match.
- "Recorded" time on the card and export screen uses `recordedSeconds()`.

### 5.3 Recording status outside the record page

Joshan chose an in-app indicator over a separate window because it carries to mobile.

- In `ContentView`, between the top bar and the page, shown when `recorder.isRecording` and
  the page is not Record: state, elapsed, frame count, countdown to the next shot
  (`Recorder.progress(at:)` already has the timing), "Back to live view", "Stop".
- **Warning state:** when `CameraController.status` is not live or `recorder.warning` is set,
  say the camera dropped and stop showing a countdown.
- **iPhone:** a compact pill, since width is tight. iOS pauses the camera in the background, so
  also consider a line when the app comes back to the foreground after shots were skipped
  ("paused for 12 min while rewnd was closed").
- **Mac:** window title "rewnd · recording".
- **Not in scope:** a Live Activity or Dynamic Island. Note it as a follow-up if it looks cheap.

### 5.4 Trim and cut at export

Joshan said mobile should work differently from the desktop panel. Design it for touch:

- **Honour `edit` first.** `Exporter.export`, `Exporter.describe` and the `ExportView` preview
  use the kept frames. This alone fixes sessions edited on a PC.
- **Timeline strip** under the scrubber showing kept and removed stretches, with **drag
  handles** for the trim start and end.
- **Cut a stretch:** "Cut from here" then "Cut to here" at the scrubber position. A short list
  of cuts, each with a remove button. "Restore all frames".
- **Preview:** a removed frame is dimmed with a "removed" tag.
- **Mac:** also the keys `I`, `O`, `X` and the arrow keys.
- **Leave out on iPhone:** typing frame numbers. Optional on the Mac.
- Save the edit with `updateMeta` when exporting and when the screen closes.
- The scrubber is a 0…1 slider today (`scrub`); step it by frame so a cut lands on the frame
  shown.

### 5.5 Merge sessions

Least urgent once continue exists.

- A pure-Swift port of `rewnd/merge.py`: plan (order, totals, warnings, space needed), merge
  (copy into `.merging-XXXX`, verify, rename), translate edits. Run it off the main actor with
  progress and cancel.
- **Free space:** `volumeAvailableCapacityForImportantUsage`. The privacy manifest already
  declares the disk-space reason; check it still matches.
- **Library:** a selection mode to pick two or more sessions. The live session and empty
  sessions can't be picked.
- **Review, working, done** screens as on desktop. Default is keep the originals; the
  destructive button waits 3 seconds.
- **Removing originals:** see trap 3. Before removing, re-check that each original is not
  recording and still has the frame count that was merged.
- Exported videos in the originals are not copied. Say so, and say how many go with them.

### 5.6 Version, listing and submission

- `MARKETING_VERSION = 1.1.0`, `CURRENT_PROJECT_VERSION = 3` (higher for every upload).
- Update `apple/README.md` and `apple/AppStore/listing.md`: "What's New" text and the
  description bullets for the new features. Keep the listing free of any mention of Windows or
  Linux.
- **Do not archive, upload or submit to App Store Connect** until Joshan says so.
- New screenshots are optional. If they are remade, use the realistic generated scenes the
  current App Store set uses, never the built-in demo scene (a gradient with a yellow dot).

---

## 6. What's next for each app

**Apple app**

- **1.1.0:** everything in section 5.
- **Later, not committed:** scheduled exposure, HDR bracketing, smooth motion and deflicker
  (listed as "not ported yet" in `apple/README.md`); a Live Activity while recording.

**Desktop app**

- **Open decision:** the stopwatch overlay jumps forward across a cut or a gap. Joshan has not
  yet said whether it should skip the removed time instead. Whatever he picks applies to both
  apps.
- **Not yet tested by hand:** unplugging the camera mid-recording, and the two buttons on the
  crash prompt.
- **Ideas raised, not committed:** a system tray icon while recording; a pause feature (the
  recording bar's states were built so one can be added); Windows code signing (SignPath said
  no for now); an in-app first-run walkthrough.
- **Decided against for now:** an H.265 encoder.

---

## 7. Working rules

- **Branch:** work on `apple-1.1`, which holds this file. `CLAUDE.md` says to branch from the
  latest `origin/main` and check for overlapping work first.
- **No pushes to `main`.** Open a pull request.
- **Build and run after every feature** for My Mac and for an iPhone. The Simulator has no
  camera. The Mac mini had no webcam attached on 2 December, so Mac testing needs Continuity
  Camera or a USB webcam.
- **Match the house style:** the existing Swift is compact, with comments that say why. Copy in
  the app is plain and short.
- **Every report back to Joshan** ends with a clearly marked **Touches user data** section:
  every place the change creates, writes, moves or deletes session files, and why it can't lose
  frames. He reads that section properly and skims the rest.
- **Report what was not verified**, such as anything only compiled and not run on a device.
