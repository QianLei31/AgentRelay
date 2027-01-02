# AgentRelay · 接力 iOS 客户端指南

> [!WARNING]
> **实验版声明（未签名，尚未经过 iPhone 真机实测）**：当前 iOS 客户端（`mobile/ios/` 与 `.github/workflows/ios-build.yml` 产出的 `AgentRelay-iOS-0.8.6-unsigned.ipa`）在 `0.8.4` 已通过 GitHub Actions `macos-15` / Xcode 16 模拟器与 arm64 真机目标编译、`40/40` 项纯 Swift Core `XCTest` 单元测试，`0.8.5` 新增沙盒隔离 HTML 网页预览器（`HtmlPreviewViewController.swift`）并通过 `254/254` 项前端/桥接测试，但**目前尚未在物理 iPhone 真机上完成实际安装与端到端联调测试**。安装包为未签名 `.ipa`，需使用你自己的 Apple ID 通过 Sideloadly / AltStore / SideStore 或 Xcode 签名安装；如遇到真机兼容或交互问题，欢迎在 Issues 反馈。

在 iPhone / iPad 上接着使用 Windows 电脑上的 **OpenAI Codex**、**Google Antigravity**、**Anthropic Claude（桌面直连与 CLI）** 以及可选的 **RelayButler 管家 V3**。

iOS 客户端与 Android 客户端共享同一套 React 19 / TypeScript 交互界面，并在 iOS 侧实现完整的原生 Swift 安全网络、密钥存储与多媒体桥接引擎，支持 **局域网直连（LAN + Bonjour）**、**Tailscale** 与 **自建双层端到端加密中继（`AR-RELAY/1`）** 三条接入路径。

---

## 目录

- [系统架构与原生能力](#系统架构与原生能力)
- [方案一：使用 macOS + Xcode 16 直接编译安装到 iPhone](#方案一使用-macos--xcode-16-直接编译安装到-iphone)
- [方案二：无 Mac 时通过 GitHub Actions 构建 `.ipa` 并侧载或签名](#方案二无-mac-时通过-github-actions-构建-ipa-并侧载或签名)
- [iOS 与 Android 后台通知机制对比（如实说明）](#ios-与-android-后台通知机制对比如实说明)
- [安全不变量与 Apple 隐私清单](#安全不变量与-apple-隐私清单)
- [常见问题与排障](#常见问题与排障)

---

## 系统架构与原生能力

```mermaid
flowchart LR
    subgraph iOS["iPhone / iPad（AgentRelay iOS）"]
        UI["共享 React 19 / TS 界面<br/>(WKWebView · Capacitor 7)"]
        Bridge["原生 Swift 桥接层<br/>Keychain · SecTrust · AR-RELAY/1 · PDFKit · AVFoundation · SFSpeech"]
        UI <--> Bridge
    end

    Bridge -->|"局域网 HTTPS/WSS · 4547<br/>+ Bonjour 自动发现"| GW["自己的 Windows 网关"]
    Bridge -->|"异地 HTTPS/WSS · 4546"| TS["Tailscale 直连 / DERP"]
    TS --> GW
    Bridge <-->|"自建 AR-RELAY/1 · 443<br/>外层固定指纹 TLS + 内层端到端 TLS"| Relay["自己的自建中继（可选）"]
    Relay <--> GW

    GW -->|"本机 CDP :9229"| Codex["Codex Desktop"]
    GW -->|"官方 Sidecar / Hooks"| AG["Antigravity Desktop"]
    GW -->|"桌面直连 / Windows & WSL CLI"| Claude["Claude Desktop & CLI"]
    GW -->|"可选"| Butler["RelayButler 管家 V3"]
```

### 前端与原生分层说明

| 层级 | 目录 / 组件 | 实现与职责 |
| --- | --- | --- |
| **共享 Web UI** | `mobile/src/` | React 19 + TypeScript + Vite 7 打包的统一工作台、流式对话、Markdown / KaTeX、审批卡片、多线路偏好设置与管家 V3 界面，通过 Capacitor 7 注入 `WKWebView`。 |
| **纯 Swift 核心库** | `mobile/ios/App/App/Core/`<br/>(`Package.swift`: `AgentRelayCore`) | 协议编解码、路由候选与健康评分、重连状态机、`AR-RELAY/1` 帧校验（`RecordGate`）与可独立在 macOS 上运行 `swift test` 的单元测试目标（`AgentRelayCoreTests`）。 |
| **原生安全网络引擎** | `mobile/ios/App/App/Engine/` | 基于 `Security` / `Network` / `URLSession` 实现：`SecTrust` 叶子证书 SHA-256 指纹锁定、`AR-RELAY/1` 双层 TLS 本机回环隧道（外层固定 ECDSA P-256 指纹 + `ALPN agentrelay-relay/1`，内层端到端校验 Windows 网关证书）、LAN Bonjour（mDNS）自动发现、Tailscale 与自建中继三路切换。 |
| **凭证与系统桥接插件** | `mobile/ios/App/App/Plugins/` | 封装与共享前端约定的 Capacitor 插件：iOS Keychain 仅本机加密存储、只写剪贴板（`UIPasteboard`）、`AVFoundation` 一次性配对二维码扫描、`SFSpeechRecognizer` 语音转写（优先离线识别）、`UNUserNotificationCenter` 本地通知与 `BGAppRefreshTask` 后台刷新调度。 |
| **原生预览器** | `mobile/ios/App/App/Viewers/` | **`PDFKit` 原生 PDF 阅读器**（支持断点续传缓存、平滑双指缩放、页码跳转与滑动翻页）；**断网沙盒 HTML 文件预览器**（`HtmlPreviewViewController.swift`，独立非持久化 `WKWebView` + `agentrelay-html` 自定义协议与严格 CSP，支持「渲染 / 源码」一键切换，零原生桥接权限）；**沙盒 `WKWebView` 电脑网页预览器**（独立非持久化 `WKWebsiteDataStore`，仅加载 Windows 网关白名单放行的只读路径，与主应用隔离）。 |
| **合规与冷启动资源** | `PrivacyInfo.xcprivacy`<br/>`Assets.xcassets/`<br/>`LaunchScreen.storyboard` | Apple 隐私清单、1024×1024 无 Alpha 通道 AppIcon、2732×2732 深色 `#1E222A` 冷启动图与匹配的 `LaunchScreen.storyboard`，消除冷启动白屏闪烁。 |

### 支持的多智能体与连接能力

- **OpenAI Codex Desktop**：对话列表、续聊、运行中排队/引导/立即停止、`∞` 持续模式、模型与推理档位切换、命令审批、图片与原生 `PDFKit` 预览。
- **Google Antigravity Desktop**：统一历史、新建对话、跟随桌面/后台队列、模型与编排器切换、命令审批与过期会话保护、图片与原生 PDF 预览。
- **Anthropic Claude（桌面直连 & CLI）**：桌面原会话直连与 Windows/WSL CLI 交接、白名单项目新建、允许/拒绝与交互式提问、5h/每周订阅额度与工具详情查看。
- **RelayButler 管家 V3（可选）**：跨项目进度汇总、待处理审批聚合、语音提问转写与按原会话确认投递。
- **网络路由与自动漫游（`0.8.4`–`0.8.5`）**：支持「跟随电脑」「自动」「仅局域网」「仅 Tailscale」「仅自建中继」，并与 Windows 网关保持完整状态同步；与 Android 对称实现 4G/5G 与异网 Wi-Fi 统一远端选路（无 VPN 或旧 `tailnet` 记忆时优先走自建中继并保留 `300 ms` 交错竞速）、同网段异主机证书隔离、回 Wi-Fi 受控鉴权预探、双栈（`IPv4 -> IPv4+IPv6`）防卡死重试，以及三助手 `.html`/`.htm` 文件沙盒渲染与源码切换预览。

---

## 方案一：使用 macOS + Xcode 16 直接编译安装到 iPhone

适合手头有 Mac（Apple Silicon 或 Intel，macOS 14/15）的用户，可直接 USB 真机调试安装，无需借助第三方签名工具。

### 1. 环境要求

- **macOS**：macOS 14.5+ / macOS 15
- **Xcode**：Xcode 16.0 或更高版本（含 iOS 18 SDK，应用最低部署目标为 **iOS 15.0**）
- **Node.js**：Node.js 22+（或 24）及 `npm`
- **CocoaPods**：1.15+（可通过 `brew install cocoapods` 安装）
- **真机**：运行 iOS 15.0+ 的 iPhone / iPad 与 USB 数据线

### 2. 拉取代码并构建前端与 Pods

```bash
git clone https://github.com/QianLei31/AgentRelay.git
cd AgentRelay

# 1. 安装 gateway 依赖（mobile 单元测试会使用其中的 tsx 加载器）
cd gateway && npm ci && cd ..

# 2. 构建共享 React 19 前端并运行 JS/TS 测试
cd mobile
npm ci
npm run build
npm test

# 3. 运行纯 Swift 核心单元测试（AgentRelayCoreTests）
(cd ios && swift test)

# 4. 将前端产物同步到 iOS 工程并安装 CocoaPods 依赖
npx cap copy ios
cd ios/App
pod install --repo-update
```

### 3. 在 Xcode 16 中签名并安装到真机

1. **打开工作区（注意不是 `.xcodeproj`）**：
   ```bash
   open mobile/ios/App/App.xcworkspace
   ```
2. 在左侧项目导航器中选中顶层 **App** → **TARGETS → App** → **Signing & Capabilities**：
   - 勾选 **Automatically manage signing**。
   - 在 **Team** 下拉列表中选择你的 Apple ID（个人免费团队 `Personal Team` 或付费开发者团队）。
   - 如果使用**个人免费 Apple ID**，将 **Bundle Identifier** 从 `local.deskduo.app` 改为你自己的唯一标识（例如 `com.yourname.agentrelay`），避免与他人的 App ID 冲突。
3. 连接 iPhone 到 Mac，在 iPhone 上开启开发者模式：
   - **设置 → 隐私与安全性 → 开发者模式** → 开启并按提示重启手机。
4. 在 Xcode 顶部设备栏选择你的 iPhone，点击运行（`⌘R`）。
5. 首次使用个人账号签名安装后，若 iPhone 提示「未受信任的开发者」，前往：
   - **设置 → 通用 → VPN 与设备管理** → 选择你的 Apple ID 开发者证书 → 点击 **信任**。

### 个人免费 Apple ID vs 付费 Apple 开发者账号对比

| 项目 | 个人免费 Apple ID（Personal Team） | 付费 Apple Developer Program（\$99/年） |
| --- | --- | --- |
| 证书有效期 | **7 天**（到期后需重新用 Xcode 编译签名或借助刷新工具续签） | **1 年**（Ad-Hoc / Development）或 **90 天**（TestFlight） |
| 单台设备侧载上限 | 最多同时安装 3 个自签 App | 无 3 个限制 |
| TestFlight 分发 | 不支持 | 支持（免 USB、支持 90 天内多台设备 OTA 安装） |
| APNs 推送证书权限 | 不支持 | 支持（仅当你自行扩展推送网关时需要） |
| 核心功能完整性 | 局域网 / Tailscale / 自建中继 / 审批 / PDF / 语音全部可用 | 全部可用 |

> **保留配对数据提示**：后续覆盖升级或 7 天续签时，请保持 **同一个 Apple ID 团队与同一个 Bundle Identifier**。这样 iOS Keychain 访问组保持一致，已配对的 Windows 电脑会话、证书指纹与自建中继配置会自动保留，无需重新扫码。

---

## 方案二：无 Mac 时通过 GitHub Actions 构建 `.ipa` 并侧载或签名

如果你只有 Windows 电脑和 iPhone（没有 Mac），可以直接利用仓库内置的 GitHub Actions 工作流 [`.github/workflows/ios-build.yml`](../.github/workflows/ios-build.yml) 在云端 `macos-15`（Xcode 16）上编译出未签名安装包 `AgentRelay-iOS-0.8.6-unsigned.ipa`。

### 1. 在 GitHub 上触发云端构建

1. Fork 本仓库到你自己的 GitHub 账号（或在你自己的私有/公开分支中启用 GitHub Actions）。
2. 打开仓库的 **Actions** 标签页，在左侧选择 **iOS Build**。
3. 点击右上角 **Run workflow**：
   - `build_simulator`（默认 `true`）：验证 iOS Simulator Debug 编译是否通过。
   - `build_unsigned_ipa`（默认 `true`）：编译 Release 真机包并打包 `AgentRelay-iOS-0.8.6-unsigned.ipa` 及 SHA-256 校验文件。
4. 工作流会自动依次执行：
   - `gateway` 依赖安装 + `mobile` 编译与前端单元测试（`npm run build && npm test`）
   - 纯 Swift 核心单元测试（`cd mobile/ios && swift test`）
   - `npx cap copy ios` 与 `pod install --repo-update`
   - Simulator 编译验证 + 无签名 Release 真机编译与 `.ipa` 打包
5. 构建完成后，在运行页面底部的 **Artifacts** 区域下载 `AgentRelay-iOS-0.8.6-unsigned`，解压得到：
   - `AgentRelay-iOS-0.8.6-unsigned.ipa`
   - `AgentRelay-iOS-0.8.6-unsigned.ipa.sha256`

### 2. 校验 `.ipa` 文件完整性

**Windows PowerShell：**
```powershell
Get-FileHash -Algorithm SHA256 .\AgentRelay-iOS-0.8.6-unsigned.ipa
Get-Content .\AgentRelay-iOS-0.8.6-unsigned.ipa.sha256
```

**macOS / Linux：**
```bash
shasum -a 256 -c AgentRelay-iOS-0.8.6-unsigned.ipa.sha256
```

确认两者的 64 位十六进制 SHA-256 摘要完全一致后再进行签名安装。

### 3. 侧载或正式签名安装方式

> `AgentRelay-iOS-0.8.6-unsigned.ipa` 是**未签名包**，无法直接拖入 iTunes 安装，必须经过以下任一方式签名：

#### 方式 A：AltStore / SideStore（推荐给无 Mac 日常用户）

- **AltStore**（Windows / macOS 安装 AltServer）：
  1. 在 Windows 安装并登录 AltServer，USB 安装 AltStore 到 iPhone。
  2. 将 `AgentRelay-iOS-0.8.6-unsigned.ipa` 传到 iPhone「文件」App，在 AltStore 中点 **My Apps → `+`** 选择该 `.ipa` 自动签名安装。
  3. 后续只要 iPhone 与运行 AltServer 的 Windows 处于同一 Wi-Fi，即可在 7 天到期前自动无感续签。
- **SideStore**（AltStore 分支，适合脱离电脑续签）：
  1. 首次通过电脑配对安装 SideStore 后，后续在 iPhone 上开启内置 WireGuard 回环 VPN 即可直接本地续签，无需电脑开机。

#### 方式 B：Sideloadly（Windows / macOS 最简工具）

1. 在 Windows 上打开 [Sideloadly](https://sideloadly.io/)，USB 连接 iPhone。
2. 将 `AgentRelay-iOS-0.8.6-unsigned.ipa` 拖入 IPA 栏，填写你的 Apple ID（首次登录需要 Apple 二次验证；建议使用专用于侧载的账号或开启自动 Wi-Fi 续签）。
3. 点击 **Start** 完成本地重签与安装；随后在 iPhone **设置 → 通用 → VPN 与设备管理** 中信任证书。
4. 升级新版本时使用同一个 Apple ID 覆盖安装即可保留 Keychain 配对数据。

#### 方式 C：付费 Apple Developer 账号签名 / TestFlight 分发

如果你拥有付费开发者账号并希望给自己的多台 iOS 设备提供 90 天免续签 OTA 安装：
1. 在 macOS 上用 Xcode 打开 `mobile/ios/App/App.xcworkspace`，选择你的 **Apple Distribution** 签名团队与自定义 Bundle ID。
2. 执行 **Product → Archive**，在 Organizer 中选择 **Distribute App → TestFlight & App Store** 上传到 App Store Connect。
3. 在 App Store Connect 的 **TestFlight → 内部测试（Internal Testing）** 中将自己加入测试组，通常无需外部审核即可在几分钟内通过 TestFlight 安装到所有绑定的 iPhone / iPad。

---

## iOS 与 Android 后台通知机制对比（如实说明）

iOS 对后台常驻进程的限制与 Android 存在本质差异。为了不制造错误预期，以下如实对比两端行为：

| 维度 | Android 客户端 | iOS 客户端 |
| --- | --- | --- |
| **退到后台后的连接存活** | 开启「后台保持连接」后通过 **Foreground Service（前台服务 + 常驻通知）** 持续维持 WebSocket 与心跳，可实时感知审批与完成事件。 | iOS **不允许**普通应用长期后台保活 WebSocket（滥用静默音频/定位/VoIP 会导致系统强杀或审核拒绝）。切入后台后仅拥有系统授予的约 **~30 秒宽限窗口（`beginBackgroundTask`）** 用于收尾当前事件，超时后连接会被系统挂起。 |
| **后台离线检查与唤醒** | 前台服务直连或按需探测，延迟通常在秒级。 | 使用 Apple 官方 **`BGAppRefreshTask`** 请求后台定期刷新。具体唤醒频率完全由 iOS 系统根据电量、低电量模式、网络状态和你的日常使用习惯动态调度，通常在 **15 分钟至数小时** 不等，**无法保证实时送达**。 |
| **本地通知触发时机** | 后台常驻连接收到审批/完成事件后立即弹出通知。 | 通过 **`UNUserNotificationCenter`** 在三种场景触发：① 切出应用后的 ~30 秒宽限期内事件到达；② `BGAppRefreshTask` 被系统唤醒并拉取到待处理审批或已结束任务；③ 应用回到前台同步时发现状态变化。 |
| **切回前台恢复速度** | 复用现有连接或按最近成功线路快速核验。 | 回到前台立即通过最近健康线路（LAN / Tailscale / `AR-RELAY/1`）重连并补齐错过的审批与消息流，通常在 1–2 秒内恢复实时流。 |

### 关于可选 APNs 唤醒推送的说明

- **默认不接入集中式 APNs 推送服务器**：AgentRelay 的核心原则是「无项目方代转服务器、无集中式账号体系」。Apple APNs 推送要求向 Apple 推送网关提交绑定到特定开发者账号与 Bundle ID 的 `.p8` 鉴权密钥，开源自编译 / 侧载客户端无法共享他人的 APNs 证书。
- **自托管扩展思路（仅付费开发者账号）**：如果你拥有付费 Apple Developer Program 账号并自行用固定 Bundle ID 编译分发，可在自己的 Windows 网关或自建中继上扩展一个**零正文唤醒推送**——仅在出现新审批或任务结束时向你的设备发送一条不含任何代码/提示词内容的通用提示（例如「AgentRelay 有新的待处理事件，请打开查看」），由 iOS 端打开后再经双层端到端加密通道拉取真实内容。这样既获得秒级锁屏提醒，又不把任何对话或命令明文经过 Apple 服务器。

---

## 安全不变量与 Apple 隐私清单

iOS 客户端严格沿用与 Android 客户端一致的端到端安全模型，不做降级妥协：

1. **叶子证书 SHA-256 指纹锁定（`SecTrust` Pinning）**
   - 局域网直连（TCP `4547`）与 Tailscale（TCP `4546`）在 TLS 握手阶段通过原生 `SecTrust` 回调严格比对 Windows 网关证书的 **SHA-256 叶子指纹**（该指纹由一次性配对二维码带入并持久化在 Keychain）。
   - 自建中继（`AR-RELAY/1`）外层连接同样锁定你自己的中继服务器 ECDSA P-256 叶子证书指纹并强制校验 `ALPN agentrelay-relay/1`，绝不盲信系统 CA 链或跳过证书校验。
2. **中继全程零明文（Double-TLS + `RecordGate`）**
   - 经自建 `AR-RELAY/1` 中继通信时，原生 Swift 引擎先建立外层固定指纹 TLS，再通过本机回环隧道在其内部跑一层完整的端到端网关 TLS，并由 `RecordGate` 强制校验内层 TLS 记录帧头。
   - 中继节点仅保存 `SHA-256` 派生密钥（`ar-key-v1|...`），仅可见客户端 IP、连接时长与密文字节数，无法解密任何对话、审批、附件或凭据。
3. **Keychain 仅本机加密存储（`ThisDeviceOnly`）**
   - 配对会话令牌、网关证书指纹与中继密钥均保存在 iOS 系统 Keychain，访问策略限定为 **仅当前设备解锁后可访问（`kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`）**：受硬件加密保护，**不同步到 iCloud Keychain，也不随未加密备份迁移到其他设备**。
4. **只写剪贴板（Write-Only Clipboard）**
   - 仅在你主动点击「复制」按钮时向 `UIPasteboard` 写入内容，启动或切回前台时**绝不读取或监听系统剪贴板**，既保护隐私也不会触发 iOS 粘贴权限弹窗。
5. **沙盒化的电脑网页预览**
   - 电脑网页预览使用独立的非持久化 `WKWebsiteDataStore` 运行在隔离 `WKWebView` 中，只允许访问 Windows 网关白名单显式授权的只读路径，不与主界面的会话状态共享 Cookie 或本地存储。
6. **Apple 隐私清单（`PrivacyInfo.xcprivacy`）**
   - `mobile/ios/App/App/PrivacyInfo.xcprivacy` 遵循 Apple App Store 隐私清单规范：
     - `NSPrivacyTracking` = `false`（无跨应用追踪）
     - `NSPrivacyTrackingDomains` = `[]`（无追踪域名）
     - `NSPrivacyCollectedDataTypes` = `[]`（无任何遥测、广告或第三方数据收集）
     - 如实申报三项 Apple Required Reason API 原因码：
       - `NSPrivacyAccessedAPICategoryUserDefaults` → `CA92.1`（仅读写本应用自身配置与 UI 偏好）
       - `NSPrivacyAccessedAPICategoryFileTimestamp` → `C617.1`（仅读取应用沙盒内缓存文件时间以管理 PDF / 图片缓存清理）
       - `NSPrivacyAccessedAPICategorySystemBootTime` → `35F9.1`（仅用于单调递增时钟计算重连退避、心跳与链路耗时）

---

## 常见问题与排障

### 1. 同一个 Wi-Fi 下找不到电脑或局域网直连失败

- **检查 iOS「本地网络」权限**：前往 iPhone **设置 → 隐私与安全性 → 本地网络**，确认 **AgentRelay** 开关已打开。首次拒绝本地网络权限会同时阻断 Bonjour 自动发现与局域网 TCP `4547` 连接。
- **检查 Windows 防火墙与路由器**：在 Windows 防火墙「专用网络」放行本机子网入站 **TCP 4547**，并关闭路由器的 AP/访客隔离。

### 2. Tailscale 线路连接超时

- 确认 iPhone 端 Tailscale App 处于 **Connected** 状态，且与 Windows 处于同一个 Tailnet（未被 ACL 策略拦截 TCP `4546`）。
- 如仅想单独测试某一条线路，可在 App 内 **设置 → 连接与设备 → 连接偏好** 临时切换为「仅 Tailscale」或「仅自建中继」。

### 3. 首次语音输入提示需要网络或权限失败

- 在 iPhone **设置 → 隐私与安全性** 中同时允许 AgentRelay 访问 **麦克风** 与 **语音识别**。
- 在 **设置 → 通用 → 键盘 → 启用听写** 下载对应语言的离线语音包后，支持设备端本地语音识别（视机型与系统语言而定）。

### 4. 免费 Apple ID 签名 7 天到期打不开应用

- 表现：点击桌面图标瞬间闪退，系统提示应用不再可用。
- 解决：使用**同一个 Apple ID 与同一个 Bundle Identifier** 在 Xcode 重新点击运行，或在 AltStore / SideStore / Sideloadly 中点击刷新签名即可恢复打开，**不要先卸载旧应用**（卸载会清除本地沙盒缓存与 Keychain 配对数据）。

### 5. 电脑换了证书或撤销了设备后如何重新配对

- 在 Windows 端 **设备管理 → 配对手机** 重新生成一次性二维码。
- 在 iPhone 端进入 **设置 → 连接与设备** 移除旧电脑记录后重新扫码，即可更新新的叶子证书指纹与会话密钥。
