# MenubarAI

Menu bar app that shows your Claude and Codex usage limits and pings you when a Claude Code session is done or needs you.

The menu bar shows a symbol (✳ by default) colored by the most urgent session state:

| Default | Meaning |
|---------|---------|
| 🔴 red | a session is waiting on you (permission prompt or dialog) |
| 🔵 blue | a session is working |
| 🟠 dark orange | all sessions are idle, ready for your next prompt |

Next to it is the share of one limit used (`✳  41%`), Claude 5-hour by default; pick another limit or none in Settings. By default it turns yellow under 40% left and red under 20% left (configurable).

Click it for usage per account (Claude, Codex) and a list of live sessions. Click a session to jump to its terminal.

## Settings (⌘, from the dropdown)

A window with a sidebar:

- **Home**: launch at login; **accounts**: sign in to Claude and Codex right in the app; notifications ("ready" and "needs you" alerts, each on/off; mute while the session's terminal is focused).
- **Dropdown**: show or hide Claude and Codex (hidden ones aren't checked); Compact or Full layout, with live previews; **color coding**: normal color (system text color by default), plus a warning and a critical level, each with its own "% left" threshold and color. These colors also apply to the % in the menu bar.
- **Menu bar**: which limit's % to show (Claude or Codex, 5-hour/weekly/monthly) or none, and the symbol and color for each session state.

## How it knows

- **Session state**: Claude Code writes `~/.claude/sessions/<pid>.json` with `status: busy | idle | waiting`. MenubarAI polls it every 1.5s.
  - busy → idle = **"✳ <session> is ready"** notification
  - any → waiting = **"● <session> needs you"** notification
  - Those are the only notifications; usage is shown, never alerted.
- **Sign-in**: the app runs each tool's own login (`claude auth login --claudeai`, `codex login --device-auth`) hidden in the background and shows the link in Settings. For Claude, you approve in the browser and paste the code back if the page shows one. For Codex, you enter the one-time code shown. Credentials stay in each CLI's own store. MenubarAI never reads the keychain, never calls private web APIs, and never edits Claude Code's settings.
  - Starting a Codex sign-in signs out the current Codex login right away (that's how `codex login` works), so the app asks before re-signing in.
- **Claude usage**: `claude -p /usage`, a local Claude Code command that makes no model call, run every 3 minutes with `--no-session-persistence --setting-sources "" --strict-mcp-config`, so it saves no transcript and runs no hooks or MCP servers.
- **Codex usage**: the official Codex app server (`codex app-server`, `account/read` then `account/rateLimits/read`).
- `~/.claude-work` sessions are shown too.

## Build

```
./build.sh                 # selftest + build MenubarAI.app
./build.sh install         # also copy to ~/Applications and launch
MenubarAI.app/Contents/MacOS/MenubarAI --snapshot <dir>   # render Settings + both layouts to PNGs
MenubarAI.app/Contents/MacOS/MenubarAI --test-login claude # run the sign-in with the browser blocked, then cancel
```

The app icon (used on notifications) is `AppIcon.icns`, drawn by `icon.swift`. Delete the `.icns` and rebuild to regenerate it.
