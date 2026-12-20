# ClaudeUsageBar

A tiny native macOS menu bar app that shows your Claude plan usage: the **5-hour session** and **7-day** limits, with gauges and reset times.

- Menu bar: a double-ring gauge (outer = 5-hour, inner = 7-day) plus your 5-hour percentage
- Click for details: percentage, "resets in" countdown, and reset clock time for each window
- Colors go green → orange (70%) → red (90%)
- Refreshes every 5 minutes, on wake, and right after a reset; optional launch at login
- Single Swift file, no dependencies, uses next to no CPU or battery

## Requirements

- macOS 14 (Sonoma) or later
- Xcode or the Command Line Tools (`xcode-select --install`)
- [Claude Code](https://docs.claude.com/en/docs/claude-code) installed and signed in with a Claude subscription (Pro/Max)

## Install

```sh
git clone https://github.com/hiritikk/ClaudeUsageBar.git
cd ClaudeUsageBar
./build.sh
open ~/Applications/ClaudeUsageBar.app
```

If macOS asks for Keychain access, click **Always Allow**. Tick **Launch at login** in the panel to start it automatically.

## How it works

The app reads the OAuth token that Claude Code already stores in your login Keychain (`Claude Code-credentials`) and calls the same usage endpoint Claude Code uses for `/usage`. The token never leaves your Mac except to go to `api.anthropic.com`. The app never refreshes the token itself (that could sign Claude Code out); if the login has expired, it asks you to open Claude Code.

> **Note:** This is an unofficial project, not affiliated with Anthropic. It relies on an undocumented endpoint that may change.

## License

MIT
