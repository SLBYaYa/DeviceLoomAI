# iOS 原生 Debug 热更新

DeviceLoomAI 可以在启动 iOS 模拟器中的 Debug App 时自动加载热更新插件。目标工程继续使用自己的源码、Scheme 和依赖，不需要添加 Swift Package 或改 `.xcodeproj`。首次使用会编译插件并缓存，后续用同一版本的 Xcode 启动时复用。

## 在工作台启动

在 iOS 模拟器的设备菜单选择「查看与调试 → 启动原生 Debug 热更新」，选 `.xcodeproj` 或 `.xcworkspace`，填写 Scheme。启动后保存目标工程里的文件。修改已有 UIKit 布局方法时，插件会让当前窗口重新布局，并保留所在页面和 App 进程。普通启动仍可照常使用。

也可以让 Codex 或其他 MCP 客户端调用 `build_and_run`，传入 `device`、`project`、`scheme` 和 `native_reload: true`。以下命令执行相同的启动流程。

```sh
build/agent-venv/bin/python agent/ci.py build --native-reload \
  --device "$SIMULATOR_ID" --project /path/to/YourApp.xcodeproj --scheme YourApp
```

## 适用范围

首版面向 iOS 模拟器的 UIKit Debug 构建。优先尝试修改已有布局方法或能在下一次交互中运行的方法体。已在本地独立 UIKit 工程验证，修改 `layoutSubviews()` 后，原有卡片会在同一 App 进程中变色。不同工程的编译配置、Swift 派发方式和界面生命周期会影响结果。改类型存储、函数签名、App 依赖或签名时，请重新构建启动。

构建输出包含插件加载回执、App PID 和编译日志路径。关闭构建窗口后，已加载的插件随该 Debug App 继续运行。停止或重新启动 App 会结束这次热更新会话。

独立的 [SwiftUI 组件热更新](SWIFTUI.md) 可用于需要保留宿主 `Binding` 的 SwiftUI 页面。
