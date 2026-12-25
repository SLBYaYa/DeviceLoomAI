# 桌面设备工作台

从项目的 `build/DeviceLoomAI.app` 打开工作台。工作台会扫描已启动的 iOS 模拟器、ADB 已授权的 Android 设备，以及已配对并通过 USB 连接的 iPhone、iPad。窗口可见时每六秒更新列表，也可以手动刷新。点击「运行台」进入本机 Web 运行台，首次使用该入口先执行 `./scripts/setup.sh`。

设备区左侧的加号和减号会调整整组设备的大小。点击「适配全部设备」会退出单台视图，并按当前可用空间排列设备。打开或关闭右侧抓包面板时，适配模式会重新计算布局。

USB 真机首次连接时，iPhone、iPad 需要解锁并信任 Mac，在 Xcode 中完成配对。工作台优先通过 Apple Core Media I/O 和 AVFoundation 接收 USB 实时画面，只显示最新一帧。卡片隐藏后会暂停视频。视频暂不可用时，工作台使用 Xcode 的设备截图继续预览。手动保存 PNG 仍通过 Xcode 截图，需要目标设备支持该命令。iOS 真机触控使用已有的 MCP 与 Appium 桥。Android 需要开启 USB 调试并授权 ADB，连接后可在工作台操作。 [Apple 信任电脑说明](https://support.apple.com/en-us/109054) · [Apple Core Media I/O](https://developer.apple.com/documentation/coremediaio/kcmiohardwarepropertyallowscreencapturedevices?language=objc) · [Android USB 调试](https://developer.android.com/studio/run/device#connect)

模拟器底部依次是主屏幕、旋转、暂停画面、标注问题、设备菜单和关机。放大、悬浮小窗、截图和录屏从设备菜单打开。折叠设备卡片右上角的三个图标从左到右依次为合上、半开、展开。悬停可查看名称。切换时高亮随选择移动，设备确认后停止闪动。旋转时画面在原位重新适配。关机仅作用于选中的 iOS 或 Android 模拟器，进行中的录屏会先保存。Android 模拟器抓包时会先恢复这台设备的代理。iOS 模拟器的方向切换依赖当前 Xcode 支持的设备方向命令。

在「全部设备」网格中，按住卡片标题或左边的拖拽图标，把卡片拖到目标位置。蓝线标出放手后的位置，设备顺序会保存在本机。点眼睛图标可让画面变黑并暂停预览采集，设备继续运行，卡片和底栏留在原位。再点一次图标即可恢复画面。每台设备的显示状态都会保存在本机。

点击设备底部的「…」或右键设备画面，打开完整操作菜单。窗口变窄时可以选择单台设备或缩为置顶小窗。

iOS 模拟器底部的房子图标单击回到主屏幕，双击打开系统的 App 切换器。也可以按住手机画面的底边向上拖，拖到屏幕中部后停一下再松开，会显示最近使用的 App 卡片。快速上滑会回到主屏幕。[iPhone 手势说明](https://support.apple.com/zh-cn/guide/iphone/iph1a1f981ad/ios)

在 iOS 或 Android 模拟器画面里点一下输入框，就可以用 Mac 键盘直接输入，也支持退格、回车、方向键和 ⌘V。键盘跟随最后点中的设备。iOS 的中文输入和粘贴使用模拟器剪贴板，较旧的运行时可能需要在 Simulator 的 I/O → Keyboard 中开启 Connect Hardware Keyboard。Android 的中文和其他 Unicode 文本需要先在卡片菜单「Android 调试 → 初始化 UI 桥接」启用 sim-use 桥接。

| 入口 | 可执行操作 |
| --- | --- |
| 设备画面 | 点按、按住、拖动和快速连点。iOS 模拟器使用可用的原生触摸通道，Android 设备按支持情况接收持续触摸输入。Android 预览通过连续视频流和 macOS VideoToolbox 解码，视频流不可用时回退到 PNG。 |
| 截图和录屏 | 选择位置保存 PNG 或 MP4。录制时卡片菜单图标变红，再次打开菜单可停止并写入文件。退出应用会先结束录像。 |
| 查看与调试 | 查看可选中复制的 UI 树、运行中的应用和持续更新的设备日志。关闭日志窗口后停止采集。iOS 可在开发 App 的源码行设置单次断点，命中后显示调用栈并恢复执行。关闭调试窗口可提前停止等待。需要与源码匹配的 Debug 构建及 LLDB 可读取的调试符号。iOS 还可导出诊断包，Android 可以读取崩溃日志。 |
| 热刷新 | 先在「查看与调试」中构建并启动模拟器 Debug App。保存代码后选择「设备菜单 → 查看与调试 → 热刷新」。[原生热刷新说明](NATIVE_DEBUG.md) |
| 应用 | 安装 iOS 模拟器 .app 或 Android .apk，从已装应用清单启动、停止或卸载应用，打开网址或深层链接。 |
| 设备环境 | 设置深浅色模式、锁屏或回到主屏幕。iOS 可以设置和清除 GPS 坐标、修改系统字号、导入媒体、发送 APNs 测试负载。Android 支持返回、最近任务、锁定旋转和恢复自动旋转。Android 模拟器可发送 GPS 坐标或已登记的指纹编号。 |
| 触摸手势 | 在 iOS 模拟器上执行双指缩放、双指旋转和边缘滑动。「传感器与方向」可模拟生物识别成功与失败，或在运行时支持时设置设备方向。预览可单独旋转 90°，会同步映射触点。 |
| 内存与服务 | 查看内存、CPU、进程、服务类别及精简状态，精简、恢复或在线启停指定类别。选择需保留的类别导出 JSON 配置，或导入配置应用、核验，并检查推送等功能依赖的服务。 |
| 磁盘与模拟器 | 查看空间占用和清理计划，选择类别确认后清理数据。支持克隆、重命名、重启、关机、抹掉数据或删除模拟器。从「启动设备」启动已关机的模拟器，也可选择已安装的运行时和设备型号创建并启动模拟器。 |

Android 预览、点按和应用管理使用 `adb`。设备必须出现在 `adb devices -l` 中并处于 `device` 状态。支持 `SIM_USE_ADB`、`ANDROID_HOME` 和 `ANDROID_SDK_ROOT`。UI 树等依赖 sim-use Android 桥接的功能还需要在目标设备上完成 `sim-use android init --device SERIAL`。Android 使用通用手机前框和轻微的玻璃圆角。画面按 ADB 实际返回的宽高适配，状态栏和导航栏来自设备画面。保存截图会输出完整的矩形像素。模拟器报告通用硬件型号时，列表使用 AVD 名称区分设备。

iOS 模拟器的资源测量、服务精简、恢复和磁盘清理由单独安装的 SimSlim CLI 执行。先用「分析可清理空间」核对内容，清理对话框会给出选中类别的影响。设备被其他会话领取时，工作台会阻止对该设备的触摸或配置更改。用户可以继续查看画面。[SimSlim 上游项目](https://github.com/MobAI-App/simslim)

打开「启动设备 → iOS · SimSlim」，选择已关机的模拟器。工作台调用 `simslim boot`，再用 `simslim on --no-reboot` 应用精简配置。「创建 iOS 模拟器」也使用这条启动路径。

「启动设备 → Android 模拟器」提供内置 Android 16 手机、Pixel Tablet 和 Pixel 9 Pro Fold。三种机型共用运行环境，应用和数据分别保存。工作台会复用本机兼容的 Android 组件，缺少时首次下载。启动或选择已运行的内置模拟器后，工作台会在全部设备的平铺视图里显示它。同一菜单中的「本地 AVD · avdslim」列出 Android SDK 里的其他 AVD。它会使用低内存参数冷启动并在开机后应用精简配置，继续使用设备的数据分区。「普通启动」沿用已有的设备设置。[avdslim 启动说明](https://github.com/kdbhalala/avdslim#12-start--launch-emulator-start-run-launch)

运行中的 Android 模拟器也有「内存与服务」菜单。可以查看主机和模拟器内存、精简当前模拟器的后台组件，并恢复 avdslim 记录的设置。工作台保留动画、蓝牙、后台进程上限、同步、定位以及初始化设置。精简与恢复需要 avdslim 1.0.18 或更新版本。[avdslim](https://github.com/kdbhalala/avdslim) · [1.0.18 恢复行为修正](https://github.com/kdbhalala/avdslim/releases/tag/v1.0.18)

## 设备测试

点击顶部「测试」，选择参与的 iOS 模拟器和 Android 设备。USB iPhone 仅预览。折叠和旋转会切换设备的实际屏幕，请使用测试账号。

- **多屏检测**。在各台设备进入同一页面，可以按合上、半开、展开检查，或加选横竖屏。完成后打开报告查看截图。文字识别可能误判，橙框表示需要人工核对。
- **同步操作**。至少选两台，指定主设备并开启同步。触控按屏幕比例映射，布局不同可能命中不同按钮。键盘输入与粘贴默认关闭。关闭测试窗口会停止同步。
- **AI 自动测试**。选择运行中的进程，可用本机模型生成步骤或直接修改模板。检查步骤后运行，查看每台设备的执行记录、失败截图和性能报告。可取消或只重跑失败设备。[步骤和报告](AI_AUTO_TEST.md)

## 性能监控

先在设备上启动待测应用，再点击顶部的「性能」。窗口较窄时，入口显示为仪表盘图标。面板会并行读取各台设备，约每秒采样一次。Android 初始选择前台应用，iOS 模拟器优先选择 PID 较大的非 Apple 应用。核对应用标识，尤其是同时装有多个构建版本时。点击设备行切换详情，应用启动后可点刷新，选择新的运行进程。切换应用会重置这台设备的记录，如需保留请先导出。

- CPU 以一个核心为 100%，多线程可能超过 100%。常驻内存是主进程 RSS，单位为 MiB。进程启动后的第一个样本只建立 CPU 基线。
- iOS 模拟器还显示线程数。模拟器使用 Mac 的资源，适合在同一环境验证改动。iPhone 真机目前不接入实时面板。
- Android 使用已授权的 ADB 连接。界面绘制 FPS 统计新完成的 HWUI 帧，同一刷新时刻只计算一次。P95 表示此采样区间内 95% 的帧在该时间内完成。超时帧依赖系统提供的截止时间。静态页面、独立视频图层、系统历史缓冲限制都可能导致样本减少。缺失值显示为「—」。
- 在曲线上移动鼠标可联动查看同一时刻的指标。点旗帜为所有正在采样的设备添加标记。CPU 从低于 80% 升至 80% 以上、相邻样本 RSS 增加至少 32 MiB 或一次采样有至少 3 个超时帧时会生成观察记录。需要结合操作复现才能判断原因。
- 点「…」导出离线 HTML 或 JSON，也可以关闭设备卡片的指标。每台设备在内存中保留最近 600 个样本与最多 100 条事件。关闭侧栏或切到数据库、抓包时采样暂停，重新打开继续。退出工作台前请导出想保留的数据。报告含设备与应用标识，分享前请检查。

### 诊断与复测

在「实时」中点旗帜，建议每次返回同一页面后等待 5 秒再标记。面板取最近 5 个连续样本的 RSS 中位数。两次标记至少间隔 5 秒，连续三次上升且累计增加至少 32 MiB 时生成提示。重启、采样中断或长时间无数据会重建基线。

「诊断」给出触发时间、证据和复测建议。以下阈值用于排查，缓存预热、动画、播放和外部输入都可能影响结果。

- 连续 45 个样本分成三段。各段最低 RSS 依次增加至少 8 MiB 且累计增加至少 32 MiB，或最低线程数连续上涨且累计增加至少 8 时提示。内存泄漏需要结合对象引用和释放情况验证。
- 至少 14 秒无工作台点按或键盘输入且每次采样 CPU 均达到 20% 时提示。Android 会定期读取前台应用，iOS 模拟器可通过 Debug 事件标记前后台。识别到后台后，持续 CPU 阈值为 10%。
- Android 任一帧达到 100 ms 或单次采样至少 3 帧超时会提示。GPU 完成等待为 SwapBuffers 到 GpuCompleted 的时间差，无法推算 GPU 利用率。磁盘读写来自进程计数器的增量，应用目录占用约每分钟更新一次。Android 实机温度、功率来自可读的整机电池数据，模拟器不显示电池读数。
- 每隔约 4 秒检查 Android 系统事件中的崩溃、ANR 和 Activity 启动记录，iOS 模拟器根据应用标识和采样 PID 匹配新生成的 IPS 崩溃报告。系统日志可能缺失或已轮转。面板只保留事件类型与时间等结构化数据。
- 先打开「抓包」，再切到「性能」。取采样期间完成的普通 HTTP 记录，最多 600 条。排除 Mock、WebSocket、SSE 和仅有 TLS 隧道的记录。设备统计包含其他应用，正文大小只累计已知值。耗时至少 2 秒、图片至少 2 MiB、其他响应至少 5 MiB 时提示。同一 GET 地址 10 秒内出现至少 3 次、至少失败 3 次或至少 2 次完整下载同一图片会提示，分段响应不计入重复项。请求地址只在本机临时用于匹配。
- 点击「AI 分析」对当前设备的采样快照生成摘要。系统模型不可用或请求失败时，使用本地规则摘要。旁边的复制按钮可把去除设备名、应用标识、网址和原始日志的分析提示词复制到剪贴板。报告仍包含设备和应用标识，以及生成摘要的时间。

### 启动与媒体

「打开并测量」会启动或切回已选应用，保留原有进程和数据。Android 读取系统返回的启动分类与总耗时。若应用已在前台，系统可能没有新的耗时。要测冷启动，可先在设备上退出应用，保留工作台里的选择。iOS 模拟器展示启动命令返回时间。启动峰值和设备请求仅取从相应起点算起 10 秒内实际采到的记录。

首屏可见、可交互、视频首帧、播放卡顿、解码尺寸、离页后请求、缓存命中和播放器释放等指标依赖应用事件。见 [Swift 与 Java 接入示例](../examples/performance/README.md)。每台设备保留最多 600 个应用和系统事件，面板显示最近 30 条，完整保留项可导出。没有可用数据时隐藏相应项。

开发验证可运行 `tests/test_performance_panel.sh`。追加 iOS 模拟器 UDID 和 Android 序列号，可同时测试两台正在运行的设备。

## 实机工作台回归

从源码根目录执行 `./build.sh`。下列回归驱动只接受名字以 `SimGrid Desktop Actions QA` 开头的、已启动的专用模拟器，输出目录需要事先创建。它会更改这台模拟器的外观、启动设置、获取 UI 树、打开并关闭日志窗口、录制并验证一段 MP4。

```sh
xcrun swiftc -D SIMGRID_TESTING -parse-as-library -import-objc-header src/TouchChannel.h \
  src/*.swift tests/DesktopSmoke.swift build/Shim.o build/TouchChannel.o build/AndroidVideo.o \
  -framework VideoToolbox -framework CoreMedia -framework CoreVideo -o build/desktop-smoke
build/desktop-smoke "$DEVICE_UDID" "$OUTPUT_DIRECTORY"
```

## 手机外观和 Android 回归

iPhone、Android 手机和 Duo 使用独立的外壳轮廓、边框和侧键布局。操作系统绘制状态栏、导航条和前置摄像头区域。Android API 36 的 Pixel 7 已实测竖屏 1080 × 2400、横屏 2400 × 1080。两种方向均可点击卡片中的设置行并进入对应页面。

以下回归只接受名称以 `SimGrid_Card_QA_` 开头的专用 Pixel 7 AVD。请在设备使用英语时执行。回归会旋转该设备、打开 Settings、点击 Network & internet，并导出 ADB 原图和带外壳的工作台截图。

```sh
xcrun swiftc -D SIMGRID_TESTING -parse-as-library -import-objc-header src/TouchChannel.h \
  src/*.swift tests/AndroidCardSmoke.swift build/Shim.o build/TouchChannel.o -o build/android-card-smoke
mkdir -p build/android-card-qa
build/android-card-smoke "$ANDROID_SERIAL" "$QA_AVD_NAME" build/android-card-qa
```

## 平板与折叠屏布局

平板、展开的 Pixel 9 Pro Fold 和 iPhone Duo 占两列，宽度等于两台普通手机加中间的间距。切回外屏后占一列。普通手机旋转后仍占一列。拖动右侧面板或缩放画布时，设备会按原有顺序换行，屏幕较窄时大屏设备会适应可用宽度。

点击 Pixel 9 Pro Fold 右上角的姿态按钮，或在底部打开「设备操作（•••）→ 折叠姿态」，可选择合上、半开或展开。工作台预览和截图跟随 Android 当前使用的屏幕。合上后如果 Android 显示锁屏，按系统提示解锁即可。Pixel Tablet 默认横屏，点击底部旋转按钮可切换横竖屏。

## iPhone Duo 内外屏

点击 iPhone Duo 右上角的姿态按钮，或打开底部的「设备操作（•••）→ 折叠姿态」，可合上、半开或展开设备。菜单会标记当前姿态。工作台读取铰链角度和屏幕背光状态，并在新屏幕的画面就绪后同步切换预览和触控。方向菜单控制当前屏幕的系统方向。「保存截图」捕获当前屏幕。录屏从开始时选定的面板持续录制，换屏后可以结束录制并新开一段。

Codex 可用 `set_fold_posture` 工具切换姿态，并调用 `tap_fraction` 在最新截图上按比例点按。也可以在已启动、空闲的模拟器上独立运行命令。

```sh
python3 agent/fold_device.py --device "$DEVICE_UDID" half-open
python3 agent/fold_device.py --device "$DEVICE_UDID" --orientation landscape-left
```

在 iOS 27.2 专用 Duo 上，合上时实测约 0°，半开约 123°，展开 180°。外屏尺寸为 1398 × 2034，内屏原生尺寸为 2007 × 2853。铰链传感器和面板状态读取来自 [Callstack agent-device](https://github.com/callstack/agent-device/blob/main/apple/fold-helper/Fold.m)。

以下回归需要名称以 `SimGrid Fold QA ` 开头的已启动 iPhone Duo。它会打开本机测试网页，轮流切换三种姿态，并检查每次桌面点击都抵达网页。

```sh
xcrun swiftc -D SIMGRID_TESTING -parse-as-library -import-objc-header src/TouchChannel.h \
  src/*.swift tests/FoldSmoke.swift build/Shim.o build/TouchChannel.o build/AndroidVideo.o \
  -framework Cocoa -framework IOSurface -framework VideoToolbox -framework CoreMedia -framework CoreVideo \
  -o build/fold-smoke
python3 tests/fold_fixture.py "$DEVICE_UDID" build/fold-smoke
```


## 外观和 Android 预览

工具栏的外观菜单支持「跟随系统 / 浅色 / 深色」。悬浮小窗右键菜单、原生 Agent 和网页运行台也可设置同一偏好。设备实时画面继续使用设备自身的主题。

iOS 单屏模拟器在新帧就绪时直接更新共享画面。单设备视图和正在操作的卡片优先刷新，网格里其余卡片最多约 30 帧/秒。工作台会合并来不及显示的帧，优先显示最新画面。旋转由 GPU 合成。多屏设备继续按当前面板读取画面。

Android 预览优先使用屏幕的连续 H.264 视频流。解码后只保留最新帧。设备卡片滚出视口、隐藏或窗口被遮挡会停止该卡片的视频流。交互期间视频帧暂时停滞时会主动请求 PNG，视频恢复后继续显示实时画面。本机 Android 模拟器在屏幕坐标与默认方向吻合时，通过本地控制台持续接收按下、移动和松开。旋转屏幕、连接 Android 真机或控制台不可用时，根据设备能力使用 ADB 的持续触摸或点按、滑动命令。

## 把手动操作录成测试

选择卡片菜单里的「回归测试 → 开始录制操作」。在设备上点按、长按或拖动时，工作台会记录动作。控件标识可用且唯一时，点按优先使用标识，其余操作可按屏幕比例重放。可以添加文字断言，或者通过设备菜单粘贴文本，导出的脚本会用参数保存该步骤。选择「停止并保存录制」生成 `.mob`，在运行台或 CLI 中运行。

在本机同一台 Pixel 7 / Android 16 专用模拟器，同一动画、各 5 秒的 AppKit 预览更新统计中，旧路径提交 20 帧。修正视频流关闭后残留编码器的问题后，新路径连续两次提交 253 和 198 帧。P90 更新间隔从 304 ms 降到 31–32 ms。两次结束后都确认测试设备上已无本次录屏进程。这是工作台接收并提交新画面的测量，显示器刷新率和设备负载会影响视觉表现。[Android screenrecord](https://android.googlesource.com/platform/frameworks/av/+/refs/heads/main/cmds/screenrecord/screenrecord.cpp) · [Apple VideoToolbox](https://developer.apple.com/documentation/videotoolbox)

## 网络抓包

从顶部「抓包」开始，工作台会自动接入在线模拟器。右侧可筛选设备、展开域名，并按同域名、方法和路径对比两台设备。抓包时可以隐藏面板并继续记录。停止会恢复本次修改的 Android 模拟器代理设置，保留请求供查看和导出，点击「关闭」即可收起面板。抓包需要 Python 3.12 或更新版本。应用自带抓包脚本，首次启动抓包时会复用或自动准备 Python 依赖。

- **域名和时间线**。默认按域名分组，抓到新接口时对应域名会短暂高亮。切换到「时间线」可按请求开始时间查看，点「最新接口」可定位当前筛选结果中最新抓到的接口。用上下方向键可在可见请求间切换。
- **筛选和查看**。可组合设备、记录类型、HTTP 方法、状态和搜索文本。在「工具 → 筛选预设」保存常用条件。详情可限定当前域名，拖动分隔线可调整列表高度。右键请求可复制脱敏 cURL、Fetch、Swift、Python 和请求头，也可固定、备注或关联同设备的问题标注。按住 Command 点选或用 Shift 选择一段请求，可以导出选中项或在「工具」批量固定。需要补鉴权或正文时，复制前会提示。
- **会话和批量对比**。在「工具 → 抓包会话」保存全部保留请求、当前筛选结果或已选项，也可从 HAR 导入。对比时可指定两台设备，按域名、方法、路径和 GraphQL 操作配对，查看新增、缺失、状态和字段差异及耗时回退。可忽略动态字段并复制 JSON 报告。关联到问题的请求会作为附件随截图交给 Agent。
- **请求编辑器**。右键请求可在 Mac 上编辑并手动发送，查看状态、响应头、正文及相对原响应的变化。编辑器可导入常见 cURL 命令作为草稿。请求来自 Mac，模拟器上的设备环境由原 App 请求反映。

- **Android 模拟器**会通过各自的 ADB 转发接入本机代理。使用系统代理的 HTTP 客户端可以直接抓取。
- **iOS 模拟器**首次启动抓包时会自动准备分流组件。如果 macOS 要求你批准 Mitmproxy Redirector，批准后正在运行的抓包会话会自动接入这些模拟器。
- **HTTPS 自动解密**。抓包会自动尝试解密从接入模拟器经过代理的 HTTPS 新连接，收到响应后按设备记住域名。iOS 模拟器会自动安装调试证书。连接详情会显示未解密的原因或置灰的「已解密」状态。握手失败后，后续连接保持加密透传。需要限制范围时，可在「HTTPS 解密」关闭自动解密并手动指定域名。
- **Android HTTPS**。工具自动配置模拟器代理、准备 `DeviceLoomAI-Capture.crt` 并尝试解密新连接。已信任这张证书的 Debug 构建可直接抓包。Android 11 起，将 CA 加入模拟器的用户证书库需要在系统设置确认。打开设备的「Android 证书设置」，在「更多安全和隐私设置 → 加密与凭据 → 安装证书 → CA 证书」确认后，在文件选择器点击左上角菜单切到「下载」，选择 `DeviceLoomAI-Capture.crt`。默认的「最近」可能是空的。旧 TLS 记录会保留。安装后若新连接仍透传，点击「重试 HTTPS」并重新打开 Debug App。使用独立证书策略的客户端仍可能拒绝抓包证书。自有 Debug 构建也可以直接信任随构建提供的抓包证书。[Android HTTPS 设置](../README.md#android-https-setup)
- **抓包状态与失败排查**。展开「设备抓包状态」查看每台模拟器的代理接入情况、接口数、连接数、失败数和最新记录时间。设备和域名筛选覆盖当前保留的记录，可加载更早的结果。收到 HTTP 响应头时会显示实际状态码，未收到响应头的网络失败会显示原因分类。「清空」会移除各设备的未固定记录，后续流量继续抓取，已固定请求和会话归档会保留。
- **弱网模拟**。可为单台模拟器或全部模拟器选择受限、慢速或高延迟档位。代理会给可读取的请求增加延迟，并按小正文和 WebSocket 消息的大小模拟传输耗时。大正文仍流式传输。HTTP 详情显示本次模拟增加的延迟，停止抓包后恢复正常。
- **流式响应和协议**。带「WS」或「SSE」标识的请求可在「消息」页实时查看或搜索。WebSocket 支持按方向筛选并记录关闭码。二进制和超大正文会显示元数据。请求详情可看 GraphQL 操作、multipart 字段与文件大小，以及 gRPC 消息帧大小。HAR 可导出握手及 HTTP 请求详情。
- **本地响应和断点**。规则按模拟器、域名、方法和路径精确匹配，可从文本或本地文件返回模拟响应、增加延迟，或为可缓冲的 HTTP 设置请求及响应断点。点击「断点」后可放行、修改请求正文、返回 503 或替换响应。断点 30 秒后自动放行，规则在停止抓包后结束。
- **耗时**。单请求详情显示代理侧收发、等待耗时和弱网额外延迟。「工具 → 接口耗时排行」按当前筛选结果计算每台设备和接口的 P95、最大耗时及失败数。
- **应用日志**。选中 iOS 模拟器或其请求，点击「应用日志」查看该模拟器上运行中的 App 的近期和实时日志。停止后可以继续同一会话，保留已抓到的请求。
- **数据和导出**。本机保留最近 1,000 条未固定记录和已固定的请求。面板按筛选结果分页，每页 250 条，HAR 可导出全部保留记录。授权头、Cookie 和识别出的敏感字段会脱敏。支持查看 JSON、表单、纯文本、头信息和代理侧耗时。大型正文、其他正文类型和部分压缩格式显示其采集状态。

AI 领取设备后可用 `list_network_requests`、`get_network_request` 和 `export_network_request_code` 查看请求或导出复现代码。用 `list_saved_network_sessions` 查会话，再用 `compare_network_sessions` 批量对比，或用 `compare_network_requests` 对比单条接口。`list_websocket_messages` 和 `list_sse_events` 可读取已领取设备的流式消息。

## 数据库预览

点击顶部「数据库」或设备菜单里的「查看数据库」，在抓包所在的侧栏选择设备、应用、文件和数据表。可查看和复制字段，按关键词筛选当前表并翻页。「打开文件」可读取本机的 SQLite 导出文件。网络抓包可在切换侧栏期间继续运行。左右拖动中间分隔线可以调整侧栏宽度，双击恢复默认。

- iOS 模拟器可列出应用沙盒和所属 App Group 中的数据库。Android 通过 ADB 读取启用调试的应用数据库，并在本机临时副本里预览。iPhone、iPad 真机可通过本机文件入口查看应用导出的 SQLite 文件。 [Android 应用文件访问](https://developer.android.com/studio/debug/device-file-explorer)
- SQLCipher 文件可以使用应用提供的开发密钥，以只读方式预览。安装 SQLCipher CLI（`brew install sqlcipher`）后，点击「使用 SQLCipher 密钥」，按库的版本选择 SQLCipher 4 或 3。保留 32 字节明文文件头的库需要选择 SQLCipher 4，并提供包含 32 字节原始密钥和 16 字节盐值的完整 `x'…'` 密钥。密钥仅用于当前预览会话。应用自定义的加密格式可从应用导出 SQLite 副本后查看。 [SQLCipher 配置](https://www.zetetic.net/sqlcipher/sqlcipher-api/)

## 问题标注

点击设备底部眼睛和更多菜单之间的「标注问题」气泡按钮。按钮高亮后，点击画面上的问题位置。也可以从「设备菜单 → Agent → 标注问题」进入。工作台定格这一帧并显示气泡，输入说明后点击 **✓** 保存。取消会放弃草稿。点击工作台顶部「运行台」右侧的「问题列表」即可打开问题清单。窄窗口下按钮只显示列表图标。也可以从每台设备的 Agent 子菜单打开同一张表，支持按设备和状态筛选。点击表格里的截图缩略图可以查看带气泡的大图。

本机、共享访客和 Agent 提交的标注都从「待修复」开始。访客不能查看或修改问题清单。

- **修改单条状态**。点击列表中这一行的状态，或单选后使用右侧的「状态」菜单。回归失败可退回「修复中」，已完成的问题也能重新打开。
- **批量处理**。勾选截图旁的复选框，或用 ⌘ 点选、Shift 连选。顶部「全选」只选中当前筛选结果，再次点击可取消全选。多选后，右侧显示各状态的数量。点击顶部「修改状态」可统一更新进度，左侧的「全部状态」只用于筛选。
- **删除问题**。点击「删除所选…」或在列表中按 Delete，核对数量后确认。问题及其截图会一起移到废纸篓。批量操作会跳过 Agent 已领取的问题。若弹出确认框后有新的领取或状态变更，工作台会停止本次操作并提示刷新。

### 让 Codex 自测并提单

在已连接本机 DeviceLoomAI MCP 的项目里，可以直接交代测试范围和提单要求。

> 测试个人主页的横竖屏和折叠适配。发现布局问题，先复现，停在出错画面，直接在 DeviceLoomAI 提单。写清复现步骤、预期和实际结果，最后给我问题 ID。这次只测试，不改代码。

Agent 先用 `claim_device` 接管目标设备。发现问题后，在切换页面前调用 `create_issue_annotation`。工具会现场截图，按左上角为原点的比例坐标添加气泡。截图和说明保存在这台 Mac，提单前请避开敏感画面。测试结束后调用 `release_device`。单独运行测试或生成报告不会自动建单。

```json
{
  "device": "android:emulator-5554",
  "note": "横屏时保存按钮被底部导航遮住",
  "x": 0.84,
  "y": 0.94,
  "app": "org.example.demo",
  "steps": ["进入个人主页", "点击编辑", "旋转至横屏"],
  "expected": "保存按钮完整可见且可点击",
  "actual": "保存按钮下半部分被遮住"
}
```

`device` 使用 `list_devices` 返回的设备 ID，`note` 最多 120 个字符，`x` 和 `y` 范围为 0 到 1。其余字段可选。列表中带 **AI ·** 的记录来自 Agent，右侧可查看并复制提单详情。相同设备、位置和内容的未完成 Agent 单会返回已有的 `issue_id` 和 `created=false`，保留原有进度。已完成后再次出现可以新建。提单不会自动领取问题。

### 处理问题和回归

| 状态 | MCP 参数 | 何时更新 |
| --- | --- | --- |
| 待修复 | `pending` | 新提交，或需要重新排查 |
| 已复现 | `reproduced` | 已确认复现步骤 |
| 修复中 | `in_progress` | 开始修改，或回归未通过 |
| 待回归 | `pending_regression` | 已修改，等待验证 |
| 已完成 | `done` | 回归验证通过 |

接入本机 DeviceLoomAI MCP 的客户端可以读取所有设备的问题，无需领取设备。升级后请重新连接 MCP 服务，让客户端加载新工具。

| 工具 | 用途 |
| --- | --- |
| `create_issue_annotation` | 对已接管设备的当前画面截图并标注，返回问题 ID、是否新建、状态与领取情况。 |
| `list_issue_annotations` | 读取问题说明、设备、坐标和状态，支持按设备、状态筛选和按 `offset` 翻页。 |
| `get_issue_annotation` | 读取单条记录并返回内嵌标注 PNG。 |
| `claim_issue_annotations` | 领取指定问题或最早的未完成、未领取问题，返回批次 ID、Markdown 和本机文档路径。 |
| `update_issue_annotation_status` | 每次完成操作后用 `batch_id`、`issue_id` 和 `status` 回写这一条的实际进度。 |
| `complete_issue_annotations` | 只提交已通过回归的 ID。省略 ID 会将整批剩余问题标为已完成。 |
| `release_issue_annotations` | 保留已回写的进度，交还尚未完成的问题并清理临时文件。 |

例如，Agent 修好代码后应立即调用 `update_issue_annotation_status(batch_id, issue_id, "pending_regression")`。如果由他人验证，再调用 `release_issue_annotations(batch_id)`。验证者领取后，回归通过才改为 `done`，失败则改回 `in_progress`。

领取有效期为两小时。领取期间，工作台会显示「Agent 已领取」并暂停手动编辑。新领取的待修复问题暂时显示为修复中。释放或超时后，保留最后一次明确写入的状态，未写入时恢复领取前的状态。只有持有当前批次的 Agent 可以更新进度。

问题表会保留已完成的问题和原始标注截图。选中一条后点击「删除…」，可将该问题及其截图移到废纸篓。整批完成或释放后会自动清理临时文档和截图副本。过期批次的副本会在下次领取时清理。
