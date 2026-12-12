# DeviceLoomAI 功能与验收

本页记录 DeviceLoomAI 的功能入口、实测情况和待验收范围。验收日期为 2026-12-10。

| 功能 | 入口和验收 |
| --- | --- |
| 多台 iOS 模拟器与多设备领取 | 桌面网格、单台放大、置顶小窗。MCP 一个会话可领取多个 ID，桌面、HTTP、CLI、CI 共用输入锁。实测两个会话占用互斥 |
| iOS 画面、输入、日志、应用、定位、外观、Face ID、调试 | 专用模拟器验证录屏、日志窗口、UI 树、外观切换、模拟 Face ID、应用安装与源码断点。Duo 模拟器实测闭合、半开、展开的角度和亮屏，桌面三种姿态及 MCP 内外屏点按均收到实际页面事件。实体 Duo 折叠待验收 |
| Android 模拟器和 USB 手机 | ADB 发现、连续视频预览、按平台绘制的机身、输入、应用、日志、定位与指纹。Pixel 7 Android 16 模拟器验证应用启动、读 UI、点按、滑动、截图、录屏、日志和性能采样，USB 真机待实测 |
| iPhone USB、Safari、Android Chrome | CoreDevice 成功枚举配对的实体手机。Appium 已在 iOS 18.6 和 Android 16 模拟器验证 Safari 与 Chrome DOM 查找及点击。真机准备检查在本机未读到在线开发服务，实体 Safari 待验证 |
| SimSlim 资源优化 | 内存、CPU、进程、精简与恢复、类别与配置、磁盘、克隆与创建。此前实测 iOS 18.6 精简后内存 2.48 → 1.27 GiB |
| MCP、CLI、HTTP、Webhook | MCP、CLI 控制设备。HTTP 有鉴权、租约、设备实况和历史。Webhook 有设备在线和离线，桥接与命名 API 尚缺对应事件 |
| .mob、自然语言 Workflow、Maestro、TypeScript | 支持确定性脚本、条件、循环、重试、JSON、TypeScript、自然语言模型、失败重放。实测 .mob、TypeScript 和模型适配。Maestro 命令入口依赖 Maestro 安装，已用原版 TypeScript e2e 引擎在 iOS 和 Android 模拟器运行用例。完整 DSL 与所有上游插件的兼容还需补 |
| AI 生成与修复、性能及探索 | 运行台支持逐行调整、生成测试草稿和查看差异。MCP 支持操作后读取 UI 变化、按预置比较截图基线。支持记录 iOS Time Profiler，实际读回 3 秒采样。Android 帧时间、电池样本与录屏逐帧转场已实测。完整的自主探索待补，实体 iPhone 和 Android 的性能采样待验收 |
| iOS、Android 构建和真机安装 | Xcode 模拟器构建安装与 XCTest 通过。Android 模拟器验证 Gradle 构建、APK 安装启动及 instrumentation 测试。真机安装与测试仍需目标设备和授权 |
| iOS 原生 Debug 热刷新 | 支持工作台闪电按钮、MCP 和 CLI。IMWE 实测在同一进程缩放聊天照片并撤销，保留当前页面和输入框位置。类型结构和资源变化走增量构建。[使用方式与实测数据](NATIVE_DEBUG.md) |
| Flutter、React Native、Expo、SwiftUI 热重载 | Flutter 原生热重载、Flutter Web 与接入 Debug 渲染位置的 SwiftUI 组件热重载已实测。提供 Metro/Expo 开发服务器，真机联调待验收。SwiftUI 无 Mac 预览待补 |
| 并行 Agent 与工作树 | 支持独立 Git 工作树、查看改动、快进合并与移除干净工作树，隔离用例通过。提供原生 Agent 面板和多个编辑器的项目 MCP 配置。通用源码编辑、多轮开发对话和 PR 界面待补 |
| SSH、局域网、Tailscale 设备农场 | MCP、CLI、运行台可连接配置好的 SSH 主机，回环 SSH 真连接验证。跨主机自动发现、外网、Mac 离线后直连 iPhone 待补或实测 |
| BrowserStack、Sauce Labs、AWS Device Farm | 可查询三家设备目录。三家均可从运行台开 Appium 会话、查看画面与点按。AWS 还能调度测试和读取产物。云设备页面经过浏览器流程验证，付费服务用协议夹具，真实租用待实测 |
| CI、运行中观看、失败后接管 | 有 GitHub Actions 入口、并行运行、逐步截图及 UI 树、录像、日志、JUnit、Allure。真实 iOS 测试验证失败后转移设备占用。复合 Action 的运行器脚本在新建 iOS 18.6 模拟器上跑通并自动清理。实况采用截图轮询。托管 CI 的反向接入与自动分片仍需补 |
| 历史、项目共享、图表 | 本机状态图、项目分组和产物下载已在浏览器验证。团队 S3 自动同步经过两个独立运行目录的模拟 S3 往返，验证去重和未分组数据隔离。自托管的团队服务已提供成员权限与项目总配额，使用本机 HTTP 验证实际上传和导入。运营托管和单点登录待补 |
| 远端构建、签名、TestFlight 与 Google Play | 提供本机 Xcode 导出、ios-builder 远端构建及 fastlane 上传。签名与商店账号环境未实跑，按需云 Mac 和 OTA 发布管理待补 |
| 无 Mac 开发与 Cloud Agent | Python CLI 和运行台支持本地 Android 或 SSH 主机。Windows/Linux 待实机验证。Flutter Web 已验证。通用相机、网络、权限和登录 mock，以及云手机会话待补 |
