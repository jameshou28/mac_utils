<div align="center">

<img src="assets/icon.png" width="128" alt="Mac Utils icon">

# Mac Utils

![macOS 26+](https://img.shields.io/badge/macOS-26%2B-1B2A4A?logo=apple&logoColor=white)
![Swift](https://img.shields.io/badge/Swift-5.9-F05138?logo=swift&logoColor=white)
[![Release](https://img.shields.io/github/v/release/jameshou28/mac_utils?color=1B2A4A)](https://github.com/jameshou28/mac_utils/releases)

<img src="assets/hero.png" width="800" alt="Mac Utils widgets and the notch island on the desktop">

</div>

Mac Utils replaces the handful of small utilities most Macs end up with: a keep-awake toggle, a stats monitor, a notch app, a clipboard manager, a scratchpad. It's one native app with one settings window. It's built for people who run Claude Code and Codex all day: it shows your usage limits and taps you on the shoulder when an agent finishes or needs you.

## Features

<table>
<tr>
<td width="50%" valign="top">

### Agents and usage
Live Claude Code and Codex sessions in the menu bar, with your limits and a ping when one is done or waiting on you.

<p align="center"><img src="assets/menu-full.png" width="300" alt="Usage dropdown"></p>

</td>
<td width="50%" valign="top">

### Quick Panel
Three-finger click anywhere for a ring of apps, links and actions. Point toward a slice and click.

<p align="center"><img src="assets/quick-ring.png" width="260" alt="Quick Panel"></p>

</td>
</tr>
<tr>
<td valign="top">

### System stats
CPU, GPU, memory, disk and network in the menu bar, with live graphs and top processes.

<p align="center"><img src="assets/stats-menu-cpu.png" width="300" alt="CPU menu"></p>

</td>
<td valign="top">

### Desktop widgets
Clock, calendar, weather, stats, music, timer and notes as Liquid Glass widgets.

<p align="center"><img src="assets/widget-stats.png" width="300" alt="Stats widget"></p>

</td>
</tr>
<tr>
<td valign="top">

### Notepad
Markdown notes from any app with <kbd>⌃⌥N</kbd>. Saves to your Obsidian vault if you have one.

<p align="center"><img src="assets/notepad-panel.png" width="300" alt="Notepad"></p>

</td>
<td valign="top">

### Dynamic Island
The notch becomes a live island with now playing, calendar, agents, weather, volume, battery and a file shelf.

<p align="center"><img src="assets/island.png" width="300" alt="Dynamic Island"></p>

</td>
</tr>
</table>

### **And more:**
- **Keep Awake**, even with the lid closed
- **Volume Mixer** with per-app volume and output device
- **Clipboard history** on <kbd>⌃⌥⌘V</kbd>
- **OCR**: copy text from anywhere on screen
- **Dictation**: hold <kbd>Fn</kbd> to type by voice, on-device
- **File Tools**: convert and merge images and PDFs; shrink videos to 1080p or 720p, or under a size like 10 MB
- **Wi-Fi, Bluetooth and Battery** menus and tools

Don't need something? Switch it off in **Settings › Features** and it disappears completely.

## Install

Download the latest `.zip` from [**Releases**](https://github.com/jameshou28/mac_utils/releases), unzip it, and move **Mac Utils** to Applications. It updates itself when a new release is out.

On first launch, a short setup lets you pick features and grant only the permissions they need.

**Requires** macOS 26 (Tahoe) or later.

<details>
<summary><b>Build from source</b></summary>

You'll need Xcode 26 command line tools and an Apple Development signing identity.

```sh
git clone https://github.com/jameshou28/mac_utils.git
cd mac_utils
./build.sh install   # runs the self-tests, builds, installs to ~/Applications, launches
```

</details>

## Privacy

Everything runs on your Mac.

- **Usage limits** come from each tool's own CLI: `claude /usage`, which makes no model call, and the Codex app server. No private APIs are called.
- **Your keychain is never read.** Sign-in uses each CLI's own login. Connecting an agent (Settings › Agents) adds Mac Utils' hooks to its settings file, after a backup; disconnecting removes them.
- **The only network calls** are those CLIs, [Open-Meteo](https://open-meteo.com) for weather, and GitHub to check for updates.
- **No analytics** and no accounts.

## Development

```sh
./build.sh                                   # self-tests + build "Mac Utils.app"
./build.sh install                           # …and install + launch
MacUtils --selftest                          # logic tests
MacUtils --snapshot <dir>                    # render every panel and page to PNGs
MacUtils --test-tap                          # check the per-app audio pipeline
./release.sh 1.2.0                           # publish a GitHub release (from main)
```

| Path | What's there |
|---|---|
| `Sources/` | The app: menu bar, settings, features (one file each, mostly) |
| `Sources/Island/` | The notch island |
| `Sources/Desk/` | Desktop widgets |
| `Sources/Agents/` | Claude Code and Codex session tracking |
| `icon.swift` | Draws the app icon |
| `site/` | The landing page: static files, deployed by Vercel (`vercel.json` at the root) |

<details>
<summary><b>Releasing</b></summary>

`./release.sh 1.2.0 ["notes"]` builds from a clean, pushed `main`, signs with Developer ID, notarizes, staples and publishes GitHub release `v1.2.0`. Installed copies check for it at launch and hourly, verify the signature matches their own, swap themselves and relaunch. `scripts/update-test.sh` runs that flow offline against a fake release.

One-time setup:
1. Xcode › Settings › Accounts › Manage Certificates › + › **Developer ID Application**. `build.sh` signs with it once it's in your keychain.
2. Make an app-specific password at account.apple.com, then run `xcrun notarytool store-credentials mac-utils --apple-id <you> --team-id ML2FCSKM46`.
3. The repo must be public, since the app reads releases without signing in to GitHub.

</details>

## Acknowledgements

- [Vorssaint](https://github.com/vorssaint/vorssaint-utils)
- [SwiftTerm](https://github.com/migueldeicaza/SwiftTerm) for the notch terminals
- [mediaremote-adapter](https://github.com/ejbills/mediaremote-adapter) (BSD-3-Clause) for Now Playing
- [boringNotch](https://github.com/TheBoredTeam/boring.notch), (inspired the island, reimplemented from scratch)
- [Open-Meteo](https://open-meteo.com) for weather data
