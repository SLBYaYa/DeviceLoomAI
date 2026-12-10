# DeviceLoomAI

<img src="assets/DeviceLoomAI.png" width="96" height="96" alt="DeviceLoomAI 应用图标">

在一个 macOS 窗口观看和操作多台 iOS 模拟器及已授权的 Android 设备。Codex 通过 MCP 领取设备，可以在同一个会话中操作多台。每次操作都指定设备 ID。

![DeviceLoomAI 同时显示 7 台 Android 和 iOS 模拟器的设备工作台](docs/screenshots/workspace.png)

## 安装和打开

需要 Mac、完整的 Xcode、至少一个 iOS 模拟器运行时、Homebrew 和 Python 3.10 或更新版本。首次打开 Xcode 完成初始化。用 `xcode-select -p` 检查是否指向完整的 Xcode，再用 `xcrun simctl list devices available` 查看可用模拟器。已在 Apple Silicon、macOS 27.2 和 Xcode 27.2 上验证源码安装。

从项目源码压缩包解压，或从团队仓库克隆后进入项目根目录，运行：

```sh
brew install lycorp-jp/tap/sim-use
./scripts/setup.sh
open build/DeviceLoomAI.app
```

如果只用桌面端，安装 sim-use 后可运行 `./build.sh` 并打开应用。若默认 Python 较旧，通过 `PYTHON=/path/to/python3 ./scripts/setup.sh` 选择解释器。Android 需安装 SDK Platform Tools 并在 `adb devices` 中看到已授权设备。使用 iOS 服务精简、资源查看或磁盘清理时，另需把 `simslim` 安装到 PATH。

## 使用工作台

1. 点击「启动设备」选择已安装的模拟器，或点击刷新同步从 Xcode 启动的设备。
2. 在网格中点按或拖动设备画面。用密度选择器调整布局，用设备下拉框或卡片上的展开按钮切换单台放大视图。卡片右上角的「缩为悬浮小窗」按钮将这台设备置顶，支持点按、长按和拖动。点「返回工作台」恢复原来的窗口和设备选择。
3. 工具栏的外观按钮可选「跟随系统、浅色、深色」。悬浮小窗、开发 Agent 和网页运行台同步使用这一偏好。
4. 每台设备画面下方可直接返回主屏幕、保存截图、开始或停止录屏、切换竖屏和横屏。通过设备操作菜单可查看内存或精简服务。精简可能影响推送、搜索等功能。恢复全部服务会重启选中的模拟器。

桌面端在可用的运行时上为每台可见设备预先连接触摸服务，鼠标按下、移动和松开都会直接送入对应模拟器。连接未就绪时，桌面端在松手后通过 sim-use 执行整个手势。MCP 根据目标设备使用 sim-use、Duo 原生触控、ADB 或 Appium。触摸协议参考 [idb 的模拟器实现](https://github.com/facebook/idb)。

Android 预览优先使用连续视频流，支持横竖屏切换。iPhone、Android 和 Duo 使用各自的窄边框与圆角。

桌面卡片可录屏、看日志、读 UI、调试和管理设备。在顶部点击「运行台」打开测试编辑器、运行历史与设备接管。

[桌面设备](docs/DESKTOP.md) · [设备与 Appium](docs/DEVICES.md) · [SwiftUI 热重载](docs/SWIFTUI.md) · [工作流和 CI](docs/WORKFLOWS.md) · [运行台、SSH 和团队共享](docs/HOST.md) · [功能与验收](docs/PARITY.md)

## iOS 模拟器内存精简

在「启动设备 → SimSlim 精简启动」选择一台已关机的 iOS 模拟器。DeviceLoomAI 通过官方 CLI 启动，再在当前会话应用默认精简配置。已经开机的设备可从卡片菜单选择「精简后台服务」。

同一台 iOS 18.6 测试模拟器启用「精简服务」后，模拟器进程的内存占用从 **2.48 GiB 降到 1.27 GiB**，少 **1.21 GiB（约 49%）**，进程数从 **167 降到 83**。这是一次精简前后的同设备测量，实际节省量取决于运行时和测试负载。[本机实测记录](STATUS.md#2026-12-10-本机验收)

**上游依赖**。DeviceLoomAI 的桌面和 MCP 会调用独立安装的 SimSlim CLI（MIT 许可证），执行 iOS 模拟器资源测量、服务精简和恢复。桌面也用它分析和清理模拟器磁盘。SimSlim 按需单独安装。[SimSlim 源码与安装说明](https://github.com/MobAI-App/simslim)

## 在 Codex 中使用

把此项目根目录作为 Codex 的工作目录打开，在受信任的项目中载入自带的 MCP 配置。可用 `codex mcp get simgrid` 检查配置。也可以在其他项目中注册本机这一份工具：

```sh
# 在 DeviceLoomAI 源码根目录执行一次
codex mcp add simgrid-local -- "$PWD/build/agent-venv/bin/python" "$PWD/agent/server.py"
```

例如告诉 Codex「用 DeviceLoomAI 列出设备，领取两台 iPhone；在第一台构建并运行这个工程的 App，在第二台跑测试，把测试结果的路径给我」。具体操作为 `list_devices`、对每台设备调用 `claim_device`、然后使用 `build_and_run` 或 `run_xcode_tests`。传入应用工程的 .xcworkspace 或 .xcodeproj 路径和 scheme 名称。可用 `read_ui`、`tap`、`swipe`、`screenshot` 检查运行结果。完成后调用 `release_device`，MCP 进程退出也会释放设备锁。

构建与测试日志及 .xcresult 位于 `~/Library/Developer/SimGrid/Runs`，编译缓存位于同目录的上一级 DerivedData 中。测试使用所选模拟器并关闭 Xcode 并行克隆。模拟器显示和操作都在本机执行，Xcode 工程自己的脚本及网络依赖按工程配置运行。

[功能范围与实测记录](STATUS.md)

## 本地或 CI 运行测试

在有 Xcode 和已启动模拟器的 macOS runner 上完成上述安装，然后运行：

```sh
build/agent-venv/bin/python agent/ci.py test --device "$DEVICE_UDID" --project "$XCODE_PROJECT" --scheme "$SCHEME"
```

成功时输出包含运行日志及 .xcresult 路径的 JSON，失败时退出码为 1。CI 可按这些路径收集产物。将 `test` 改为 `build` 可构建、安装并启动应用。同一台设备在 CLI 和 MCP 之间使用同一把锁。

使用多次 `--device` 可并发运行同一测试。GitHub Actions 使用 `action.yml`，其他 CI 可调用 `scripts/ci-runner.py`。无桌面主机可执行 `python3 scripts/setup-agent.py` 安装 CLI 和运行台。

## 开发 Agent、测试和团队

- 在工具栏打开「开发 Agent」，选一台或多台设备，描述要检查的行为。可从同一面板给选定项目生成 Codex、Claude Code、Cursor 或 VS Code 的 MCP 配置。
- 运行台可以跑 DeviceLoomAI 工作流和 TypeScript e2e 项目。e2e 项目安装自己的 Node 依赖，并在项目根目录提供设备引擎配置。
- 团队共享可以用 S3 或自托管 HTTP 服务。自托管服务提供每人独立凭据、成员角色与项目总配额，运行台可以管理成员和配额。
- 设备性能工具可读取 Android 应用帧时间与电池指标，并逐帧分析录屏。指标覆盖取决于目标设备和系统提供的数据。

[工作流与 e2e](docs/WORKFLOWS.md) · [e2e 项目配置](docs/E2E.md) · [团队部署与模型配置](docs/HOST.md) · [性能和设备设置](docs/DEVICES.md)

## 面向 AI 开发的路线

以下是计划推进的开发能力。

1. **一条指令完成开发验收**。从同一 Codex 会话为多台设备分配任务，串联构建、安装、启动、测试，汇总每台设备的结果。
2. **把手动演示保存为回归用例**。从桌面记录点击、拖动、输入和界面状态，生成可编辑、可重放的 `.mob` 或 e2e 测试。
3. **对比多设备和主题**。固定相同步骤，对比 iOS、Android、深浅色、屏幕尺寸和折叠姿态，标出布局差异。
4. **导出可复现的失败证据**。合并截图、UI 树、日志、录屏、提交和设备状态，方便开发者或下一个 AI 会话复跑。
5. **复用设备环境和测试数据**。保存已安装应用、权限、测试账号和本地夹具，每次从可重复的初始状态开始。

## 尚未覆盖和需要外部验收的功能

### 仍需实现或扩展

| 项目 | 目前边界 |
| --- | --- |
| SwiftUI 通用热重载 | 已支持 Debug 模拟器内预先接入的组件。现有工程的自动接入、宿主代码、资源与依赖变更后的热更新、真机热重载和 Linux SwiftUI 预览待补。 |
| 内置 Agent 与工作区 | 已能操作选定设备和执行指定项目的构建、测试。通用源码编辑、多轮项目会话、自动分配工作树及设备、PR 管理仍需补。 |
| .mob / e2e / Maestro | 已支持常用脚本和 Web 动作，已运行原版 TypeScript e2e 用例。完整 DSL 谓词、系统弹窗策略、OCR 选择、凭据与复杂夹具等互操作能力仍有差距。 |
| 测试探索与故障分析 | 已能生成测试草稿、根据失败结果修复和逐帧分析录屏。完整的自主探索、多设备视觉基线及应用崩溃证据关联待补。 |
| 远端与 CI | 已支持配置好的 SSH 主机与失败接管。设备主机自动发现、托管 CI 反向连接、跨 runner 自动分片、低延迟远程串流、Mac 离线后的 iPhone 直连和云手机会话待补。 |
| 团队服务 | 已有自托管服务、成员权限、总配额和自动同步。仍缺由 DeviceLoomAI 运营的账号服务、组织登录、生产托管和备份。 |
| 云构建与分发 | 已有远端构建及签名成品上传入口。按需云 Mac 的创建与回收、OTA 安装链接和完整发布管理待补。 |
| 测试环境模拟 | 已有定位、深浅色、部分生物识别等设备环境控制。通用相机、网络响应、权限状态和登录状态 mock 待补。 |
| HTTP 与 Webhook | 已有 HTTP 工具调用和设备连接／断开事件。与上游完整 HTTP 路由、命名 API 和桥接事件的兼容还需扩展。 |
| Android 外观 | 已支持通用 Android 前框。按机型匹配机身尺寸、玻璃圆角、挖孔及侧键位置仍待补。 |

### 已有入口，待在目标环境验收

| 项目 | 完整验收条件 |
| --- | --- |
| 真机 Safari 与 Android USB | 模拟器端流程已跑通。真机 Safari 需要在线且授权的 iPhone、WebDriverAgent 签名和 Web 检查器。Android 输入需要已授权的 USB 真机。实体 Duo 的折叠行为也待验收。 |
| 真机性能 | Android 应用帧、电池采样及录屏分析已在专用模拟器运行。Android USB 和 iOS 真机的 FPS、功耗以及设备支持范围需实机验证。 |
| 三家付费云设备与发布 | BrowserStack、Sauce Labs、AWS Device Farm 已有设备入口。TestFlight 和 Google Play 已有上传入口。真实租用、签名与发布需要对应账号、权限和测试产物。 |
| 跨平台开发工具链 | Android Gradle 完整设备测试链路、React Native／Expo 真机热重载、Maestro 真机、外网或 Tailscale 的实际接入，以及 Windows／Linux 主机均还有验收项。 |

[逐功能实现与测试证据](docs/PARITY.md)

## 第三方组件与工具

| 上游 | 用途 |
| --- | --- |
| [Callstack agent-device 0.21.48](https://www.npmjs.com/package/agent-device/v/0.21.48) | 源码包含基于上游实现修改的折叠屏辅助程序，用于读取铰链角度与亮屏状态。保留 [MIT 许可证](src/vendor/agent-device/LICENSE) 和 [修改说明](src/vendor/agent-device/SOURCE.md)。 |
| [SimSlim](https://github.com/MobAI-App/simslim) · [sim-use](https://github.com/lycorp-jp/sim-use) | 调用独立安装的 CLI。SimSlim（MIT）用于 iOS 模拟器资源管理和精简启动。sim-use（Apache-2.0）用于输入回退、设备界面树和截图。 |
| [idb](https://github.com/facebook/idb) | iOS 模拟器的原生触摸通道参考其 HID 消息格式和连接协议。 |
| [MCP Python SDK](https://github.com/modelcontextprotocol/python-sdk) · [HTTPX](https://github.com/encode/httpx) · [Tomli](https://github.com/hukkin/tomli) | 安装脚本载入的 Python 依赖。Tomli 用于 Python 3.10 的 TOML 支持。运行台和本机服务使用 [Starlette](https://www.starlette.io/) 与 [Uvicorn](https://www.uvicorn.org/)。 |
| [Xcode](https://developer.apple.com/xcode/) · [Android SDK Platform Tools](https://developer.android.com/tools/releases/platform-tools) | 使用 Apple 模拟器与构建工具、Android ADB 和设备端录屏。 |
| [Appium](https://appium.io/) · [Maestro](https://maestro.dev/) · [FFmpeg](https://ffmpeg.org/) · [fastlane](https://fastlane.tools/) | 按需接入真机与浏览器自动化、测试、录屏分析及商店上传。 |
| [Flutter](https://flutter.dev/) · [React Native](https://reactnative.dev/) · [Expo](https://expo.dev/) · [Node.js](https://nodejs.org/) · [Gradle](https://gradle.org/) | 调用项目自带或独立安装的开发工具，提供调试、热重载、e2e 和 Android 构建。 |
| [ios-builder](https://github.com/MobAI-App/ios-builder) · [GitHub Actions upload-artifact](https://github.com/actions/upload-artifact) | 按需调用 ios-builder 派发远端 iOS 构建。仓库提供的复合 Action 通过 upload-artifact 收集测试产物。 |

## 分享给其他开发者

运行 `./scripts/package.sh` 生成 `build/DeviceLoomAI-source.tar.gz`。压缩包包含安装脚本、应用及 MCP 源码、项目配置和测试。接收者解压后按本文档安装。可私下发送给试用者，也可通过团队仓库分发。
