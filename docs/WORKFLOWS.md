# 应用、工作流和 CI

## 多设备矩阵和操作反馈

支持 MCP 的客户端可调用 `run_device_matrix`，传入同一份工作流与一组设备。每个目标可按需指定应用、安装产物或构建工程。报告聚合各设备的阶段、结果、首个失败步骤和证据文件。

```sh
build/agent-venv/bin/python agent/ci.py matrix ./login.mob \
  --device "$IOS_UDID" --device "android:$ANDROID_SERIAL"
```

要为设备指定不同应用、安装产物或构建工程，改用 `--targets matrix.json`。目标数组支持 `device`、`app`、`artifact`、`project`、`scheme`、`module` 和 `variant`。MCP 使用相同字段。

对已经领取的设备，`interact_and_observe` 可执行一条原生输入动作。传 `until` 可等待指定控件出现，`screenshot=true` 时同时保存截图。结果返回新增和消失的控件。若读取超时，检查 `action_executed` 后再决定是否重试。

桌面录制生成的 `.mob` 使用可编辑的 JSON 工作流格式。粘贴步骤会生成 `recorded_input_1` 等参数，运行时用 `--param recorded_input_1=测试数据` 或 MCP 的 `params` 填写。

## 在指定设备上运行测试

先按 README 安装。以下命令从 DeviceLoomAI 根目录执行。命令行自动领取设备并在退出时释放。多个 CLI、MCP 会话和 Dashboard 共用设备锁。MCP 中先调用 `claim_device`，然后将该设备的 ID 和本机测试文件绝对路径传给 `run_workflow`。

```sh
build/agent-venv/bin/python agent/ci.py workflow --device "$DEVICE_ID" ./checkout.mob
build/agent-venv/bin/python agent/ci.py workflow --device "$IPHONE_SIM" --device "$ANDROID_DEVICE" ./checkout.mob
```

重复 `--device` 会在多个目标上并行运行同一份工作流。每个目标有独立记录；任一目标失败时命令以非零状态退出。跨平台测试应使用相同的可访问性标签，应用启动步骤可按平台分别编写。单设备测试返回 JSON，其中 `directory` 指向运行目录。

### 确定性脚本

下面的 `.mob` 脚本适用于提供这些标签的测试 App。

```text
app "com.example.checkout"
wait_for "Email" timeout:5000
type "Email" → "tester"
tap "Continue"
assert_exists "Welcome" timeout:5000
```

支持 `tap`、`long_press`、`wait_for`、`assert_exists`、`assert_not_exists`、`type`、`paste`、`button`、`scroll`、`app`、`link`、`delay`、`checkpoint` 和 `observe`。选择器可用 `"文字"` 精确匹配、`~"部分文字"` 或 `id:标识符`。断言对结构化 UI 条目求值。等待和延迟的单位是毫秒。脚本在执行首个操作前检查全部步骤。

MCP 的 `execute_dsl(device,script)` 可直接接受 JSON 工作流。JSON 输入使用对象内的 `steps` 数组，可以带 `version`。例如 `{"steps":[{"action":"wait_for","predicate":{"text":"Welcome"},"timeout_ms":5000}]}`。支持按条件分支、按次数或谓词循环，并可组合文字、可访问性 ID、控件类型和序号。以下示例在按钮出现时点按。每次失败可重试两次。Safari 和 Chrome 的 CSS 步骤通过本机 Appium 驱动执行。参数、平台段、Web 页面选择和断言详见下文的兼容说明。

```text
if_exists "Next" type:Button {
  tap "Next" type:Button on_fail:retry retries:2 retry_delay:300
} else {
  checkpoint "already on next screen"
}
repeat while ~"Loading" max:10 {
  delay 300
}
```

### 自然语言工作流

`.mobflow` 每个非空行是一条指令。可以用中文描述操作和断言。测试时明确选择规划器。内置的模型提供方使用 `--planner model`，也可以选择下面的 Codex CLI。

```sh
build/agent-venv/bin/python agent/ci.py workflow --device "$DEVICE_ID" --planner codex ./checkout.mobflow
```

`codex` 需要已登录、支持 `exec --ephemeral --ignore-user-config` 的 Codex CLI。工作流会向该客户端发送当前可访问性树、指令和该步已执行的操作。客户端根据新画面决定下一步，每条指令最多调用 12 次；测试报告按指令记录结果。也可选择 `--planner external`，将 `SIMGRID_FLOW_PLANNER` 设为自有规划器可执行文件。它从 stdin 读取含 `instruction`、`ui`、`prior_actions` 的 JSON，向 stdout 输出一个受支持的 JSON 动作、`{"done":true}` 或 `{"error":"原因"}`。运行记录保存每一条规划决策、动作和错误，`replay.json` 可作为确定性脚本重放已尝试的动作。返回 `{"done":true,"assertion":{"text":"Welcome"}}` 时会独立读取 UI 验证断言并写入重放脚本。只返回 done 的决策以规划器判断为准。关键回归应使用确定性断言。

### Maestro 与 TypeScript

Maestro YAML 交给本机的 `maestro --device … test`。应预先安装 Maestro CLI 并完成对应设备驱动配置。DeviceLoomAI 保存原生 JUnit 和 Maestro 的输出目录。[Maestro 测试报告](https://docs.maestro.dev/maestro-flows/workspace-management/test-reports-and-artifacts)

TypeScript e2e 项目、跨平台脚本、参数和网页断言的用法见 [e2e 项目配置](E2E.md)。

普通 JavaScript 和 TypeScript 测试文件由 `node --test` 执行，TypeScript 需要支持相应语法的 Node 版本。测试可以使用项目依赖或 DeviceLoomAI 提供的轻量驱动。以下示例保存为 `checkout.test.mts` 后，用上面的 `workflow` 命令运行。

```typescript
import test from 'node:test';
const { screen } = await import(process.env.SIMGRID_TEST_DRIVER!);
test('完成结账', async () => {
  await screen.tap('Checkout');
  await screen.waitFor('Order received');
});
```

脚本与构建命令使用当前账户执行，只运行自己信任的测试和项目。Node 测试可从 `SIMGRID_RUN_DIR` 取得本次产物目录。

### 失败诊断与 CI

```sh
build/agent-venv/bin/python agent/ci.py workflow --device "$DEVICE_ID" \
  --recording --device-logs --hold-on-failure 120 ./checkout.mob
```

确定性和自然语言脚本默认逐步保存 PNG 与 UI JSON。使用 `--failures-only` 可以只保留失败步骤的证据。`--recording` 和 `--device-logs` 分别尝试记录整场视频和设备日志；采集失败的原因写入运行记录。失败时可在 Dashboard 中查看运行，或在等待期内请求接管设备。此倒计时结束后 CLI 会释放设备。

每次运行生成 `run.json`、JUnit XML 及 Allure 结果。默认产物目录为 `~/Library/Developer/SimGrid/Runs`，可用 `SIMGRID_RUNS` 指定 CI 工作区的产物路径。截图、UI、日志和视频可能包含应用测试数据。

在专用 iPhone 16 / iOS 18.6 模拟器上，已用 CLI 和 MCP 打开本机 Safari 夹具、等待、点按和断言，并验证失败时的截图与 UI 树。独立验收还包括 Node TypeScript、外部规划器、Xcode 构建和 XCTest（1 项通过），以及在同一 MCP 会话中修改 Flutter 控件并用模拟器 UI 树读回热重载后的新文字。

### GitHub Actions

在应用仓库的 `.github/workflows/mobile-tests.yml` 中引用 DeviceLoomAI。将 `test-file` 改为仓库内的 `.mob` 文件路径。macOS runner 需要完整的 Xcode、已安装的 iOS 模拟器运行时和 Python 3.10 或更高版本。

```yaml
name: Mobile tests
on: workflow_dispatch
permissions:
  contents: read
jobs:
  mobile:
    runs-on: macos-latest
    steps:
      - uses: actions/checkout@v4
      - uses: SLBYaYa/DeviceLoomAI@v0.1.0
        with:
          test-file: tests/smoke.mob
```

省略 `device` 时，Action 会创建并清理临时 iPhone 模拟器。测试自有 App 时，可在前置步骤准备设备并安装 App，再把设备 ID 传给 `device`。运行报告从工作流的 **Artifacts** 下载。

### 构建与热重载

| 操作 | 入口 | 依赖 |
| --- | --- | --- |
| iOS 构建安装及 XCTest | CLI `build` / `test`，MCP `build_and_run` / `run_xcode_tests` | 完整 Xcode、scheme；真机还需要配对和签名 |
| Android 安装和启动 | CLI `android-build`，MCP `android_build_or_test` | 项目的 Gradle wrapper、Android SDK、adb、指定包名和可安装的通用 APK |
| Android instrumentation | CLI `android-test`，MCP `android_build_or_test(test=true)` | 项目配置 connected Android tests |
| iOS 签名归档和本地 IPA 导出 | MCP `export_signed_ios_app(project,scheme,export_options)` | Xcode、签名凭据、导出 plist |
| Flutter 调试应用启动和热重载 | MCP `flutter_debug(device,project,launch=true)` 启动，之后使用 `launch=false` 热重载 | Flutter SDK、受支持的 debug App |
| 使用多个 CI 设备 | CLI `workflow` 重复传 `--device` | Maestro 或 DeviceLoomAI 工作流依赖 |

```sh
build/agent-venv/bin/python agent/ci.py android-build --device 'android:emulator-5554' \
  --project /absolute/path/to/project --module app --variant debug --package com.example.app
build/agent-venv/bin/python agent/ci.py android-test --device 'android:emulator-5554' \
  --project /absolute/path/to/project --module app --variant debug
```

Flutter 调用会在设备租约内保留调试连接。先以 `launch=true` 启动，再编辑项目源码并以 `launch=false` 等待 daemon 确认增量重载。调用 `detach_flutter` 或释放设备会分离调试器，保留运行中的应用。React Native 和 Expo 项目可在已领取设备的 MCP 会话中调用 `start_metro(device, project, engine, port)`，再从对应开发客户端连接该端口。服务仅在本机回环接口监听。支持调试客户端的 Fast Refresh，以及 Android 的 `android_reverse=true`。用 `stop_metro` 或释放设备会关闭本次启动的服务。iOS 真机需要另行配置可达开发服务器。SwiftUI 的 Debug 模拟器可通过命名组件在保存源码时热重载。[接入 SwiftUI 热重载](SWIFTUI.md) 签名归档支持本地 IPA 导出。具备相应授权和签名产物时，可分别调用 `upload_testflight` 或 `upload_play_bundle` 提交到实际商店。[Flutter 调试协议](https://github.com/flutter/flutter/blob/master/packages/flutter_tools/doc/daemon.md)

## 桌面开发 Agent 与编辑器

在 DeviceLoomAI 工具栏点击「开发 Agent」图标，或在运行台选择同名页面。选择一台或多台测试设备，输入任务并选择 Codex CLI 或已配置的模型。Agent 可以查看 UI、点按、滑动、输入和启动 App。填写 Xcode 工程与 scheme 或 Gradle 工程与 Android 应用包名后，可让 Agent 用该项目进行构建和测试。任务绑定选择的设备，结束或停止时释放占用。运行历史保存步骤、UI 快照、总结或错误。

在「连接编辑器」选择目标项目与编辑器。DeviceLoomAI 会检测本机安装并写入该项目的 MCP 配置，可用 Codex、Claude Code、Cursor 或 VS Code。已有 DeviceLoomAI 项目配置会保留；已有 JSON 如果包含注释或无效语法，会提示手动合并。

[MCP 项目配置 · Claude Code](https://code.claude.com/docs/en/mcp) · [MCP 项目配置 · VS Code](https://code.visualstudio.com/docs/agent-customization/mcp-servers)
