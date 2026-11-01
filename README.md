# MenubarAI

Menu bar app that shows your Claude usage limits and pings you when a Claude Code session is done or needs you.

The menu bar always shows a ✳ star. Its color is the most urgent session state:

| Star | Meaning |
|------|---------|
| 🔴 red | a session is waiting on you (permission prompt or dialog) |
| 🔵 blue | a session is working |
| 🟠 dark orange | all sessions are idle, ready for your next prompt |

Next to the star:
- **Count**: how many sessions are working or waiting. It's hidden when all are idle.
- **%**: share of your 5-hour limit used. It turns yellow at 60% and red at 80%.

```
✳  3%      idle, 3% of 5-hour limit used
✳ 2  41%   2 sessions working or waiting
```

Click it for 5-hour + weekly bars with reset times, and a list of live sessions. Click a session to jump to its terminal.

## How it knows

- **Session state**: Claude Code writes `~/.claude/sessions/<pid>.json` with `status: busy | idle | waiting`, the same state that drives its ✳/◐ icon. MenubarAI polls it every 1.5s.
  - busy → idle = **"ready"** notification
  - any → waiting = **"needs you"** notification
  - Muted while that session's terminal app is frontmost (toggle in menu).
- **Usage limits**: `~/.claude/usage/latest.json`, which your statusline (`~/.claude/statusline-usage.sh`) writes from the `rate_limits` Claude Code receives from your account. It refreshes whenever any session is open. When a window's reset time passes, it shows 0%.
- Alerts at 80% and 95% of either limit, once per window.
- `~/.claude-work` sessions are shown too. Its usage shows only if the work statusline also writes `usage/latest.json`.

## Build

```
./build.sh           # selftest + build MenubarAI.app
./build.sh install   # also copy to ~/Applications and launch
```

Turn on **Launch at login** from the menu.
