# Bluetooth controller support notes

## Current status

Bluetooth pairing and forgetting are implemented, but **gamepad input is not**. The Xbox One S controller paired successfully and appeared in the Bluetooth device list, but its buttons and sticks did not reach Moonlight.

The Apple TV 3 target is iOS 8.4.4. Although the build SDK contains GameController headers, the TV itself has no `GameController.framework`; do not build a solution that assumes `GCController` is available.

## What was observed on the TV

- A scan found `Xbox Wireless Controller`; one advertisement included HID UUID `1812`.
- After connecting, CoreBluetooth reported services `180A`, `180F`, and the Microsoft-specific service `00000001-5F60-4C4F-9C83-A7953298D40D`. It did **not** report the standard HID service (`1812`), HID Report Map (`2A4B`), or Input Report (`2A4D`).
- The custom service exposed characteristics `...0002` and `...0003` as read-only (properties `0x2`), and `...0004` as write-only (properties `0x8`).
- Programmatic pairing completed, but the system IOHID event tap produced no recognized gamepad button/axis events while streaming.

This suggests the Xbox One S path needs more investigation: determine whether BTServer exposes its input through another IOHID event representation, or reverse-engineer the controller-specific GATT protocol. The `xpadneo` project has useful Xbox HID descriptor and button-layout references, but its USB/Linux descriptor must not be assumed to match Apple TV's Bluetooth transport: <https://github.com/atar-axis/xpadneo>.

## Implementation paths

1. **Check the system HID path first.** On the TV, log the event type and relevant fields for all IOHID events while pressing each controller control. Verify the event source can be distinguished from keyboards/mice. If a stable button/axis representation exists, normalize it and send state changes to Moonlight.
2. **For standard BLE HOGP controllers**, connect with CoreBluetooth, inspect HID service `1812`, read Report Map `2A4B` and Report Reference descriptors `2908`, and subscribe to Input Report characteristics `2A4D`. Parse HID report IDs, bit offsets, sizes, signedness, logical ranges, buttons, axes, and hat switches. Keep the app's GATT connection alive for input only if it does not conflict with BTLEServer; otherwise use the system HID path.
3. **For Xbox One S**, first identify what `5F60…` characteristics `2` and `3` contain and how input reports are delivered. The current observed properties do not expose a standard report-notification path, so this may require a protocol-specific implementation and repeated hardware captures.

## Moonlight input and UI integration

- Send `LiSendControllerArrivalEvent` when a controller becomes usable, with an accurate supported-button mask and controller type. Send `LiSendControllerEvent` for button/trigger/stick state; send `LiSendMultiControllerEvent` to remove it. Use a consistent controller slot and active-gamepad mask.
- Gate events on an active stream, clear/release state on disconnect, and avoid synthesizing stuck buttons when a device drops.
- Map physical labels deliberately (Xbox A/B/X/Y, bumpers, triggers, stick clicks, Back/Menu, D-pad, and sticks); document any ambiguous generic HID mapping. Triggers may be analog and should not be reduced to buttons when their report provides analog values.
- Menu navigation is a separate mode: only while **not streaming**, map D-pad to existing root-view navigation, A to Select, and Back/Menu to Menu. While streaming, send controller events to the host instead of consuming them for the local UI.

## Hardware test checklist

1. Pair and reconnect the Xbox controller; capture advertisements, discovered services/characteristics, descriptors, and report/event bytes.
2. Press one control at a time (all face buttons, D-pad, shoulders, triggers, stick clicks, both stick axes) and correlate bytes/events to controls.
3. Confirm Moonlight reports controller arrival and the host receives each control; test both sticks at center and extremes, triggers at partial and full travel, and button release.
4. Disconnect/reconnect and stop/restart streaming; verify active controller state and buttons are released cleanly.
5. Verify keyboard and mouse input still work. Test local menu navigation only outside a stream.

Keep the target constraints in mind: armv7, iOS 8.4.4, manual retain/release, and limited memory. Pairing and mouse support are established; gamepad input needs a verified transport and hardware evidence before being described as supported.
