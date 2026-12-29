# DeviceLoomAI

<img src="assets/DeviceLoomAI.png" width="96" height="96" alt="DeviceLoomAI app icon">

DeviceLoomAI is a macOS workbench for mobile development, debugging, and testing. Operate iOS and Android simulators side by side, preview paired USB iPhones, and inspect the network requests each simulator makes as you reproduce an issue.

When the same screen behaves differently on iOS and Android, compare requests, responses, and timing in one window. Mark a UI issue directly on the device preview and share its location, description, screenshot, and related requests with a developer or an AI agent. Verify fixes with native Swift hot refresh or rerun the same regression test across devices.

![DeviceLoomAI showing an iPhone 17, iPhone Duo, iPad Pro, Android 16 phone, Pixel Tablet, and Pixel 9 Pro Fold alongside live CPU, memory, and thread charts](docs/screenshots/workspace-dark.png)

[Download the latest release for macOS on Apple silicon](https://github.com/SLBYaYa/DeviceLoomAI/releases/latest) · [Version history](CHANGELOG.md)

## What's new in [v0.4.5](CHANGELOG.md)

- **iPad rotation** keeps the picture, frame and taps aligned in the workbench and shared previews, including on iOS 17.2 and 26.5 simulators.
- **[Android startup modes](#quick-start)** default to Low Memory on built-in phones, tablets and foldables. Choose Balanced or Full Performance for native resolution, audio and cameras. Minimal is experimental.
- **[Issue numbers](#issue-annotations-and-agent-workflow)** let you ask an agent to look up or update a report by number. Set an issue to **Deferred** to keep it out of automatic claims.

## Features

### Multi-device control

- Use touch gestures and the Mac keyboard to operate iOS and Android simulators side by side. Install apps, take screenshots, record the screen, rotate devices, and return to the home screen. Reorder cards, resize the grid, focus on one device, open a floating window, or pause a preview. The translucent interface supports light, dark, and system appearance.
- Preview and control Android phones over USB after authorizing USB debugging. Preview paired iPhones and iPads over USB and take screenshots through Xcode. Switch between the inner and outer displays and folding postures on the iPhone Duo simulator. Appium can connect physical devices and mobile browsers for testing. [Device setup](docs/DEVICES.md)
- Choose **Start Device → Android Emulators → Built-in Pixel Tablet** to launch the Android tablet. The tablet, Android 16 phone, and Pixel 9 Pro Fold share one Android runtime and keep separate apps and data. DeviceLoomAI reuses compatible SDK components or downloads them on first use. [Device setup](docs/DEVICES.md)
- iPad simulators require Xcode and an installed iOS Simulator runtime. Launch an existing iPad from **Start Device → Standard Boot → iOS**. With SimSlim installed, choose **Start Device → Create iOS Simulator…** and select a runtime and an iPad model to create one.
- Use the card’s top-right controls or **Device Actions (•••) → Fold Posture** to switch between closed, half-open, and open. In the grid, tablets and unfolded devices use two phone columns when space allows. Folding a Pixel 9 Pro Fold or iPhone Duo to its cover display returns it to one column. Screenshots follow the active display.
- An MCP agent can call `start_managed_android` with `profile` set to `phone` (default), `tablet`, or `fold` and `mode` set to `low-memory` (default), `balanced`, `performance`, or `minimal` (experimental). After claiming the returned device ID, call `set_fold_posture` with `closed`, `half-open`, or `open` to test layout changes.
- Launch iOS simulators with SimSlim or use avdslim for low-memory Android launches and background resource reduction. Inspect memory usage and restore defaults on both platforms. Measured memory usage on one iOS 18.6 simulator fell from 2.48 GiB to 1.27 GiB, a reduction of about 49%. [Benchmark conditions](STATUS.md)

### Share the dashboard on a LAN

On the Mac, choose **Share Devices** in the workbench toolbar. Leave control off for view-only access or enable **Allow guests to control devices** before choosing **Start Sharing**. Choose **Copy Link** and send the link to a trusted teammate on the same subnet. Guests see **Live Devices** with no access to run history, logs, or saved test artifacts.

The first online device starts streaming when you open **Live Devices**. Use the bottom switcher to watch another device. Switching releases control of the previous device. Choose **Take Control** to interact with the selected device. If another guest on the same share is controlling it, their gesture ends and they continue watching. Guests cannot interrupt host or automation sessions. Use the expand button for a larger view. **Release Device** returns to viewing. The Mac shows a viewer count or a control badge on each device. Click the stop icon on **Guest**, **Local Web**, or **AI Control** to reclaim just that device. **Tool control** supports the same handoff. Click **External** to identify a legacy process by name and PID. Stop the task in its original tool. Only eligible detached emulator launchers offer an explicit **End launcher** action.

On supported simulators, drag with the mouse or a finger, or scroll with a trackpad or mouse wheel. On the Mac, hold Option to scroll the workbench instead. Once you have control, use Home and Rotate on supported simulators and Back and Recents on Android. A busy device stays available for viewing. Rotation follows the incoming screen and requires an app that supports the requested orientation. Fold controls show the reported posture and hinge angle when available. A disconnected guest loses control after about 20 seconds.

Even view-only guests can choose **Annotate**, click a spot on the frozen frame, and submit up to 120 characters. The host receives the marked screenshot, device, location and note in **Issue Inbox**. Guests cannot browse the inbox or send input in annotation mode. Treat guest feedback as untrusted. Only share devices whose screen content can be saved.

**Pause** suspends guest viewing and releases guest control. **Resume** keeps the same link and guests must take control again. To change access from the workbench, stop sharing and create a new link.

Sharing is off by default. **Stop sharing** closes the LAN listener and invalidates the link. The link contains a private access token and traffic uses unencrypted HTTP. Use it only on a trusted network. [Dashboard setup](docs/HOST.md)

### Network capture and API comparison

- Start capture for running iOS and Android simulators with one click. DeviceLoomAI attempts to decrypt new HTTPS connections and remembers domains that decrypt successfully. It prepares the debug certificate on iOS simulators and offers [Android HTTPS setup](#android-https-setup) when needed. Failed handshakes fall back to encrypted passthrough and show the reason in the request details.
- Expand requests by domain or switch to a timeline. Filter by device, method, status, or keyword. Domains briefly highlight as new requests arrive. Inspect headers, bodies, HTTP status, failure reasons, and timing by phase. View WebSocket and server-sent event (SSE) messages as they arrive.
- Copy redacted cURL, Fetch, Swift, or Python snippets. Pin requests, take notes, and link requests to issue annotations. Import and export HAR files, save capture sessions, and compare endpoints, response fields, failures, and timings across two devices.
- Edit and resend requests manually, simulate slow networks per device, set up local mock responses, and use request or response breakpoints. [Network capture guide](docs/DESKTOP.md#网络抓包)

#### Android HTTPS setup

DeviceLoomAI sets up the proxy and attempts HTTPS decryption for new connections automatically. Domains are handled as the app connects. The built-in emulator has its own data disk, so certificates installed on another emulator stay with that emulator.

On Android 11 and later, adding a CA to the emulator's user trust store requires confirmation in Android Settings. Do this once per emulator for the current capture certificate if your debug build trusts user-added CAs. [Android certificate installation](https://developer.android.com/reference/android/security/KeyChain#createInstallIntent())

1. Start capture and click **Open Android Certificate Settings** for the emulator. In Android, open **More security & privacy → Encryption & credentials → Install a certificate → CA certificate**, then confirm the system prompt.
2. In the file picker, tap the menu in the top-left, choose **Downloads**, and select **`DeviceLoomAI-Capture.crt`**. The picker can open at an empty **Recent** view even when the file has been prepared.
3. Return to the app and make a new request. A decrypted request shows its method, path, and HTTP status. Earlier TLS entries stay in the capture history. If new requests still tunnel after installation, click **Retry HTTPS** for the emulator and relaunch the debug app to establish fresh connections.

For a debug build you control, you can skip the emulator-wide certificate installation by bundling the capture CA in that build's [Network Security Configuration](https://developer.android.com/privacy-and-security/security-config#debug-overrides). In **Capture → HTTPS Decryption**, use **Show Certificate** to locate the public CA, then reference it under `debug-overrides` in the debug variant. Use `overridePins="false"` to preserve any configured certificate pins. If the capture CA changes, update the debug build's bundled certificate.

An app's separate HTTP or WebSocket client can use its own trust store or certificate pins. If that client rejects the capture CA, DeviceLoomAI can show the encrypted connection while the app continues to use its own trust policy. [Android certificate trust and pinning](https://developer.android.com/privacy-and-security/security-config#CertificatePinning)

### Database inspection

- Use the resizable sidebar to browse app databases in read-only mode. Select a device, app, file, and table, then filter rows and page through the results. Open SQLite files exported from a device or inspect app databases from iOS simulators and debuggable Android apps.
- Preview SQLCipher databases with the SQLCipher CLI and the app's development key. The inspector supports SQLCipher 3 and 4, including SQLCipher 4 files with a 32-byte plaintext header and a key that includes the salt. [Database inspection guide](docs/DESKTOP.md#数据库预览)

### Issue annotations and AI agents

- Pin an issue directly on a device preview and save a note with an annotated screenshot. The issue list collects annotations across devices. Filter by device and status, open the full-size screenshot, or delete a record.
- Use MCP clients such as Codex, Claude Code, or Cursor to control devices, observe UI changes, read annotations and related requests, and compare iOS and Android in one session. When an agent claims an issue, DeviceLoomAI creates a temporary document with the screenshot and cleans up those copies when the batch is complete. [Issue annotations and MCP tools](docs/DESKTOP.md#问题标注)

### Live performance monitoring

Open **Performance** and select an app on each iOS Simulator or Android device. Compare CPU, resident memory and threads as you repeat a workflow. Flag the same point after each run to compare memory levels.

- **Live** shows synchronized charts and Android HWUI frame times. **Findings** highlights rising memory and thread counts, sustained CPU use without workbench input, slow frames and available crash reports. Disk I/O, app storage and battery readings depend on platform permissions.
- Start **Capture** first to include device-wide traffic. Look for slow responses, repeated downloads, retry loops and large images. Device totals can include other apps.
- **Launch & media** shows Android launch timing or iOS Simulator launch command time. [Optional Debug events](examples/performance) add first screen, interactivity, playback stalls, cache hits and thumbnail sizing.
- Request an on-device AI analysis or copy a sanitized prompt. A local rule summary is available when the model cannot respond. Export offline HTML or JSON from the menu. [Metrics and limitations](docs/DESKTOP.md#性能监控)

### iOS hot refresh and regression testing

- Apply supported native Swift changes to a running iOS debug app while preserving the current screen and scroll position. Use an incremental build for changes to types, resources, or dependencies. The workbench also supports SwiftUI component watching and development workflows for Flutter, React Native, and Expo. [Native hot refresh](docs/NATIVE_DEBUG.md)
- Record manual interactions as editable `.mob` workflows. Run them in parallel on iOS and Android and collect the first failing step, screenshots, and other artifacts. Use Maestro, TypeScript end-to-end tests, XCTest, or GitHub Actions. [Testing and CI](docs/WORKFLOWS.md)
- Restore Android AVD snapshots or clone iOS test devices from templates. Maintain screenshot baselines by device, appearance, and folding posture, and generate visual diffs. Connect configured device hosts over SSH and share run records through S3 or a self-hosted service. [Visual regression](docs/FIXTURES_AND_VISUAL.md) · [Device hosts](docs/HOST.md)

## Roadmap

- Expand OCR-based targeting, system dialog handling, and support for complex test scripts.
- Integrate test status and visual baselines into the device matrix and link failures to screenshots, recordings, logs, and commits.
- Expand SwiftUI setup and hot reload on physical devices, along with source editing, multi-turn sessions, and worktree management for development agents.
- Add schema-based Protobuf and gRPC decoding, packet-level network simulation, and OpenAPI request and response validation.
- Improve device host discovery, parallel tests across hosts, remote streaming, team hosting, and cloud build distribution.

## Quick start

DeviceLoomAI opens in English by default. Pick English or 简体中文 under Appearance → Language. The workbench reopens in your chosen language.

**Packaged app.** Drag DeviceLoomAI.app into Applications and open it. New builds made with `DEVICELOOM_BUILD_VERSION` include the dashboard, preview helper, Python runtime, capture tools, SimSlim, avdslim and sim-use. iOS simulation requires full Xcode and a matching Simulator runtime. Built-in Android reuses compatible SDK components or prompts for a first-time download. Optional tools such as SQLCipher are separate.

**Build from source.** Install full Xcode, at least one iOS Simulator runtime, Homebrew, and Python 3.10 or later. Clone this repository and run the following from its root.

```sh
./scripts/setup.sh
open build/DeviceLoomAI.app
```

The setup script installs any missing sim-use and SimSlim CLIs through Homebrew. If avdslim is missing or outdated, it downloads the official release, verifies its SHA-256 checksum, and installs it in `build/tools`. The script reuses compatible tools already on your Mac. If a resource management tool fails to install, you can still install the workbench and add the tool later using the links below. If Homebrew asks you to trust a third-party tap, follow its prompt and rerun setup.

Under **Start Device → Android Emulators**, select a built-in phone, tablet or foldable to start in **Low Memory** mode. For audio or camera tests, choose **Balanced** or **Full Performance** first, then select the device.

| Startup mode | Android RAM | Audio and cameras | Best for |
| --- | --- | --- | --- |
| Low Memory (default) | 1.5 GB | Off | Running several devices together |
| Balanced | 2 GB | Audio and emulated cameras | Everyday development |
| Full Performance | 4 GB | Audio and emulated cameras | Video and multitasking |
| Minimal (experimental) | 1.25 GB target | Off | Light UI checks only |

All modes run headless with host GPU acceleration. These RAM figures apply to Android. macOS also accounts for graphics buffers and emulator overhead. **Minimal** requests 1280 MB, below the [documented minimum of 1536 MB](https://developer.android.com/studio/run/emulator-commandline). Some emulators increase it automatically. DeviceLoomAI retries at 1536 MB if the emulator explicitly rejects the smaller budget. Check the running-device menu for the effective RAM.

Low Memory and Minimal skip the boot animation and scale pixels and density together to keep a similar layout. The built-in phone renders at 720 × 1600, the tablet at 1920 × 1200 and the foldable at 1384 × 1434 inside or 720 × 1616 outside. On Minimal, heavy apps may stall during launch or lose background state. Use **Balanced** or **Full Performance** for native screenshots, display checks or heavier workloads.

To switch modes, shut down that emulator and start it in the desired mode. Installed apps and data stay on the device. Selecting a running device reconnects to it without changing its settings.

For other devices, choose **Start Device → iOS · SimSlim** or **Android Emulators → Local AVD · avdslim** for a lighter launch. Use the device card’s memory and services menu to inspect usage, reduce background services or restore settings. For Android element targeting and Unicode input, initialize the sim-use UI bridge from the device menu.

For MCP clients, configure `build/agent-venv/bin/python` and `agent/server.py` as a stdio server using absolute paths. The workbench's development agent panel can generate editor configurations. For Codex CLI, run the following from the repository root.

```sh
codex mcp add simgrid-local -- "$PWD/build/agent-venv/bin/python" "$PWD/agent/server.py"
```

Once connected, ask your agent to run the same login test on an iPhone simulator and an Android emulator and summarize the results with screenshots of failures.

[Desktop workbench](docs/DESKTOP.md) · [Device setup](docs/DEVICES.md) · [Testing and CI](docs/WORKFLOWS.md) · [Test fixtures and visual regression](docs/FIXTURES_AND_VISUAL.md) · [End-to-end test configuration](docs/E2E.md) · [SwiftUI hot reload](docs/SWIFTUI.md) · [SSH and team sharing](docs/HOST.md) · [Feature status and benchmarks](docs/PARITY.md)

## Native iOS hot refresh

1. Open the target simulator's device menu. Under debugging, choose the option to build and launch an Xcode project. For projects that use Make, choose the option to build and launch with the project Makefile.
2. Save your Swift changes and select **Device Actions → Inspect and Debug → Hot Reload** under the device. Changes to existing method bodies and layouts can update in the running process. Changes to type structure, resources, or dependencies require an incremental build.
3. An MCP client can call `refresh_native_preview` to verify the target screen. It can also limit the operation to a hot refresh to preserve the running process.

Hot refresh was verified on an iOS simulator. [Test results](docs/NATIVE_DEBUG.md#实测)

## Issue annotations and agent workflow

Codex and other MCP agents can file defects directly in **Issues** during a test. Ask the agent to reproduce the problem and call `create_issue_annotation` on the claimed device while the problem is visible. DeviceLoomAI captures the current screen, marks the location, and keeps the report on this Mac. Identical submissions for an open agent issue return its existing ID. Reconnect existing MCP clients after updating.

> Test the profile screen in portrait and landscape. File each confirmed layout defect in DeviceLoomAI with steps, expected and actual results. Return the issue numbers and leave the issues unclaimed.

Each issue has a permanent number on this Mac. Click **#12** to copy it, search for **12** or **#12**, or ask your agent to “Show me the screenshot for #12” or “Mark #12 as Deferred.” Existing reports get numbers in creation order. Deleting a report never frees its number for reuse.

**Deferred** keeps the issue and screenshot out of automatic claims. Reopen it by setting **To fix** or ask the agent to pick it up by number. For explicit status changes to unclaimed reports, agents can call `set_issue_annotation_status("#12", "deferred")`. Claimed reports still require the owning batch.

1. Click the **Annotate Issue** speech bubble between the eye and the menu below the device. Click the affected spot on the preview, write a description, and save it. You can also use **Device Actions → Agent → Annotate Issue**.
2. Open **Issues** from the top toolbar. Filter by device or status and click a thumbnail to see the marked screenshot. Click a row’s status to track **To fix → Reproduced → Fixing → To retest → Done**. Use the checkboxes, Command-click, Shift-click, or **Select All** to select issues in the filtered list. **Set Status** and **Delete Selected** apply to the selection and skip issues claimed by an agent. Confirming deletion moves the selected reports and screenshots to the Trash.
3. Have your MCP agent claim open issues and call `update_issue_annotation_status` after each action. Use `pending_regression` after a fix and `done` only after a successful retest. For a handoff, save progress and call `release_issue_annotations` so someone else can claim the issue at its current stage. DeviceLoomAI keeps the originals and cleans up temporary evidence when the batch closes. [MCP tool guide](docs/DESKTOP.md#问题标注)

## Support development

If DeviceLoomAI saves you debugging time, you can star the project on GitHub or scan the WeChat QR code to support development.

<img src="assets/support-wechat.png" width="200" alt="WeChat payment QR code for DeviceLoomAI">

## Third-party components and tools

| Upstream project | Use in DeviceLoomAI |
| --- | --- |
| [Callstack agent-device 0.21.48](https://www.npmjs.com/package/agent-device/v/0.21.48) | Includes an adapted foldable-device helper to read hinge angle and screen power state. See the [MIT license](src/vendor/agent-device/LICENSE) and [source notes](src/vendor/agent-device/SOURCE.md). |
| [scrcpy 5.0.1](https://github.com/Genymobile/scrcpy/tree/v5.0.1) | Bundles the upstream Android server to stream previews over a local Unix socket. See the [Apache 2.0 license](src/vendor/scrcpy/LICENSE) and [source notes](src/vendor/scrcpy/SOURCE.md). |
| [InjectionLite](https://github.com/johnno1962/InjectionLite/tree/6deabedc623793c611275bf7ff5be7a1e27b4979) | Provides recompilation and dynamic updates for the native debug plug-in. See the [pinned dependencies](scripts/native-debug/Package.resolved), [background build and refresh result patch](scripts/native-debug/patches/injectionlite-refresh.patch), [DLKit symbol table bounds patch](scripts/native-debug/patches/dlkit-readable-symbol-tables.patch), and [InjectionLite, DLKit, Popen, SwiftRegex5, and fishhook licenses](scripts/native-debug/licenses). |
| [SimSlim](https://github.com/MobAI-App/simslim) · [sim-use](https://github.com/lycorp-jp/sim-use) | Packaged builds include both CLIs. SimSlim (MIT) manages iOS simulator resources and launches with reduced services. sim-use (Apache 2.0) provides fallback input, UI trees, and screenshots. |
| [avdslim](https://github.com/kdbhalala/avdslim) | Packages the CLI (MIT) for low-memory Android emulator launches, memory inspection, background resource reduction, and restoration. |
| [mitmproxy](https://github.com/mitmproxy/mitmproxy) | Bundled network capture dependency (MIT). The upstream project provides the local proxy and macOS traffic redirection extension. |
| [SQLCipher](https://github.com/sqlcipher/sqlcipher) | Optional CLI for read-only inspection of encrypted SQLite databases. |
| [idb](https://github.com/facebook/idb) | Reference for HID message formats, keyboard reports, and the connection protocol used by native iOS simulator touch and keyboard input. |
| [MCP Python SDK](https://github.com/modelcontextprotocol/python-sdk) · [HTTPX](https://github.com/encode/httpx) · [Tomli](https://github.com/hukkin/tomli) | Python dependencies installed by setup. Tomli provides TOML support for Python 3.10. The run dashboard and local service use [Starlette](https://www.starlette.io/) and [Uvicorn](https://www.uvicorn.org/). |
| [Xcode](https://developer.apple.com/xcode/) · [Android SDK Platform Tools](https://developer.android.com/tools/releases/platform-tools) | Provides Apple simulators and build tools along with Android ADB and on-device screen recording. |
| [Appium](https://appium.io/) · [Maestro](https://maestro.dev/) · [FFmpeg](https://ffmpeg.org/) · [fastlane](https://fastlane.tools/) | Optional tools for device and browser automation, testing, video analysis, and app store uploads. |
| [Flutter](https://flutter.dev/) · [React Native](https://reactnative.dev/) · [Expo](https://expo.dev/) · [Node.js](https://nodejs.org/) · [Gradle](https://gradle.org/) | Uses project-provided or separately installed tools for debugging, hot reload, end-to-end tests, and Android builds. |
| [ios-builder](https://github.com/MobAI-App/ios-builder) · [GitHub Actions upload-artifact](https://github.com/actions/upload-artifact) | Optionally dispatches remote iOS builds through ios-builder. The repository's composite action uses upload-artifact to collect test artifacts. |
