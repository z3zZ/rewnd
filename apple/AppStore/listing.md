# rewnd — App Store listing draft

Paste each block into the matching field in App Store Connect. The same text works for the iOS and
the Mac listing; the two places that differ are marked. Character limits are Apple's.

## App name (30 max)

```
rewnd: Timelapse Camera
```

If "rewnd" on its own is free when you create the app record, use that instead.

## Subtitle (30 max)

```
Free, private, on your device
```

## Promotional text (170 max; can be changed any time without a new review)

```
Free timelapses made entirely on your device. No account, no cloud, no ads. Point the camera, press record, and turn hours into a few seconds you can share.
```

## Description (4000 max)

```
rewnd is a free timelapse app that works entirely on your device. There is no account to make, nothing is uploaded, and there are no ads.

Point the camera at your desk, a sunset, a build or a drawing, press record, and rewnd takes a shot every few seconds. When you stop, it turns the shots into a video you can keep or share.

FREE AND LOCAL
• Free to use, with no subscription and no ads
• No account and no sign-in
• Your shots and videos stay on your device. Nothing is sent anywhere
• A camera is required. That is the only permission rewnd needs to record

RECORD
• Choose how often to shoot, from every second to every two minutes
• Pinch to zoom the camera
• Front and back cameras; the front camera shows a mirror image
• The picture follows the way you hold the phone, with a lock to keep it still
• Lock focus and exposure so the shot stops pulsing
• Keeps the screen on while you record, and can stop by itself after a set time
• On a Mac: use a webcam or your iPhone as the camera

MAKE IT YOURS
• Brightness, contrast, saturation and warmth
• A stopwatch, the time of day, your own caption and the rewnd tag, each of which you can turn off or move to any corner
• What you see while recording is what the video will look like

EXPORT
• Fit hours into 15, 30, 60 or 90 seconds, or use every shot
• 24, 30 or 60 frames per second, up to 4K
• Hold the last frame so the ending lands
• Exporting again never replaces a video you already made
• Every shot is kept, so you can export the same session again with a different look or length

YOUR LIBRARY
• Every session with a thumbnail: play, share, rename or delete
• Save a video to Photos, or find your sessions in the Files app
• On a Mac, sessions live in your Movies folder

GOOD TO KNOW
• Keep rewnd open while recording on iPhone and iPad. iOS pauses the camera when an app is in the background
• rewnd also has a free desktop version for Windows and Linux, and sessions use the same folder format
```

## Keywords (100 max, comma-separated, no spaces after commas)

```
time lapse,timelapse,hyperlapse,interval,camera,webcam,study,art,drawing,build,sunset,offline,local
```

## What's New (first version)

```
The first release of rewnd for iPhone, iPad and Mac.
```

## Category and rating

- Primary category: Photo & Video
- Age rating: 4+ (answer "None" to every content question)
- Price: Free

## App Privacy answers

- "Do you or your third-party partners collect data from this app?" → **No**
- Result shown on the listing: **Data Not Collected**

This matches `apple/Rewnd/PrivacyInfo.xcprivacy`. The only network request the app makes is the
App Store version lookup to `itunes.apple.com`, which sends no personal data.

## Required URLs

App Store Connect will not accept a submission without these two.

- **Support URL:** `https://github.com/z3zZ/rewnd` (or the issues page)
- **Privacy Policy URL:** a public page containing the policy below, for example a
  `PRIVACY.md` in the repository

### Privacy policy text

```
rewnd privacy policy

rewnd does not collect, store or share any personal data.

• Camera: rewnd uses the camera only to take the shots for your timelapse. The shots and the videos made from them are saved on your device and are never uploaded.
• Photos: rewnd adds a video to your Photos library only when you choose Save to Photos. It cannot read your library.
• Network: the only request rewnd makes is to Apple's App Store to check whether a newer version is available. It contains no personal information.
• No accounts, no analytics, no advertising and no tracking.

Deleting a session in rewnd, or deleting the app, removes its data from your device.

Questions: open an issue at https://github.com/z3zZ/rewnd/issues
```

## App Review notes

```
rewnd is a timelapse camera. It requires a camera, so please test on a physical device: the iOS Simulator has no camera and shows "No camera found".

No account or sign-in is needed, and there are no in-app purchases.

To test:
1. Open the app and allow camera access.
2. Tap the round record button. A shot is taken every 10 seconds by default; tap the "10s" button over the picture first to switch to 1s for a quicker test.
3. After a few shots, tap the button again to stop. The export screen opens and makes the video.
4. Play it, share it, or use Save to Photos (iOS).
5. The Library tab lists every session, where it can be exported again, renamed or deleted.

The app makes one network request, to itunes.apple.com, to check for a newer App Store version. Everything else stays on the device.

On iPhone the interface is portrait and the picture and controls turn with the device using the motion sensor. Recording continues only while the app is in the foreground, which the app tells the user.
```

## Screenshots

Still to make. Apple needs at least one set per platform, and they must show the app itself:

| Platform | Size (pixels) | Count |
|---|---|---|
| iPhone 6.9" | 1320 × 2868 or 1290 × 2796 | 1–10 |
| iPad 13" | 2064 × 2752 | 1–10 |
| Mac | 2880 × 1800 (or 1440 × 900, 2560 × 1600, 1280 × 800) | 1–10 |

Suggested set of five, each with one short caption above the app:

1. Record screen, mid-recording — "Hours into seconds"
2. Record screen with the buttons and overlays — "Free. Private. No account."
3. Export screen — "Fit a whole day into 30 seconds"
4. Library — "Every session, ready to export again"
5. Phone on its side — "Turn it any way you like"
