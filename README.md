# AirCode Releases

<div align="center">

**AirCode is a fast terminal-first AI coding agent for developers who work across real codebases, terminals, tools, and multiple sessions.**

Install once, run with:

```bash
aircode
```

</div>

## Install

The installer detects your operating system and CPU architecture, downloads the
matching release asset, verifies the checksum, and adds `aircode` to your PATH.

### macOS and Linux

```bash
curl -fsSL https://raw.githubusercontent.com/jettysoft/aircode-releases/main/install.sh | sh
```

### Windows PowerShell

```powershell
irm https://raw.githubusercontent.com/jettysoft/aircode-releases/main/install.ps1 | iex
```

### Homebrew

```bash
brew install jettysoft/aircode/aircode
```

### npm

```bash
npm install -g @jettysoft/aircode
```

If Homebrew stops with an Apple Command Line Tools (CLT) error, the AirCode
download may already be verified but Homebrew cannot finish linking the
formula. You can either use the install script above, or repair CLT and retry:

```bash
sudo rm -rf /Library/Developer/CommandLineTools
sudo xcode-select --install
brew install jettysoft/aircode/aircode
```

## Uninstall

Remove installed binaries while keeping config, auth, sessions, and logs:

```bash
curl -fsSL https://raw.githubusercontent.com/jettysoft/aircode-releases/main/uninstall.sh | bash -s -- --yes
```

Use `--purge --yes` for a full wipe.

On Windows PowerShell:

```powershell
irm https://raw.githubusercontent.com/jettysoft/aircode-releases/main/uninstall.ps1 | iex
```

## What Is AirCode?

AirCode is a native coding-agent runtime built for serious development work. It brings AI assistance into the terminal, where it can understand your project, edit files, run commands, inspect output, and help move work from idea to implementation.

It is designed for:

- working inside real repositories
- fast terminal-based coding workflows
- multi-step implementation tasks
- agent-assisted debugging and refactoring
- coordinating longer-running development sessions
- using AI without leaving the developer environment

## Supported Platforms

Current public release assets:

| Platform | Asset |
| --- | --- |
| macOS Apple Silicon | aircode-macos-aarch64.tar.gz |
| macOS Intel | aircode-macos-x86_64.tar.gz |
| Linux x64 | aircode-linux-x86_64.tar.gz |
| Windows x64 | aircode-windows-x86_64.tar.gz |

Windows ARM64 and Linux ARM64 support are planned for a later release lane.

## Verification

Each release includes SHA256SUMS so downloaded assets can be verified.

Release assets are available from the Releases page.

## About This Repository

This repository hosts official AirCode release artifacts, installer scripts, checksums, and package-manager distribution assets.

It is not intended for issue tracking or source browsing.
