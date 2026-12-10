# 设备测试状态与视觉回归

## 恢复测试起点

Android 快照工具使用 MCP 的 `claim_device` 领取目标。iOS 克隆工具会临时锁定指定的模板。

- **Android 模拟器快照**。用 `list_android_snapshots(device)` 获取当前 AVD 名称与快照列表。用 `save_android_snapshot(device, name)` 保存一个新的快照。恢复时调用 `restore_android_snapshot(device, name, confirm_avd, confirm_replace_guest_state=true)`，其中 `confirm_avd` 是列表返回的 AVD 名称。恢复会用快照里的系统状态、应用数据和存储覆盖当前 guest 状态。适合独立的测试 AVD。 [Android Emulator 官方说明](https://developer.android.com/studio/run/emulator-console)
- **iOS Simulator 模板**。用 `list_ios_fixture_templates()` 查看已关机的模拟器，再用 `clone_ios_fixture(device, name)` 创建并启动新设备。可传入 `setup_workflow` 指定一份确定性的 `.mob` 或 `.json` 脚本，例如用深链接进入测试页并准备应用状态。返回的新设备可供后续任务领取。模板保持关机。测试结束后可在工作台移除测试副本。

## 保存和比较截图基线

在设备进入目标界面后，用 `save_visual_baseline(device, name, preset)` 保存一张基线。例如 `name=checkout`、`preset=iphone17-dark`。不同机型、主题或姿态可分别保存预置。更新既有基线时明确传入 `replace=true`。

`compare_visual_baseline(device, name, preset)` 读取屏幕，输出通过或失败结果，以及基线、实际图、标红的差异图和 JSON 结果。两次截图应使用相同的分辨率；尺寸不等会在报告中单独注明。机器需安装 FFmpeg。

常用参数包括 `channel_tolerance`（单通道 0–255 色阶误差，默认 8）、`max_changed_fraction`（允许变化的可比像素比例，默认 0.001）和 `masks`（用于忽略时钟或动画等区域，每项为 `[x, y, width, height]`，单位为像素）。

多台设备进入相同流程后，可运行 `compare_visual_matrix` 汇总对比。每台设备使用独立预置和可选掩码。

```json
{
  "name": "checkout",
  "targets": [
    {"device": "<iOS Simulator UDID>", "preset": "iphone17-dark"},
    {"device": "android:emulator-5558", "preset": "pixel-light"}
  ],
  "max_changed_fraction": 0.001
}
```

运行台和 CI 可读取保存的结果。基线位于配置的运行目录内的 `.visual-baselines/`，通过同一名称和预置复用。报告记录变化像素范围和原始的对比产物，方便定位问题。
