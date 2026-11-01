# MenubarAI

Menu bar app that shows your Claude usage limits and pings you when a Claude Code session is done or needs you.

The menu bar always shows a ✳ star. Its color is the most urgent session state:

| Star | Meaning |
|------|---------|
| 🔴 red | a session is waiting on you (permission prompt or dialog) |
| 🔵 blue | a session is working |
| 🟠 dark orange | all sessions are idle, ready for your next prompt |

Next to the star is the share of your 5-hour limit used (`✳  41%`). It turns yellow at 60% and red at 80%.

Click it for 5-hour + weekly bars with reset times, and a list of live sessions. Click a session to jump to its terminal.

## How it knows

- **Session state**: Claude Code writes `~/.claude/sessions/<pid>.json` with `status: busy | idle | waiting`, the same state that drives its ✳/◐ icon. MenubarAI polls it every 1.5s.
  - busy → idle = **"✳ <session> is ready"** notification
  - any → waiting = **"● <session> needs you"** notification
  - Those are the only notifications; usage is shown, never alerted.
  - Muted while that session's terminal app is frontmost (toggle in menu).
- **Usage limits**: `~/.claude/usage/latest.json`, which your statusline (`~/.claude/statusline-usage.sh`) writes from the `rate_limits` Claude Code receives from your account. It refreshes whenever any session is open. When a window's reset time passes, it shows 0%.
- `~/.claude-work` sessions are shown too. Its usage shows only if the work statusline also writes `usage/latest.json`.

## Build

```
./build.sh           # selftest + build MenubarAI.app
./build.sh install   # also copy to ~/Applications and launch
```

The app icon (used on notifications) is `AppIcon.icns`, drawn by `icon.swift`. Delete the `.icns` and rebuild to regenerate it.

Turn on **Launch at login** from the menu.
