<div align="center">

<img src="docs/assets/hero_banner.jpg" alt="AgentRelay Hero Banner" width="100%" />

# AgentRelay · 接力

**Continue your Windows coding sessions from Android — plus an experimental iOS client.**

Follow Codex, Antigravity and Claude as they work. Open an existing conversation, steer a running task or review an approval. RelayButler V3 brings progress and pending decisions from multiple projects into one view. Connect over your LAN, Tailscale, or your own self-hosted end-to-end encrypted relay (`AR-RELAY/1`) without static client IPs or project-operated servers.

[![Release](https://img.shields.io/badge/Release-v0.8.6-6D5BD0?style=for-the-badge&logo=github)](https://github.com/QianLei31/AgentRelay/releases/tag/v0.8.6)
[![Platform](https://img.shields.io/badge/Windows%20%E2%86%94%20Android%20%2F%20iOS%20(Experimental)-LAN%20%2F%20Tailscale%20%2F%20Self--Hosted%20Relay-2563EB?style=for-the-badge)](#architecture--security)
[![Agents](https://img.shields.io/badge/Codex%20%7C%20Antigravity%20%7C%20Claude-Unified-10B981?style=for-the-badge)](#multi-agent-capability-matrix)
[![Core MIT](https://img.shields.io/badge/Core-MIT-F59E0B?style=for-the-badge)](LICENSE) [![Desktop UI AGPL](https://img.shields.io/badge/Desktop_UI-AGPL_3.0-4064AF?style=for-the-badge)](desktop-ui/LICENSE)

[**English**](README.md) · [**简体中文**](README_CN.md) · [**Download 0.8.6**](https://github.com/QianLei31/AgentRelay/releases/tag/v0.8.6) · [**iOS Guide (Experimental)**](docs/IOS.md) · [**Self-Hosted Relay Guide**](relay/README.md) · [**Claude CLI Guide**](docs/CLAUDE-CLI.md)

</div>

## What's new in 0.8.6

[Android APK](https://github.com/QianLei31/AgentRelay/releases/download/v0.8.6/AgentRelay-Android-0.8.6.apk) · [Windows x64 installer](https://github.com/QianLei31/AgentRelay/releases/download/v0.8.6/AgentRelay-Windows-0.8.6-x64.exe) · [Checksums](https://github.com/QianLei31/AgentRelay/releases/tag/v0.8.6) · [Validation](docs/validation/0.8.6.md)

**0.8.6** fixes non-destructive Claude Desktop control hook merging on projects that already have `.claude/settings.local.json`, removes the intrusive permanent chat-area unavailable banner, adds backward compatibility for older `0.8.4`–`0.8.5` mobile clients reading HTML files from Claude, and raises self-contained HTML preview support to **`8 MiB`** across **Windows (`0.8.6`)**, **Android (`versionCode 114`)**, and **iOS (Experimental)** (`v0.8.5` remains available unchanged). Existing `0.7.8`–`0.8.5` installations can upgrade in place without uninstalling.

- **Non-destructive Claude Desktop `.claude/settings.local.json` hook merge & clean chat banner**:
  - `tools/claude/desktop-control.mjs` now merges temporary approval/interrupt `hooks` cleanly into projects that already have `.claude/settings.local.json` (such as Claude Code's `permissions.allow` rules), recovers from stale AgentRelay hook entries/symlinks left by an unclean shutdown, restores the exact original file bytes on disconnect, and still fails closed without touching the file if a conflicting custom user hook exists.
  - Removes the permanent `"此项目未能接入控制..."` gray box above the mobile chat composer during normal messaging; clear remote-approval details live in the top **Handoff (`交接 >`)** sheet and only show inline if Claude Desktop actually pauses on an approval prompt without hooks attached.
- **Large self-contained HTML previews (`8 MiB`) & legacy mobile compatibility**:
  - Raises HTML preview reading, native response, and mobile cache limits to **`8 MiB`** (`16 MiB` response / `24 MiB` cache budget, while keeping plain text/code/markdown at `1 MiB` and clipping the `Source` text view to `256 KB` so large Base64-embedded interactive HTML mockups render intact without UI jank).
  - Negotiates `X-AgentRelay-Html: 1` on Claude's `/file` endpoint so `0.8.6+` clients receive full `8 MiB` `kind: "html"` previews while older `0.8.4`–`0.8.5` phones gracefully receive backward-compatible `kind: "text"` (`<= 1 MiB`) instead of failing with `"Claude 返回了无法识别的数据。"`.
- **Verification & signing boundaries**:
  - **Automated tests**: WSL Linux `tools/claude/desktop-control.test.mjs` `22/22` passed, gateway Claude + file-preview `128/128` passed, mobile web `254/254` passed, and Android JVM `253/253` passed.
  - **Signing & iOS boundary**: Android APK (`versionCode 114`) is signed with the same release certificate as `0.7.8`–`0.8.5`. Windows `0.8.6` x64 installer is **not Authenticode-signed**. iOS (`AgentRelay-iOS-0.8.6-unsigned.ipa`) builds via `.github/workflows/ios-build.yml` on `macos-15` / Xcode 16 and **has NOT been tested on a physical iPhone** — see [`docs/IOS.md`](docs/IOS.md).

Core connection, desktop caching, and roaming capabilities carried forward from `0.8.2`–`0.8.5`:

| Goal | Steps |
|---|---|
| Instant Windows "Apps & Paths" & sandboxed HTML (`0.8.5`) | Synchronous cache hydration (`ar_desktop_apps_cache_v1`), background startup prewarm, `120 s` host discovery TTL, accurate green status dots on status-only management probes, and isolated network-blocked HTML viewers (`HtmlPreviewDialog` / `HtmlPreviewViewController` / `<iframe sandbox="">`). |
| Unified 4G/5G & off-site Wi-Fi roaming (`0.8.4`) | Cellular and off-site Wi-Fi follow one unified remote routing policy with `300 ms` staggered racing, same-subnet foreign-host certificate isolation, bounded (`4 s`) authenticated LAN preflight on Wi-Fi return, and non-replaying in-flight write protection. |
| Run your own encrypted relay (`AR-RELAY/1`) | Deploy [`relay/server.py`](relay/README.md) (Python 3.11+ standard library only, hardened `systemd` unit in `relay/deploy/`), paste the `arrelay://` enrollment string or JSON in Windows **Network Settings → Self-hosted relay**, and stay connected across Wi-Fi, 5G and dynamic IPs without Tailscale or static IP allowlists. |
| Inspect routes and verify safely | Gateway overview and network settings separate **Allowed routes** (e.g., `Auto · Only self-hosted relay enabled`), **Entry readiness**, and **Phone active route**, with separate metrics for control connect latency, full verification total duration, and latest mobile action receipt (`—` when unmeasured). Relay checks split non-disruptive **Test network** from **Full verification** (double TLS + revocation check without dropping an active control session). |
| Choose a route | Control LAN, discovery, Tailscale and self-hosted relay entries on Windows. Under Android **Settings → Connection & Devices**, choose `Follow computer`, `Automatic`, `LAN only`, `Tailscale only`, `Relay only`, or route preferences per computer. |
| Upgrade and reconnect reliably | Android separates pairing identity/session from route candidates so invalid legacy addresses are quarantined without wiping pairing. Windows uses 3-state relay storage (`healthy` / `degraded_legacy_nodes` / `corrupt_readonly`), RFC 5952 IPv6 canonicalization, and single-owner `CONTROL` arbitration. Android recovers across transient and auth errors via generation-bound `PhoneReconnectCoordinator` without letting one bad route abort healthy routes. |

The Windows installer is not Authenticode-signed. Download it from this repository and check the published SHA-256 digests.
**RelayButler is optional.** Model features such as summaries require DeepSeek Harness (DSH) and a signed-in WorkBuddy plugin on Windows. Review the destination, message and attachments before forwarding. See [how to disable RelayButler](gateway/docs/guide.md#agentrelay-butler).

**Network paths**　On a LAN, devices connect directly. Remote access works over Tailscale or your own self-hosted double-TLS relay (`AR-RELAY/1`). See [how connections and data are handled](#architecture--security).

## Live Mobile Interface Showcase

<table>
  <tr>
    <td width="25%" align="center">
      <img src="docs/assets/01_mobile_workbench.png" alt="Unified Multi-Agent Workbench & Usage Heatmap" width="100%" />
      <br /><b>Multi-Agent Workbench</b><br /><sub>17-week token heatmap, Codex / Antigravity / Claude status &amp; live quotas</sub>
    </td>
    <td width="25%" align="center">
      <img src="docs/assets/02_mobile_chat.png" alt="Live Streaming Chat with Markdown Tables & Continuous Mode" width="100%" />
      <br /><b>Live Chat &amp; ∞ Continuous</b><br /><sub>Tool steps, diffs, Markdown/KaTeX, mid-run steering &amp; stop</sub>
    </td>
    <td width="25%" align="center">
      <img src="docs/assets/03_mobile_approval.png" alt="Mobile Command Approval Sheet" width="100%" />
      <br /><b>One-Tap Approvals</b><br /><sub>Review shell commands &amp; permission requests securely on mobile</sub>
    </td>
    <td width="25%" align="center">
      <img src="docs/assets/04_mobile_pairing.png" alt="Pair a phone with a one-time QR code" width="100%" />
      <br /><b>QR pairing</b><br /><sub>One-time QR with SHA-256 TLS cert pinning over LAN / Tailscale / Relay</sub>
    </td>
  </tr>
</table>

## Multi-Agent Capability Matrix

| Capability | OpenAI Codex Desktop | Google Antigravity Desktop | Anthropic Claude (Desktop Direct & CLI) |
| :--- | :---: | :---: | :---: |
| **Thread List, Unified History & Resume** | ✓ | ✓ | ✓ *(Desktop Direct in-place + WSL/Windows CLI handoff)* |
| **Start New Conversation (Project Picker)** | ✓ | ✓ | ✓ *(explicitly allow-listed projects)* |
| **Mid-Run Queue / Steer / Instant Stop** | ✓ *(+ `∞` Continuous Mode)* | ✓ *(follow-desktop, background queue, next-step steer & instant stop)* | ✓ *(Desktop Direct steer/stop; CLI stop with safe busy lock)* |
| **Model & Reasoning Switcher** | ✓ | ✓ *(new thread & next turn)* | ✓ *(new thread or idle next turn)* |
| **Command Approvals & Interactive Prompts** | ✓ | ✓ *(+ stale-session guard)* | ✓ *(allow/deny, single/multi-choice, custom)* |
| **Images, Markdown, HTML & Native PDF Preview** | ✓ *(resumable PDF/image, sandboxed HTML & safe Markdown)* | ✓ *(resumable PDF/image, sandboxed HTML & gateway-gated send)* | ✓ *(Desktop Direct images, diffs, sandboxed HTML & project files)* |
| **Quota Bars & Local Token Heatmap** | ✓ | ✓ | ✓ *(shared Desktop 5h/weekly quotas + CLI turn usage)* |
| **Background Tracking & Notifications** | ✓ | ✓ *(foreground/background separation)* | ✓ *(gateway-managed sessions)* |
| **RelayButler Pocket Companion** | ✓ *(optional cross-session status & voice)* | ✓ *(optional cross-session status & voice)* | ✓ *(optional cross-session status & voice)* |

## Architecture & Security

```mermaid
flowchart LR
    Phone["Android / iOS (Experimental)"] -->|"LAN HTTPS/WSS · 4547"| GW["Your Windows gateway"]
    Phone -->|"Remote HTTPS/WSS · 4546"| TS["Tailscale direct or encrypted relay"]
    TS --> GW
    Phone <-->|"Self-hosted AR-RELAY/1 · 443 (Double TLS)"| Relay["Your self-hosted relay (optional)"]
    Relay <--> GW
    GW -->|"Optional"| AI["RelayButler model provider"]
    GW -->|"Local CDP :9229"| Codex["Codex Desktop Bridge"]
    GW -->|"Official Sidecar / Hooks"| AG["Antigravity Sidecar Bridge"]
    GW -->|"Desktop Direct / Native & WSL PTY"| Claude["Claude Desktop & CLI<br/>(Windows / WSL)"]
```

| Connection or feature | Who can see what |
| --- | --- |
| LAN | Mobile clients connect to your Windows gateway over HTTPS/WSS on TCP 4547. No public port forwarding or project-operated message server is required. |
| Tailscale | Tailscale reaches the same gateway on TCP 4546. [Direct links are preferred](https://tailscale.com/docs/reference/connection-types). If needed, a DERP relay forwards [WireGuard-encrypted traffic](https://tailscale.com/docs/reference/derp-servers) and cannot decrypt it. The [coordination service](https://tailscale.com/docs/concepts/control-data-planes) processes device and network metadata. |
| Self-hosted relay (`AR-RELAY/1`) | Windows, Android, and iOS clients connect outbound to your own [`relay/server.py`](relay/README.md) over outer pinned ECDSA P-256 TLS (`ALPN agentrelay-relay/1`), and run inner end-to-end pinned gateway TLS inside the tunnel. `RecordGate` enforces inner TLS record framing. The relay stores only SHA-256 derived keys (`ar-key-v1\|...`), supports secret rotation and immediate device revocation, sees client IPs, timing and byte counts, and cannot decrypt inner conversations or approvals. |
| Pairing | The [admin interface](windows/DeskDuoTray.cs) listens on `127.0.0.1:4545`. Mobile clients use a [one-time pairing code](gateway/src/server/desktop-pairing.ts) and [verify the certificate fingerprint](mobile/android/app/src/main/java/local/deskduo/app/PhoneRoutes.kt) (on iOS via [`PinnedTLS.swift`](mobile/ios/App/App/Core/PinnedTLS.swift) and device-only Keychain storage in [`SecureTokenStore.swift`](mobile/ios/App/App/Core/SecureTokenStore.swift)). A paired phone can read conversations, give instructions and review approvals. Keep the QR code private and revoke lost devices. |
| RelayButler and models | The gateway keeps the conversation index and device memories locally. Android transcribes audio locally. Model requests can include questions, persona, recent context, relevant memories and conversation excerpts. Selected images go to an external vision model. Coding agents still use their own model providers. |
| Computer webpages | The allowlist starts empty. All paired phones can read approved URLs. Grant only needed paths and exclude administration, debug and credential endpoints. [Scope of access](gateway/docs/guide.md#computer-webpages) |

Version 0.7.8 removed the inherited Cloudflare Tunnel and reverse SSH management scripts. Upgrading leaves separately installed proxies, system services and Tailscale settings alone.

## Install and pair

### 1. Prerequisites
- **Windows 10/11 x64 and an Android phone (or an iOS 15+ iPhone using the experimental, untested-on-hardware iOS build)**. Pair on the same LAN or through a configured self-hosted relay. For remote access, either join the same [Tailscale network](https://tailscale.com/) (allowing TCP 4546) or deploy your own `AR-RELAY/1` relay on a Linux host you control.
- **Self-hosted relay** *(optional)*: Run `relay/deploy/install.sh` on a Linux host with Python 3.11+ and `openssl`, then paste the generated `arrelay://` enrollment string (or JSON) into Windows **Network Settings → Self-hosted relay** before or after QR pairing. See [`relay/README.md`](relay/README.md) for hardened `systemd` deployment and rollback instructions.
- **Codex Desktop** *(optional, Microsoft Store)*: Launch with the local-only debug port enabled (or use the AgentRelay tray action **"Restart Codex & Attach"**):
  ```powershell
  $pkg = Get-AppxPackage -Name "OpenAI.Codex"
  & (Join-Path $pkg.InstallLocation "app\ChatGPT.exe") --remote-debugging-port=9229 --remote-debugging-address=127.0.0.1
  ```
- **Antigravity Desktop** *(optional)*: Toggle **"Allow mobile control of Antigravity"** in the Windows tray—installs user-level hooks & official Sidecar config cleanly and reverts when disabled.
- **Claude Desktop / Claude Code CLI** *(optional)*: Supports Claude Desktop direct connect as well as Windows native or WSL CLI mode (bundled Linux Node runtime; uses your existing CLI login). See [`docs/CLAUDE-CLI.md`](docs/CLAUDE-CLI.md).

### 2. Install the apps
1. Download the installers from [**GitHub Releases (v0.8.6)**](https://github.com/QianLei31/AgentRelay/releases/tag/v0.8.6):
   - Windows Gateway & Tray *(not Authenticode-signed)*: `AgentRelay-Windows-0.8.6-x64.exe`
   - Android Client: `AgentRelay-Android-0.8.6.apk`
   - iOS Client *(Experimental — unsigned `.ipa`, **not yet tested on a physical iPhone**)*: build `AgentRelay-iOS-0.8.6-unsigned.ipa` via [`.github/workflows/ios-build.yml`](.github/workflows/ios-build.yml) or Xcode 16
2. In the Windows app, open **Device management → Pair phone**. Follow the first-run prompt to set an AgentRelay password locally. Anyone using your unlocked desktop can manage devices from the installed app. The [local web manager](http://127.0.0.1:4545/deskduo) still requires login.
3. **Android**: Install the `.apk` and tap **Scan QR Code** in AgentRelay.
4. **iOS (Experimental, unsigned & untested on physical hardware)**:
   - **Without a Mac (from Windows/macOS)**: Self-sign and sideload `AgentRelay-iOS-0.8.6-unsigned.ipa` with **Sideloadly**, **AltStore**, or **SideStore** using your own Apple ID (free Apple IDs re-sign every 7 days; paid Apple Developer accounts sign for 1 year).
   - **First launch trust**: On iOS 16+, enable **Settings → Privacy & Security → Developer Mode**, then trust your developer certificate under **Settings → General → VPN & Device Management** before opening AgentRelay and scanning the pairing QR code.
   - **With a Mac**: Open `mobile/ios/App/App.xcworkspace` in Xcode 16 and build directly to your iPhone (see [`docs/IOS.md`](docs/IOS.md)).

> **Firewall note**: If LAN direct connection fails on the same Wi-Fi, allow inbound **TCP 4547** for your local subnet in Windows Defender Firewall (Private profile), ensure router AP/client isolation is off, and grant iOS Local Network permission on first launch.

**Verify downloads**　Download the matching `.sha256` files from the release. Run these commands in the download directory and compare each hash with the first field in its checksum file.

```powershell
Get-FileHash -Algorithm SHA256 .\AgentRelay-Android-0.8.6.apk
Get-FileHash -Algorithm SHA256 .\AgentRelay-Windows-0.8.6-x64.exe
```

[Previous changes and validation](docs/validation/) · [All releases](https://github.com/QianLei31/AgentRelay/releases)

## Building from Source

### Requirements
- **Node.js 24** & `npm`
- **Android build**: JDK 21 + Android SDK (`compileSdk 35`, Build-Tools ≥ 34.0.0) — exact versions in [`mobile/VERSIONS.md`](mobile/VERSIONS.md)
- **iOS build (Experimental)**: macOS + Xcode 16 + CocoaPods (iOS 15.0+), or trigger the included [`.github/workflows/ios-build.yml`](.github/workflows/ios-build.yml) GitHub Actions workflow to build an unsigned `.ipa` in the cloud
- **Windows installer**: NSIS (`makensis.exe`), Flutter SDK with web support and the WebView2 SDK. See [build and validation notes](docs/validation/0.8.6.md).
- **Optional self-hosted relay**: Python 3.11+ standard library only (plus `openssl` for `--init-config`).

### 1. Run Windows Gateway in Dev Mode

```powershell
git clone https://github.com/QianLei31/AgentRelay.git
cd AgentRelay

cd gateway
npm ci
npm run build
cd ..
.\Start-DeskDuo.cmd    # Local :4545 · Tailscale :4546 · LAN HTTPS :4547
```

Package a full Windows installer with system tray & verified auto-updater:

```powershell
.\windows\Build-Installer.ps1 `
  -FlutterSdk "<flutter-sdk-root>" `
  -WebView2Sdk "<Microsoft.Web.WebView2-sdk-root>" `
  -Makensis "C:\Program Files (x86)\NSIS\makensis.exe" `
  -NodeRuntime "<path-to-node24-win-x64>" `
  -WslNodeRuntime "<path-to-node24-linux-x64>"
```

### 2. Build & Sign Android APK

```powershell
# First-time build only: create your own release signing keystore
keytool -genkeypair `
  -keystore "$env:LOCALAPPDATA\DeskDuo\AndroidSigning\DeskDuo.jks" `
  -alias deskduo -keyalg RSA -keysize 4096 -validity 10000

$env:JAVA_HOME = "<path-to-jdk-21>"
$env:ANDROID_HOME = "<path-to-android-sdk>"
cd mobile
npm ci
.\Build-Release.ps1    # Outputs dist\AgentRelay-Android-<version>.apk
```

### 3. Build iOS Client (Experimental — macOS Xcode 16 or GitHub Actions)

```bash
cd mobile
npm ci
npm run sync:ios       # Builds web bundle, copies assets, and installs CocoaPods
cd ios && swift test   # Runs 40 pure-Swift Core XCTest unit tests
open App/App.xcworkspace
```

In Xcode 16, select the `App` target → **Signing & Capabilities**, choose your Apple ID Team, and Run on your connected iPhone. Without a Mac, trigger [`.github/workflows/ios-build.yml`](.github/workflows/ios-build.yml) to produce an unsigned `.ipa`. Full instructions and caveats are in [`docs/IOS.md`](docs/IOS.md).

---

## Repository Layout

```text
AgentRelay/
├── gateway/               # HTTPS/WSS Gateway, Codex/Antigravity/Claude bridges & local admin UI
├── mobile/                # Capacitor + React 19 mobile app (Android Kotlin + experimental iOS Swift)
├── desktop-ui/            # Flutter gateway dashboard and desktop workspace (AGPL-3.0)
├── relay/                 # Self-hosted double-TLS encrypted relay (Python 3.11+ stdlib & systemd deploy)
├── windows/               # Windows tray app, NSIS installer, verified updater & Codex launcher
├── tools/
│   ├── antigravity/       # Antigravity Sidecar & user-level Hook bridge
│   └── claude/            # Claude Code CLI Windows / WSL configuration helper
├── docs/                  # Architecture, iOS guide, Claude CLI guide, brand SVGs, validation records & assets
└── Start-DeskDuo.cmd      # Quick development launcher
```

---

## Risks & Limitations

- **Experimental iOS Build — Unsigned & Not Yet Tested on Physical Hardware**: `mobile/ios/` passes `macos-15` / Xcode 16 compilation (`0.8.4` verified on GitHub Actions; `0.8.5` adds `HtmlPreviewViewController.swift` with static & `project.pbxproj` checks and `.github/workflows/ios-build.yml` cloud packaging), `40/40` Swift Core `XCTest` unit tests, and `254/254` JS/TS tests, but **has NOT yet been tested on a physical iPhone** (installation, QR pairing, HTML preview, or live network handoff). Due to iOS platform rules, background monitoring relies on Apple's ~30-second background grace window and system-scheduled `BGAppRefreshTask` radar checks rather than an Android-style persistent foreground WebSocket service.
- **Route preference vs active connection**: When multiple routes (LAN, Tailscale, self-hosted relay) are enabled simultaneously, returning to a reachable Wi-Fi runs a controlled background LAN preflight (`LAN` / `Auto` policies) without tearing down a healthy remote session until verified; changing route preference manually while a session is already healthy still avoids abrupt drops unless you select a single-route mode (`LAN only`, `Tailscale only`, or `Relay only`) or temporarily enable only one entry on Windows.
- **0.8.4 Physical-Device Test Scope**: Early `0.8.4` candidate runs on a physical Android phone observed ~`5.1`–`5.4 s` cellular relay cutover and uncovered a dual-stack (`IPv4 -> IPv4+IPv6`) stale-probe stall on one of three Wi-Fi return rounds. The final fix passed deterministic Android/iOS/gateway automated regression tests (`259/259` Android, `40/40` Swift Core, `250/250` JS/TS, `99/99` gateway routing) and the final packaged mobile build's roaming/switching scenarios were not re-run on physical phones prior to release.
- **Antigravity Internal Interfaces**: Model switching on existing threads, interactive approvals, and instant cancel call undocumented Connect RPCs via the Antigravity-authorized Sidecar process. Upstream Antigravity updates may break these endpoints; unavailable actions safely fall back to handling on desktop.
- **Codex Local Debug Port**: Codex integration relies on `--remote-debugging-port=9229` bound strictly to `127.0.0.1`. Any local process on your Windows host can access localhost ports—do not enable this on untrusted machines.
- **Platform Scope**: **Windows 10/11 + Android** are verified on real devices; **iOS** is shipped as an experimental unsigned `.ipa` (not yet tested on physical iPhone hardware). No macOS desktop gateway installer is provided at this time.
- **File Preview Scope**: Mobile file preview reads regular files on Windows fixed drives while blocking credentials and gateway private state. `.html`/`.htm` files open in an isolated network-blocked viewer (`connect-src 'none'`, zero native bridge or cookie access) with a one-tap **Source / Rendered** toggle. Set `AGENTRELAY_PREVIEW_PROJECTS_ONLY=1` to restrict preview strictly to configured project directories.

---

## License & Trademarks

The core uses [MIT](LICENSE). The [Flutter desktop UI](desktop-ui/) is licensed under [AGPL-3.0](desktop-ui/LICENSE) and adapts DSH Go. See the [attribution record](desktop-ui/UPSTREAM-ATTRIBUTION.md), [UI notices](desktop-ui/THIRD_PARTY_NOTICES.md) and [project notices](THIRD_PARTY_NOTICES.md).

*Codex and ChatGPT are trademarks of OpenAI; Antigravity and Gemini are trademarks of Google; Claude is a trademark of Anthropic. This project is an independent open-source tool and is not affiliated with OpenAI, Google, or Anthropic.*
