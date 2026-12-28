# DISCLAIMER
I did **not** make this. Not one bit of it is my code. This is a slop project.

---

# Moonlight for Apple TV 3 — test release

This is a **jailbreak-only test build**, not an App Store app. It targets Apple TV 3,2 (`J33iAP`) on Apple TV software/iOS 8.4.4 (12H1006). Other Apple TV models and firmware versions are untested.

## Info

* Bluetooth keyboard and mouse pairing (in the app)
* Game controllers **don't work** (see docs/CONTROLLER_SUPPORT.md if you want to help)
* h264 hardware decoding only
* Pairing with hostname/IP and code

### Requirements and effects

- The Apple TV must be jailbroken, reachable over SSH as `root`, and have MobileSubstrate installed. The target must have `/Applications/AppleTV.app/Appliances` and `/Library/MobileSubstrate/DynamicLibraries`.
- Exit Moonlight before installing/upgrading. The installer replaces `/Applications/MoonlightTest.frappliance`, creates its AppleTV appliance symlink, and installs `atvblefix.dylib` plus its filter plist under `/Library/MobileSubstrate/DynamicLibraries`.
- Reboot the Apple TV after installation so BTServer loads the BLE scanning fix, then open Moonlight from the Apple TV menu.
- The app stores its host, client identity, and pinned server certificate in `/var/mobile/Media/moonlight/`. Pair it with a compatible GameStream/Sunshine host from the UI.

The installer does not jailbreak the device, change its firmware, configure SSH, or reboot automatically. Review `install.sh` before running it: it writes to `/Applications` and `/Library` on the Apple TV.

## Install a published release

On a Mac or Linux host with `curl`, `ssh`, `scp`, and `tar`:

```sh
curl -fLO https://raw.githubusercontent.com/LeoMerlino/ai-moonlight-appletv-3/main/install.sh
chmod +x install.sh
./install.sh root@APPLE_TV_IP
```

## Usage

1. Run the app and connect to the computer running sunshine
2. Pair with keyboard and mouse (or don't) using the bluetooth devices option
3. Start streaming
4. Exit the stream by holding menu for 3s or pressing Ctrl + Alt + Shift + Q

## Jailbreak compatibility

The app is independent of the jailbreak tool. The original [Blackb0x](https://github.com/NSSpiral/Blackb0x) lists Apple TV 3,2 on 8.4.x as supported, so it should work if the resulting TV is on the target firmware and has working root SSH and MobileSubstrate. **Blackb0x-- is not required.** The installer checks for the expected system paths, but it does not install or repair SSH or MobileSubstrate; install those first if the jailbreak did not provide them. Only Apple TV 3,2 on 8.4.4 has been tested with this app.

## Build a release package yourself

The build host needs the project's ARMv7 iOS toolchain, patched iOS 9.3 SDK, `ldid`, and the vendored dependency artifacts. In particular, the Makefile expects the Theos toolchain and SDK under `~/theos`.

```sh
git clone --recurse-submodules https://github.com/LeoMerlino/ai-moonlight-appletv-3.git
cd ai-moonlight-appletv-3
make release
```

This creates `build/release/moonlight-appletv3.tar.gz`. Set `RELEASE_VERSION=x.y.z` to change the embedded version string. `make deploy` is the developer shortcut for the configured SSH alias `tv`; use `install.sh` for a basic external install.

Contributor setup, the TV development helper, and the experimental network relay are documented in [docs/DEVELOPMENT.md](docs/DEVELOPMENT.md).

## Known limitations

- This is an Apple TV 3 / iOS 8 backport and uses private BackRow, Bluetooth, and IOKit APIs.
- Mouse and keyboard input are supported through the Apple TV HID system. Bluetooth gamepad pairing works, but gamepad input is not implemented.
- A compatible jailbreak and MobileSubstrate are required; installing the app does not install or configure those prerequisites.
