# Mac App Store: what the App Sandbox changes

The Mac App Store accepts only apps that use the App Sandbox. The Mac app does not use the sandbox now. This file lists the entitlements that the app needs and the features that stop under the sandbox. Nothing in the code is changed yet.

The direct download (the notarized DMG, `scripts/make-dmg.sh`) does not use the sandbox. All features stay in that version.

## Entitlements for the App Store build

| Entitlement | Why |
|---|---|
| `com.apple.security.app-sandbox` | Required by the Mac App Store. |
| `com.apple.security.network.server` | The iPhone link listens on port 8765 on the Tailscale address. |
| `com.apple.security.network.client` | The self-check of the link, model downloads, online transcription and summary providers. |
| `com.apple.security.device.bluetooth` | The Bluetooth link to the Pendant. |
| `com.apple.security.device.audio-input` | Mac recording with the microphone. |
| `com.apple.security.personal-information.calendars` | Calendar and Reminders. |
| `com.apple.security.files.user-selected.read-write` | Export (save panel) and import (open panel). |

The helper `whisper-cli` in `Resources` must have its own signature with only `com.apple.security.app-sandbox` and `com.apple.security.inherit`.

The app does not use USB. It has no IOKit or serial code. It connects to the Pendant only through Bluetooth. Thus the App Store build needs no USB entitlement.

## What works without a change

- The iPhone link server. It uses plain sockets and `getifaddrs`. Both work in the sandbox with the two network entitlements.
- Bluetooth, the microphone, ScreenCaptureKit system audio, Calendar and Reminders, the login item (`SMAppService.mainApp`), the Keychain.
- whisper.cpp and Core ML. The models go into the app container.
- `/usr/bin/unzip` for the Core ML encoder. A sandboxed app can start system tools. The tool gets the same sandbox. A later change can use Foundation for this.

## What stops under the sandbox

1. **The library moves.** A sandboxed app sees `~/Library/Containers/capital.sureka.pendant/Data/Library/Application Support/Pendant`, not `~/Library/Application Support/Pendant`. A person who used the direct download sees an empty library in the App Store version. A fix: an "Open existing library" button that uses the open panel and keeps a security-scoped bookmark. A temporary-exception entitlement for the old path is possible, but App Review usually refuses it.
2. **Claude Code and Codex summaries stop.** The sandbox does not let the app start programs outside its bundle, such as `/opt/homebrew/bin/claude`. These programs also need files in the home folder. The App Store build must hide these two providers. Apple Intelligence and the HTTP providers (OpenAI-compatible and local endpoints) still work.
3. **The `lesslimitless` command and its Claude Code skill stop.** They read the library at the old path. A command started from Terminal is not in the app container. The App Store build must leave the command out.
4. **`LESSLIMITLESS_LIBRARY` has no effect.** The sandbox blocks folders that the person did not choose.
5. **The tool-path pickers in Settings** (for Claude and Codex) have no use. Hide them with item 2.

## Changes needed for the App Store build

- A second entitlements file with the table above.
- A compile condition (for example `APP_STORE`) that hides items 2, 3 and 5, and adds the library button of item 1.
- `build-macos.sh --app-store`: sign with "Apple Distribution", embed the Mac App Store provisioning profile, sign `whisper-cli` with the inherit entitlements, and make a `.pkg` with `productbuild` and the "Mac Installer Distribution" certificate.
- Upload with `xcrun altool --upload-package` or Transporter.

## Risks for the live Mac during the trip

- Do not install the App Store version on this Mac. It has the same bundle ID. It would also listen on port 8765 and connect to the Pendant. Two apps would then compete for the iPhone link and the Pendant.
- Test the App Store build only in a separate macOS user or on another Mac, after the trip.
