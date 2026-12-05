<p align="center"><img src="site/assets/icon.png" alt="Ornetic app icon" width="128" height="128"></p>
<h1 align="center">Ornetic</h1>
<p align="center"><strong>One setup for your Claude Code and Codex accounts on Mac.</strong></p>
<p align="center">
  <a href="https://github.com/revylfitness/ornetic/releases/latest"><img alt="Latest release" src="https://img.shields.io/github/v/release/revylfitness/ornetic?label=release"></a>
  <img alt="Apple silicon · macOS 15+" src="https://img.shields.io/badge/macOS-15%2B-45454b">
  <a href="LICENSE"><img alt="MIT license" src="https://img.shields.io/badge/license-MIT-45454b"></a>
  <a href="https://github.com/revylfitness/ornetic/releases"><img alt="Release downloads" src="https://img.shields.io/github/downloads/revylfitness/ornetic/total"></a>
</p>
<p align="center"><a href="https://github.com/revylfitness/ornetic/releases/latest/download/Ornetic.dmg"><strong>Download for Mac</strong></a> · <a href="https://revylfitness.github.io/ornetic/">Website</a> · <a href="docs/guide.md">Guide</a> · <a href="https://snaptic.dev">Meet Snaptic</a></p>

Ornetic puts your work, personal, and client accounts in one native Mac window. Open a terminal in the right account, choose which tools to share, and see which plugins still need installing. Your provider logins stay separate.

<p align="center"><img src="site/assets/servers.webp" width="690" alt="Ornetic’s MCP Servers page with four demo Claude accounts in the sidebar"></p>

## Install

1. Download [Ornetic.dmg](https://github.com/revylfitness/ornetic/releases/latest/download/Ornetic.dmg). Open it and drag **Ornetic** into **Applications**.
2. Open Ornetic. It finds existing Claude Code and Codex account folders; choose **Add Account** to create or point to another.
3. Select an account to open its CLI, or choose **MCP Servers**, **Skills**, or **Plugins** in the sidebar to review shared tools.

The download is for **Apple silicon and macOS 15 or later**. Install [Claude Code](https://code.claude.com/docs/en/overview) 2.1 or later for Claude accounts, and the [Codex CLI](https://github.com/openai/codex) for Codex accounts. Check [Releases](https://github.com/revylfitness/ornetic/releases) for updates, the ZIP, and SHA-256 checksums. Ornetic does not update itself.

## What you can do

| | |
| --- | --- |
| **Open the right account** | Start Claude Code or Codex in its own folder from the sidebar or menu bar. One account’s sign-in does not replace another’s. |
| **Share tools selectively** | Add an MCP server once and choose which accounts receive it. Share skills and instructions; share agents, commands, and settings between Claude accounts. |
| **Review plugin changes** | See which accounts are missing a plugin or have an older copy. Review the target account, marketplace, and affected plugins before you apply a change. [Claude and Codex behavior →](docs/guide.md#plugins) |
| **Check what changed** | Review externally edited files, see configuration history, and undo supported file changes. Plugin installs and updates have no Undo. |
| **Use the terminal** | The app also includes `pdctl`. Try the fictional account inventory with `/Applications/Ornetic.app/Contents/MacOS/ProfileDeck pdctl status --demo`. |

Codex plugin changes require the [qualified arm64 Codex 0.172.0 build](docs/codex-plugin-qualification.md). On ordinary Codex homes, install and update are manual; a different Codex build can still use its native plugin screen. The optional [Local API](docs/local-api/README.md) is experimental. It is independent of account management and is not a supported replacement for a live gateway.

## Privacy

Account configuration, backups, and history live on your Mac. Ornetic can keep server keys in macOS Keychain. Configuration backups can contain credentials that were already inline; treat them as private. An explicit registry search sends the search term to the MCP registry, and installing plugins can contact their source. Ornetic does not need an Ornetic account or a hosted sync service. [How changes and backups work →](docs/guide.md#safety-model)

## Build from source

With Xcode 27 and a signing identity installed:

```sh
git clone https://github.com/revylfitness/ornetic.git
cd ornetic
swift package resolve --force-resolved-versions
scripts/test.sh
scripts/bundle.sh
```

The local build is `build/Ornetic.app`. See the [guide](docs/guide.md#signing) for development signing and the [release process](docs/releasing.md) for distribution signing and notarization.

## Credits and license

Ornetic and [Snaptic](https://github.com/revylfitness/snaptic) are sister Mac apps from [revyl fitness technology, Inc.](https://github.com/revylfitness). Snaptic manages windows and displays; Ornetic manages coding accounts and their tools. Ornetic is independent of Anthropic and OpenAI.

[MIT License](LICENSE) · [Third-party notices](THIRD_PARTY_NOTICES.md) · [Report an issue](https://github.com/revylfitness/ornetic/issues). Please leave account folders, credentials, and configuration backups out of public reports.
