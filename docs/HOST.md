# 运行台、设备主机与团队配置

## 运行台与 HTTP

在桌面工作台点击「运行台」，或在项目根目录运行 `./scripts/dashboard.sh`。这里可以筛选项目、下载截图及录像、编辑工作流、观看设备和接管失败的 CI 设备。

从 `~/Library/Application Support/SimGrid/dashboard.json` 读取端口和令牌。所有 API 请求使用 `Authorization: Bearer <token>`。设备请求另外携带 `X-SimGrid-Session`。

| HTTP 请求 | 用途 |
| --- | --- |
| `POST /api/sessions` | 创建会话，可传 `{"host":"lab"}` 连接已配置的 SSH 主机 |
| `GET /api/tools` | 查看允许的设备操作 |
| `POST /api/call` | 发送 `{"tool":"list_devices","arguments":{}}`，或调用其他允许的工具 |
| `GET /api/screen?device=ID` | 观看设备，返回 PNG |
| `DELETE /api/sessions` | 关闭设备会话 |
| `GET /api/runs` | 浏览运行历史 |
| `GET /api/runs/ID` | 查看步骤、状态与产物 |

设备实况中可领取设备后操作 Safari 或 Chrome。在「Safari / Chrome」中填写设备主机的 Appium 端口，再选择网页上下文和标签页即可按 CSS 查找、点击或读取 HTML。配对 iPhone 可先执行「检查 iPhone 接入」。

先调用 `claim_device` 再发送输入。同一会话可以领取多台。此前运行的 CI 可继续占用设备，失败并进入保留期后可由观看者接管。

## SSH 主机

在每台主机安装 DeviceLoomAI。确认本机能用 SSH 配置别名登录另一台。设置 `~/Library/Application Support/SimGrid/hosts.json`。

~~~json
{
  "lab": {
    "ssh": "lab-mac",
    "directory": "/Users/build/SimGrid"
  }
}
~~~

运行台的设备页会显示 `lab`。Codex 可使用 `farm_connect`、`farm_call` 和 `farm_disconnect`。命令行使用 `build/agent-venv/bin/python agent/control.py --host lab list_devices`。构建和安装参数使用远端文件路径。SSH 可使用局域网或 Tailscale 地址。远端 iPhone 需要这台主机运行设备桥接。

## 团队项目

在主机上安装并登录 AWS CLI，用 IAM 管理成员的 S3 前缀权限。设置 `~/Library/Application Support/SimGrid/projects.json`。

~~~json
{
  "移动应用 QA": {
    "bucket": "your-team-test-artifacts",
    "prefix": "qa/mobile",
    "auto_upload": true,
    "auto_import": true
  }
}
~~~

在运行台中点「团队共享项目」上传已完成的运行。成员列出共享运行并导入本地浏览。MCP 对应 `share_run`、`shared_runs` 和 `import_shared_run`。每个运行包上限 5 GiB，导入时校验 SHA-256。

两项自动同步设置可单独启用。运行台约每分钟检查一次，只上传已结束且明确分到该团队项目的运行。可在运行详情保存项目名称，或在运行测试前设置 `SIMGRID_PROJECT`。共享导入不会重新上传。同步失败时会在团队项目下显示原因，下一轮继续重试。只运行 CI 的主机可执行 `python agent/team_sync.py --watch`，或者在作业末尾执行 `python agent/team_sync.py --project "移动应用 QA" --upload-only`。GitHub Action 接受 `team-project` 输入。

## 模型、云设备与发布

- 模型可用 Codex CLI 或 OpenAI 兼容服务。设置 `SIMGRID_MODEL_ENDPOINT`、`SIMGRID_MODEL` 和可选的 `SIMGRID_MODEL_KEY`。Ollama 端点示例为 `http://127.0.0.1:11434/v1`。从带有这些变量的终端启动运行台后，可以选择它生成、修复或执行自然语言工作流。
- BrowserStack 与 Sauce Labs 可使用 Appium 应用引用开启云设备。设置 `BROWSERSTACK_USERNAME`、`BROWSERSTACK_ACCESS_KEY` 或 `SAUCE_USERNAME`、`SAUCE_ACCESS_KEY`。MCP 提供截图、UI、触摸和结束会话。AWS Device Farm 可调度已上传的自动化测试，也可创建交互式会话。运行台的「云设备」页能查询三家设备目录、开启和结束会话、观看画面、点按和读 UI 树。AWS 需要选择设备并填已有项目 ARN。上传过应用时可添加应用 ARN。AWS CLI 必须能读取 `endpoints.remoteDriverEndpoint`，其服务账号需有创建、读取和停止远端会话的权限。[AWS Device Farm Appium 文档](https://docs.aws.amazon.com/devicefarm/latest/developerguide/appium-endpoint-interaction.html)
- 已签名的 IPA 或 AAB 可通过 `upload_testflight`、`upload_play_bundle` 上传。需要 fastlane 与对应的服务账号。配置过 ios-builder 的工程可使用 `remote_ios_build` 派发 GitHub Actions、Codemagic 或 Bitrise 构建。
- 指定 `SIMGRID_WEBHOOK_SECRET` 后可通过 `python agent/events.py --url <HTTPS 地址>` 推送设备连接、断开。接收方按 `X-SimGrid-Signature` 对原始请求体校验 HMAC-SHA256。

## 自行托管团队账号、权限与总配额

团队可部署 DeviceLoomAI 的 HTTP 项目服务，也可继续用前面的 S3 模式。项目服务对每个成员发放单独凭据，服务端记录哈希。所有者配置项目总配额和成员权限。可上传成员能同步产物，只读成员能查看、下载和导入。相同内容哈希在同一项目内只计一次空间。

在已安装 DeviceLoomAI Python 依赖的主机上创建项目并启动服务。

~~~sh
build/agent-venv/bin/python agent/team_host.py --directory /var/lib/simgrid-team create mobile-qa owner --quota-mib 5120
build/agent-venv/bin/python agent/team_host.py --directory /var/lib/simgrid-team serve --port 8841
~~~

创建命令输出所有者凭据。将其保存在部署方的密钥管理工具中。服务监听回环地址，跨机器使用由部署方配置 HTTPS 反向代理、守护进程与数据备份。

在运行台或 CI 主机的 projects.json 中为团队项目配置服务地址和凭据环境变量。

~~~json
{
  "移动 QA": {
    "server": "https://simgrid-team.example.com",
    "project": "mobile-qa",
    "token_env": "SIMGRID_MOBILE_QA_TOKEN",
    "auto_upload": true,
    "auto_import": true
  }
}
~~~

在「运行历史 → 团队共享项目 → 成员与配额」查看实际占用。所有者能创建成员、调整可读/可上传角色、撤销访问和修改总配额。新增成员凭据仅在生成时显示。CI 应使用独立的可上传成员凭据；只读成员启用自动导入即可。
