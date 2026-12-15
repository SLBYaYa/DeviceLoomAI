# DeviceLoomAI

<img src="assets/DeviceLoomAI.png" width="96" height="96" alt="DeviceLoomAI 应用图标">

DeviceLoomAI 是面向移动端开发与测试的 macOS 多设备工作台。在一个窗口里操作 iOS 和 Android 模拟器、预览已配对的 USB iPhone，边复现问题边查看对应设备发出的请求。

同一个页面在两端表现不同，可以并排复现并对比请求、响应和耗时。发现界面问题，可以直接在画面上打点，把位置、说明、截图和关联请求一起交给开发或 AI。修复后可热刷新验证 iOS Debug App，或在多台设备上重跑同一份回归测试。

![DeviceLoomAI 浅色工作台，显示 iOS 和 Android 模拟器、USB iPhone、问题标注与清单，以及右侧的域名分组和 HTTPS 请求详情](docs/screenshots/workspace-light.png)

## 功能

### 多设备操作

- 并排操作多台 iOS 和 Android 模拟器，支持触控手势、Mac 键盘输入、截图、录屏、旋转、应用安装和返回主屏幕。卡片可拖动排序、整体缩放、单台放大、悬浮置顶或暂停预览。毛玻璃界面支持浅色、深色和跟随系统。
- Android 真机通过 USB 调试授权后可预览和操作。已配对的 iPhone、iPad 支持 USB 视频预览和 Xcode 截图。iPhone Duo 模拟器支持内外屏和折叠姿态切换。真机及移动浏览器也可通过 Appium 接入。 [设备接入](docs/DEVICES.md)
- iOS 启动可使用 SimSlim 精简运行服务。Android 支持 avdslim 低内存启动和后台精简。两端都可以查看内存和恢复设置。同一台 iOS 18.6 模拟器实测从 2.48 GiB 降到 1.27 GiB，减少约 49%。 [实测条件](STATUS.md)

### 多模拟器抓包与接口对比

- 点击「抓包」即可接入在线的 iOS 和 Android 模拟器。发现新 HTTPS 连接时自动尝试解密，成功后记住该域名，无需逐个配置。iOS 会自动准备模拟器证书。Android 应用拒绝调试证书时，工具会准备证书并提供设备级处理入口。握手失败的连接会回退为加密透传，详情显示原因。
- 按域名展开请求，或切换时间线，按设备、方法、状态和关键词筛选。新接口会短暂高亮域名。详情可看请求与响应头、正文、HTTP 状态、失败原因和分阶段耗时。支持实时查看 WebSocket、SSE 消息。
- 复制脱敏的 cURL、Fetch、Swift 或 Python，把请求固定、备注或关联到标注。可导入、导出 HAR，保存抓包会话并批量对比两台设备的接口、响应字段、失败和耗时变化。
- 支持手动编辑和重发请求、按设备模拟弱网、配置本地模拟响应以及请求／响应断点。 [抓包使用说明](docs/DESKTOP.md#网络抓包)

### 问题标注与 AI 协作

- 在任意设备画面打点，保存文字和带气泡的原图。所有设备的标注汇总到问题清单，可按设备、状态筛选，打开大图或删除记录。
- Codex、Claude Code、Cursor 等支持 MCP 的客户端能操作设备、观察 UI 改动、读取标注和关联请求，在同一个会话中比较 iOS 与 Android。Agent 领取问题时会生成附截图的临时文档，整批处理完成后自动清理副本。 [标注与 MCP 工具](docs/DESKTOP.md#问题标注)

### iOS 热刷新与回归测试

- iOS 模拟器 Debug App 支持原生 Swift 热刷新，优先在当前进程更新可热更的改动，保留当前页面和列表位置。类型、资源或依赖变动可以走增量构建。支持 SwiftUI 组件监听及 Flutter、React Native、Expo 的开发流程。 [原生热刷新](docs/NATIVE_DEBUG.md)
- 将手动操作录成可编辑的 `.mob`，在 iOS 和 Android 上并行执行，汇总首个失败步骤、截图及其他产物。支持 Maestro、TypeScript e2e、XCTest 和 GitHub Actions。 [测试与 CI](docs/WORKFLOWS.md)
- 恢复 Android AVD 快照，或从 iOS 模板克隆测试设备。按机型、主题和折叠姿态维护截图基线，生成视觉差异图。支持经 SSH 接入已配置的设备主机，通过 S3 或自托管服务共享运行记录。 [视觉回归](docs/FIXTURES_AND_VISUAL.md) · [设备主机](docs/HOST.md)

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

## 支持作者

如果 DeviceLoomAI 帮你省下了调试时间，欢迎在 GitHub 点个 Star，也可以用微信扫码支持后续开发。

<img src="assets/support-wechat.png" width="200" alt="DeviceLoomAI 微信收款码">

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
