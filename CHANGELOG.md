# DeviceLoomAI changelog

[Back to README](README.md) · [Download the latest release](https://github.com/SLBYaYa/DeviceLoomAI/releases/latest)

## [v0.4.5](https://github.com/SLBYaYa/DeviceLoomAI/releases/tag/v0.4.5)

- **iPad rotation** now works when a single-screen simulator reports its orientation without a display UUID. The workbench and shared preview use the same screen information to keep the frame and touch coordinates aligned.
- **USB iPhone and iPad screenshots** use device orientation when available. If another capture is in progress, DeviceLoomAI retries briefly before reporting a failure.
- **[Built-in Android devices](README.md#quick-start)** start in Low Memory mode with 1536 MB of guest RAM, reduced resolution and matching display density. Balanced and Full Performance keep native resolution, audio and cameras. Minimal requests 1280 MB for light UI checks and may stall on larger apps. Shut down a running emulator before switching modes. Installed apps and data are preserved.
- **[Issue numbers](README.md#issue-annotations-and-agent-workflow)** stay with each report on this Mac. Search by number, copy it from the inbox, or use it with an MCP agent. Shared annotations return the new number. **Deferred** keeps a report out of automatic claims. Reconnect your MCP client after updating.

## [v0.4.4](https://github.com/SLBYaYa/DeviceLoomAI/releases/tag/v0.4.4)

- **[Issues](README.md#issue-annotations-and-agent-workflow)** is available from the workbench toolbar. Update a report in place or select several in the filtered list. Batch actions skip reports claimed by an agent. Confirming deletion moves the reports and their screenshots to the Trash.
- **Agent reporting** lets Codex and other MCP clients file issues during tests with a marked screenshot. Identical reports reuse the open issue ID. Agents can track each issue through **To fix → Reproduced → Fixing → To retest → Done**. Reconnect your MCP client after upgrading.
- **iOS rotation** follows the active simulator display, including switches between opposite landscape orientations. USB previews and screenshots use the orientation reported by the device when available.
- **Android input and previews** prioritize new frames during interactions and keep touch coordinates consistent throughout a gesture. The workbench filters tiny trackpad movements that could register as taps and refreshes the device list off the main thread.

## [v0.4.3](https://github.com/SLBYaYa/DeviceLoomAI/releases/tag/v0.4.3)

- **[Share Devices](README.md#share-the-dashboard-on-a-lan)** lets teammates on a trusted LAN watch a device in their browser. The first device opens automatically. Keep the link view-only or enable guest control. Run history and artifacts stay private.
- **Take Control** hands the selected device to the next guest while the previous guest keeps watching. The Mac shows who has control and can reclaim a device or pause the share. If a live iPhone Duo stops responding during takeover, DeviceLoomAI tries to reconnect its touch service once.
- **Guest annotations** send a marked screenshot and note to the Mac’s Issue Inbox, even from a view-only link.
- **The Apple silicon download** includes the dashboard, live preview, capture runtime and simulator tools. See [Quick start](README.md#quick-start) for Xcode and Android requirements.

## [v0.4.2](https://github.com/SLBYaYa/DeviceLoomAI/releases/tag/v0.4.2)

- **iPad previews** now use a dedicated tablet frame. The clock, battery indicator, and app controls near the corners stay visible in portrait and landscape. The power button follows the device as it rotates.
- **Renamed iPads** keep their tablet frame and two-column layout when space allows, even before the first frame arrives.

## [v0.4.1](https://github.com/SLBYaYa/DeviceLoomAI/releases/tag/v0.4.1)

Open **Test** in the Mac toolbar. Select the devices you want to use and open the same page on each one.

- **Screen Inspector** captures the active screen on each device. Check portrait and landscape, or test the cover, half-open and unfolded displays. The offline report marks possible text clipping, overlap and blank screens for review.
- **Sync Control** mirrors taps, long presses, swipes, Home and rotation from one primary preview. Hinge changes go to foldables. Keyboard mirroring is opt-in. Close the test window to stop syncing.
- **AI Auto Test** turns a description into editable steps when the on-device model is available. Templates and manual steps work offline. Run across devices, inspect app performance, open screenshots for failed assertions and retry just the failures. [Test guide](docs/AI_AUTO_TEST.md)
- **Issue annotations** are one click away from the speech bubble on each device’s bottom toolbar.
- **Large screens** include the built-in Pixel Tablet and Pixel 9 Pro Fold. The three icons at the top right of a Fold or iPhone Duo card show the folded, half-open and unfolded positions. Hover over an icon for its label.

## [v0.4.0](https://github.com/SLBYaYa/DeviceLoomAI/releases/tag/v0.4.0)

- **Live performance monitoring.** Select an app on each iOS Simulator or Android device to compare CPU, memory, threads and available I/O readings. Flag repeated steps and export an offline HTML or JSON report.
- **Diagnostics.** Review rising memory, sustained CPU use, slow Android frames and available crash events. Start Capture to include device-wide request timing, repeated downloads and large responses. On-device AI can summarize the evidence, with a local rule summary when the model is unavailable.
- **Launch and media.** Measure Android startup or iOS Simulator launch command time. Optional Debug events add first screen, interactivity, playback stalls and cache hit rate.
- **Built-in Android.** Starting or selecting the built-in emulator keeps all devices in the tiled view.

## [v0.3.3](https://github.com/SLBYaYa/DeviceLoomAI/releases/tag/v0.3.3)

- **Capture connection checks.** Android runs a local request when capture connects and retries a failed check. The built-in emulator recovers an unreachable local proxy left behind by a previous session. iOS reports when traffic routing is ready and waits for the first app request.
- **Empty-list diagnostics.** The capture panel explains when it is waiting for traffic, a proxy conflict blocks a device, only TLS connections are visible, the app rejects the debug certificate, or an upstream connection fails.
- **Cross-device API comparison.** Open the comparison from request details. It pairs the closest request to the same endpoint by time, lets you select a different match, and shows HTTP status, response changes, and timing side by side.

## [v0.3.2](https://github.com/SLBYaYa/DeviceLoomAI/releases/tag/v0.3.2)

- **Android HTTPS setup in the capture panel.** The panel identifies the built-in emulator, shows when HTTPS remains encrypted, and links directly to Android certificate settings. The [setup guide](README.md#android-https-setup) covers first-time certificate trust and how to verify a new request.

## [v0.3.1](https://github.com/SLBYaYa/DeviceLoomAI/tree/v0.3.1)

- **Built-in Android HTTPS recovery.** A new capture retries HTTPS domains that previously fell back to encrypted passthrough. The workbench prepares the debug certificate in Android Downloads. HTTPS capture runs automatically when the app already trusts that certificate. [Android HTTPS setup](README.md#android-https-setup)

## [v0.3.0](https://github.com/SLBYaYa/DeviceLoomAI/tree/v0.3.0)

- **Built-in Android 16.** Start Android from the workbench or through MCP. DeviceLoomAI prepares the runtime on first use and opens the hardware-accelerated emulator in the device grid. Cold boot uses the existing data disk and avoids corrupt Quick Boot snapshots.
- **iPhone Duo folding and rotation.** Fold, half-open, and unfold the simulator from its card. The preview follows the active inner or outer screen and can turn when the foreground app holds its orientation.
- **Read-only database inspector.** Select a device and app, browse SQLite tables, and filter or page through rows. Open supported SQLCipher databases with the app's development key and the SQLCipher CLI.
- **Automatic simulator HTTPS capture.** The workbench prepares iOS debug certificates, tries new HTTPS connections automatically, and remembers domains that decrypt successfully. Android capture shows certificate or proxy issues per device. The resizable sidebar includes failure reasons and a clear-records control.
- **Updated workbench and GitHub release notices.** Translucent controls, more consistent device cards, and thinner scrollbars. The interface defaults to English and supports Simplified Chinese. An update button appears when a newer GitHub release is available.

## Earlier releases

[v0.2.0](https://github.com/SLBYaYa/DeviceLoomAI/releases/tag/v0.2.0) · [v0.1.0](https://github.com/SLBYaYa/DeviceLoomAI/releases/tag/v0.1.0)
