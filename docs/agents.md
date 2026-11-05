# Agent workspace

The main Mac Utils menu bar icon opens Agents. Right-click opens the existing usage menu. Agents is the first sidebar destination and the first default notch module. Other utility features remain available through their existing settings, menu items, shortcuts and widgets.

## Existing terminal discovery

Claude Code and Codex terminal processes are detected automatically, including sessions that were running before Mac Utils opened. Discovery reads only this user's process identities, controlling TTYs, working directories and start times; it does not read terminal input, start a new agent, or edit CLI configuration. Background app-server helpers and duplicate child CLI processes are excluded. Process discovery runs off the UI thread.

Claude's native session files and optional hook records provide richer state when available. Otherwise a process is labeled **Running in terminal**, without claiming to know whether it is working, ready or awaiting approval. Detailed activity and GUI request controls remain optional hook features. `--agent-list-terminals` prints discovered terminal sessions for diagnosis.

Jake's local preferences hide all menu bar items and disable desktop widgets. The collapsed notch requires the pointer in the top 6 pixels of its screen; once expanded, its entire panel remains interactive. Other users can keep the optional menu bar items or widgets.

## Integration behavior

| Agent | Session status / tool history | Permission decisions | Questions / plans | Usage |
| --- | --- | --- | --- | --- |
| Claude Code | Native session files plus lifecycle hooks (primary integration) | Allow once / deny | Questions, multiple selections, free text; Markdown plan review when the hook supplies plan text | Existing official CLI usage reader |
| Codex | Automatic terminal discovery plus optional lifecycle hooks (primary integration) | Allow once / deny | Continue in Codex for questions / plans | Existing app-server usage reader |
| Gemini CLI | Lifecycle hooks | Continue in terminal | Continue in terminal | Not implemented |

The protocol and subprocess tests use isolated fixtures. They do **not** establish compatibility with every installed CLI version. In particular, Codex requires lifecycle hooks enabled and trusted in its own UI. A deployment that runs its orchestration in the cloud may not invoke local command hooks.

## Setup and removal

Existing Claude/Codex terminals require no connection step. For optional richer controls, open Agents → Connections. Connect adds command hooks to the provider's JSON config and copies the current Mac Utils executable to a stable private agent-bridge path. This copy continues working when the application bundle moves. Reconnect after updating Mac Utils to refresh the bridge executable.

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

## Current verification limits

Debug and release compilation and isolated tests passed. Live read-only process discovery identified three already-running Codex terminal sessions with their distinct TTYs and project directories, excluding the app-server daemons. The existing full-app `--selftest` stops at `main.swift`'s disk-capacity assertion because its current root-volume API reports zero free bytes on this system; this is outside the agent implementation. The new Swift checks also run at the start of that full selftest. Live authenticated Claude/Codex sessions, Automation consent and Wispr Flow coexistence still need a desktop pass.

A local `Mac Utils.app` was packaged using the repository's existing bundle/signing steps. CMake is unavailable in this environment, so the existing vendored media helper was compiled with system Clang using the same sources, ARC flags, frameworks and universal architectures specified by its CMake file. The normal `build.sh` still expects CMake. The local packaging run used `--agent-selftest` rather than claiming the unrelated full-app selftest passed. No app was installed, no CLI configuration was changed, and no hooks were connected during verification.

The delivered local bundle uses an ad-hoc signature, verified with `codesign --verify --deep --strict`. Signing was performed in `/tmp` to avoid iCloud Desktop reattaching Finder metadata during signing; the verified bundle was then copied back into the repo. It is a local development build, not a notarized distribution release.
