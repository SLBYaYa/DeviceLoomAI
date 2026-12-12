# iOS 原生 Debug 热更新

DeviceLoomAI 默认在构建并启动 iOS 模拟器的 Debug App 时加载热更新插件。插件源码、依赖和构建产物放在 DeviceLoomAI 的缓存里，启动参数仅传给所选模拟器 App。目标工程仍使用原有的源码、Scheme 和依赖。首次使用需要联网构建插件，同一版本的 Xcode 可以复用缓存。

## 在工作台启动

在 iOS 模拟器的设备菜单选择「查看与调试 → 构建并启动 Xcode 工程」，选 `.xcodeproj` 或 `.xcworkspace`，填写 Scheme。Debug 构建成功后可以保存源码尝试热更新。修改已有 UIKit 布局方法时，插件会让当前窗口重新布局，并保留所在页面和 App 进程。若插件无法加载，默认回退到普通启动，构建结果会显示原因。

Codex 或其他 MCP 客户端调用 `build_and_run` 时，只需传入 `device`、`project` 和 `scheme`。命令行使用同样的默认行为。

```sh
build/agent-venv/bin/python agent/ci.py build \
  --device "$SIMULATOR_ID" --project /path/to/YourApp.xcodeproj --scheme YourApp
```

## 适用范围

首版面向 iOS 模拟器的 UIKit Debug 构建。优先尝试修改已有布局方法或能在下一次交互中运行的方法体。已在本地独立 UIKit 工程验证，修改 `layoutSubviews()` 后，原有卡片会在同一 App 进程中变色。不同工程的编译配置、Swift 派发方式和界面生命周期会影响结果。改类型存储、函数签名、App 依赖或签名时，请重新构建启动。

插件随 DeviceLoomAI 的构建并启动流程生效。直接从 Xcode 或模拟器主屏幕打开 App 使用系统原有的启动流程。Release 和真机使用普通启动。需要暂时关闭热更新时，CLI 传 `--no-native-reload`，MCP 传 `native_reload: false`。

构建输出包含插件加载回执、App PID 和编译日志路径。关闭构建窗口后，已加载的插件随该 Debug App 继续运行。停止或重新启动 App 会结束这次热更新会话。

独立的 [SwiftUI 组件热更新](SWIFTUI.md) 可用于需要保留宿主 `Binding` 的 SwiftUI 页面。
