# MenubarAI

Menu bar app that shows your Claude and Codex usage limits and pings you when a Claude Code session is done or needs you.

The menu bar shows a symbol (✳ by default) colored by the most urgent session state:

| Default | Meaning |
|---------|---------|
| 🔴 red | a session is waiting on you (permission prompt or dialog) |
| 🔵 blue | a session is working |
| 🟠 dark orange | all sessions are idle, ready for your next prompt |

Next to it is the share of your Claude 5-hour limit used (`✳  41%`). By default it turns yellow under 40% left and red under 20% left (configurable).

Click it for usage per account (Claude, Codex) and a list of live sessions. Click a session to jump to its terminal.

## Settings (⌘, from the dropdown)

A window with a sidebar:

- **Home**: launch at login; accounts (Claude Code and Codex sign-in status and login buttons, Claude usage sync); notifications ("ready" and "needs you" alerts, each on/off; mute while the session's terminal is focused).
- **Dropdown**: Compact or Full layout, with live previews; **color coding**: normal color (system text color by default), plus a warning and a critical level, each with its own "% left" threshold and color. These colors also apply to the % in the menu bar.
- **Menu bar**: show or hide the %, and the symbol and color for each session state.

## How it knows

- **Session state**: Claude Code writes `~/.claude/sessions/<pid>.json` with `status: busy | idle | waiting`. MenubarAI polls it every 1.5s.
  - busy → idle = **"✳ <session> is ready"** notification
  - any → waiting = **"● <session> needs you"** notification
  - Those are the only notifications; usage is shown, never alerted.
- **Claude usage**: `~/.claude/usage/latest.json`, holding the `rate_limits` that Claude Code hands its statusline. It refreshes whenever a session is open. After a window's reset time passes, it shows 0% and "reset".
  - If you don't already have a statusline saving it, **Settings → Accounts → Set up usage sync** sets Claude Code's statusline to `MenubarAI --statusline …`. That saves the limits, then runs your original statusline so it still shows. **Remove** restores the original exactly. `~/.claude/settings.json` is backed up once to `settings.json.bak-menubarai` before the first edit.
  - The statusline points at the app's path, so redo the setup if you move the app.
- **Codex usage**: read from the rate limits Codex logs in `~/.codex/sessions/**/rollout-*.jsonl`. It only reads the newest files, and only their tail.
- `~/.claude-work` sessions are shown too, and its usage if `~/.claude-work/usage/latest.json` exists.

## Build

```
./build.sh                 # selftest + build MenubarAI.app
./build.sh install         # also copy to ~/Applications and launch
MenubarAI.app/Contents/MacOS/MenubarAI --snapshot <dir>   # render Settings + both layouts to PNGs
```

The app icon (used on notifications) is `AppIcon.icns`, drawn by `icon.swift`. Delete the `.icns` and rebuild to regenerate it.
