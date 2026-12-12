# SwiftUI 模拟器热重载

DeviceLoomAI 可以在已运行的 Debug App 中更新一块 SwiftUI 界面。应用开发者选定需要热重载的组件，并在 App 中加入渲染位置。保存源码时会用本机 iOS Simulator SDK 重新编译组件；宿主 App 保持运行。发布版和真机运行的渲染位置只显示原始内容。

## 将测试组件接到 App

1. 将 `scripts/swiftui/SimGridLiveView.swift` 加到 iOS App target 的 Compile Sources。
2. 用稳定的名称将要预览的组件包在 `SimGridLiveView` 中。需要在编辑期间保留的状态，由宿主通过 `Binding` 传入。
3. 使用 Debug 配置启动模拟器里的 App，显示包含该组件的页面。

例如宿主已有一个计数器，可以这样接入。

```swift
struct CounterScreen: View {
    @State private var count = 0

    var body: some View {
        SimGridLiveView("counter", bindings: ["count": $count]) {
            Text("Count \(count)")
        }
    }
}
```

把可以独立编译的组件放在 `Counter.swift`。初始化器接收宿主提供的键值。

```swift
import SwiftUI

struct Counter: View {
    @Binding private var count: Int

    init(simGrid: [String: Any]) {
        _count = simGrid["count"] as! Binding<Int>
    }

    var body: some View {
        Button("Count \(count)") { count += 1 }
    }
}
```

## 从工作台启动热更新

1. 在运行中的 iOS 模拟器打开已接入的 Debug 页面，在该设备的菜单中选择「查看与调试 → SwiftUI 热更新」。
2. 选择组件的 `.swift` 源文件，确认运行中的组件和 Swift 类型，然后点击「开始监听」。
3. 在编辑器里保存代码，工作台会显示编译结果、更新耗时和 App PID。编译失败时保留上一版画面，修正并保存后会重试。

监听期间可以继续在工作台操作模拟器。关闭热更新窗口会停止监听，App 保持当前画面。离开已接入的页面或重启 App 后，重新打开页面并启动监听。

## 在同一个 Codex 会话中使用

领取模拟器后调用 `watch_swiftui`，传入设备 ID、宿主 App 的 bundle ID、渲染位置名、组件 Swift 源文件绝对路径列表以及要实例化的 Swift 类型名。例如：

```json
{
  "device": "模拟器 UUID",
  "bundle_id": "com.example.counter",
  "slot": "counter",
  "sources": ["/absolute/path/Counter.swift"],
  "view_type": "Counter"
}
```

首次调用会编译并载入组件，随后监视这些文件。修改按钮标题或动作，保存后会再次编译。编译错误保留在运行记录的 `swiftc.log` 中，界面继续显示上一个成功版本。用 `swiftui_watch_status` 查看状态，`stop_swiftui_watch` 停止监听，`reset_swiftui` 恢复宿主写在闭包里的原始内容。手动单次更新使用 `reload_swiftui`。释放设备会停止对应的文件监听。

多个文件可以组成一个组件模块。源文件可以导入 SDK 框架，依赖 App 内部类型时应将可独立编译的依赖源码一并传入。宿主和组件必须约定同一套键名和绑定类型。组件本身新建的局部状态在类型替换时可能重置，宿主传入的状态可持续使用。旧组件的 Swift 类型元数据在 App 退出前会保留在内存。更改宿主、签名、资源或 App 级依赖仍需正常构建。

## 本机验证

在 iPhone 16 / iOS 18.6 的 Debug App 中，宿主按钮把值从 0 加到 1。热重载后，组件显示修改后的文字及已有的 1。新按钮执行修改后的逻辑，将值加 3 得到 4。恢复原始界面后，它读到 4；宿主进程 PID 在这几步中相同。随后在同一 MCP 会话中打开文件监听，保存标签文字后从目标设备的 UI 树读到了新标签，触发按钮和恢复原始界面时状态也保持一致。
