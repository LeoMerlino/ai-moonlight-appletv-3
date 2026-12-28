# Development guide

Moonlight for Apple TV 3 targets Apple TV 3,2 (`J33iAP`) on iOS 8.4.4. It
uses private BackRow/Bluetooth APIs and manual retain/release Objective-C.
Most contributors can work on the UI, protocol, or build without changing the
device-specific Bluetooth tweak.

## Build requirements

- Linux build host (the current Makefile paths and toolchain are Linux-oriented)
- Theos armv7 iOS clang toolchain and patched iOS 9.3 SDK under `~/theos`
- `ldid`, `make`, `tar`, Python 3; `ssh`/`scp` for device work
- Project submodules and vendored dependency artifacts

Clone with submodules and build:

```sh
git clone --recurse-submodules https://github.com/LeoMerlino/ai-moonlight-appletv-3.git
cd ai-moonlight-appletv-3
make
make release
```

`make` builds `build/MoonlightTest.frappliance`. `make release` also builds the
BTServer BLE-discovery tweak and packages the installer and documentation at
`build/release/moonlight-appletv3.tar.gz`. `make clean` removes `build/`.

The Makefile defaults to the SSH alias `tv`. To use another target:

```sh
make deploy TV_SSH_TARGET=root@APPLE_TV_IP
```

Deployment replaces the app bundle under `/Applications`; quit Moonlight first.
The installer in the repository is for end users and also installs the
MobileSubstrate BLE fix. Reboot after installing that fix so BTServer loads it.

## TV development helper

`tools/tv-dev.sh` wraps the project’s SSH developer hooks and reduces repetitive
commands. It uses `tv` by default; pass `--tv` or set `TV_SSH_TARGET`:

```sh
tools/tv-dev.sh --tv root@APPLE_TV_IP check
tools/tv-dev.sh --tv root@APPLE_TV_IP deploy
tools/tv-dev.sh --tv root@APPLE_TV_IP reload
tools/tv-dev.sh --tv root@APPLE_TV_IP cmd open
tools/tv-dev.sh --tv root@APPLE_TV_IP logs 120
tools/tv-dev.sh --tv root@APPLE_TV_IP shot build/tv-shot.png
```

`check` verifies root SSH and the expected Apple TV/MobileSubstrate paths.
`cmd` accepts only the commands listed in `tools/tv-dev.sh`; the app polls
`/var/mobile/Media/ml_cmd.txt`. Logs are written to
`/var/mobile/Media/ml_log.txt`.

The screenshot command captures the BackRow/UI layer from
`/var/mobile/Media/ml_shot.png`. It **cannot capture the hardware video layer**,
so use the physical TV to verify streamed video, visual layout, and audio.

## Network test relay (advanced/experimental)

The pair `tools/udpbridge.c` and `tools/ml_udp_bridge.py` was used for streaming
tests when the ATV3 client needed to reach Sunshine's local UDP ports through
an SSH reverse tunnel. It is not required for ordinary Moonlight use and should
not be left running as a service.

Build the Apple TV armv7 helper:

```sh
make udpbridge
scp build/udpbridge root@APPLE_TV_IP:/var/mobile/Media/udpbridge
```

On the host running Sunshine, start the Python bridge. It binds only to
127.0.0.1 TCP ports 57998-58000 and forwards to 127.0.0.1 UDP ports
47998-48000:

```sh
python3 tools/ml_udp_bridge.py
```

In another host terminal, create remote forwards to that host-local bridge:

```sh
ssh -N \
  -R 57998:127.0.0.1:57998 \
  -R 57999:127.0.0.1:57999 \
  -R 58000:127.0.0.1:58000 \
  root@APPLE_TV_IP
```

In a separate SSH session, run the helper on the TV:

```sh
ssh root@APPLE_TV_IP /var/mobile/Media/udpbridge
```

Stop each process with Ctrl-C. The relay uses a simple length-prefixed TCP
framing protocol between the two helpers; it is a development workaround, not
a secure or general-purpose tunnel.

## BLE and historical probes

- `tools/atvblefix.m` is the source for the release’s MobileSubstrate tweak. Its
  BTServer filter is `resources/atvblefix.plist`; `make release` builds and
  packages it.
- `tools/aslprobe.m`, `bksprobe.m`, `bleprobe.m`, `cbprobe.m`, and
  `MLBluetoothTweak.m` are historical diagnostics for Apple TV Bluetooth
  internals. They are not part of the app/release build and should not be
  installed as production tweaks. Treat private API findings as firmware-specific.

## Tests and contribution notes

There is no automated Apple TV simulator or hardware test suite. Before a
change, build with `make`; for deployable changes also run `make release` and
`sh -n install.sh`. Test on Apple TV 3,2 where possible, inspect
`/var/mobile/Media/ml_log.txt`, and describe hardware-only checks in the PR.
Avoid committing generated `build/` output or device-specific logs.

Keep changes compatible with the project’s constraints:

- armv7 and iOS 8.4.4; avoid APIs introduced after the target OS
- manual retain/release (`-fno-objc-arc`)
- no private keys, pairing certificates, or host-specific credentials
- visual, streaming, and audio results need human confirmation on the TV
