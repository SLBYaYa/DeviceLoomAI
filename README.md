# DeviceLoomAI

<img src="assets/DeviceLoomAI.png" width="96" height="96" alt="DeviceLoomAI 应用图标">

DeviceLoomAI 是面向开发与测试的 macOS 多设备工作台。你可以在同一个窗口操作 iOS 和 Android 模拟器、预览已配对的 USB iPhone，并在右侧查看多台模拟器的 HTTP / HTTPS 接口。发现问题时可直接在设备画面打点并保存截图。支持 MCP 的 AI 客户端可在同一会话中操作多台设备、读取问题标注和对比接口。

![DeviceLoomAI 深色工作台，左侧展示六台设备和问题标注，右侧展示按域名分组的网络请求、WebSocket 标识、复制 cURL 和接口耗时分布](docs/screenshots/workspace.png)

## 已有功能

- **多设备工作台**。在同一个窗口实时预览和操作 iOS 模拟器与 Android 设备。左侧可整体缩放或一键适配全部设备，卡片支持单台放大、置顶小窗、拖动排序和隐藏预览。支持浅色／深色主题。Android 预览通过本地 ADB 连接接收逐帧视频，设备不兼容时自动回退到系统录屏或截图。
- **设备操作与 USB 真机**。支持点按、拖动和 Mac 键盘输入。设备卡片下方可快速截图、录屏或旋转，卡片菜单还提供返回主屏幕、最近使用的 App、应用安装、设备环境和调试工具。Android 通过 USB 调试授权后可预览和触控。已配对的 iPhone、iPad 支持 USB 视频预览，并可通过 Xcode 保存截图。iPhone Duo 模拟器支持折叠操作，真机与手机网页可接入 Appium。
- **SimSlim 精简**。可一键精简启动 iOS 模拟器，也可查看内存、恢复服务和清理磁盘。同一台 iOS 18.6 模拟器实测内存从 2.48 GiB 降到 1.27 GiB，约减少 49%。[实测记录](STATUS.md)
- **Android 模拟器精简**。在运行中的 Android 模拟器卡片里查看内存、精简后台服务，或恢复 avdslim 记录的设置。使用 avdslim 1.0.18 或更新版本执行精简和恢复。
- **MCP 和开发 Agent**。Codex、Claude Code、Cursor 等支持 MCP 的客户端可领取设备。操作后可以等待目标出现，读取 UI 差异并保存截图。内置 Agent 也能调用设备、构建和测试。
- **多模拟器网络抓包**。一键接入在线模拟器，查看每台的抓包状态和失败原因，自动解密并记住已配置 iOS 和 Android 测试环境中的新域名。按设备、域名或时间筛选，复制脱敏 cURL／Fetch，固定、备注或清空记录，保存会话或导入、导出 HAR。可编辑并重发请求、按设备模拟弱网、配置本地响应或断点，并查看 WebSocket、SSE 消息和接口耗时排行。支持跨设备批量对比已保存的会话，以及把网络请求和问题标注一并交给 Agent。[使用说明](docs/DESKTOP.md#网络抓包)
- **跨设备问题标注**。点击设备下方的 Agent 按钮，在画面上打点并保存说明和带气泡的截图。所有设备的标注汇总到问题清单，可按设备和状态筛选、点缩略图查看大图和手动删除。接入 MCP 的 Agent 可领取问题并读取截图。
- **测试与 CI**。可把桌面操作录成可编辑的 `.mob`，为 iOS 和 Android 并行构建或安装并执行同一流程，汇总每台设备的首个失败步骤与证据。也支持 Maestro、TypeScript e2e、XCTest 和 GitHub Actions。
- **测试状态与视觉回归**。保存和恢复 Android AVD 快照，用 iOS 模板克隆和初始化测试设备。可按机型、主题和折叠姿态保存截图基线，批量比较并输出差异图。
- **iOS 原生热刷新**。在工作台启动模拟器 Debug App 后，保存 Swift 代码即可尝试热更，也可点设备下方的闪电按钮。支持后台编译、保留 UIKit 页面和列表位置，以及用 MCP 检查控件出现、消失和草稿保留。插件在本机缓存中加载，目标项目沿用原有源码与构建流程。[使用说明](docs/NATIVE_DEBUG.md)
- **框架热重载与团队共享**。支持 SwiftUI 组件监听、Flutter、React Native 和 Expo 开发流程。运行记录可通过 S3 或自托管服务共享，也可接入已配置的 SSH 设备主机。

## 规划中的功能

- 扩展 OCR 定位、系统弹窗处理和复杂测试脚本。
- 将测试状态和视觉基线自动串入设备矩阵，关联失败截图、录屏、日志与代码提交。
- 扩展 SwiftUI 自动接入与真机热重载，以及开发 Agent 的源码编辑、多轮会话和工作树管理。
- 扩展抓包的 Protobuf／gRPC schema 解码、数据包级弱网模拟，以及基于 OpenAPI 的请求和响应校验。
- 完善设备主机发现、跨主机并行测试、远程串流、团队托管和云构建发布。

## 快速开始

Mac 上安装完整的 Xcode、至少一个 iOS 模拟器运行时、Homebrew 和 Python 3.10+。克隆仓库后在项目根目录运行：

```sh
./scripts/setup.sh
open build/DeviceLoomAI.app
```

安装脚本会通过 Homebrew 补装缺失的 sim-use 和 SimSlim。avdslim 缺失或版本过旧时，会下载官方发行包，校验 SHA-256 后安装到项目的 `build/tools`。已有可用的 CLI 会复用。精简工具安装失败时，仍可安装工作台，再按下方上游链接补装。若 Homebrew 要求信任第三方 tap，请按提示确认后重新运行安装脚本。

在「启动设备」里选一台模拟器，iOS 默认通过 SimSlim 启动并精简，Android 默认以 avdslim 的低内存参数启动，再应用后台精简。菜单中的「普通启动」沿用设备现有设置。Android 需要 Android Emulator 和 SDK Platform Tools。已运行的模拟器可以从卡片菜单「内存与服务」查看内存、精简或恢复。三个 CLI 安装在运行工作台的 Mac 上。Android 的按控件定位和 Unicode 输入可通过设备菜单初始化 sim-use UI 桥接。

支持 MCP 的客户端可以把 `build/agent-venv/bin/python` 和 `agent/server.py` 配成 stdio 服务，使用它们在本机的绝对路径。桌面「开发 Agent」面板支持生成编辑器配置。以 Codex CLI 为例，从源码根目录执行：

```sh
codex mcp add simgrid-local -- "$PWD/build/agent-venv/bin/python" "$PWD/agent/server.py"
```

接入后，可在同一个 AI 会话中发出「在一台 iPhone 模拟器和一台 Android 模拟器上跑同一份登录测试，汇总结果和失败截图」。

[桌面工作台](docs/DESKTOP.md) · [设备接入](docs/DEVICES.md) · [测试与 CI](docs/WORKFLOWS.md) · [测试状态与视觉回归](docs/FIXTURES_AND_VISUAL.md) · [e2e 配置](docs/E2E.md) · [SwiftUI 热重载](docs/SWIFTUI.md) · [SSH 和团队共享](docs/HOST.md) · [功能与实测](docs/PARITY.md)

## iOS 原生热刷新

1. 在目标模拟器的卡片菜单选择 **查看与调试 → 构建并启动 Xcode 工程**。使用 Make 的项目可选择「使用项目 Make 构建并启动」。
2. 保存 Swift 改动后，点击卡片底部的 **热刷新**。现有方法体和布局改动优先在当前进程更新。类型结构、资源和依赖变化需要增量构建。
3. 支持 MCP 的客户端可调用 `refresh_native_preview` 验证目标设备的页面，也可指定只尝试热更并保留当前进程。

在 IMWE 的 iOS 18.6 模拟器中，聊天照片缩小至一半用了 **1.98 秒**，撤销后恢复原尺寸用了 **1.27 秒**。两次均保留当前聊天、输入框位置和 App 进程。这是同一台开发机上从保存到首次截图匹配的实测。[完整用法与实测条件](docs/NATIVE_DEBUG.md#实测)

## 问题标注与 Agent 协作

1. 点击设备下方的 **Agent → 标注问题**，在画面上点出问题位置，写好说明后点击 **✓ 保存**。
2. 在顶部打开「问题清单」。所有设备的标注汇总在这里，可以按设备和状态筛选。点击缩略图查看带气泡的大图。选中一条后点击「删除…」，可将该问题及其截图移到废纸篓。
3. 让接入 MCP 的 Agent 读取并领取待处理问题。领取会生成一份带截图的临时 Markdown。Agent 修复并验证整批问题后，临时文档和截图副本会自动清理。问题记录和原图留在清单里。[MCP 工具说明](docs/DESKTOP.md#问题标注)

## 第三方组件与工具

| 上游 | 用途 |
| --- | --- |
| [Callstack agent-device 0.21.48](https://www.npmjs.com/package/agent-device/v/0.21.48) | 源码包含基于上游实现修改的折叠屏辅助程序，用于读取铰链角度与亮屏状态。保留 [MIT 许可证](src/vendor/agent-device/LICENSE) 和 [修改说明](src/vendor/agent-device/SOURCE.md)。 |
| [scrcpy 5.0.1](https://github.com/Genymobile/scrcpy/tree/v5.0.1) | 内置上游 Android 服务端，用于通过本地 Unix socket 传输预览视频。保留 [Apache-2.0 许可证](src/vendor/scrcpy/LICENSE) 和 [版本来源](src/vendor/scrcpy/SOURCE.md)。 |
| [InjectionLite](https://github.com/johnno1962/InjectionLite/tree/6deabedc623793c611275bf7ff5be7a1e27b4979) | 原生 Debug 插件使用其重新编译与动态更新能力。固定 [依赖版本](scripts/native-debug/Package.resolved)，在插件构建缓存中应用 [后台编译与刷新回执补丁](scripts/native-debug/patches/injectionlite-refresh.patch) 和 [DLKit 符号表边界补丁](scripts/native-debug/patches/dlkit-readable-symbol-tables.patch)，并保留 [InjectionLite、DLKit、Popen、SwiftRegex5、fishhook 许可证](scripts/native-debug/licenses)。 |
| [SimSlim](https://github.com/MobAI-App/simslim) · [sim-use](https://github.com/lycorp-jp/sim-use) | 调用独立安装的 CLI。SimSlim（MIT）用于 iOS 模拟器资源管理和精简启动。sim-use（Apache-2.0）用于输入回退、设备界面树和截图。 |
| [avdslim](https://github.com/kdbhalala/avdslim) | 调用独立安装的 CLI（MIT），用于 Android 模拟器的低内存启动、内存查看、后台精简和恢复。 |
| [mitmproxy](https://github.com/mitmproxy/mitmproxy) | 网络抓包的可选依赖（MIT）。本机代理和 macOS 分流扩展均由上游提供。 |
| [idb](https://github.com/facebook/idb) | iOS 模拟器的原生触摸与键盘通道参考其 HID 消息格式、键盘报告和连接协议。 |
| [MCP Python SDK](https://github.com/modelcontextprotocol/python-sdk) · [HTTPX](https://github.com/encode/httpx) · [Tomli](https://github.com/hukkin/tomli) | 安装脚本载入的 Python 依赖。Tomli 用于 Python 3.10 的 TOML 支持。运行台和本机服务使用 [Starlette](https://www.starlette.io/) 与 [Uvicorn](https://www.uvicorn.org/)。 |
| [Xcode](https://developer.apple.com/xcode/) · [Android SDK Platform Tools](https://developer.android.com/tools/releases/platform-tools) | 使用 Apple 模拟器与构建工具、Android ADB 和设备端录屏。 |
| [Appium](https://appium.io/) · [Maestro](https://maestro.dev/) · [FFmpeg](https://ffmpeg.org/) · [fastlane](https://fastlane.tools/) | 按需接入真机与浏览器自动化、测试、录屏分析及商店上传。 |
| [Flutter](https://flutter.dev/) · [React Native](https://reactnative.dev/) · [Expo](https://expo.dev/) · [Node.js](https://nodejs.org/) · [Gradle](https://gradle.org/) | 调用项目自带或独立安装的开发工具，提供调试、热重载、e2e 和 Android 构建。 |
| [ios-builder](https://github.com/MobAI-App/ios-builder) · [GitHub Actions upload-artifact](https://github.com/actions/upload-artifact) | 按需调用 ios-builder 派发远端 iOS 构建。仓库提供的复合 Action 通过 upload-artifact 收集测试产物。 |
