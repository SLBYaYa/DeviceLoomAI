# iOS 原生 Debug 热更新

DeviceLoomAI 默认在构建并启动 iOS 模拟器的 Debug App 时加载热更新插件。插件源码、依赖和构建产物放在 DeviceLoomAI 的缓存里，启动参数仅传给所选模拟器 App。目标工程仍使用原有的源码、Scheme 和依赖。首次使用需要联网构建插件，同一版本的 Xcode 可以复用缓存。

## 在工作台启动

在 iOS 模拟器的设备菜单选择「查看与调试 → 构建并启动 Xcode 工程」，选 `.xcodeproj` 或 `.xcworkspace`，填写 Scheme。Debug 构建成功后可以保存源码尝试热更新。修改已有 UIKit 布局方法时，插件会让当前窗口重新布局，并保留所在页面和 App 进程。若插件无法加载，默认回退到普通启动，构建结果会显示原因。

Codex 或其他 MCP 客户端调用 `build_and_run` 时，只需传入 `device`、`project` 和 `scheme`。命令行使用同样的默认行为。

```sh
build/agent-venv/bin/python agent/ci.py build \
  --device "$SIMULATOR_ID" --project /path/to/YourApp.xcodeproj --scheme YourApp
```

## 保存后刷新

点击模拟器底部的闪电按钮「热刷新」，即可刷新这台模拟器上次启动的工程。Swift 文件在后台编译，主线程应用补丁和刷新界面。已经随保存应用的补丁会复用。同一个文件在编译期间再次保存时，旧版本会被跳过，新的保存会进入队列。现有 Swift 方法体会优先逐文件热更，结构、资源、依赖或工程配置变化会走同一工程的增量构建并重新启动。没有改动时刷新当前界面的布局。没有启动过工程时，按钮打开构建并启动对话框。

更新后会重新计算当前可见的 UICollectionView 布局，并尽量保住可见单元格的屏幕位置。正在触摸、减速和处理批更新的列表继续由应用管理。已有视图在热更中写入的隐藏状态、透明度、变换、背景色和按钮可用状态，可在下一次相关热更时还原。

如果撤回的是安装包里的 UIKit 持久视图属性赋值，例如删除 `button.isHidden = true`，刷新会增量重建，让新的视图实例用源码里的初始状态显示。MCP 或命令行提供了预期文本时，刷新后仍找不到该文本也会尝试构建一次。

MCP 调用 `refresh_native_preview`。`expect` 检查文本，`appear` 和 `disappear` 检查可访问性 ID 是否存在，`preserve` 检查一个元素的值与屏幕位置是否保留。结果包含用时、刷新方式和逐项验证结果。传 `rebuild: false` 或 CLI 的 `--hot-only` 可禁止自动重建和重启。

```sh
build/agent-venv/bin/python agent/ci.py refresh \
  --device "$SIMULATOR_ID" --hot-only --appear checkout.submit --preserve checkout.draft
```

本地模拟器 Debug 构建从临时构建参数启用可替换链接符号，并把刷新会话按设备保存在主机上。实现了 `make build` 和 `make install`，且接受 `SIM_UDID`、`DERIVED_DATA_PATH` 和 `SKIP_BUILD` 的项目，可选择「使用项目 Make 构建并启动」，或传 `--make-app IMWE.app`。如果应用已有用于清理布局缓存的进程内通知，可在 MCP 传 `invalidate` 或在 CLI 传 `--invalidate 通知名`，让刷新结束时通知应用重新测量。该值用于当前运行会话的后续刷新，包括工作台按钮，传空字符串可清除。对于尺寸等可视变化，可用截图或界面树坐标验证。

## 实测

在同一台开发机的 iOS 18.6 模拟器上运行以下测试。IMWE 使用独立源码副本，通过项目自己的 Make 流程启动 Debug 版本，并复用应用已有的布局缓存通知。

| 操作 | 耗时 | 验证结果 |
| --- | ---: | --- |
| 将聊天照片缩至一半 | 1.98 秒 | 截图匹配到 50% 尺寸，App 进程和聊天输入框位置保持 |
| 撤销照片尺寸改动 | 1.27 秒 | 照片从一半恢复到原尺寸，App 进程与聊天输入框位置保持 |
| 工作台点击「热刷新」 | 0.2 秒 | 源码未改动，当前布局刷新完成 |
| 独立 UIKit 样例修改行高和撤销 | 1.84 秒、1.60 秒 | 行高 86 → 142 → 86 pt，滚动锚点位移 0 pt，草稿和 App 进程保留 |
| 独立 UIKit 样例隐藏控件和撤销 | 1.80 秒、2.16 秒 | 界面树验证控件消失并重新出现，草稿和 App 进程保留 |

照片的耗时从保存源码到首次截图匹配，UIKit 样例包含界面验证时间。另一次照片缩放测试用模板匹配确认两张照片撤销后都恢复了原始尺寸和屏幕坐标。编译期间工作台仍可操作，应用补丁及复杂界面重排的耗时随工程与设备负载变化。

## 适用范围

首版面向 iOS 模拟器的 UIKit Debug 构建。优先尝试修改已有布局方法或能在下一次交互中运行的方法体。已在本地独立 UIKit 工程验证，修改 `layoutSubviews()` 后，原有卡片会在同一 App 进程中变色。不同工程的编译配置、Swift 派发方式和界面生命周期会影响结果。改类型存储、函数签名、App 依赖或签名时，请重新构建启动。

插件随 DeviceLoomAI 的构建并启动流程生效。直接从 Xcode 或模拟器主屏幕打开 App 使用系统原有的启动流程。Release 和真机使用普通启动。需要暂时关闭热更新时，CLI 传 `--no-native-reload`，MCP 传 `native_reload: false`。

构建输出包含插件加载回执、App PID 和编译日志路径。关闭构建窗口后，已加载的插件随该 Debug App 继续运行。停止或重新启动 App 会结束这次热更新会话。

独立的 [SwiftUI 组件热更新](SWIFTUI.md) 可用于需要保留宿主 `Binding` 的 SwiftUI 页面。
