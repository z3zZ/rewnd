# rewnd for Mac, iPhone and iPad

A native SwiftUI version of rewnd, built for the App Store. It's one Xcode target that builds for both macOS and iOS/iPadOS. It isn't a port of the Python app: PySide6 can't run on iOS and won't pass Mac App Store review. The two apps share the same session folder format.

## Open and run

1. Open `apple/Rewnd.xcodeproj` in Xcode 16 or newer.
2. Select the **rewnd** target, go to **Signing & Capabilities**, and pick your team under *Team*. Xcode creates the signing certificates and profiles for `dev.rewnd.app` the first time.
3. Pick a run destination in the toolbar: **My Mac**, an iOS Simulator, or your iPhone. Then press **⌘R**.

The Simulator has no camera, so record on a real Mac or iPhone. On a Mac the app asks for camera access on first launch.

Requirements: macOS 14+, iOS/iPadOS 17+.

## What's new in 1.1

These are the features the desktop app got in 1.5. The session files they write are the same in both apps.

- **Continue a session:** *Continue recording* in a session's menu carries on into the same folder, numbered on from its last shot, at that session's own interval. If the app was closed or crashed mid-recording, the next launch offers to continue the session (within 12 hours) or leave it. It never continues by itself. On iPhone it says so when the camera is turned differently from the earlier part.
- **Recording bar:** while recording, every page but Record shows the elapsed time, the shots taken, a countdown to the next shot, *Back to live view* and *Stop*. On iPhone it's a pill. It says when the camera has dropped. On iPhone and iPad a line appears when the app comes back after shots were skipped in the background.
- **Trim and cut at export:** a strip under the scrubber shows kept and removed stretches, with a handle to drag at each end. *Start here*, *End here*, *Cut from here* then *Cut to here*, and *Restore all shots*. On the Mac: `I`, `O`, `X` and the arrow keys, and a field to type the shots to remove (`120-180, 400, 950-`). Nothing is deleted; the choice is saved as `edit` in `session.json`, and a session trimmed on the desktop app exports the same way here.
- **Merge sessions:** pick two or more sessions in the library to copy into one new session, ordered by capture time. A review screen shows the order, the space needed and anything worth knowing first (different picture sizes or intervals, overlaps, gaps). Afterwards, keeping the originals is the default. On the Mac the other choice moves them to the Trash; on iPhone and iPad it deletes them, and says that can't be undone.
- **Live Activity (iPhone and iPad):** while a recording is going, the Lock Screen and Dynamic Island show the shot count. iOS pauses the camera once rewnd leaves the screen, so what they mostly say is "Paused", for how long, and "Open rewnd to carry on". Tapping opens the app. It ends when recording stops, and a note left by a run that was killed is cleared at the next launch. It is display only: no session file is read or written for it.

Typing shot numbers is Mac only; the iPhone and iPad use the strip and buttons.

## What's in v1

- **Record:** camera picker (external webcams and Continuity Camera on Mac; back, front and ultra-wide on iPhone), shot interval, live preview rendered through the export pipeline, lock focus and exposure, exposure bias on iOS, keep-awake, auto-stop.
- **Look:** mirror, upside down, brightness, contrast, saturation, warmth, and rotate on the Mac. The video always keeps the camera's own shape.
- **iPhone:** the picture and controls turn with the phone (with a lock button to hold them), the front camera is mirrored, pinch zooms the camera, a double-tap on the picture flips between the front and back cameras (not while recording), and buttons over the picture change the shot interval and the stopwatch overlay.
- **Overlays:** stopwatch, time of day, caption and the rewnd tag, each with a position, plus size and colours.
- **Export:** H.264 MP4, fit to length or every frame, 24/30/60 fps, hold the last frame, three quality levels, up to 4K. The preview can be scrubbed and matches the output. Export runs automatically when you stop (this can be turned off). Videos are named after their shape and length, such as `rewnd_9x16_30s.mp4`; exporting again with the same settings saves `rewnd_9x16_30s_2.mp4`, then `_3`, so an earlier video is never replaced.
- **Library:** every session with a thumbnail, re-export, play, share, rename, delete (to the Trash on the Mac), Show in Finder (Mac) and Save to Photos (iOS).
- **Update notice:** checks the App Store listing at launch and links to it when a newer version is out. App Store builds aren't allowed to point to downloads anywhere else. Until the app is live the check finds nothing and stays quiet.

Not ported yet: scheduled exposure, HDR bracketing, smooth motion and deflicker.

## Where sessions live

- **macOS:** `~/Movies/rewnd/<date_time>/`, the same layout as the desktop app (`frames/frame_000001.jpg`, `frames.jsonl`, `session.json`, plus exported `.mp4`s).
- **iOS:** the app's Documents folder, which shows in the Files app under *On My iPhone › rewnd*.

## Platform notes

- **iOS pauses the camera when rewnd isn't on screen.** Keep it open while recording. Keep screen on (the default) stops auto-lock, and the frame orientation is locked for the whole session.
- **Mac sandbox:** the app has entitlements only for the camera, `~/Movies`, and outgoing network for the update check (`Config/rewnd-macOS.entitlements`).
- `Rewnd/PrivacyInfo.xcprivacy` is the privacy manifest App Store Connect requires: no tracking, no data collected, and the reasons for the settings, file-date and disk-space APIs the app calls.
- `Config/Info.plist` holds the few keys the build settings can't generate: Files app sharing and the export-compliance flag (no non-exempt encryption, so App Store Connect stops asking).

## Shipping to the App Store

1. Bump `MARKETING_VERSION` (and `CURRENT_PROJECT_VERSION` for every upload) in the **project's** build settings. The app and the `RewndLive` extension both inherit them, and App Store Connect wants the two to match.
2. Choose **Any Mac** or **Any iOS Device** as the destination, then go to **Product › Archive**.
3. In the Organizer, **Distribute App › App Store Connect › Upload**. Do this once per platform: the Mac build and the iOS build go to the same `dev.rewnd.app` record.
4. In App Store Connect, add screenshots, the privacy answers (no data collected) and the review notes, then submit.

## Layout

```
apple/
  Rewnd.xcodeproj
  Config/            Info.plist additions for the app and the extension, macOS entitlements
  RewndTests/        unit tests
  Shared/            RecordingStatus.swift, compiled into the app and the extension
  RewndLive/         the Live Activity extension (iOS only, bundle id dev.rewnd.app.live)
  Rewnd/
    RewndApp.swift   app, window, top bar, update banner
    RecordView.swift / SettingsPanel.swift
    LibraryView.swift / ExportView.swift
    CameraController.swift   AVFoundation capture, reconnects
    Recorder.swift           interval shots, live preview model
    Renderer.swift           orient → colour → frame → overlays (preview and export)
    Exporter.swift           AVAssetWriter H.264 export
    Session.swift            session folders, same format as rewnd/session.py
    Edit.swift               trim and cuts, port of rewnd/edit.py
    Merge.swift / MergeView.swift   merging sessions, port of rewnd/merge.py
    Models.swift             settings, same keys as rewnd/config.py
    UpdateChecker.swift      App Store version check
    Support.swift / Components.swift
    Assets.xcassets, Fonts/
```

## Tests

`RewndTests` is an XCTest target hosted by the app, covering the code that decides which frames survive: the edit rules, `session.json` updates, continuing, exporting kept frames, and merging.

```
xcodebuild test -project apple/Rewnd.xcodeproj -scheme rewnd -destination 'platform=macOS'
```

The app icons are generated by `python tools/apple_icons.py apple/Rewnd/Assets.xcassets/AppIcon.appiconset`.
