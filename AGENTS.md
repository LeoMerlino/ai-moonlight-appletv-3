# Agent notes for this repo

## Ask the user to verify visual things

**A human with eyes on the TV is available.** When a change affects anything
visible on screen (video output, menu layout, overlays, colors, alignment),
build, deploy, and then **ask the user to confirm on the actual TV** instead of
relying only on `ml_shot.png` screenshots:

- Screenshots (`/var/mobile/Media/ml_shot.png`, rendered via
  `BRWindow rootLayer` + ffmpeg `vflip`) **cannot capture the hardware video
  layer** — streamed video never appears in them.
- Pixel-color analysis of screenshots works for UI overlays, but the user
  gives a much faster and more reliable verdict.
- Audio can only be verified by the user (listening to the TV).

So: for video/audio/visual confirmation, send a short "please check the TV
now: X, Y, Z" message rather than trying to verify it programmatically.

## Working conventions in this project

- Target: AppleTV3,2 (armv7, iOS 8.4.4). Manual retain/release (MRR,
  `-fno-objc-arc`); ivars holding autoreleased objects must be retained.
- Build with `make`; deploy with `make deploy` (streams a tar over SSH —
  never overwrite the deployed binary in place; iOS caches code signatures).
- Restart the app on the TV with the dev command file:
  `ssh tv 'echo reload > /var/mobile/Media/ml_cmd.txt'` exits the process and
  Apple TV relaunches it; `open` pushes the controller,
  `select`/`up`/`down`/`left`/`right`/`play`/`menu`/`shot` etc. simulate
  remote presses.
- Logs live at `/var/mobile/Media/ml_log.txt` on the TV.
- Config/state: `/var/mobile/Media/moonlight/` (config.txt, client cert/key,
  pinned server cert).
- Sunshine host pairing PINs are approved through the authenticated web API
  (`/api/pin`, Basic auth) — ask the user for the PIN shown on the TV when a
  pairing test is needed.
