# CodeIsland

本项目 fork 自 [wxtsky/CodeIsland](https://github.com/wxtsky/CodeIsland)。

在 macOS 菜单栏查看 Codex、Kiro 等编程助手的会话。哪个任务还在跑、哪个在等你处理，点开就能看到，也可以直接跳回对应的对话或终端。

[下载 Apple Silicon 版](https://github.com/kbfx1234/CodeIsland/releases/latest/download/CodeIsland.dmg) · [历史版本](https://github.com/kbfx1234/CodeIsland/releases) · [English](README.md)

## 这个 fork 的特色

- **Codex 桌面端与 CLI。** 区分桌面和命令行会话，合并桌面辅助进程导致的重复卡片。能识别对话 ID 时，点桌面端卡片就能打开对应对话。
- **Kiro CLI v3 与用量。** Kiro CLI V3 无需指定 CodeIsland agent 即可上报会话。CLI 3.4 及以上的待审请求会显示在灵动岛上，可一键跳回原会话审批。启动 CodeIsland 时恢复仍在跑的任务，任务暂时没有输出时也会保留运行状态。面板底栏显示近 5 小时和今日的本地 credits，有账户缓存时优先显示账户用量。
- **跳回终端和桌面应用。** 会话提供定位信息时，可跳到 cmux 对应工作区中的面板，或 Rex 中对应的终端块。也能识别 T3 Code 托管的会话和自定义 T3 Desktop 应用。
- **更顺手的会话面板。** 点击收起栏即可展开，标题栏可切换完整卡片和紧凑列表，右键卡片可复制项目路径。待处理的审批和提问可以翻页，审批详情可以选中复制。

![CodeIsland 面板中的 Codex、Kiro、Claude Code 和 MiMo 示例会话，以及底部的 Kiro 本地用量](docs/images/fork-panel-zh.png)

## 安装与接入

本仓库发布的 DMG 适用于运行 macOS 14 Sonoma 或更高版本的 Apple Silicon Mac。

1. 打开 `CodeIsland.dmg`，将 `CodeIsland.app` 拖到「应用程序」。升级时先退出 CodeIsland，再用本仓库的新版覆盖安装。
2. 打开 CodeIsland，在 **设置 → Hooks** 检查或安装对应工具的集成。如果 Codex 提示审查新 Hook，在 Codex 中确认 CodeIsland 的条目。
3. 打开一个编程助手会话并发送一条消息，点击灵动岛查看会话卡片。

安装包使用 ad-hoc 签名。首次启动若被 macOS 拦截，可对确认来自本仓库的安装包按系统指引单独放行。[Apple 支持](https://support.apple.com/zh-cn/102445)

## 从源码构建

使用 Xcode 26 或更高版本构建应用和图标。

```bash
git clone https://github.com/kbfx1234/CodeIsland.git
cd CodeIsland
./build.sh
open .build/release/CodeIsland.app
swift test
```

## 许可证

采用 [MIT 许可证](LICENSE)。各版本的变化见[更新日志](CHANGELOG.md)。
