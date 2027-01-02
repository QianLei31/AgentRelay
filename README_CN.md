<div align="center">

<img src="docs/assets/hero_banner.jpg" alt="AgentRelay 视觉头图" width="100%" />

# AgentRelay · 接力

**在安卓手机（及实验版 iOS 客户端）上接着用 Windows 上的 Codex、Antigravity 和 Claude。**

打开电脑上已有的会话，跟进运行进度、补充指令、处理审批。管家 V3 可以跨会话查进展，把需要你决定的事放在一起。电脑和手机支持局域网、Tailscale 或自建双层端到端加密中继（`AR-RELAY/1`）连接，无需固定客户端公网 IP，也无需依赖项目方代转服务器。

[![Release](https://img.shields.io/badge/Release-v0.8.6-6D5BD0?style=for-the-badge&logo=github)](https://github.com/QianLei31/AgentRelay/releases/tag/v0.8.6)
[![Platform](https://img.shields.io/badge/Windows%20%E2%86%94%20Android%20%2F%20iOS%20%E5%AE%9E%E9%AA%8C%E7%89%88-LAN%20%2F%20Tailscale%20%2F%20%E8%87%AA%E5%BB%BA%E4%B8%AD%E7%BB%A7-2563EB?style=for-the-badge)](#系统架构与安全设计)
[![Agents](https://img.shields.io/badge/Codex%20%7C%20Antigravity%20%7C%20Claude-%E7%BB%9F%E4%B8%80%E6%8E%A5%E5%8A%9B-10B981?style=for-the-badge)](#多智能体能力矩阵)
[![Core MIT](https://img.shields.io/badge/Core-MIT-F59E0B?style=for-the-badge)](LICENSE) [![Desktop UI AGPL](https://img.shields.io/badge/Desktop_UI-AGPL_3.0-4064AF?style=for-the-badge)](desktop-ui/LICENSE)

[**English**](README.md) · [**简体中文**](README_CN.md) · [**下载 0.8.6 安装包**](https://github.com/QianLei31/AgentRelay/releases/tag/v0.8.6) · [**iOS 实验版指南**](docs/IOS.md) · [**自建加密中继指南**](relay/README.md) · [**Claude CLI 接入说明**](docs/CLAUDE-CLI.md)

</div>

## 0.8.6 有什么新变化

[安卓 APK](https://github.com/QianLei31/AgentRelay/releases/download/v0.8.6/AgentRelay-Android-0.8.6.apk) · [Windows x64 安装包](https://github.com/QianLei31/AgentRelay/releases/download/v0.8.6/AgentRelay-Windows-0.8.6-x64.exe) · [校验文件](https://github.com/QianLei31/AgentRelay/releases/tag/v0.8.6) · [验证记录](docs/validation/0.8.6.md)

**0.8.6** 重点修复了 Claude 桌面直连在已有 `.claude/settings.local.json` 的项目上无法挂接审批 Hook 与聊天区常驻灰条打扰问题，同时补齐旧版手机（`0.8.4`–`0.8.5`）读取 Claude HTML 文件的向后兼容，并将单文件 HTML 网页预览上限提升至 **`8 MiB`**（覆盖 **Windows `0.8.6`**、**Android `versionCode 114`** 与 **iOS 实验版**，既有 `v0.8.5` 保留不变）。已安装 `0.7.8`–`0.8.5` 的用户可直接覆盖升级，无需卸载。

- **Claude 桌面直连 `.claude/settings.local.json` 无损合并与常驻提示优化**：
  - `tools/claude/desktop-control.mjs` 支持向已有 `.claude/settings.local.json`（如 Claude Code 写入的 `permissions.allow`）无损合并临时审批/停止 Hook，异常退出重启后自动清理残留的 AgentRelay Hook 与软链，断开连接时精确还原原文件内容；若存在与本工具冲突的用户自定义 Hook，仍保持只读 fail-closed 不改动原文件。
  - 移除正常对话时输入框上方常驻的「此项目未能接入控制，仍可发消息。已有本地设置已保留。」灰条；详细说明收进顶部 **「交接 >」** 面板，仅在实际弹出桌面审批且未启用手机远程审批时给出明确提示。
- **大型单文件 HTML 预览扩容至 `8 MiB` + 旧版手机兼容**：
  - 将网关读取、原生响应与移动端缓存的 HTML 预览上限提升至 **`8 MiB`**（普通文本/代码/Markdown 维持 `1 MiB`，`源码` 视图展示自动截取前 `256 KB` 防卡顿，渲染视图完整加载），内嵌多张 Base64 截图的交互式 HTML 预览页可完整打开。
  - Claude `/file` 接口按 `X-AgentRelay-Html: 1` 请求头协商能力：`0.8.6+` 手机端获得完整 `8 MiB` `kind: "html"` 渲染预览，未升级的 `0.8.4`–`0.8.5` 手机端自动降级为兼容的 `kind: "text"`（`<= 1 MiB`），不再报错「Claude 返回了无法识别的数据」。
- **签名与验证边界说明（如实披露）**：
  - **自动化测试**：WSL Linux `tools/claude/desktop-control.test.mjs` **22/22 通过**，网关 Claude + 文件预览测试 **128/128 通过**，移动端 JS/TS 测试 **254/254 通过**，Android JVM 单测 **253/253 通过**。
  - **签名与 iOS 边界**：Android APK（`versionCode 114`）沿用 `0.7.8`–`0.8.5` 同一正式签名证书；Windows `0.8.6` x64 安装包**未做 Authenticode 代码签名**；iOS 端未签名包 `AgentRelay-iOS-0.8.6-unsigned.ipa` 通过 `.github/workflows/ios-build.yml` 云端构建，**尚未经过物理 iPhone 真机实测**，详见 [`docs/IOS.md`](docs/IOS.md)。

`0.8.2`–`0.8.5` 引入并继续提供的核心能力：

| 想做什么 | 操作 |
|---|---|
| 桌面端「应用与路径」秒开缓存与沙盒 HTML（`0.8.5`） | 本地缓存秒开（`ar_desktop_apps_cache_v1`）、启动后台预热、`120 s` 重发现 TTL 缓存与状态探测绿点修正；三助手 `.html`/`.htm` 文件在独立断网沙盒视图中渲染并支持「源码 / 渲染」一键切换。 |
| 4G / 5G 与异网 Wi-Fi 统一自动漫游（`0.8.4`） | 蜂窝与异网 Wi-Fi 走同一套远端选路规则，支持 `300 ms` 交错竞速、同网段异主机证书隔离、回 Wi-Fi 有界（`4 s`）鉴权预探回切与在途写入防重放保护。 |
| 搭建自建加密中继（`AR-RELAY/1`） | 在自己的 Linux 主机部署 [`relay/server.py`](relay/README.md)（仅依赖 Python 3.11+ 标准库，`relay/deploy/` 含非特权 `systemd` 安装与回滚脚本），将生成的 `arrelay://` 接入串或 JSON 粘贴进 Windows **网络与连接 → 自建中继**，电脑与手机均支持动态 IP 及 Wi-Fi / 5G 漫游，无需 Tailscale 或公网 IP 白名单。 |
| 查看三路状态与无损检测 | 网关概览与网络设置区分 **允许接入线路**（如「自动 · 仅自建中继已启用」）、**入口就绪** 与 **手机实际在线线路**，并将控制连接耗时、完整验证总耗时与最近一次手机操作回执独立展示（未测量时显示 `—`）。中继检测拆分轻量 **测网络** 与 **完整验证**（双层 TLS + 吊销核验，不挤掉当前在线控制连接）。 |
| 选择网络线路 | 电脑端可独立控制局域网、自动发现、Tailscale 与自建中继节点；安卓端在 **设置 → 连接与设备 → 连接偏好** 按电脑选择「跟随电脑」「自动」「仅局域网」「仅 Tailscale」「仅自建中继」或指定优先线路。 |
| 平稳升级与断线重连 | 安卓端隔离配对身份/会话与候选线路，含无效旧地址的配置会被单条隔离而保留配对；Windows 端采用三态存储保护（`healthy` / `degraded_legacy_nodes` / `corrupt_readonly`）、RFC 5952 IPv6 规范化与单主控制连接仲裁；安卓端通过代次绑定的 `PhoneReconnectCoordinator` 恢复临时或认证中断，避免单条坏线路拖垮正常线路。 |

Windows 安装包未做 Authenticode 签名，请从本项目发布页下载并核对发布的 SHA-256 校验文件。
**管家可选。** 进度总结等模型功能需要电脑上已登录的 DeepSeek Harness（DSH）和 WorkBuddy 插件。转达指令前请核对目标、文字和图片。可在电脑端[停用管家](gateway/docs/guide.zh-CN.md#agentrelay-管家)。

**关于中继**　同一局域网可以直接连接；异地访问可使用 Tailscale，或在自己的 Linux 主机部署 `AR-RELAY/1` 双层端到端加密中继。详见[连接方式与数据去向](#系统架构与安全设计)。

## 移动端实机界面一览

<table>
  <tr>
    <td width="25%" align="center">
      <img src="docs/assets/01_mobile_workbench.png" alt="多智能体工作台与用量热力图" width="100%" />
      <br /><b>多智能体工作台</b><br /><sub>17 周 Token 热力图、Codex / Antigravity / Claude 状态与实时额度</sub>
    </td>
    <td width="25%" align="center">
      <img src="docs/assets/02_mobile_chat.png" alt="实时流式对话与持续模式" width="100%" />
      <br /><b>实时对话 &amp; ∞ 持续模式</b><br /><sub>折叠步骤、代码 Diff、Markdown/公式、运行中引导与随时停止</sub>
    </td>
    <td width="25%" align="center">
      <img src="docs/assets/03_mobile_approval.png" alt="移动端命令审批弹窗" width="100%" />
      <br /><b>一键命令审批</b><br /><sub>手机端直接审查 Shell 命令与权限请求，安全允许或拒绝</sub>
    </td>
    <td width="25%" align="center">
      <img src="docs/assets/04_mobile_pairing.png" alt="扫码加密配对引导页" width="100%" />
      <br /><b>扫码加密配对</b><br /><sub>一次性二维码 + 证书指纹锁定，支持 LAN、Tailscale 与自建中继</sub>
    </td>
  </tr>
</table>

## 多智能体能力矩阵

| 核心能力 | OpenAI Codex 桌面版 | Google Antigravity 桌面版 | Anthropic Claude（桌面直连 & CLI） |
| :--- | :---: | :---: | :---: |
| **对话列表、统一历史与续聊** | ✓ | ✓ | ✓ *（桌面直连原会话 + WSL/Windows CLI 交接）* |
| **新建对话（选择本机项目）** | ✓ | ✓ | ✓ *（仅本机明确放行的项目）* |
| **运行中排队 / 引导 / 立即停止** | ✓ *（含 `∞` 持续模式）* | ✓ *（跟随桌面、后台队列、下一步引导与立即停止）* | ✓ *（桌面直连可引导/停止；CLI 停止且忙时安全锁定）* |
| **模型与推理档位切换** | ✓ | ✓ *（新建对话与下一条消息）* | ✓ *（新建或空闲时下一轮）* |
| **命令审批与交互式提问** | ✓ | ✓ *（含过期会话保护）* | ✓ *（允许/拒绝、单选/多选/自定义）* |
| **图片、Markdown、HTML 网页与原生 PDF 预览** | ✓ *（断点续传 PDF/图片、沙盒 HTML 与安全 Markdown）* | ✓ *（断点续传 PDF/图片、沙盒 HTML 与按网关能力发图）* | ✓ *（桌面直连发图、Diff、沙盒 HTML 与项目文件预览）* |
| **额度条与本机 Token 用量统计** | ✓ | ✓ | ✓ *（共享桌面 5h/每周订阅额度 + CLI 轮次用量）* |
| **后台任务追踪与通知** | ✓ | ✓ *（前后台运行状态分离）* | ✓ *（网关管理的会话）* |
| **RelayButler 口袋管家** | ✓ *（可选跨会话状态查询与语音转写）* | ✓ *（可选跨会话状态查询与语音转写）* | ✓ *（可选跨会话状态查询与语音转写）* |

## 系统架构与安全设计

```mermaid
flowchart LR
    Phone["安卓 / iOS（实验版）"] -->|"局域网 HTTPS/WSS · 4547"| GW["自己的 Windows 网关"]
    Phone -->|"异地 HTTPS/WSS · 4546"| TS["Tailscale 直连或加密中继"]
    TS --> GW
    Phone <-->|"自建 AR-RELAY/1 · 443（双层 TLS）"| Relay["自己的自建中继（可选）"]
    Relay <--> GW
    GW -->|"按需调用"| AI["管家外部模型"]
    GW -->|"本机调试端口 :9229"| Codex["Codex Desktop Bridge"]
    GW -->|"官方 Sidecar / Hooks"| AG["Antigravity Sidecar Bridge"]
    GW -->|"桌面直连 / Windows 与 WSL 原生"| Claude["Claude Desktop & CLI"]
```

| 连接或功能 | 谁能接触什么数据 |
| --- | --- |
| 局域网 | 手机通过 HTTPS/WSS 连接自己的 Windows 网关（TCP 4547）。无需向路由器申请公网端口，也无需项目方代转聊天。 |
| Tailscale | 手机通过 Tailscale 访问同一台电脑（TCP 4546）。[能直连时优先直连](https://tailscale.com/docs/reference/connection-types)，必要时可经中继。DERP 转发 [WireGuard 加密数据](https://tailscale.com/docs/reference/derp-servers)，仅凭转发无法解密正文。[协调服务](https://tailscale.com/docs/concepts/control-data-planes)会处理设备、地址等元数据。 |
| 自建加密中继（`AR-RELAY/1`） | Windows 网关与安卓 / iOS 端均主动出站连接你自己的 [`relay/server.py`](relay/README.md)，外层采用固定 ECDSA P-256 证书指纹的 TLS（`ALPN agentrelay-relay/1`），隧道内透传手机与电脑端到端固定指纹的内层 TLS；`RecordGate` 强制校验内层 TLS 帧头。服务端仅存 `SHA-256` 派生密钥（`ar-key-v1\|...`），支持轮换密钥与即时吊销设备；中继节点仅可见客户端 IP、连接时间与流量大小，无法解密对话与审批内容。 |
| 配对和权限 | [本机管理页](windows/DeskDuoTray.cs)仅监听 `127.0.0.1:4545`。手机用[一次性配对码](gateway/src/server/desktop-pairing.ts)建立会话并[核对证书指纹](mobile/android/app/src/main/java/local/deskduo/app/PhoneRoutes.kt)（iOS 侧由 [`PinnedTLS.swift`](mobile/ios/App/App/Core/PinnedTLS.swift) 与 [`SecureTokenStore.swift`](mobile/ios/App/App/Core/SecureTokenStore.swift) 在 Keychain 仅本机保存）。已配对手机能读取会话、下达指令和处理审批。请勿分享配对二维码，设备丢失后及时撤销。 |
| 管家和模型 | 网关在本机维护会话索引和设备记忆。语音在安卓端转写。使用模型时，提问、角色、近期上下文、相关记忆和对话片段可能发给模型服务。选中的图片交给外部视觉模型。各编程助手仍使用各自的模型服务。 |
| 电脑网页 | 默认没有允许访问的页面。托盘中添加的只读地址可供所有已配对手机查看。请只授权需要的路径，避免添加管理、调试或凭据页面。[授权范围](gateway/docs/guide.zh-CN.md#电脑网页预览) |

0.7.8 移除了上游遗留的 Cloudflare Tunnel 和 SSH 反向隧道管理脚本。升级不会修改你自行安装的代理、系统服务或 Tailscale 设置。

## 安装与配对

### 1. 环境准备
- **Windows 10/11 x64 和安卓手机（或 iOS 15+ iPhone，实验版尚未真机实测）**。同一局域网可直接配对，也可通过已配置的自建中继配对。异地访问时，可让电脑和手机加入同一个 [Tailscale 私有网络](https://tailscale.com/)（放行电脑 TCP 4546），或在自己的 Linux 主机部署 `AR-RELAY/1` 自建中继。
- **自建加密中继**（可选）：在装有 Python 3.11+ 与 `openssl` 的 Linux 主机运行 `relay/deploy/install.sh`，再将生成的 `arrelay://` 接入串（或 JSON）粘贴到 Windows 端 **网络与连接 → 自建中继**（配对前后均可添加）。安装、配置与一键回滚说明见 [`relay/README.md`](relay/README.md)。
- **Codex 桌面版**（可选，Microsoft Store 版）：需开启仅限本机的调试端口（或直接使用 AgentRelay 托盘菜单中的 **「重启 Codex 并接入」**）：
  ```powershell
  $pkg = Get-AppxPackage -Name "OpenAI.Codex"
  & (Join-Path $pkg.InstallLocation "app\ChatGPT.exe") --remote-debugging-port=9229 --remote-debugging-address=127.0.0.1
  ```
- **Antigravity 桌面版**（可选）：在 Windows 托盘开启 **「让手机控制 Antigravity」**，自动写入用户级 Hook 与官方 Sidecar 配置，关闭时自动撤销还原。
- **Claude Desktop / Claude Code CLI**（可选）：支持 Claude 桌面直连与 Windows 原生 / WSL CLI 模式（安装包已内置 Linux Node 运行时，沿用用户原有 CLI 登录态），详见 [Claude 接入说明](docs/CLAUDE-CLI.md)。

### 2. 下载安装
1. 前往 [**GitHub Releases (v0.8.6)**](https://github.com/QianLei31/AgentRelay/releases/tag/v0.8.6) 下载：
   - Windows 网关与托盘安装包（未做 Authenticode 签名）：`AgentRelay-Windows-0.8.6-x64.exe`
   - Android 手机客户端：`AgentRelay-Android-0.8.6.apk`
   - iOS 客户端（实验版，未签名，**尚未经过 iPhone 真机实测**）：可通过 [`.github/workflows/ios-build.yml`](.github/workflows/ios-build.yml) 或 Xcode 16 构建 `AgentRelay-iOS-0.8.6-unsigned.ipa`
2. 启动 Windows 版，进入 **设备管理 → 配对手机**。首次使用先按提示在本机设置 AgentRelay 访问密码。已解锁电脑上的正式工作台可以直接管理授权，[网页版](http://127.0.0.1:4545/deskduo) 仍需登录。
3. **Android**：直接安装 `.apk`，打开 **AgentRelay** 点击 **「扫码配对」**。
4. **iOS（实验版，未签名且未真机实测）**：
   - **无 Mac（Windows 直接安装）**：获取 `AgentRelay-iOS-0.8.6-unsigned.ipa`，使用 **Sideloadly / AltStore / SideStore** 配合你自己的 Apple ID 自签并装入 iPhone（免费 Apple ID 证书需每 7 天续签一次；付费开发者账号 1 年有效）。
   - **首次打开授权**：在 iPhone 上前往 **设置 → 隐私与安全性 → 开发者模式**（iOS 16+）开启开发者模式，并在 **设置 → 通用 → VPN 与设备管理** 信任你的开发者证书，随后打开 App 扫码配对即可。
   - **有 Mac**：详见 [`docs/IOS.md`](docs/IOS.md) 使用 Xcode 16 连接 iPhone 直接编译安装。

> **局域网排障提示**：若同 Wi-Fi 下手机连不上电脑，请检查路由器是否开启访客/AP 隔离，并在 Windows 防火墙「专用网络」中为本地子网放行 **TCP 4547**（iOS 首次打开时请允许「本地网络」权限）。

**核对下载文件**　从同一版 Release 下载对应的 `.sha256` 文件。在下载目录运行下面的命令，把显示的 SHA-256 与校验文件的首列比对。

```powershell
Get-FileHash -Algorithm SHA256 .\AgentRelay-Android-0.8.6.apk
Get-FileHash -Algorithm SHA256 .\AgentRelay-Windows-0.8.6-x64.exe
```

[历次更新及验证](docs/validation/) · [全部版本](https://github.com/QianLei31/AgentRelay/releases)

## 从源码构建

### 构建依赖
- **Node.js 24** 与 `npm`
- **Android 端**：JDK 21 + Android SDK（`compileSdk 35`，Build-Tools ≥ 34.0.0），详细版本见 [`mobile/VERSIONS.md`](mobile/VERSIONS.md)
- **iOS 端（实验版）**：macOS + Xcode 16 + CocoaPods（iOS 15.0+），或直接运行仓库自带的 GitHub Actions [`ios-build.yml`](.github/workflows/ios-build.yml) 云端打包未签名 `.ipa`
- **Windows 安装包**：NSIS（`makensis.exe`）、已启用 Web 的 Flutter SDK 和 WebView2 SDK。构建前安装依赖，参见 [构建和验证记录](docs/validation/0.8.6.md)。
- **可选自建中继**：仅需 Python 3.11+ 标准库（`--init-config` 初始化证书需系统 `openssl`）。

### 1. 启动 Windows 网关（开发模式）

```powershell
git clone https://github.com/QianLei31/AgentRelay.git
cd AgentRelay

cd gateway
npm ci
npm run build
cd ..
.\Start-DeskDuo.cmd    # 本机 :4545 · Tailscale :4546 · 局域网 HTTPS :4547
```

打包带托盘、开机自启与校验自动更新器的 Windows 安装程序：

```powershell
.\windows\Build-Installer.ps1 `
  -FlutterSdk "<Flutter SDK 目录>" `
  -WebView2Sdk "<Microsoft.Web.WebView2 SDK 目录>" `
  -Makensis "C:\Program Files (x86)\NSIS\makensis.exe" `
  -NodeRuntime "<解压后的 Node 24 Windows 目录>" `
  -WslNodeRuntime "<解压后的 Node 24 Linux x64 目录>"
```

### 2. 编译与签名安卓 APK

```powershell
# 仅首次全新编译：生成你自己的签名密钥（后续覆盖安装须沿用同一把密钥）
keytool -genkeypair `
  -keystore "$env:LOCALAPPDATA\DeskDuo\AndroidSigning\DeskDuo.jks" `
  -alias deskduo -keyalg RSA -keysize 4096 -validity 10000

$env:JAVA_HOME = "<JDK 21 目录>"
$env:ANDROID_HOME = "<Android SDK 目录>"
cd mobile
npm ci
.\Build-Release.ps1    # 输出 dist\AgentRelay-Android-<版本>.apk
```

### 3. 构建 iOS 客户端（实验版，macOS Xcode 16 或 GitHub Actions）

```bash
cd mobile
npm ci
npm run sync:ios       # 构建前端、同步资源并安装 CocoaPods 依赖
cd ios && swift test   # 运行 40 项纯 Swift Core 单元测试
open App/App.xcworkspace
```

在 Xcode 16 中选中 `App` Target → **Signing & Capabilities** 选择你的 Apple ID Team，连上 iPhone 点击 Run 即可；没有 Mac 时也可手动触发 [`.github/workflows/ios-build.yml`](.github/workflows/ios-build.yml) 获取未签名 `.ipa`。完整步骤与排障见 [`docs/IOS.md`](docs/IOS.md)。

---

## 目录结构

```text
AgentRelay/
├── gateway/               # HTTPS/WSS 网关、Codex/Antigravity/Claude 桥接与本机管理页
├── mobile/                # Capacitor + React 19 移动端（Android Kotlin 正式版 & iOS Swift 实验版）
├── desktop-ui/            # Flutter 桌面工作台与网关管理界面（AGPL-3.0）
├── relay/                 # 自建双层 TLS 加密中继服务端（Python 3.11+ 标准库与 systemd 部署）
├── windows/               # Windows 托盘程序、NSIS 安装包、自动更新器与 Codex 启动辅助
├── tools/
│   ├── antigravity/       # Antigravity Sidecar 与用户级 Hook 桥接
│   └── claude/            # Claude Code CLI 本机与 WSL 配置工具
├── docs/                  # 架构文档、iOS 指南、Claude 接入指南、品牌图标、验证记录与展示图集
└── Start-DeskDuo.cmd      # 开发模式一键启动脚本
```

---

## 风险与限制说明

- **iOS 版本未签名且尚未经过真机测试（实验版）**：`mobile/ios/` 在 `0.8.4` 已通过 `macos-15` / Xcode 16 模拟器与 arm64 真机编译、`40/40` 项 Swift Core `XCTest`，`0.8.5` 新增的隔离 HTML 预览器（`HtmlPreviewViewController.swift`）已通过静态与工程文件校验及 `254/254` 项前端测试（未签名包通过 `.github/workflows/ios-build.yml` 云端构建），但**尚未在物理 iPhone 真机上进行安装、扫码配对、HTML 预览与长连实测**。此外，受 iOS 系统限制，App 退后台后仅具备约 30 秒宽限窗口与系统调度的 `BGAppRefreshTask` 周期性雷达拉取，无法像 Android 前台服务那样 24 小时常驻保持 WebSocket。
- **多线路并存时的自动回切与手动偏好**：策略允许局域网时（局域网优先 / 自动），回到可达 Wi-Fi 后会在保留远端连接的前提下执行受控鉴权预探并回切；手动切换偏好时若已有健康连接，不会强行掐断当前会话。如需立即强制单路验证，请在手机端选择「仅局域网」「仅 Tailscale」或「仅自建中继」，或在 Windows 端临时仅启用目标入口。
- **0.8.4 真机验证边界**：早期 `0.8.4` 候选在真实荣耀手机上实测关 Wi-Fi 切入自建中继首包约 `5.1`–`5.4 s`，前三轮开回 Wi-Fi 回切中有两轮回切成功、一轮因双栈（`IPv4 -> IPv4+IPv6`）中途状态过期卡住；后续针对双栈过期清理与主动重试的修复已通过自动化回归（Android `259/259`、Swift Core `40/40`、前端 `250/250`、网关选路 `99/99`），最终打包版的手机切网漫游未在真机复跑。
- **Antigravity 部分接口为未公开实现**：切换已有对话模型、审批、回答提问与立即停止由官方 Sidecar 授权进程调用内部 Connect RPC 实现，Antigravity 后续版本升级可能导致失效；不可用时将安全回退为「在电脑上处理」。
- **Codex 本机调试端口**：仅绑定 `127.0.0.1:9229`，但本机任意进程均可连接回环端口，请勿在不信任的多用户主机环境开启。
- **平台支持范围**：Windows 10/11 桌面端与 Android 客户端已经过实机验证；iOS 客户端以实验性未签名 `.ipa` 形式提供（暂未真机实测），暂不提供 macOS 桌面网关安装包。
- **文件预览范围**：手机端文件预览默认可读取 Windows 固定磁盘普通文件（已拦截凭据与网关私有目录）；`.html`/`.htm` 文件在独立断网沙盒视图中渲染（`connect-src 'none'`，零原生桥接与 Cookie 权限）并支持一键切换源码与渲染；如需严格限制为仅预览配置的项目目录，设置环境变量 `AGENTRELAY_PREVIEW_PROJECTS_ONLY=1`。

---

## 开源许可与商标声明

核心代码沿用 [MIT](LICENSE)。[桌面界面源码](desktop-ui/) 使用 [AGPL-3.0](desktop-ui/LICENSE)，包含对 DSH Go 的适配。参见[来源与修改说明](desktop-ui/UPSTREAM-ATTRIBUTION.md)、[界面第三方许可](desktop-ui/THIRD_PARTY_NOTICES.md)和[项目第三方许可](THIRD_PARTY_NOTICES.md)。

*Codex、ChatGPT 为 OpenAI 商标；Antigravity、Gemini 为 Google 商标；Claude 为 Anthropic 商标。本项目为独立开源工具，与 OpenAI、Google、Anthropic 均无关联。*
