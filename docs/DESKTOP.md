# 桌面设备工作台

从项目的 `build/DeviceLoomAI.app` 打开工作台。工作台会扫描已启动的 iOS 模拟器、ADB 已授权的 Android 设备，以及已配对并通过 USB 连接的 iPhone、iPad。窗口可见时每六秒更新列表，也可以手动刷新。点击「运行台」进入本机 Web 运行台，首次使用该入口先执行 `./scripts/setup.sh`。

设备区左侧的加号和减号会调整整组设备的大小。点击「适配全部设备」会退出单台视图，并按当前可用空间排列设备。打开或关闭右侧抓包面板时，适配模式会重新计算布局。

USB 真机首次连接时，iPhone、iPad 需要解锁并信任 Mac，在 Xcode 中完成配对。工作台优先通过 Apple Core Media I/O 和 AVFoundation 接收 USB 实时画面，只显示最新一帧。卡片隐藏后会暂停视频。视频暂不可用时，工作台使用 Xcode 的设备截图继续预览。手动保存 PNG 仍通过 Xcode 截图，需要目标设备支持该命令。iOS 真机触控使用已有的 MCP 与 Appium 桥。Android 需要开启 USB 调试并授权 ADB，连接后可在工作台操作。 [Apple 信任电脑说明](https://support.apple.com/en-us/109054) · [Apple Core Media I/O](https://developer.apple.com/documentation/coremediaio/kcmiohardwarepropertyallowscreencapturedevices?language=objc) · [Android USB 调试](https://developer.android.com/studio/run/device#connect)

模拟器和 Android 设备正下方有快捷按钮。左侧从主屏幕开始，接着是录屏和截图。iOS 模拟器在主屏幕与录屏之间还有「热刷新」闪电按钮。右侧提供旋转和眼睛按钮。USB iPhone、iPad 卡片下方提供截图和眼睛按钮。录屏期间按钮变红，再点一次即可结束。iOS 模拟器的旋转依赖当前 Xcode 支持设备方向命令，应用按自身规则响应方向变化。

在「全部设备」网格中，按住卡片标题或左边的拖拽图标，把卡片拖到目标位置。蓝线标出放手后的位置，设备顺序会保存在本机。点击眼睛按钮会收起该设备的屏幕并暂停预览采集，设备保持运行。再次点击「显示屏幕」即可恢复预览。每台设备的显示状态都会保存在本机。

在卡片右上角点击「…」或右键设备画面打开完整操作菜单。窗口变窄时可以选择单台设备或缩为置顶小窗。

iOS 卡片下方的九宫格单击回到主屏幕，双击打开系统的 App 切换器。也可以按住手机画面的底边向上拖，拖到屏幕中部后停一下再松开，会显示最近使用的 App 卡片。快速上滑会回到主屏幕。[iPhone 手势说明](https://support.apple.com/zh-cn/guide/iphone/iph1a1f981ad/ios)

在 iOS 或 Android 模拟器画面里点一下输入框，就可以用 Mac 键盘直接输入，也支持退格、回车、方向键和 ⌘V。键盘跟随最后点中的设备。iOS 的中文输入和粘贴使用模拟器剪贴板，较旧的运行时可能需要在 Simulator 的 I/O → Keyboard 中开启 Connect Hardware Keyboard。Android 的中文和其他 Unicode 文本需要先在卡片菜单「Android 调试 → 初始化 UI 桥接」启用 sim-use 桥接。

| 入口 | 可执行操作 |
| --- | --- |
| 设备画面 | 点按、按住、拖动和快速连点。iOS 模拟器使用可用的原生触摸通道，Android 设备按支持情况接收持续触摸输入。Android 预览通过连续视频流和 macOS VideoToolbox 解码，视频流不可用时回退到 PNG。 |
| 截图和录屏 | 选择位置保存 PNG 或 MP4。录制时卡片菜单图标变红，再次打开菜单可停止并写入文件。退出应用会先结束录像。 |
| 查看与调试 | 查看可选中复制的 UI 树、运行中的应用和持续更新的设备日志。关闭日志窗口后停止采集。iOS 可在开发 App 的源码行设置单次断点，命中后显示调用栈并恢复执行。关闭调试窗口可提前停止等待。需要与源码匹配的 Debug 构建及 LLDB 可读取的调试符号。iOS 还可导出诊断包，Android 可以读取崩溃日志。 |
| 热刷新 | 先在「查看与调试」中构建并启动模拟器 Debug App。保存代码后点击卡片底部闪电按钮。提示会显示热更、布局刷新或增量启动的结果与耗时。[原生热刷新说明](NATIVE_DEBUG.md) |
| 应用 | 安装 iOS 模拟器 .app 或 Android .apk，从已装应用清单启动、停止或卸载应用，打开网址或深层链接。 |
| 设备环境 | 设置深浅色模式、锁屏或回到主屏幕。iOS 可以设置和清除 GPS 坐标、修改系统字号、导入媒体、发送 APNs 测试负载。Android 支持返回、最近任务、锁定旋转和恢复自动旋转。Android 模拟器可发送 GPS 坐标或已登记的指纹编号。 |
| 触摸手势 | 在 iOS 模拟器上执行双指缩放、双指旋转和边缘滑动。「传感器与方向」可模拟生物识别成功与失败，或在运行时支持时设置设备方向。预览可单独旋转 90°，会同步映射触点。 |
| 内存与服务 | 查看内存、CPU、进程、服务类别及精简状态，精简、恢复或在线启停指定类别。选择需保留的类别导出 JSON 配置，或导入配置应用、核验，并检查推送等功能依赖的服务。 |
| 磁盘与模拟器 | 查看空间占用和清理计划，选择类别确认后清理数据。支持克隆、重命名、重启、关机、抹掉数据或删除模拟器。从「启动设备」启动已关机的模拟器，也可选择已安装的运行时和设备型号创建并启动模拟器。 |

Android 预览、点按和应用管理使用 `adb`。设备必须出现在 `adb devices -l` 中并处于 `device` 状态。支持 `SIM_USE_ADB`、`ANDROID_HOME` 和 `ANDROID_SDK_ROOT`。UI 树等依赖 sim-use Android 桥接的功能还需要在目标设备上完成 `sim-use android init --device SERIAL`。Android 使用通用手机前框和轻微的玻璃圆角。卡片按 ADB 实际返回的宽高显示，状态栏和导航栏来自设备画面。保存截图会输出完整的矩形像素。网格和悬浮窗口可随横竖屏切换调整大小。模拟器报告通用硬件型号时，列表使用 AVD 名称区分设备。

iOS 模拟器的资源测量、服务精简、恢复和磁盘清理由单独安装的 SimSlim CLI 执行。先用「分析可清理空间」核对内容，清理对话框会给出选中类别的影响。设备被其他会话领取时，工作台会阻止对该设备的触摸或配置更改。用户可以继续查看画面。[SimSlim 上游项目](https://github.com/MobAI-App/simslim)

打开「启动设备 → iOS · SimSlim」，选择已关机的模拟器。工作台调用 `simslim boot`，再用 `simslim on --no-reboot` 应用精简配置。「创建 iOS 模拟器」也使用这条启动路径。

「启动设备 → Android · avdslim」列出 Android SDK 里的 AVD。工作台先通过 `avdslim start` 使用低内存参数冷启动，待 Android 完成启动后，再对这台设备执行 `avdslim on`。冷启动跳过已有快照，设备的数据分区会继续使用。「普通启动」通过 Xcode 或 Android Emulator 沿用设备现有设置，可用于测试依赖 Android 相机、音频或 iOS 后台服务的功能。设备已精简过时，可先从卡片菜单恢复需要的服务。[avdslim 启动说明](https://github.com/kdbhalala/avdslim#12-start--launch-emulator-start-run-launch)

运行中的 Android 模拟器也有「内存与服务」菜单。可以查看主机和模拟器内存、精简当前模拟器的后台组件，并恢复 avdslim 记录的设置。工作台保留动画、蓝牙、后台进程上限、同步、定位以及初始化设置。精简与恢复需要 avdslim 1.0.18 或更新版本。[avdslim](https://github.com/kdbhalala/avdslim) · [1.0.18 恢复行为修正](https://github.com/kdbhalala/avdslim/releases/tag/v1.0.18)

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

## iPhone Duo 内外屏

在设备卡片菜单中选择「合上」「半开」或「展开」。工作台读取铰链角度和屏幕背光状态，并按实际亮起的屏幕切换预览、点按和拖动。方向菜单控制该屏幕的系统方向。「保存截图」捕获当前屏幕。录屏从开始时选定的面板持续录制，换屏后可以结束录制并新开一段。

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

从顶部「抓包」开始，工作台会自动接入在线模拟器。右侧可筛选设备、展开域名，并按同域名、方法和路径对比两台设备。抓包时可以隐藏面板并继续记录。停止会恢复本次修改的 Android 模拟器代理设置，保留请求供查看和导出，点击「关闭」即可收起面板。抓包组件使用 Python 3.12 或更新版本，可通过 `./scripts/setup-network-capture.sh` 单独安装。

- **Android 模拟器**会通过各自的 ADB 转发接入本机代理。使用系统代理的 HTTP 客户端可以直接抓取。
- **iOS 模拟器**首次启动抓包时会自动准备分流组件。如果 macOS 要求你批准 Mitmproxy Redirector，批准后正在运行的抓包会话会自动接入这些模拟器。
- **HTTPS**连接和 HTTP 接口分开计数。安装脚本会准备本机抓包证书。在 iOS 模拟器的连接详情点「在此模拟器解密」，工作台会在对应模拟器安装证书并开启该域名的解密。证书失败的记录可点「安装证书并重试」，后续抓到接口时可直接跳到最新请求。「HTTPS 解密」中的全局域名适用于已经信任证书的设备。Android App 需要已有的 Debug 证书信任配置。
- **应用日志**。选中 iOS 模拟器或其请求，点击「应用日志」查看该模拟器上运行中的 App 的近期和实时日志。停止后可以继续同一会话，保留已抓到的请求。
- **数据和导出**。本机保留当前或最近一次会话的最近 1,000 条请求，面板显示最近 250 条，HAR 包含保留的全部记录。授权头、Cookie 和识别出的敏感字段会脱敏。支持查看 JSON、表单、纯文本、头信息和代理侧耗时。大型正文、其他正文类型和部分压缩格式显示其采集状态。

AI 领取需要比较的设备后，可以调用 `list_network_requests` 查请求 ID，使用 `get_network_request` 读取详情，再调用 `compare_network_requests` 对比同一接口。每个工具只读取当前 MCP 会话已领取设备的记录。

## 问题标注

在设备底部点击 **Agent**，选「标注问题」，再点设备画面上的问题位置。工作台定格这一帧并显示气泡，输入说明后点击 **✓** 保存。取消会放弃草稿。工作台顶部的「问题清单」按钮和每台设备的 Agent 菜单都可以打开同一张表，支持按设备和状态筛选。点击表格里的截图缩略图可以查看带气泡的大图。

接入本机 DeviceLoomAI MCP 的客户端可以读取所有设备的问题，无需领取设备。

| 工具 | 用途 |
| --- | --- |
| `list_issue_annotations` | 读取问题说明、设备、坐标和状态，支持按设备、状态筛选和按 `offset` 翻页。 |
| `get_issue_annotation` | 读取单条记录并返回内嵌标注 PNG。 |
| `claim_issue_annotations` | 领取指定问题或最早的待处理问题，返回批次 ID、Markdown 和本机文档路径。 |
| `complete_issue_annotations` | 修复并验证后提交已完成的 ID。整批完成后，自动删除该批次的临时文档及截图副本。 |
| `release_issue_annotations` | 放回未完成的问题并清理本批次的临时文件。 |

问题表会保留已完成的问题和原始标注截图。选中一条后点击「删除…」，可将该问题及其截图移到废纸篓。已生成的 Agent 临时文档和截图副本会随批次清理。领取有效期为两小时。到期后未完成的问题重新可领，下次有 Agent 尝试领取时会清理过期批次的副本。
