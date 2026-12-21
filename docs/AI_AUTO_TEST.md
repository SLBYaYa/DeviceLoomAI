# Device tests in v0.4.1

Select **Test** in the top toolbar. Choose iOS Simulators and Android devices, then navigate to the screen you want to test. USB iPhone previews do not accept input. Use a test account and keep purchases, destructive actions and credentials out of test flows.

## Screen Inspector

Choose folded, half-open and unfolded postures for compatible devices. Add portrait and landscape to capture up to six variants on a foldable. Other devices only run supported checks. DeviceLoomAI attempts to restore the starting posture and orientation after a run, including cancellation. An app can lock orientation. Unlock the device first. For an initially unlocked built-in Pixel Fold, the test can dismiss the swipe screen triggered by a hinge change. A secure lock requires your input.

Vision reads rendered Chinese and English text on this Mac. Orange boxes mark candidates for review, including ellipses, text touching an edge, overlapping text boxes and nearly uniform frames. They can include intentional designs. Check the original screenshot before filing a bug. An empty finding list does not guarantee that every view fits.

## Sync Control

Choose a primary device and at least one follower. Align pages before enabling sync. Gestures replay in order at proportional screen positions when you release the pointer in the primary preview. Different layouts can hit different controls. Home, rotation and compatible hinge commands are also forwarded. Typing and pasted text require a separate opt-in. Stop sync or close the test window before entering sensitive information.

## AI Auto Test

Open the app first. Select its running process on each device for performance measurements. Auto-select uses the first entry in the process picker, which may differ from the visible app on iOS. Use a template, enter steps directly or use the on-device model when available. When the model is unavailable, the offline planner accepts comma-separated actions such as `fold, half open, unfold` or `合上，半开，展开` and adds a screen check after each hinge change, rotation or swipe. Review generated steps before clicking **Run Test**.

Each line describes one step. A simple Settings test on an English iOS Simulator could use the following steps.

```text
expect Settings
tap General
wait 0.5
expect About
inspect
```

| Step | Behavior |
| --- | --- |
| `tap Label` | Tap a unique full OCR label. Ambiguous labels fail without a tap. |
| `expect Label` | Look for text containing the label, up to four observations. |
| `inspect` | Save a screenshot and flag potential layout problems. |
| `swipe up`, `down`, `left`, `right` | Use one direction per swipe command, for example `swipe left`. |
| `wait 1`, `home` | Wait 0.1–30 seconds or return to the home screen. |
| `portrait`, `landscape` | Request an orientation. Follow with `inspect` to check screen dimensions. |
| `closed`, `half-open`, `open` | Change the posture of a foldable. Use only on supported targets. |

Run 1–40 steps up to 20 times. Each iteration starts where the last one ended. Include navigation back to the starting page for a repeatable loop. Devices run independently. A failing step stops that device. **Retry Failed** uses the original plan on connected failed devices. Return to the starting page first.

## Reports

**Open Report** shows the latest local run. The folder button reveals the files in Finder. Runs live under `~/Library/Application Support/SimGrid/Test Reports/`. Each folder includes `report.html`, `run.json`, available screenshots and per-device performance pages when samples exist. Keep the folder together. Screenshots, labels and app identifiers can contain private data. Delete a run folder when you no longer need it.

Performance monitoring samples the selected process independently of the Performance sidebar. CPU needs two readings from the same process. Missing data is reported separately. On-device analysis uses numeric performance evidence with a rule-based fallback. A CPU spike or rising RSS alone does not prove a regression. For existing `.mob` workflows and CI, see [Workflows](WORKFLOWS.md).

## 后续规划

下面是后续验收目标。当前版本支持上面的步骤格式，已有工作流仍通过原来的运行台执行。

## 第一条验收场景

> 在 iOS 和 Android 上各进入、退出同一个测试会话 20 次。检查返回后会话列表能否正常显示，并对比操作前后的内存。

1. 在「运行台 → AI Auto Test」选择两台设备、各自的应用和测试会话。工作台展示生成的步骤、断言和次数，并允许修改。已有的工作流可直接重跑。
2. 每台设备先等待列表可见，采集 5 秒基线。每次进入后检查会话标题和输入框。返回后检查列表，记录耗时和内存。两端的控件标识可分别指定。
3. 运行中显示设备进度、当前步骤、最近一次断言和实时性能。任一设备失败时保存失败位置，其他设备继续。支持取消或仅重跑失败设备。
4. 等待最后一次返回后 5 秒，展示起止两个窗口的 RSS 中位数差值、峰值、CPU 和有效样本数。单次内存增长只标为观察项。对比基准优先选择同设备、同系统、同场景的历史运行。
5. 打开本地 HTML 报告。点某一步，查看截图、控件树、运行日志和该时间段的性能数据。报告将实际测量、断言结论和 AI 的推测分别标明。

## 工作拆分

| 阶段 | 复用的能力 | 新增内容 | 验收条件 |
| --- | --- | --- | --- |
| 1. 运行与报告 | [多设备执行器](../agent/device_matrix.py)、[运行记录](../agent/run_records.py)、现有 .mob 脚本 | 运行台入口、目标选择、进度、取消、离线 HTML 总览 | 同一脚本在两台设备并行执行。故意让一端断言失败，报告能定位设备、首个失败步骤和证据。结束后释放设备 |
| 2. 性能关联 | [Performance 采样器](../src/PerformanceSampler.swift) 和 [报告格式](../src/PerformanceReport.swift) | 为采样器提供本机无界面入口。按设备与应用启动采样，以运行 ID 和步骤时间关联。把记录附加到运行目录 | 切换工作台侧栏不影响自动测试。重启应用后重新建立 CPU 基线。采样不足标记缺失，失败截图仍可查看 |
| 3. 自然语言生成 | [.mobflow、规划器与重放](WORKFLOWS.md#自然语言工作流) | 从自然语言生成可编辑脚本，显示选择器、平台差异和断言，保存可重复运行的版本 | 无模型时已有脚本仍可运行。以控件断言判定通过，模型无证据的判断标记为待核对 |
| 4. 历史比较 | 现有 JUnit、Allure 与[视觉基线](FIXTURES_AND_VISUAL.md) | 历史趋势、同配置对照、失败重跑与 CI 摘要 | 缺少基线时显示首次采样。只在用户配置阈值后将性能回退计入失败 |

每次运行保留已有的 `run.json` 和测试产物。新增 `report.html`，以及按设备分目录的 `performance.json`。每步记录单调时钟的起止偏移、步骤 ID、迭代序号、断言目标、实际结果、重试次数和证据相对路径。采样时间以主机为准，设备时间只用于计算各自的 CPU 与帧间隔。

## 边界与验证

- 先接 iOS 模拟器和 Android。iPhone 真机另行验证 Instruments 权限。没有 HWUI 数据时不推断视频掉帧。首帧和缓冲时长由测试应用提供播放器事件后再展示。
- 默认在本机运行并保留报告。调用外部规划器前展示需要发送的界面信息。测试参数与凭据分开传入，导出前检查截图、日志和输入值。
- 使用测试账号与可恢复的夹具。验证码、付款和删除操作需要明确的测试策略。对可能已执行的写操作先检查结果，避免重复提交。
- 补齐一端离线、设备被占用、应用退出、超时、取消、规划器不可用和采样器中断的自动化用例。验证每个设备的状态与证据独立，重跑不会覆盖原记录。
