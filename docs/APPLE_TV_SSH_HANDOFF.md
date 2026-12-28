# Apple TV SSH handoff notes

These notes describe the Apple TV as used by the Moonlight/iOS project. **OrchardLinux may change the OS, login, paths, and startup process; rediscover those after boot rather than assuming the old iOS details still apply.**

## Known connection

- On the current development host, the TV is reachable with the SSH alias `tv` (historically forwarded to `127.0.0.1:9999`). Use `ssh tv '…'` and `scp tv:/remote/path ./local-copy` from this host.
- The alias and port forwarding are host-specific. If `ssh tv` fails in a different agent/container, inspect that environment's SSH config and forwarding setup; don't assume the TV is offline or hard-code a guessed address.
- Start with read-only identification commands, for example:

  ```sh
  ssh tv 'id; uname -a; cat /etc/os-release 2>/dev/null; head -30 /proc/cpuinfo; df -h; mount'
  ```

  These identify the running OS, account/privileges, CPU, free space, and mount layout before choosing tools or write locations.

## Hardware identity (before OrchardLinux)

- Apple TV 3,2 (`J33iAP`), Apple A5 / ARMv7, about 512 MB RAM.
- Previous OS: Apple TV software/iOS 8.4.4, build `12H1006`.
- These are historical facts, not proof of what is currently booted. Check `uname`, `/etc/os-release`, and `/proc` on the device after switching OS.

## Old iOS project paths — do not assume on Linux

- Moonlight logs: `/var/mobile/Media/ml_log.txt`.
- Moonlight developer command file: `/var/mobile/Media/ml_cmd.txt` (`reload`, `open`, `shot`, remote-button simulations, etc.). These commands only work when the old Moonlight appliance is running.
- Moonlight config/certificates: `/var/mobile/Media/moonlight/`.
- Appliance install: `/Applications/MoonlightTest.frappliance/`; the old deployment also used an AppleTV.app symlink and MobileSubstrate libraries.
- `/var/mobile`, BackRow, `BluetoothManager`, CoreBluetooth, `BTServer`, and MobileSubstrate instructions are all specific to the jailbroken iOS environment. They are not OrchardLinux paths/APIs.

## Safe operating habits

- Begin with read-only checks (`id`, `uname`, `df`, `mount`, directory listings, service status). Confirm the active filesystem and writable locations before copying files.
- The old root partition was small; Moonlight state was kept under `/var/mobile/Media` rather than the root filesystem. OrchardLinux may have a different partition scheme, so inspect it instead of reusing those paths.
- Do not run the old `make deploy`, reload command, jailbreak/substrate commands, or any iOS-specific startup edits against OrchardLinux.
- Ask before rebooting, changing bootloader/partition state, remounting filesystems, or writing outside an established data partition. Prefer reversible changes and keep a recovery path.
- For large transfers, verify the destination and available space first. The old app deployment used a tar stream over SSH because it needed to replace an iOS app bundle/symlink; that deployment command is not a generic Linux installer.
- For anything visible or audible on the TV, request a human check on the actual display/speakers. Old screenshots could not capture the Apple TV hardware video layer.

## Useful project context

The Moonlight source tree in this workspace targets armv7/iOS 8.4 and uses manual retain/release. Its build/deploy workflow and private Bluetooth techniques do not apply to an OrchardLinux project, but the hardware identity and historical SSH alias may help orient the new agent.
