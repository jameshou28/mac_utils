# Agent workspace

The main Mac Utils menu bar icon opens Agents. Right-click opens the existing usage menu. Agents is the first sidebar destination and the first default notch module. Other utility features remain available through their existing settings, menu items, shortcuts and widgets.

## Existing terminal discovery

Claude Code and Codex terminal processes are detected automatically, including sessions that were running before Mac Utils opened. Discovery reads only this user's process identities, controlling TTYs, working directories and start times; it does not read terminal input, start a new agent, or edit CLI configuration. Background app-server helpers and duplicate child CLI processes are excluded. Process discovery runs off the UI thread at most once every ten seconds; Refresh sessions requests an immediate scan. Local activity and connected-hook heartbeats update every two seconds. No heartbeat is written when hooks are disconnected.

Claude's native session files and optional hook records provide richer state when available. Otherwise a process is labeled **Running in terminal**, without claiming to know whether it is working, ready or awaiting approval. Detailed activity and GUI request controls remain optional hook features. `--agent-list-terminals` prints discovered terminal sessions for diagnosis.

Menu bar items and desktop widgets can be disabled independently. The collapsed notch requires the pointer in the top 6 pixels of its screen; once expanded, its entire panel remains interactive. The optional menu bar items and widgets remain available.

## Embedded terminals

Open **Agents → Terminals → New terminal** to start a shell, Claude Code or Codex in a chosen project directory. These are real pseudo-terminals rendered by [SwiftTerm](https://github.com/migueldeicaza/SwiftTerm) (MIT, license in `vendor/SwiftTerm-LICENSE.txt`), with native keyboard input, terminal escape sequences, resizing, scrollback and selection. No Automation or Accessibility grant is needed for embedded input. CLI sign-in and approval policies still apply. Existing external sessions cannot be moved into an embedded terminal.

Use the terminal picker to switch sessions. Sessions keep running when switching views. Close terminal asks before stopping a running process; completed output remains visible until closed. Quitting Mac Utils stops its embedded sessions. Output stays in memory; no new transcript is saved by Mac Utils. The CLIs retain their own normal configuration and history behavior.

## Integration behavior

| Agent | Session status / tool history | Permission decisions | Questions / plans | Usage |
| --- | --- | --- | --- | --- |
| Claude Code | Native session files plus lifecycle hooks (primary integration) | Allow once / deny | Questions, multiple selections, free text; Markdown plan review when the hook supplies plan text | Existing official CLI usage reader |
| Codex | Automatic terminal discovery plus optional lifecycle hooks (primary integration) | Allow once / deny | Continue in Codex for questions / plans | Existing app-server usage reader |
| Gemini CLI | Lifecycle hooks | Continue in terminal | Continue in terminal | Not implemented |

The protocol and subprocess tests use isolated fixtures. They do **not** establish compatibility with every installed CLI version. In particular, Codex requires lifecycle hooks enabled and trusted in its own UI. A deployment that runs its orchestration in the cloud may not invoke local command hooks.

## Setup and removal

Existing Claude/Codex terminals require no connection step. For optional richer controls, open Agents → Connections. Connect adds command hooks to the provider's JSON config and copies the current Mac Utils executable to a stable private agent-bridge path. This copy continues working when the application bundle moves. On app launch, an existing bridge copy is compared with the current executable and atomically refreshed when it changes. Reconnecting after updates is unnecessary.

- Claude: `$CLAUDE_CONFIG_DIR/settings.json`, otherwise `~/.claude/settings.json`.
- Codex: `$CODEX_HOME/hooks.json`, otherwise `~/.codex/hooks.json`.
- Gemini: `~/.gemini/settings.json`.

Setup preserves unrelated keys and hook handlers, refuses malformed hook structures, and saves a unique `.mac-utils-*.bak` alongside each changed config. Disconnect removes only handlers whose command exactly matches this integration. It preserves subsequent edits by other tools. Restart CLI sessions after connecting or disconnecting. No configuration is changed merely by launching Mac Utils.

The default global shortcut is Control–Option–Command–A. Change it in Connections. Built-in voice typing is off by default; turn it off in Home → General or Connections → Controls when using Wispr Flow. Off removes Fn event monitors and cancels audio capture.

## Request transport and privacy

Hooks invoke the same Swift executable with `--agent-hook <provider>`. There is no HTTP listener, cloud service, Python runtime, or typed terminal command involved. Session records, requests and responses are stored under `~/Library/Application Support/Mac Utils/Agents`, with directories mode `0700` and files mode `0600`. Session IDs are hashed before forming paths. Updates are atomic; concurrent hooks serialize per-session writes with a file lock.

The app publishes a heartbeat. Only a fresh heartbeat from a live process permits an interactive hook to wait. Each request has a unique ID and a live hook PID; responses apply only to that request. Waiting ends after 120 seconds, on app exit, or on heartbeat loss. No response is emitted in those cases, leaving the CLI's own approval flow in charge. Responses never grant persistent permissions or change approval policies.

Commands, file paths and prompt snippets can contain sensitive material. They stay local. Each session retains its latest 40 activity events; no telemetry or prompt upload was added. The UI hides sessions after the process exits or their last event is over 24 hours old. The local files remain available in the data directory. Request and response files are removed after each completed or abandoned round trip.

## Terminal return

Process ancestry identifies the existing host application. Passive terminal discovery captures its TTY without hooks. Hooked iTerm2 sessions also retain their stable session ID for exact tab/pane selection. Terminal.app sessions use their controlling TTY to select the exact tab. Other hosts currently activate the containing application and explicitly tell you to select the relevant session when multiple tabs are open. Missing or detached terminals produce an actionable message. Automation permission may be required for exact iTerm2 selection.

## Public product analysis and remaining parity

References: [Vibe Island](https://vibeisland.app/), its [community repository](https://github.com/vibeislandapp/vibe-island), [CrewNotch](https://karabogadev.github.io/crewnotch/), and its [source repository](https://github.com/karabogadev/crewnotch). Public behavior is the product reference; no proprietary binary was decompiled and no competitor artwork or source was copied.

| Public behavior | Mac Utils implementation / remaining work |
| --- | --- |
| Unified local sessions and urgency | Shared agent hub across workspace, notch, menu, desktop widget and Keep Awake |
| GUI permission cards | Claude and Codex single-request decisions, full raw command/input preview |
| Questions | Claude single/multi-choice and custom answers in the workspace |
| Plan review | Reuses native Notepad Markdown styling; refuses approval if plan text wasn't supplied |
| Quota windows | Existing Claude/Codex readers, timestamps and reset estimates in workspace |
| Completion / attention alerts | Existing native and notch notifications now consume unified sessions |
| Multiple displays / no physical notch | Existing island windows and floating fallback |
| Keyboard access | Global workspace shortcut and native focusable workspace controls |
| Keep Awake | Existing timed and agent-linked modes |
| Other utility modules | Existing music, calendar, weather, shelf, audio and battery modules remain |
| Thirty-provider coverage | **Remaining:** adapters beyond Claude, Codex, Gemini, with version-specific protocol tests |
| Exact terminal navigation everywhere | Terminal and iTerm2 routing implemented; **remaining:** Ghostty, IDE tab selection and tmux routing |
| Full edit diffs | **Remaining:** formatted old/new diff view; complete raw input is available now |
| Remote SSH sessions | **Remaining:** authenticated remote transport and host identity |
| Every provider's quota | **Remaining:** documented readers for other providers and reset alerts |
| CrewNotch token history and exports | **Remaining:** usage accounting, deduplication and daily history |
| CrewNotch reply/resume/run workflow | **Remaining:** provider-specific input/resume APIs and command wrapper |
| Phone notifications | **Remaining:** opt-in push transport and delivery verification |
| Custom sound packs and localization | **Remaining:** sound selection/import and translated copy |

These are explicit parity gaps, not hidden controls or advertised integrations. Do not label the product a complete clone while they remain.

## Verification

```sh
CLANG_MODULE_CACHE_PATH=/tmp/mac-utils-clang-cache \
SWIFTPM_MODULECACHE_OVERRIDE=/tmp/mac-utils-swift-cache \
swift build --scratch-path /tmp/mac-utils-build --cache-path /tmp/mac-utils-package-cache --disable-sandbox
/tmp/mac-utils-build/debug/MacUtils --agent-selftest
python3 scripts/test-agent-bridge.py /tmp/mac-utils-build/debug/MacUtils
/tmp/mac-utils-build/debug/MacUtils --agent-preview /tmp/mac-utils-agent-previews
```

The Swift tests cover config preservation/idempotence, malformed config refusal, private file permissions, lifecycle status, bounded history, path traversal, exact decision JSON, required answers and request expiry. Subprocess tests cover app absent, a live subprocess round trip for both permission protocols, heartbeat loss, question input preservation, malformed events, large pipe payloads, and concurrent history updates. Preview renders cover empty, permission, question and notch states in native light/dark appearance.

The Oxfords mechanical checker currently scans no Swift files. Native UI review therefore uses rendered fixtures and the skill's manual checks; a zero-file checker run is not an automatic UI pass.

## Build and signing

`build.sh install` requires an Apple Development identity, keeps the bundle identifier, and installs at `~/Applications/Mac Utils.app`. Keep the signing identity and install path stable across updates. macOS controls permission grants; changing from ad-hoc signing can require a new grant. No privacy database is edited. This is a development build, not a notarized distribution. The normal build also requires CMake for the bundled media helper.

The full-app `--selftest` has a separate disk-capacity assertion failure on systems where its root-volume API returns zero free bytes. Use the isolated checks above to diagnose agent behavior; they do not establish that the full-app check passed.

## Direct terminal controls and remaining usage

Select **Control** on an existing Claude/Codex session in Terminal.app or iTerm2 to read its current screen and send a reply from the notch. Text is passed as AppleEvent data to the exact TTY; it is never inserted into AppleScript source, a shell command, or process arguments. Every read/write rechecks the same live agent PID, TTY, process start time and host application through kernel process metadata, without spawning `ps`. Terminal scripts are compiled once per host and reused; output refreshes every two seconds while controls are open. If the agent is detected as exited or replaced, input is refused. Input stays disabled until the initial screen read succeeds. As with native external-terminal input, there is a small unavoidable race if a process exits between the final check and terminal delivery; agent-native IPC would be needed for atomic process-bound delivery.

Enter, Escape, arrows, Tab, Backspace and Ctrl+C are available through labeled controls. Navigation keys additionally require Accessibility consent and are posted to the selected terminal application's PID after selecting its exact session. Automation consent is needed for Terminal/iTerm2. No permissions are bypassed or granted silently. Other terminal hosts still offer **Open terminal**.

Control–Option–Command–A toggles a keyboard-focusable notch, Tab reaches its controls, Command–Return sends a draft, and Escape/Done closes it. Screen output and quota windows have VoiceOver labels and values. Draft text is retained by session after an error or session switch. The notch remains open while it holds keyboard focus.

Both notch and workspace show percentages **left** for each provider's quota windows. Refresh uses the existing CLI readers, publishes accounts independently, and preserves last good values with a stale indicator. Missing limits are not rendered as zero. Codex CLI discovery can reuse the executable of an already-running terminal session when no CLI is on the app's PATH. Claude usage runs its usage command directly, without a separate auth-status subprocess. Unavailable results preserve the last good value as stale.

Music is optional. When enabled, the music module occupies no space while paused/stopped, and the closed music indicator disappears immediately. Playback changes update the module layout without requiring a settings change.

## Verification status (2026-11-05)

- Agent selfchecks and all seven bridge subprocess tests pass, including unchanged-hook write suppression, stale executable replacement and no heartbeat writes without connected hooks.
- `--embedded-terminal-selftest` starts a real isolated zsh PTY, verifies Unicode output, Enter and Up/history, resizes its view, then checks normal exit. It also renders native light/dark terminal fixtures under `/tmp`. This is shell integration coverage, not an authenticated Claude/Codex run.
- `--terminal-control-selftest --live-fixture` verifies Terminal.app text delivery/read-back and rejection of changed start-time/TTY identities in its own disposable fixture. No input goes to existing user agents. The terminal script is compiled and reused.
- Read-only discovery found three existing Codex sessions with distinct TTYs and project directories. Claude Code 2.1.296 is installed but logged out; Codex CLI is 0.166.0.
- Converter checks pass outside the restricted sandbox, where the HEIC encoder's hardware services are available. The sandbox-only HEIC check fails.

Still unverified: external Terminal arrow/Enter/Ctrl+C delivery (the signed fixture reports Accessibility unavailable even though the installed app’s device-control entry is enabled in System Settings), iTerm2 (not installed), live authenticated Claude/Codex hook decisions, Finder Shift-drag and export-folder picker, full VoiceOver, and Wispr Flow coexistence. Desktop automation sees the notch but interaction returns `AXError.notImplemented`, so the Finder/notch flow cannot be completed through that surface. Synthetic hook tests and rendered fixtures do not verify these live integrations.

Debug and release builds pass. The signed release update was installed at the existing path and verified against the previous app’s designated requirement. Its disposable Terminal text/read-back check also passes; external keys remain blocked as described above. Native light/dark embedded terminal layouts were reviewed.

No hooks were installed into real CLI configuration during these checks. Hook updates are exercised only in temporary storage. Test the signed installed app again after granting the permissions needed for external controls.
