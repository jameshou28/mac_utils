# TODO: Agent workspace is the primary Mac Utils feature; keep this checklist current.

- [x] Inspect Mac Utils and public Vibe Island / CrewNotch behavior.
- [x] Make the menu bar icon open the agent workspace by default; right-click retains usage.
- [x] Put agents first in navigation and the default notch layout; prioritize attention over music.
- [x] Add shared live sessions, bounded activity history, and pending requests.
- [x] Implement reversible hook setup. Claude Code and Codex are Jake's first-build priorities; Gemini is secondary.
- [x] Implement explicit permission decisions, Claude questions, and supplied-plan review; refuse unseen plans.
- [x] Implement Terminal/iTerm2 jump-back, global workspace shortcut, and unified notifications.
- [x] Add accessible voice typing switches; off by default, removes Fn monitors and cancels recording for Wispr Flow.
- [x] Pass isolated protocol/configuration tests, debug build, and rendered native UI review.
- [x] Finish debug/release builds, package local `Mac Utils.app`, and verify its signature and bundled-executable protocol tests.
- [x] Document integration behavior, privacy, setup/removal, and product parity in `docs/agents.md`.
- [ ] Verify hooks and decisions in live authenticated Claude Code and Codex sessions; synthetic tests are not this check.
- [ ] Verify exact terminal targeting and Wispr Flow coexistence on the desktop.
- [ ] Resolve the existing full-app selftest's disk-capacity failure (root volume reports 0 free through its current API).
- [ ] Add provider adapters beyond Claude/Codex/Gemini, with their own protocol tests.
- [ ] Add Ghostty/IDE/tmux targeting and authenticated SSH session transport.
- [ ] Add formatted edit diffs, additional quota providers/reset alerts, and token history/exports.
- [ ] Add reply/resume/run workflows, optional phone notifications, sound packs, and localization if required for subsequent parity.

## Working rules

Update this list as work lands. Never mark an integration verified from a screenshot or synthetic fixture alone; distinguish protocol tests from live CLI verification.

Agent monitoring and control is the main feature. A normal click on the main menu bar icon opens the agent workspace. Agents come first in the notch and navigation. Preserve the existing utilities and user preferences.

Use the Oxfords skill for UI work and read its relevant references. Follow the existing native SwiftUI/AppKit design, system fonts, SF Symbols, and user-selected accent.

Use BrowserOS neo for browser work. Prefer purpose-built service connectors when sufficient. Ask Jake before falling back to another browser if neo is unavailable.

Use public behavior and documented integration protocols as references. Keep implementation original unless deliberately importing licensed code with attribution. Never silently approve requests or overwrite unrelated CLI configuration. Keep hook setup reversible, local, and fail back to the agent's own prompt when the app is unavailable.

Build and test with a scratch path under `/tmp` if the environment restricts cache writes. Do not install hooks into the developer's real CLI configuration during automated tests.
