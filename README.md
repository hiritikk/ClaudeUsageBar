# ClaudeUsageBar

I kept getting rate limited by Claude in the middle of things, and running `/usage` every twenty minutes got old fast. So I put it in the menu bar.

ClaudeUsageBar shows your 5-hour and 7-day limits as two small rings next to the clock. The outer ring is the 5-hour window and the inner one is the week. Your 5-hour number sits beside it. Green means you're fine, orange starts at 70%, and red at 90% means you should probably wrap up whatever you're doing.

Click it and you get both gauges, how long until each one resets, and the actual time it resets ("Tue 9:00 AM"), so you can plan around it.

It's one Swift file with no dependencies. It checks every 5 minutes, when your Mac wakes up, and right after a reset. The rest of the time it sits there at 0% CPU, so your battery won't notice.

## What you need

macOS 14 or newer, the Xcode command line tools (`xcode-select --install`), and [Claude Code](https://docs.claude.com/en/docs/claude-code) signed in with a Pro or Max plan.

## Install

```sh
git clone https://github.com/hiritikk/ClaudeUsageBar.git
cd ClaudeUsageBar
./build.sh
open ~/Applications/ClaudeUsageBar.app
```

macOS might ask about Keychain access the first time. Click Always Allow. If you want it there every time you log in, tick "Launch at login" in the panel.

## How it gets your numbers

Claude Code already keeps a login token in your Keychain. The app borrows it and asks Anthropic's usage endpoint, the same one behind `/usage`. Your token goes to `api.anthropic.com` and nowhere else.

The app never refreshes the token itself, because doing that can quietly sign Claude Code out. If the login expires, the app tells you, and opening Claude Code once fixes it.

One caveat: Anthropic doesn't document that endpoint, and this isn't an Anthropic project. If they change the endpoint, this breaks until someone patches it. PRs welcome.

## License

MIT. Do whatever you want with it.
