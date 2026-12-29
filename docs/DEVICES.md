# 设备接入

在同一条 MCP 连接中调用 `list_devices`，复制每台设备返回的 `udid`，分别调用 `claim_device`。一个连接可以同时操作多台设备，相同设备在其他会话领取或桌面正在发送手势时会报告冲突。用完后调用 `release_device`，该设备的录屏和真机控制连接会一起结束。

| 目标 | 接入条件 | 可用操作 |
| --- | --- | --- |
| iOS 模拟器 | 完整 Xcode、已启动的设备、sim-use | 读取 UI、点按、滑动、文字、PNG 截屏、MP4 录屏、日志、定位、外观、模拟推送、应用安装与启动 |
| Android 模拟器和 USB / 无线调试真机 | 安装 Android SDK Platform-Tools，在设备上授权 ADB。可执行文件位于 PATH 或 Android SDK 目录 | ADB 截屏、录屏、按键、坐标输入、日志、APK 安装、应用启动与终止、深色模式。Android 模拟器还支持模拟定位 |
| iPhone / iPad | macOS 与 Xcode，设备启用开发者模式并完成配对，`devicectl list devices` 显示已连接 | USB 连接可在桌面预览并保存截图。MCP 可列出、安装及启动兼容的签名 App，提供 capture 子命令的 Xcode 与设备组合可录屏。控制 UI 与读取 syslog 需要 Appium XCUITest |

Android 的设备 ID 以 `android:` 开头，真机 iOS 的设备 ID 以 `iphone:` 开头。ID 中的前缀需要一并传入。模拟器沿用原来的 UUID。

**内置 Android 16。** 在「启动设备 → Android 模拟器」中选择内置手机、Pixel Tablet 或 Pixel 9 Pro Fold。三台设备共享运行环境和系统镜像，分别保存应用和数据，可以同时在平铺视图中使用。再次选择已启动的机型会回到对应的设备卡片。已有匹配的官方运行组件会复用。首次需要下载时，在工作台确认 Android SDK 许可即可自动准备模拟器、调试工具和适配当前 Mac 的系统镜像。运行组件与模拟器数据保存在 `~/Library/Application Support/SimGrid/Android`。[Android SDK 许可](https://developer.android.com/studio/terms)

调用 MCP 工具 `start_managed_android` 时，参数 `profile` 可选 `phone`（默认手机）、`tablet`（平板）和 `fold`（折叠屏）。首次需要下载时，先在工作台确认许可，等待启动后用相同参数再次调用。

| `mode` | Android 内存 | 音频与摄像头 |
| --- | --- | --- |
| `low-memory`（默认） | 1.5 GB，降低渲染分辨率 | 关闭 |
| `balanced` | 2 GB | 保留音频和模拟摄像头 |
| `performance` | 4 GB | 保留音频和模拟摄像头 |
| `minimal`（实验） | 目标 1.25 GB，仅用于轻量界面测试 | 关闭 |

已运行的设备会原样复用。返回值中 `requested_mode` 是请求的模式，`mode` 是实际启动模式，`memory_mb` 是可读取到的 Android 内存配额。部分模拟器版本会提高配额，明确拒绝 1280 MB 时会以 1536 MB 重试。旧版设备的模式可能显示为 `unknown`。切换前请先关闭该模拟器，再用所需模式启动。应用和数据会保留。

低内存和极省内存模式同时调整渲染分辨率和密度。自动化操作前请读当前屏幕尺寸，合屏和展开后重新读取。极省内存模式可能导致大型应用卡顿或被系统回收。需要原生像素截图、验证密度资源或多任务切换时，请使用 `balanced` 或 `performance`。

将返回的 `device` 传给 `claim_device`，再用 `set_fold_posture` 切换折叠屏的 `pose`，支持 `closed`、`half-open` 和 `open`。切换后重新截图，再按新屏幕坐标操作。

**Android 输入。** 主机安装 sim-use 时，第一次对已领取设备调用 `initialize_android_controls` 安装辅助功能桥，之后可按标签或 ID 点按、读取界面树及输入 Unicode 文本。仅安装 ADB 的主机通过 UIAutomator 获取 XML，支持按标签或资源 ID 点按及可打印 ASCII 输入。该模式使用 Android 自带的 `screenrecord` 录制 MP4。

**iOS 真机输入。** 在 Mac 配好 Appium、XCUITest driver 和可在该设备运行的 WebDriverAgent 签名配置，启动绑定 127.0.0.1 的 Appium。领取 `iphone:…` 后调用 `connect_ios_controls(device, appium_port=4723)`。DeviceLoomAI 将实际硬件 UDID 绑定到 XCTest 会话，可按标签、ID、坐标操作，读取 XML、输入文字并查看 syslog。长时间空闲导致会话过期时，再次调用连接工具。USB 签名、首次信任和开发者模式需要在自己的 Mac 和手机上完成。[XCUITest 设备配置](https://appium.github.io/appium-xcuitest-driver/latest/preparation/real-device-config/) · [Appium XCUITest 能力](https://appium.github.io/appium-xcuitest-driver/latest/reference/capabilities/)

**录屏。** 调用 `record_screen(device, seconds=15)` 后可以继续点击或运行工作流。`recording_status` 返回进展，`stop_recording` 可提前停止并等待文件写完。默认输出在 `~/Library/Developer/SimGrid/Runs/recording-…/`。每次录制时长 1 至 180 秒。失败时同目录的 `recording.log` 保留底层工具输出。

**手机浏览器。** 先领取设备，再调用 `connect_browser`。iOS 使用 XCUITest 与 Safari，真机需打开 Safari 的 Web 检查器。Android 使用 UiAutomator2、Chrome 和兼容版本的 ChromeDriver。通过 `browser_contexts` 选择网页上下文，需要指定标签页时再调用 `browser_windows`。使用 `browser_navigate` 打开 URL，`browser_source` 读取页面，`browser_find` 和 `browser_tap` 以 CSS 选择器定位并点击元素。完成后释放设备。[Safari 网页上下文](https://appium.github.io/appium-xcuitest-driver/latest/guides/hybrid/) · [Android UiAutomator2](https://appium.github.io/appium-uiautomator2-driver/)

**性能。** 对运行中的 Android 应用调用 `android_performance` 可读取该包的系统内存报告和最近 CPU 采样区间。iOS 的 `profile_ios_process` 指定 PID 和 1 至 30 秒的采样时长，使用 Xcode Instruments 的 Time Profiler 或 Allocations 模板，输出可在 Instruments 中打开的 .trace。可采样的进程取决于设备与应用的调试权限。

**主机。** iOS 设备需要运行 Xcode 的 Mac。Android 后端可在仅配置 Python 和 ADB 的 Linux、Windows 或 macOS 主机运行。macOS 桌面工作台是单独的应用。Windows 使用本机文件锁，Android SDK 可通过 `ANDROID_HOME`、`ANDROID_SDK_ROOT`、PATH 或用户默认的 SDK 目录定位。

### 配置可选的 Appium 控制桥

按 Appium 版本要求安装 Node.js 和 npm。在运行 DeviceLoomAI MCP 的同一台主机执行需要的平台命令，启动服务后保持终端运行。iOS 真机还需在 Xcode 中选择有权签名和安装 WebDriverAgent 的开发团队。可先用 `appium driver doctor xcuitest` 或 `appium driver doctor uiautomator2` 检查主机依赖。

```sh
npm install --global appium
# iOS 主机
appium driver install xcuitest
# Android 主机
appium driver install uiautomator2
appium --address 127.0.0.1 --port 4723
```

需要服务器为真机签名时，可用下面的命令启动 Appium。替换成自己的团队 ID 和已获授权的 WebDriverAgent bundle ID。

```sh
appium --address 127.0.0.1 --port 4723 --default-capabilities '{"appium:xcodeOrgId":"YOUR_TEAM_ID","appium:xcodeSigningId":"Apple Development","appium:updatedWDABundleId":"your.provisioned.WebDriverAgentRunner"}'
```

Android Chrome 的主要版本应与主机 ChromeDriver 匹配。使用独立的 ChromeDriver 时，可传入 `--default-capabilities '{"appium:chromedriverExecutable":"/absolute/path/to/chromedriver"}'`。在同一条 MCP 会话中依次调用 `claim_device`、`connect_browser`、`browser_contexts`，将返回的网页上下文原样传给 `browser_navigate` 和 `browser_find`。iOS 真机原生应用的控件操作则使用 `connect_ios_controls`。

已实测专用 Pixel 7 Android 16 / API 36 模拟器。MCP 安装辅助功能桥、启动系统设置并点击进入网络设置，返回、滑动、日志、内存、1080 × 2400 PNG 和可解码的 H.264 MP4 均通过。编译后的 Swift 桌面设备后端单独验证了设备发现与领取、设置应用启动、帧抓取和坐标点击。Chrome 133 配合 Appium UiAutomator2 10.7.1 与 ChromeDriver 133.0.6943.141，通过网页会话选择、导航、读取 HTML、CSS 查找与点击，回读按钮文字已变化。仍待验收的环境包括 Android USB 真机、Windows/Linux 实机和已配置签名的 iOS 真机 Appium 会话。对已配对真机进行了设备发现和会话领取释放验证；设备操作在专用 iOS 模拟器上实测。在 iPhone 16 / iOS 18.6 模拟器上，Appium 4.1.0 与 XCUITest 13.9.1 已完成 Safari 网页端到端测试，能够选择上下文和标签页、导航、读取 HTML、定位并点击 CSS 元素，测试页面的按钮文字随点击发生变化。同一专用模拟器实测产出可由 xctrace 导出目录的 Time Profiler 追踪文件。

调用 `ios_device_readiness` 可在打开 Safari 前检查当前已配对设备、连接状态、开发者模式、开发者服务、本机开发签名身份，以及指定端口的 Appium 状态。WebDriverAgent 的 provisioning 与手机 Safari 的 Web 检查仍需在目标机上验证。

### 应用帧耗时、电池与录屏转场

领取设备并启动应用后，可在同一 MCP 会话依次调用以下工具。

1. 调用 `start_device_metrics(device, package="com.android.settings", seconds=15, interval_seconds=1)`。Android 从运行中的包采集新完成的 HWUI 帧和电池读数。只采电池时省略包名。在已通过 `connect_ios_controls` 连接的实体 iPhone 上，省略包名后可获取 XCUITest 提供的电量和充电状态。
2. 正常点按、滑动或运行工作流。调用 `device_metrics_status` 读取状态。采样到期自动结束，也可调用 `stop_device_metrics` 提前完成。运行目录会保存逐帧渲染数据 `frames.csv`、电池样本 `battery.json` 和汇总 `metrics.json`。采样无需重置系统图形统计。
3. 对录像调用 `analyze_recording(path, start_seconds=0, duration_seconds=15, threshold_percent=0.35)`。本机需安装 FFmpeg 和 ffprobe。结果给出相邻视频帧的时间间隔、超过阈值的帧、连续变化段及变化最大的帧编号。原始画面先缩放到 256 像素宽，再比较相邻帧的亮度、色度变化。很小的控件变化可以降低阈值重新检测。
4. 调用 `recording_frame(path, frame=9, start_seconds=0)` 取出指定编号的原分辨率 PNG；帧编号从分析起点的第 0 帧算起。已掌握录像时间轴上的操作时刻时，可向分析工具传入 `marker_seconds`，读取标记至下一次可检测画面变化的毫秒数。测端到端点击延迟还需要与录像同步的输入事件。

Android 渲染汇总按窗口给出新完成帧数、观测期内的平均 HWUI FPS、渲染耗时中位数、P95、最大值和超过系统截止时间的帧数。应用静止、SurfaceView、游戏引擎或轮询之间系统历史缓冲被覆盖，都可能降低观测到的帧数。电池统计中，设备若能读取实际电流或功率，报告会给出电池端功率绝对值。完整的实体设备样本还会得到该时间区间的能量估计。功率与电量属于整台设备。没有传感器读数时字段为空，Android 模拟器电池会标为模拟数据。

对配备开发者服务并支持相应模板的 iOS 真机，`profile_ios_process(device, pid, metric="frames")` 录制 Animation Hitches，`metric="power"` 录制 Power Profiler。产物可在 Instruments 查看。当前环境实测的 iOS 18.6 Simulator 拒绝图形 Instruments，模拟器可通过录屏分析观察画面时序。真机模板的可用性与数据质量仍待授权实体设备实测。

专用 Pixel 7 / Android 16 实测中，滑动系统设置时，4.245 秒观察期内保存了 59 个 HWUI 帧和 6 个电池读数。该模拟器报告 100% 电量、5 V、25 °C，未提供电流。同次录屏为 1080 × 2400 H.264，成功分析 29 个编码帧，默认阈值下 8 帧有可检测变化，共 6 段，也成功抽取其中第 9 帧 PNG。此样本用于验证采集、分析与归档流程。
