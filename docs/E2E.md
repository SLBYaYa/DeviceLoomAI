# TypeScript e2e 项目配置

项目需安装自己的 `e2e` 运行器和设备引擎。根目录的 `simgrid.e2e.config.mjs` 默认导出一个同步函数。函数接收 `{ platform, device, hostUrl, token }`，并按当前引擎的方式配置本地地址、访问令牌及设备 ID，返回引擎对象。

```js
import { createEngine } from "./my-device-engine.mjs";

export default ({ platform, device, hostUrl, token }) =>
  createEngine({ platform, device, hostUrl, token });
```

示例里的模块由测试项目提供。测试桥只绑定本机回环地址。引擎请求使用 `X-API-Key` 请求头访问 `/api/v1/devices/<设备 ID>/<操作>`。每次运行使用独立令牌、目标设备和临时配置。

```sh
build/agent-venv/bin/python agent/ci.py e2e --device "$DEVICE_ID" \
  --project "$TEST_PROJECT" --bundle-id com.example.shop tests/cart.e2e.ts
```

MCP 可先调用 `claim_device`，再调用 `run_e2e_project(device, project, files, bundle_id)`。也可将单个 `.e2e.ts` 的绝对路径和 `bundle_id` 传给 `run_workflow`。并行使用多个目标时，在同一个会话中分别领取设备，每次调用指定一个设备。

| 接口 | 支持范围 |
| --- | --- |
| 设备 | 一个已领取的 iOS 模拟器、Android 模拟器或 Android 设备 |
| 应用 | 启动、重启、结束已安装的应用，打开链接 |
| 定位 | 按可访问性 ID、文本、角色和层级定位 |
| 操作 | 单击、双击、双指点击、长按、滑动、缩放、输入、清空、按键、Home |
| 结果 | 保存 `e2e/report.json`、运行终端输出和 DeviceLoomAI 的逐用例状态 |

## 跨平台脚本与参数

`.mob` 支持按平台执行、参数默认值和相对路径引用。CLI 用 `--param 名称=值` 覆盖，MCP 用 `params` 对象覆盖。在 JSON 文件根节点声明 `params` 可以使用同样的插值。

```text
# Param: email = qa@example.test
# ios
app "com.example.shop"
# end
# android
app "com.example.android.shop"
# end
run "./login.mob" user="${email}"
```

```text
# Param: user
type "Email" → "${user}" clear
tap "Continue" type:Button
assert_count type:Button expected:1
```

预检会在操作设备前检查所选平台的所有步骤，包括插入的文件。未闭合或嵌套的平台段、缺失的参数、循环引用以及不支持的动作都会报错。参数在解析动作后替换，带引号和换行的值仍是一段输入文本。

文本及 JSON 支持双击、双指点按、缩放、指定长按时长、按方向或坐标滑动、滚动到目标和等待无障碍树稳定。JSON 支持 `bundleId`、`textContains` 等驼峰形式，支持 `tap` 的绝对或百分比坐标，支持 `assert_count`、`assert_property`、`clear`、`press_key`、`navigate`、`kill_app` 和步骤 `id`。JSON 的 `mode` 可写作 `deterministic`。`assert_property` 使用设备后端提供的无障碍标签、值、角色和状态。各平台可见的属性取决于应用的无障碍实现。

## Safari 和 Chrome 网页

运行本地 Appium 服务，安装 iOS XCUITest 或 Android UiAutomator2 驱动。如需指定端口，设置 `SIMGRID_APPIUM_PORT`，默认值为 `4723`。Android Chrome 还需要驱动能启动与设备上 Chrome 版本匹配的 Chromedriver。iOS 或 Android 模拟器可先用 `open_link` 打开测试页面。iOS 真机可从已经打开且能被 Web Inspector 检查的页面开始。

```json
{
  "version": "0.2",
  "steps": [
    {"action":"select_web_context","url_contains":"qa.example.test"},
    {"action":"type","context":"web","predicate":{"css_selector":"input[name=email]"},"text":"qa@example.test","clear_first":true},
    {"action":"tap","context":"web","predicate":{"css_selector":"button[type=submit]"}},
    {"action":"assert_exists","context":"web","predicate":{"css_selector":"#success"},"timeout_ms":5000},
    {"action":"observe","context":"web","include":["page_info"]}
  ]
}
```

可按页面 URL、标题或 `page_id` 选择目标。`tap`、`type`、`clear` 要求选择器只匹配一个元素。支持按键、等待、存在与不存在断言，也可将 CSS 选择器用于 Web 分支和循环条件。每次运行维护自己的页面选择，并在结束时关闭 Appium 会话。`observe` 可将 URL、标题和最多 128,000 个字符的 HTML 记录在步骤结果中。
