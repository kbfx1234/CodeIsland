# CodeIsland

Forked from [wxtsky/CodeIsland](https://github.com/wxtsky/CodeIsland).

Keep Codex, Kiro, and other coding agents in view from the macOS menu bar. Find the session that needs attention, handle a pending request, or jump back to where the work is running.

[Download for Apple Silicon](https://github.com/kbfx1234/CodeIsland/releases/latest/download/CodeIsland.dmg) · [Release history](https://github.com/kbfx1234/CodeIsland/releases) · [简体中文](README.zh-CN.md)

## What this fork adds

- **Codex Desktop and CLI.** Keep Desktop conversations distinct from CLI sessions, merge duplicate cards created by the Desktop helper, and open the matching conversation from its card when CodeIsland has its thread ID.
- **Kiro CLI v3 and credits.** Kiro CLI V3 reports sessions without selecting the CodeIsland agent. With Kiro CLI 3.4 or later, the island shows pending approvals and opens the original session to answer them. Recover active turns when CodeIsland starts and keep their cards active during quiet stretches. The panel footer shows local credit usage for the last five hours and today, or account usage when Kiro's local account cache is available.
- **Terminal and app jumps.** Focus a cmux surface in its workspace or a Rex terminal block when the session provides the relevant IDs. CodeIsland also recognizes sessions hosted by T3 Code, including custom T3 Desktop bundles.
- **A quicker session panel.** Click to expand, switch between full cards and compact rows in the header, or right-click a session to copy its path. Page through approvals and questions, and select and copy approval details.

![CodeIsland panel with example sessions in Codex, Kiro, Claude Code, and MiMo, plus local Kiro credit usage](docs/images/fork-panel.png)

## Install and connect

The DMG published here requires an Apple Silicon Mac running macOS 14 (Sonoma) or later.

1. Open `CodeIsland.dmg` and drag `CodeIsland.app` to Applications. To update, quit CodeIsland first, then replace the existing copy with the latest release from this repository.
2. Launch CodeIsland and open **Settings → Hooks** to check or install integrations for your tools. If Codex asks you to review new hooks, review the CodeIsland entries in Codex.
3. Start a session in your agent, send a prompt, and click the island to see the session card.

The DMG uses ad-hoc signing. If macOS blocks the first launch, follow the per-app opening steps for the verified download. [Apple Support](https://support.apple.com/en-us/102445)

## Build from source

Use Xcode 26 or later to build the app bundle, including its icon.

```bash
git clone https://github.com/kbfx1234/CodeIsland.git
cd CodeIsland
./build.sh
open .build/release/CodeIsland.app
swift test
```

## License

Distributed under the [MIT License](LICENSE). See the [changelog](CHANGELOG.md) for version details.
