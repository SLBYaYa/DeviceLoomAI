# scrcpy Android 服务端

`scrcpy-server-v5.0.1` 是 Genymobile 发布的未修改的 Android 服务端。完整对应源码和构建说明随上游标签提供。

- [scrcpy v5.0.1 源码](https://github.com/Genymobile/scrcpy/tree/v5.0.1)
- [v5.0.1 发布与服务端下载](https://github.com/Genymobile/scrcpy/releases/tag/v5.0.1)
- [上游构建说明](https://github.com/Genymobile/scrcpy/blob/v5.0.1/doc/build.md)
- [Apache-2.0 许可证](LICENSE)
- SHA-256 `764eb6f79811d5211fe9df341120882ba9994c7a61b897d7bf3fb662e53bc536`

DeviceLoomAI 通过已授权的 ADB 连接在目标设备上临时启动服务端，仅启用预览视频。桌面端通过权限受限的本地 Unix socket 接收画面，退出预览时释放连接并清理临时文件。
