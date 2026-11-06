# Mac Utils

A native agent workspace in your menu bar and notch, with the rest of your Mac utilities alongside it.

**Move your pointer to the top 6 pixels over the notch to open it.** Existing Claude Code and Codex terminal sessions appear automatically. Agents are the first default notch module. If enabled, the main menu bar icon opens Agents and right-click retains the usage dropdown; menu bar icons and desktop widgets can be hidden independently.

- Follow existing Claude Code/Codex terminals automatically; optional hooks add detailed activity.
- Start a shell, Claude Code or Codex inside **Agents → Terminals**. Switch between embedded sessions and use the full terminal keyboard directly. Sessions run until closed or Mac Utils quits.
- Click **Control** to read and reply to an existing Terminal/iTerm2 session in the notch. Enter, Esc, arrows, Tab, Backspace and Ctrl+C controls are available with Accessibility permission.
- See **remaining** five-hour/weekly quota whenever you open the notch; unavailable accounts show a sign-in route.
- Allow or deny individual Claude/Codex permission requests. Review the full request in the notch before allowing it.
- Answer Claude questions and review supplied plans in the workspace. A plan without its text must be reviewed in the terminal.
- Open an agent's terminal; hooked iTerm2 sessions use their exact session ID.
- Keep the existing Claude/Codex quota tracking, completion alerts, and agent-linked Keep Awake.
- Press **Control–Option–Command–A** to toggle the keyboard-accessible notch, or change the shortcut in Connections.

No setup or session restart is required to discover existing Claude/Codex terminals. Process-only detection says **Running in terminal** when detailed state is unavailable. For optional approval controls and richer activity, open **Agents → Connections** and click **Connect**; restart those sessions to load hooks. Codex requires a version with lifecycle hooks enabled and trusted. Existing config entries are preserved and backed up; **Disconnect** removes only Mac Utils hooks. No hooks are installed just by launching the app.

**Using Wispr Flow?** Built-in voice typing is off by default. Its switch is in **Home → General** and **Agents → Connections → Controls**. Turning it off removes Fn listeners and cancels recording.

See [agent integration details and parity checklist](docs/agents.md) for tested behavior and remaining gaps.

**Image and PDF tools:** open **Files** in the notch, or **File tools** in Settings. Convert images to PNG/JPEG/HEIC/TIFF, resize or adjust JPEG/HEIC quality, combine images and PDFs into one PDF, export PDF pages as images, or extract selectable PDF text. Drag files and hold **Shift** for format targets. Choose an export folder once; each batch creates a new folder and preserves originals. Everything runs locally. See [file tools](docs/file-tools.md) for limits and checks.

The menu bar shows a symbol (✳ by default) colored by the most urgent session state:

| Default | Meaning |
|---------|---------|
| 🔴 red | a session is waiting on you (permission prompt or dialog) |
| 🔵 blue | a session is working |
| 🟠 dark orange | all sessions are idle, ready for your next prompt |

Next to it is the share of one limit used (`✳  41%`), Claude 5-hour by default; pick another limit or none in Settings. By default it turns yellow under 40% left and red under 20% left (configurable).

Click it for usage per account (Claude, Codex) and a list of live sessions. Click a session to jump to its terminal.

## Keep Awake (second icon)

A separate ☕ icon in the menu bar (same app), like Amphetamine/Vorssaint. **Left-click** opens a menu: an on/off switch, timed chips (15m–8h, ∞, Until + a ± time stepper; click an active chip to stop). **Right-click** starts your default duration, or stops it if on. Settings › Keep Awake has the default duration, active icon + color, allow display sleep, start when the app opens, move the pointer slightly while idle (needs Accessibility), and keep going with the lid closed.

- Uses an IOKit power assertion (`pmset -g assertions` shows "Mac Utils Keep Awake").
- Lid closed = `pmset -a disablesleep 1` while active. The first time you turn it on, one admin prompt installs `/etc/sudoers.d/menubarai-pmset`, which allows only `pmset -a disablesleep 0|1`. It is undone on stop, on quit, and on the next launch after a crash.

## System Stats (CPU, GPU, Memory, Disk)

One menu bar item per metric (⌘-drag to reorder; each can be hidden). Click one for a dropdown with a live 2-minute graph, key numbers and the top 5 processes.

Each metric has its own Settings page with the same layout: big current value, history graph (1m/5m/15m/1h), details (per-core bars for CPU, volumes for Disk), top processes (5–20), and menu bar options: display (value, graph, bar, graph + value, bar + value), label (icon, name, name above value, none), which value (e.g. CPU total/user/system/load, Memory used %/used/free/swap, Disk used %/free/read-write speed), graph color, and a highlight threshold + color. Update interval (1–10s) is shared.

- CPU: `host_processor_info` tick deltas. GPU: IOKit `IOAccelerator` `PerformanceStatistics`; per-process GPU % from each client's `accumulatedGPUTime`. Memory: `host_statistics64` (app + wired + compressed, like Activity Monitor), swap and pressure from sysctl. Disk: volume capacity + IOKit `IOBlockStorageDriver` byte counters.
- Processes come from `ps` (CPU %, all users) plus `proc_pid_rusage` (memory footprint, disk I/O; your own processes only), and are only collected while a dropdown or stats page is open.

## Notepad

A floating markdown notepad, opened from any app with a global shortcut (default ⌃⌥N, set in Settings › Notepad) or the ✳ dropdown. No extra menu bar icon.

- Each tab is a `.md` file in the folder set in Settings › Notepad (**Choose Folder…**). The default is `Notepad/` in your open Obsidian vault (read from Obsidian's own vault list), or `~/Documents/Notepad` without Obsidian. Inside a vault, edits made in Obsidian show up within 2 s and ⋯ › Open in Obsidian works; outside one they're plain markdown files. It saves by itself. Same live markdown as the Desklets Notes widget (headings, bold/italic/strike, code, lists, checkboxes, quotes, links, rules).
- Tabs: **+** new, double-click a name to rename the file, × closes the tab (the file stays), **⋯** reopens any note or opens it in Obsidian/Finder.
- Bottom bar: **Aa** text size + monospaced, **eye** shows the raw markdown, copy all, move to Trash.
- **Pin**: pinned, it stays open when you click away; unpinned, clicking elsewhere or Esc hides it. Resizable with a minimum size and no maximum; it remembers its size and spot.
- It takes the keyboard without pulling Mac Utils to the front (non-activating panel), so the app you were in stays active.

## Desktop widgets

The Desklets widgets (formerly the separate Widgets app, github.com/jameshou28/widgets) now run inside Mac Utils: Clock, Calendar, System Stats, Weather, Bluetooth, Notes, Now Playing, Timer and Claude, as Liquid Glass widgets on the desktop of every monitor. Code in `Sources/Desk/`.

- **Arrange:** while the Settings window is open, drag widgets; they snap to a 180 pt grid and push others aside.
- **Right-click** a widget: size (S/M/L/XL), clock options, accent color, Widget Settings…, Remove.
- **Settings › Widgets:** show/hide and size each one, clock, weather city, notes folder. **Settings › Appearance:** accent color and glass.
- The Claude widget shows the same usage numbers as the menu bar (one poll), Notes uses the Notepad's editor and saves to `Desktop Notes/` in your Obsidian vault.
- The first launch copies the old Widgets app's layout and settings over.
- Requires macOS 26 (Liquid Glass). Now Playing uses the bundled `vendor/mediaremote-adapter` (BSD-3-Clause).

## Dynamic island

Replaces boringNotch: a black notch-shaped island at the top of each screen (Settings › Island). Its look and springs match boringNotch's (reimplemented from scratch; boringNotch is GPL). It is not capped at 640 pt wide and grows to fit its modules, up to the screen width.

- **Closed:** hugs the notch. It widens for a live activity: music (art + bars, collapses 3 s after it stops), Claude working (spinner + count), and Keep Awake (off by default).
- **Open:** hover (0.1 s) or click. You get a header plus a row of modules you add, remove, reorder and size (Small / Full): Now Playing (a play button when stopped), Calendar (day strip + events), Claude, Keep Awake, Wi-Fi, Weather, Volume, Battery and Shelf (drop files, drag them out).
- The window spans the top strip but ignores the mouse except over the island, so the menu bar keeps working.

## Quick panel (three-finger click)

A three-finger trackpad click opens a ring of tiles around the pointer (Settings › Quick Panel). You can also give it an optional shortcut.

- **Tiles:** Notepad, Clipboard, Volume Mixer, Wi-Fi, Keep Awake, media keys, Settings, Lock, Screenshot, Mission Control, any app, any website. Up to 12, reorderable.
- **Detection:** finger count comes from the private MultitouchSupport framework, and a CGEvent tap catches the click, which needs Accessibility.

## Volume mixer

Settings › Volume Mixer covers output, system sounds and microphone devices, plus per-app volume and per-app output device.

- Per-app control uses Core Audio process taps. The app's audio is muted at the system and replayed with our gain through a private aggregate device on the chosen output.
- Apps at 100% on the default device aren't touched.
- The first change asks for System Audio Recording.
- `MacUtils --test-tap` checks the pipeline with an afplay loop.

## Clipboard history

⌃⌥⌘V (Settings › Clipboard) keeps text, images and files.

- History is saved in `~/Library/Application Support/Mac Utils/clipboard.json`.
- The panel searches and previews items. ↩ pastes into the app you were in (needs Accessibility), ⌘1–9 picks quickly, and ⌘P pins.
- Concealed copies from password managers are skipped.

## Wi-Fi

Settings › Wi-Fi: scan and join networks (CoreWLAN; names need Location). It can also show as a menu bar icon, an island module or a quick-panel tile.

Keep Awake's right-click (and the **Sync to Agent Sessions** row) keeps the Mac awake while any Claude Code session is working or waiting. It stops after they've all been idle for a grace period (2 min by default).

## Settings (⌘, from the dropdown)

A window with a sidebar:

- **Home**: launch at login; System / Light / Dark appearance; **accounts**: sign in to Claude and Codex right in the app. **Notifications** controls "ready" and "needs you" alerts, including whether to mute while the session's terminal is focused.
- **Dropdown**: show or hide Claude and Codex (hidden ones aren't checked); Compact or Full layout, with live previews; **color coding**: normal color (system text color by default), plus a warning and a critical level, each with its own "% left" threshold and color. These colors also apply to the % in the menu bar.
- **Menu bar**: which limit's % to show (Claude or Codex, 5-hour/weekly/monthly) or none, and the symbol and color for each session state.

## How it knows

- **Session state**: Claude Code writes `~/.claude/sessions/<pid>.json` with `status: busy | idle | waiting`. Mac Utils polls it every 1.5s.
  - busy → idle = **"✳ <session> is ready"** notification
  - any → waiting = **"● <session> needs you"** notification
  - Those are the only notifications; usage is shown, never alerted.
- **Sign-in**: the app runs each tool's own login (`claude auth login --claudeai`, `codex login --device-auth`) hidden in the background and shows the link in Settings. For Claude, you approve in the browser and paste the code back if the page shows one. For Codex, you enter the one-time code shown. Credentials stay in each CLI's own store. Mac Utils never reads the keychain, never calls private web APIs, and only adds its own hook entries when you click Connect.
  - Starting a Codex sign-in signs out the current Codex login right away (that's how `codex login` works), so the app asks before re-signing in.
- **Claude usage**: `claude -p /usage`, a local Claude Code command that makes no model call, run every 3 minutes with `--no-session-persistence --setting-sources "" --strict-mcp-config`, so it saves no transcript and runs no hooks or MCP servers.
- **Codex usage**: the official Codex app server (`codex app-server`, `account/read` then `account/rateLimits/read`).
- `~/.claude-work` sessions are shown too.

## Build

```
./build.sh                 # selftest + build Mac Utils.app
./build.sh install         # also copy to ~/Applications and launch
"Mac Utils.app/Contents/MacOS/MacUtils" --snapshot <dir>   # render Settings + both layouts to PNGs
"Mac Utils.app/Contents/MacOS/MacUtils" --test-login claude # run the sign-in with the browser blocked, then cancel
```

The app icon (used on notifications) is `AppIcon.icns`, drawn by `icon.swift`. Delete the `.icns` and rebuild to regenerate it.

The music module disappears when playback pauses or stops, including its closed-notch indicator. Removing the module also keeps it hidden during playback.

## Contributing

Keep personal agent instructions and setup notes local. Never commit or merge `AGENTS.md` files into pull requests; they are ignored by Git. Keep the README and product documentation useful to all users, without personal preferences or agent-browser instructions.

Embedded terminals use SwiftTerm under the MIT license; see [its license](vendor/SwiftTerm-LICENSE.txt).
