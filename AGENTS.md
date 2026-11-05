# TODO: Agents lead the hover notch; ship local image/PDF tools and stable signed updates.

- [x] Inspect Mac Utils and public Vibe Island / CrewNotch behavior.
- [x] Jake uses notch-only mode: all Mac Utils menu bar icons and desktop widgets disabled in his preferences; existing optional icons remain available.
- [x] Disable Jake's closed-notch agent icon/count using its existing preference.
- [x] Use the valid Apple Development identity and a fixed installed path; verify signing requirements remain stable across code changes.
- [x] Add local image conversion/resize, ordered image/PDF merging, page rasterization, selectable-text extraction, and Shift-drag format targets; preserve originals.
- [x] Verify converter logic with synthetic files and review empty/ready/error/success native light/dark fixtures.
- [ ] Verify the global Shift-drag wheel and export-folder picker with real Finder dragging; rendered fixtures are not this check.
- [x] Put agents first in navigation and the default notch layout; prioritize attention over music.
- [x] Detect existing Claude/Codex terminal processes automatically; hooks remain optional for detailed state and controls.
- [x] Implement direct Terminal/iTerm2 output, replies, navigation keys, keyboard notch toggle and VoiceOver labels; revalidate PID/TTY/start time before input.
- [x] Verify live Unicode/quoted text delivery and screen read-back in an isolated terminal echo fixture; no test input sent to Jake's active agents.
- [ ] Verify raw navigation-key delivery after Jake grants Accessibility consent; controls explain this requirement and remain disabled beforehand.
- [x] Show remaining account limits on notch open, refresh accounts independently, and display unavailable/stale state honestly.
- [x] Disable music for Jake and hide enabled music modules when playback is paused or stopped.
- [x] Require the top 6 pixels to hover-open the collapsed notch; keep its full hit area once expanded.
- [x] Add shared live sessions, bounded activity history, and pending requests.
- [x] Implement reversible hook setup. Claude Code and Codex are Jake's first-build priorities; Gemini is secondary.
- [x] Implement explicit permission decisions, Claude questions, and supplied-plan review; refuse unseen plans.
- [x] Implement Terminal/iTerm2 jump-back, global workspace shortcut, and unified notifications.
- [x] Add accessible voice typing switches; off by default, removes Fn monitors and cancels recording for Wispr Flow.
- [x] Pass isolated protocol/configuration tests, debug build, and rendered native UI review.
- [x] Finish debug/release builds, package local `Mac Utils.app`, and verify its signature and bundled-executable protocol tests.
- [x] Document integration behavior, privacy, setup/removal, and product parity in `docs/agents.md`.
- [ ] Verify hooks and decisions in live authenticated Claude Code and Codex sessions; synthetic tests are not this check.
- [x] Verify read-only discovery of Jake's three existing Codex terminals and exclude background app-server processes.
- [ ] Verify exact terminal targeting and Wispr Flow coexistence on the desktop.
- [ ] Resolve the existing full-app selftest's disk-capacity failure (root volume reports 0 free through its current API).
- [ ] Add provider adapters beyond Claude/Codex/Gemini, with their own protocol tests.
- [ ] Add Ghostty/IDE/tmux targeting and authenticated SSH session transport.
- [ ] Add formatted edit diffs, additional quota providers/reset alerts, and token history/exports.
- [ ] Add reply/resume/run workflows, optional phone notifications, sound packs, and localization if required for subsequent parity.

## Working rules

Update this list as work lands. Never mark an integration verified from a screenshot or synthetic fixture alone; distinguish protocol tests from live CLI verification.

Agent monitoring and control is the main feature. Jake wants only the hover notch, without menu bar icons or desktop widgets. Detect existing terminal sessions rather than starting new agents or requiring hook setup. If the optional main menu bar icon is enabled, a normal click opens the agent workspace. Agents come first in the notch and navigation. Preserve the existing utilities and user preferences.

Use the Oxfords skill for UI work and read its relevant references. Follow the existing native SwiftUI/AppKit design, system fonts, SF Symbols, and user-selected accent.

Use BrowserOS neo for browser work. Prefer purpose-built service connectors when sufficient. Ask Jake before falling back to another browser if neo is unavailable.

Use public behavior and documented integration protocols as references. Keep implementation original unless deliberately importing licensed code with attribution. Never silently approve requests or overwrite unrelated CLI configuration. Keep hook setup reversible, local, and fail back to the agent's own prompt when the app is unavailable.

Build and test with a scratch path under `/tmp` if the environment restricts cache writes. Do not install hooks into the developer's real CLI configuration during automated tests.

For Jake's installed app, use his valid Apple Development signing identity and `~/Applications/Mac Utils.app`. Do not replace it with an ad-hoc build, change the bundle ID, silently grant permissions, or alter the macOS privacy database. The first switch from ad-hoc signing can require a new user grant; persistence across updates depends on macOS policy and the same signing identity.
