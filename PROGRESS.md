# Moonlight ATV3 backport — progress

## 2026-12-24 — working Moonlight client on AppleTV3,2 (iOS 8.4.4)

The hardware H.264 probe has been extended into a full Moonlight GameStream
client using modern `moonlight-common-c`, with pairing, app list/launch/resume,
720p60 / 1080p30 hardware video decode, stereo Opus/AudioQueue output, and
IR-remote keyboard input.

### Target

- AppleTV3,2 (`J33iAP`), iOS 8.4.4 (12H1006), armv7, 1 CPU, 512 MB RAM.
- 100 Mbps Ethernet, hardware H.264 decoder up to level 4.1.
- UI framebuffer 1920x1080.
- BackRow `.frappliance` loaded by beigelist; installed as
  `/Applications/MoonlightTest.frappliance` and symlinked into
  `/Applications/AppleTV.app/Appliances/`.

### Client layout

- `src/MLAppliance.m` — BackRow appliance/controller registration and
  category/controller event routing.
- `src/MLLegacyNav.m` — auto-opens the Moonlight category entry on Apple TV
  8.4 and returns to the Apple TV menu when the app exits.
- `src/MLRootView.m` — main menu UI (4x3 tile grid, status, pairing PIN
  overlay), on-screen host keyboard and settings overlays, remote keyboard /
  mouse input modes while streaming, clean disconnect on Menu.
- `src/MLInput.m` — optional IOHID event-system capture for Bluetooth
  keyboards/mice (private IOKit API resolved via `dlsym`), translating USB HID
  usages to Windows VK codes and mouse deltas/buttons/scroll.
- `src/MLBleMouse.m` / `src/MLBleMouse.h` — BLE pairing manager for the
  in-app "Pair Mouse" overlay: scans while the overlay is open, shows
  named/HID-advertising BLE peripherals, connects, and pairs through the
  private `CBPairingAgent` API (the app carries
  `com.apple.BTServer.programmaticPairing`).
- `src/MLClient.m` — config/identity, HTTP/HTTPS discovery, pairing state
  machine, app list, launch/resume/cancel, streaming worker queue, callbacks.
- `src/MLHttp.m` — minimal HTTP/HTTPS client over POSIX sockets + static
  OpenSSL 1.1.1w, mTLS client cert/key, exact leaf-certificate pinning
  (`SSL_VERIFY_PEER` custom callback), content-length and chunked decoding.
- `src/MLXml.m` — small XML parsing helpers for serverinfo/applist/status.
- `src/MLVideoRenderer.m` — `AVSampleBufferDisplayLayer` renderer with
  direct-submit callback, Annex-B -> AVCC conversion, SPS/PPS/VPS handling,
  `CMVideoFormatDescription`, layer reinit on failure, and stats logging.
- `src/MLAudioRenderer.m` — `AudioQueue` stereo renderer with Opus
  multistream decoder, ring buffer, priming headroom, and stats logging.
- `src/MLDevHooks.m` — dev commands read from
  `/var/mobile/Media/ml_cmd.txt`: `open`, `reload`, `shot`, `select`/`pair`,
  `up`, `down`, `left`, `right`, `forward`, `rewind`, `play`, `refresh`,
  `stop`/`menu`. `open` is ignored if a controller is already active.
- `src/MLLog.m` — thread-safe logging to `/var/mobile/Media/ml_log.txt`.
- `Makefile` — builds `build/MoonlightTest.frappliance` and deploys by
  streaming a tar over SSH to avoid rewriting in place (iOS caches executable
  signatures).

### Vendored dependencies / build notes

- `third_party/moonlight-common-c` at `b926036` with enet (`dc2b340`) and
  nanors (`5c1685d`), modern Sunshine/GFE protocol support.
- Static armv7 OpenSSL 1.1.1w, expat 2.5.0, and thin armv7 Opus.
- Theos iOS 9.3 patched SDK + armv7 clang toolchain, `ldid -S`.
- `third_party/out/libSystem_missing.tbd` re-exports libc symbols missing from
  the iOS 9.3 stub; it is appended to `STATIC_LIBS` (and needed when linking
  standalone armv7 tools such as `udpbridge`).
- Source is non-ARC (`-fno-objc-arc`); cached objects stored in ivars/globals
  are explicitly retained.

### Configuration / persistent state

Stored under `/var/mobile/Media/moonlight/` on the TV:

- `config.txt` — host, width, height, fps, bitrate, optional default app.
  Defaults: `1280x720@60`, `15000` kbps.
- `client_cert.pem`, `client_key.pem` — RSA-2048 client identity generated on
  first run (mode 0600).
- `server_cert.pem` — host server certificate pinned after successful pairing
  (mode 0600). Persists across app/device restarts.

Dev logs/control: `/var/mobile/Media/ml_log.txt`,
`/var/mobile/Media/ml_cmd.txt`, screenshot `/var/mobile/Media/ml_shot.png`.

### Protocol choices

- Pairing uses `LiAllocatePairingContext` / `LiNextPairingStep` /
  `LiGeneratePairingPin` on the serial worker queue, with blocking
  `getservercert` requests given a 60 s timeout. The PIN is shown in a TV
  overlay; pressing Menu during pairing cancels it. The server certificate
  from the pairing transport is saved/pinned only after `LI_PS_OK`.
- Subsequent HTTPS requests (`/serverinfo`, `/applist`, `/launch`, `/resume`,
  `/cancel`) use mTLS with the generated client cert/key and exact pinned
  server cert.
- `STREAM_CONFIGURATION.encryptionFlags = ENCFLG_NONE` so the A5 does not need
  software AES video decryption; remote input encryption remains enabled via
  `remoteInputAesKey`/IV from the launch response.
- Video uses `AVSampleBufferDisplayLayer` with `CAPABILITY_DIRECT_SUBMIT` and
  reference-frame invalidation; enqueue and teardown happen on the main thread.
- Audio uses `AudioQueue` + Opus multistream decoder at 48 kHz stereo
  (240 samples/frame = 5 ms), with a 128-frame ring buffer and 12-frame
  priming headroom to reduce jitter underruns.

### Verified end-to-end

Test harness: Sunshine v2026.914.233613 on the host VM (Debian 13, X11
capture `:0`, software libx264 ultrafast/zerolatency, PulseAudio
`virtual_speaker` with 440 Hz tone and `TestPattern` window), reached from the
TV through SSH reverse TCP forwards plus a UDP-over-TCP relay
(`tools/udpbridge.c` on TV, `tools/ml_udp_bridge.py` on host) for ports
47998/47999/48000. All validation below was driven by dev commands through the
same remote-action pipeline as the physical remote.

- **Pairing**: real Sunshine pairing completed with PIN submitted through
  `https://127.0.0.1:47990/api/pin`; server cert pinned (1038 bytes), then
  `serverinfo ... pair=1`, `applist: 3 apps` over pinned mTLS. Pairing/certs
  persisted across app restarts and `killall AppleTV`.
- **720p60 stream** (`/resume` and `/launch`):
  `decoder configured 1280x720 H.264`, ~59-60 fps submitted/enqueued, video
  `status=1`, `notReady=0`, `dropped=0`, `corrupted=0`; audio 48 kHz stereo
  `running=1`, `errors=0`, steady decode ~200 packets/s.
- **1080p30 stream** (`/launch` with `mode=1920x1080x30`):
  `decoder configured 1920x1080 H.264`, ~30 fps (59 frames/2 s), video
  `status=1`, `notReady=0`, `dropped=0`, `corrupted=0`; audio running clean.
- **Clean disconnect**: Menu during stream calls `LiStopConnection`; mcc stops
  all streams (`LiStopConnection complete`), Sunshine logs
  `CLIENT DISCONNECTED`, UI returns to the app list with `Disconnected`.
- **Reconnect/resume**: killing/reopening the app while Sunshine reports
  `state=SUNSHINE_SERVER_BUSY current=<appid>` logs
  `stream: /resume appid=... resume=1` and reconnects (`tokenValid=1`).
- **Input**: while streaming, remote actions delivered to a host xterm:
  arrows -> `ESC[D/C/A/B`, forward/rewind -> `ESC[6~`/`ESC[5~`, play -> space,
  select -> newline. Menu/Exit when not streaming pops the controller and
  exits to the Apple TV menu.
- **UI**: `ml_shot.png` rendered via `BRWindow rootLayer` (vertically flipped
  in capture; flip with ffmpeg) shows the menu/PIN overlay correctly. The
  hardware video layer is not included in `renderInContext:` screenshots.
- **Audio note**: over the TCP UDP-relay test path, host/network startup
  stalls can cause a transient burst of underruns/full drops in the first
  ~10 s; after that counts stay flat and decode remains error-free. On a
  direct LAN/UDP connection this should be substantially smoother.

### Added 2026-12-27 — host switching, settings, input

- **Host switching**: the "Change Host" tile opens a remote-navigable
  on-screen keyboard (digits, lowercase a-z, `.`, `-`, Del, Clear, Cancel,
  Save). Save calls `setHost:`, updates `config.txt`, clears the pinned server
  cert/pair state, and refreshes. Single-label hostnames without `.` or `:`
  automatically get `.local` appended (`ml_normalize_host`), and `MLHttp`
  retries bare hostnames with `.local`.
- **Settings overlay**: rows for Host, Resolution (720p/1080p), Frame Rate
  (30/60), Bitrate (5/10/15/20 Mbps), Done; writes immediately to `config.txt`;
  1080p clamps/forces 30 fps.
- **Streaming input**: Menu still disconnects. `Select` tap sends Enter in
  keyboard mode; holding `Select` >= 0.65 s toggles mouse mode (also action 22
  hold if delivered). In mouse mode arrows move the host cursor (tap or
  continuous hold), `Select` left-clicks, `Play` right-clicks, Forward/Rewind
  scroll up/down. `Select` tap in keyboard mode still sends Enter.
- **Mouse/keyboard APIs**: `MLClient` wraps `LiSendMouseMoveEvent`,
  `LiSendMouseButtonEvent`, `LiSendScrollEvent`; `MLInput` registers an
  `IOHIDEventSystemClient` event callback on the main run loop to capture
  Bluetooth HID keyboard (usage page 0x07 -> Windows VK/modifiers) and mouse
  (relative X/Y, buttons, scroll) whenever a device is connected.
- **Bluetooth mouse note**: Apple TV 3 officially supports Bluetooth
  keyboards, not mice, but the underlying stack is more capable than that.
  The paired Keychron K5 Pro was accepted with `ServiceHID = Supported` and a
  HID descriptor that includes a standard mouse collection (report ID 0x0b:
  5 buttons, relative X/Y, wheel), and while streaming the TV delivered a
  real `kIOHIDEventTypeMouse` event to our `IOHIDEventSystemClient` callback.
  `IOHIDEventGetFloatValue` is present in the shared cache, and MLInput now
  logs the first few mouse/button/scroll events for verification plus fixes
  right/middle button mapping and ignores duplicate key-down/repeat events.
  If Settings pairs a pure mouse it should work directly with Moonlight; if
  the pairing picker filters mice out, a small pairing-filter tweak/hook is
  the next step rather than a new HID stack.

### Added 2026-12-28 — BLE mouse pairing, scroll fix, remote exit gesture

- **BLE HID pairing**: Razer Basilisk X HyperSpeed paired through the app's
  programmatic `CBPairingAgent` (`pairPeer:` + auto-accepted Just Works
  request); `BTLEServer` then created the HID service and the mouse worked
  for movement, clicks, middle/back buttons, and scrolling. Scrolling needed
  the integer-field fallback in `MLInput.m` because iOS 8 BLE wheel ticks
  arrive in integer field `0x60001` while `IOHIDEventGetFloatValue` returns 0.
- **TV-side BLE discovery fix**: `/Library/MobileSubstrate/DynamicLibraries/atvblefix.dylib`
  (source under `tmp/atvblefix.m`)
  hooks `BTServer`'s `translateApplicationState:` to map BKS state 16 -> 0x10,
  which enables LE scanning on iOS 8.4. It logs to
  `/var/mobile/Media/blefix.log` and must stay installed on the TV for the
  app's `CBCentralManager` scan to receive advertisements.
- **In-app Bluetooth device UI**: the main grid has a `Bluetooth Devices` tile that opens
  the Bluetooth device overlay. Up/Down selects a row, Select pairs/connects,
  Play rescans, Menu returns, and Left twice (within five seconds) confirms Forget.
  Forget uses the TV's `BluetoothManager unpairDevice:` API for classic devices
  and `CBPairingAgent unpairPeer:` for BLE. BLE Forget is hardware-verified: the
  Xbox controller was successfully unpaired; classic Forget still needs testing.
  The list includes named/classic HID devices, BLE HID devices, bonded BLE devices
  that are currently connected, and paired classic devices.
- **BLE mouse pairing**: the Razer Basilisk X HyperSpeed is bonded and its mouse
  movement/clicks/scroll reach the stream through the system HID path. The connected
  HID seeding query requests service `1812`, so the bonded Basilisk remains listed
  after it stops advertising. Background scanning is off when the overlay closes.
- **Classic Bluetooth pairing**: `MLClassicBt` loads the private `BluetoothManager`
  at runtime and handles BR/EDR discovery, pairing, SSP confirmation, and PIN
  submission. The Keychron K5 Pro and an older Apple mouse (`karentowns’s mouse`)
  appear in the list; the Apple mouse successfully paired after fixing its row to
  retain the device Bluetooth address. Avoid the legacy `pair` dev command: it
  means Select and can launch the selected streaming app.
- **Gamepad input (not working yet)**: the TV does not contain
  `GameController.framework`, and the experimental system IOHID button/axis path
  produced no controller events for the Xbox One S. Its BLE connection exposes a
  Microsoft-specific GATT service rather than a standard HID Report Map/Input
  Report characteristic. Supporting it would require reverse-engineering that
  protocol or a usable system HID event source. Menu navigation via controller is
  therefore also blocked; it should be straightforward only after button events
  are available.
- **Remote streaming input / exit**: while streaming, all Apple TV remote
  actions are consumed and ignored except **hold Menu for 3 seconds**, which
  disconnects cleanly. Physical remote Menu presses arrive as action 1 and/or
  MenuHold action 2 (no release events); the timer starts on either and is
  guarded against keyboard Escape being translated into a Menu action.
  Menu + Play/Pause was rejected because it triggered an Apple TV reboot.
  Keyboard hotkey Ctrl/Cmd+Alt+Q also disconnects.
- **Still useful to verify on hardware**: pairing a second, previously
  unpaired BLE mouse through the new overlay; movement/clicks/scroll in the
  stream; normal remote tap vs 3 s Menu hold; and keyboard Escape hold.

### Known limitations / next ideas

- Native mouse/keyboard capture depends on Apple TV 3 Bluetooth HID support
  and pairing a device; only IR remote keys are guaranteed out of the box.
  Network virtual gamepad (`LiSendControllerEvent`) is not wired yet, though
  standard BLE HID gamepads are the next plausible extension using the same
  pairing agent + IOHID/GATT report path.
- No on-screen full keyboard overlay for text entry while streaming; use a
  Bluetooth keyboard or the host's on-screen keyboard via mouse mode.
- In-app Bluetooth pairing covers BLE peripherals that advertise a name or
  HID service `1812`; classic-Bluetooth-only mice are not handled by the
  CoreBluetooth path. Proprietary LE gamepads/mice that require vendor init
  or passkey entry beyond Just Works may still not pair.
- H.264 only (A5 has no HEVC hardware decode); no adaptive bitrate/quality
  switching; no audio surround modes beyond stereo.
- Pairing cancellation hides the overlay and invalidates the pending worker
  result, but the in-flight blocking HTTP request (max 60 s) still occupies
  the serial worker until it completes/times out.
- Audio prebuffer adds ~60 ms latency to reduce jitter underruns; visual
  A/V sync and real TV speaker output are still worth confirming on hardware.
- The TCP UDP-relay harness is only for this test VM; it is not part of the
  client and should not be needed when the TV and host share a reachable LAN.
- Home screen default apps/banner are hidden because the TV's DNS resolver
  (`194.168.0.60`) times out; store-dependent appliances (Movies/TV Shows/
  Music have `FRHideIfNoCategories=true`) have no categories offline. Not
  caused by the Moonlight frappliance. Fix DNS (e.g. 8.8.8.8) to restore.
