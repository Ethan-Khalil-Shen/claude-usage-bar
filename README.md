# Claude Usage Bar

<p align="center"><em>Claude subscription usage and per-window Claude Code cost, right in your macOS menu bar.</em></p>

<p align="center">
  <img alt="Platform: macOS 14+" src="https://img.shields.io/badge/macOS-14%2B-black">
  <img alt="Language: Swift" src="https://img.shields.io/badge/Swift-AppKit%20%2B%20SwiftUI-orange">
  <img alt="License: MIT" src="https://img.shields.io/badge/License-MIT-blue">
</p>

> Screenshots coming soon — menu bar item, drop-down menu and the floating window-usage panel.

**Claude Usage Bar** is a native macOS menu bar app, written in Swift, that shows three things at a glance:

1. **Subscription usage.** The percentage of your Claude subscription's **5-hour window** already used, shown as a coloured ring and a number. Open the menu to see your weekly limits and when each one resets. This requires Claude Code to be signed in.
2. **API-equivalent cost of local Claude Code usage.** The tokens used by Claude Code on this Mac, converted to US dollars at Anthropic's official API list prices. The menu bar shows **today's** figure (refreshed every 30 seconds by default); the drop-down menu shows each of the **last 7 days** with cost, tokens and a breakdown.
3. **Per-window / per-terminal cost and usage.** A translucent floating panel in a corner of the screen shows **one card per running Claude Code window**, with what that window has cost in dollars and how many tokens it has used, updated live. Start `claude` in a new terminal and a card appears automatically; when the window exits, its card moves to **"Closed today"**.

It also includes **session history and efficiency views**:

- A **session history** window lists usage per window and per session, grouped by day.
- A **detail** window shows a summary of one session or window, where tokens were wasted, a timeline of each request, and the prompt of each turn.
- Cards and the drop-down menu show an **efficiency** figure.
- You can ask your local Claude Code to write a short **summary** of a session, or to **review** how a turn's prompt or a whole session was written (verdict, issues, rewrite, CLAUDE.md suggestions). Each run asks for confirmation first, and these calls are not counted in the totals.
- The **"Cross-session"** tab aggregates the last 30 days of sessions: trends in each kind of waste, issues that keep coming up in reviews, and CLAUDE.md suggestions, optionally filtered by project.

> **About the dollar amounts.** Every dollar figure (menu bar, 7-day breakdown, window-usage panel) is an **API-equivalent cost**: the tokens used by local Claude Code priced at Anthropic's official API rates, i.e. roughly "what this would cost if billed through the API". It is **not your actual bill**. On a subscription plan (Pro / Max) you pay a fixed subscription fee, which does not change with these figures.

Menu bar example: `◔ 35% · $132.14`

## Requirements

- macOS 14 or later
- Xcode Command Line Tools (which provide `swiftc`)
- A signed-in Claude Code installation. The subscription usage feature requires you to be logged in to Claude Code on this Mac.

## Installation

```bash
git clone https://github.com/Ethan-Khalil-Shen/claude-usage-bar.git
cd claude-usage-bar
./build.sh
open ~/Applications/ClaudeUsageBar.app
```

`build.sh` compiles the app, installs it to `~/Applications/ClaudeUsageBar.app` and applies a local ad-hoc signature.

If full Xcode is installed, prefix `./build.sh` with `DEVELOPER_DIR=/Library/Developer/CommandLineTools`: the build scripts target the Command Line Tools and have not been tested with the Xcode toolchain.

## Known limitations

- The Claude Code login token expires every 8 hours. While a Claude Code window is open it renews itself; when none is open, the app renews it in the background through Claude Code (it first tries `claude auth status`, which uses no quota, then falls back to sending Haiku a very short message). The app never writes to the keychain itself. If renewal fails (for example after logging out), the menu shows the reason; opening `claude` or running `/login` in a terminal restores it. Cost figures only read local files and are not affected.
- Claude Code deletes session records older than 30 days by default. The menu bar only looks at the last 7 days. Session history and the cross-session view use the app's own database, so they keep their numbers after session files are deleted; however, summaries and reviews can no longer be generated for deleted sessions.
- Cards for windows that are still running do not yet include background calls (such as permission checks in auto mode, roughly 2–5%); these are added once the window exits or `/clear` is run in it.
- Windows that were opened and closed while the app was not running do not appear under "Closed today".
- When the panel is pinned to the desktop, it stays in place in Mission Control (public APIs cannot hide it the way system widgets are hidden).
- The registry files in `~/.claude/sessions/` are an internal Claude Code format and may change in future versions. If they do, the panel shows that no Claude Code is running; menu bar cost figures are not affected.
- On a MacBook with a notch and many menu bar icons, the ring may end up hidden under the notch after the app restarts.
- In time zones where daylight saving time changes at midnight, the 7-day cost can miss some days around the change. London is not affected.
- The efficiency figure, waste categories and "suspicious" markers are rule-based and have not been checked by hand.
- Summaries and reviews use your own Claude Code login and consume a small amount of quota; they are not included in the menu bar totals. Review verdicts are model inferences and are for reference only.

## License

[MIT](LICENSE) © 2026 Ethan Khalil Shen

Website: [ethankshen.com](https://ethankshen.com)
