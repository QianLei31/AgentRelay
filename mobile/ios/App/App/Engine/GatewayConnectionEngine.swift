import Capacitor
import Darwin
import Foundation
import Network
import os.log

// MARK: - Constants & Foreground Bridge Protocol

public let AGENTRELAY_IOS_USER_AGENT = "AgentRelay-iOS/0.8.6"
public let MAX_PHONE_INBOUND_FRAME = 4 * 1024 * 1024
public let MAX_CHAT_FRAME_CHARS = 65_536
public let MAX_CLAUDE_TEXT_CHARS = 98_304
public let MAX_CLAUDE_TEXT_BYTES = 131_072

public protocol GatewayForegroundBridge: AnyObject {
    func onConnectionState(_ state: [String: Any])
    func onRouteChanged(_ payload: [String: Any])
    func onChatFrame(_ frame: String)
    func onMediaProgress(_ payload: [String: Any])
}

public extension GatewayForegroundBridge {
    func onMediaProgress(_ payload: [String: Any]) {}
}

// MARK: - Frame Limits & Outgoing Chat Frame Validation

public func phoneFrameWithinLimit(_ text: String) -> Bool {
    text.count <= MAX_PHONE_INBOUND_FRAME && text.utf8.count <= MAX_PHONE_INBOUND_FRAME
}

internal func validateChatFrame(_ raw: String) throws -> [String: Any] {
    if raw.count < 2 || raw.count > MAX_IMAGE_FRAME {
        throw GatewayError("INVALID_FRAME", "消息过大，请减少图片或文字。")
    }
    guard let rawData = raw.data(using: .utf8),
          let parsed = (try? JSONSerialization.jsonObject(with: rawData)) as? [String: Any] else {
        throw GatewayError("INVALID_FRAME", "此操作不是手机对话功能。")
    }
    let type = parsed["type"] as? String ?? ""
    let method = parsed["method"] as? String ?? ""
    let allowed: Bool
    switch type {
    case "thread.watch", "sync.resume", "server.request.respond":
        allowed = true
    case "rpc":
        switch method {
        case "thread/read":
            let params = parsed["params"] as? [String: Any]
            allowed = strictJSONBool(params?["includeTurns"]) == false
        case "getAuthStatus":
            let params = parsed["params"] as? [String: Any]
            allowed = strictJSONBool(params?["includeToken"]) == false
                && strictJSONBool(params?["refreshToken"]) == false
        default:
            allowed = GatewayConnectionEngine.chatMethods.contains(method)
        }
    default:
        allowed = false
    }
    guard allowed else {
        throw GatewayError("INVALID_FRAME", "此操作不是手机对话功能。")
    }

    let withinSizeLimit: Bool
    if type == "rpc" && GatewayConnectionEngine.claudeTextMethods.contains(method) {
        withinSizeLimit = raw.count <= MAX_CLAUDE_TEXT_CHARS && rawData.count <= MAX_CLAUDE_TEXT_BYTES
    } else if raw.count <= MAX_CHAT_FRAME_CHARS {
        withinSizeLimit = true
    } else {
        withinSizeLimit = rawData.count <= MAX_IMAGE_FRAME && isBoundedImageMessage(parsed)
    }
    guard withinSizeLimit else {
        throw GatewayError("INVALID_FRAME", "图片或消息过大，请减少图片或文字。")
    }
    return parsed
}

private let visibleCodexIdPattern = "^[A-Za-z0-9_-]{1,180}$"

internal func sanitizeVisibleThreadId(provider: String?, threadId: String?) -> String? {
    guard let threadId else { return nil }
    switch provider {
    case "codex":
        return matchesFullRegex(threadId, pattern: visibleCodexIdPattern) ? threadId : nil
    case "claude":
        return isValidClaudeUUID(threadId) ? threadId : nil
    case "antigravity":
        return isValidAntigravityUUID(threadId) ? threadId : nil
    default:
        return nil
    }
}

// MARK: - Local Interface Inspection (for Diagnostics & Cellular/VPN Status)

private struct EngineIPv4Interface {
    let interfaceName: String
    let address: String
    let prefixLength: Int
    let isWifiOrEthernet: Bool
    let isCellular: Bool
    let isVpn: Bool
}

private func currentEngineIPv4Interfaces() -> [EngineIPv4Interface] {
    var ifaddrPtr: UnsafeMutablePointer<ifaddrs>?
    guard Darwin.getifaddrs(&ifaddrPtr) == 0, let firstAddr = ifaddrPtr else { return [] }
    defer { Darwin.freeifaddrs(firstAddr) }

    var results: [EngineIPv4Interface] = []
    var ptr: UnsafeMutablePointer<ifaddrs>? = firstAddr
    while let current = ptr {
        defer { ptr = current.pointee.ifa_next }
        let flags = Int32(current.pointee.ifa_flags)
        guard (flags & IFF_UP) != 0, (flags & IFF_RUNNING) != 0, (flags & IFF_LOOPBACK) == 0 else { continue }
        guard let namePtr = current.pointee.ifa_name,
              let addrPtr = current.pointee.ifa_addr,
              Int32(addrPtr.pointee.sa_family) == AF_INET else {
            continue
        }
        let name = String(cString: namePtr)
        var sin = sockaddr_in()
        memcpy(&sin, addrPtr, MemoryLayout<sockaddr_in>.size)
        var addrBuf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        var rawAddr = sin.sin_addr
        guard inet_ntop(AF_INET, &rawAddr, &addrBuf, socklen_t(INET_ADDRSTRLEN)) != nil else { continue }
        let ipString = String(cString: addrBuf)

        var prefix = 24
        if let maskPtr = current.pointee.ifa_netmask, Int32(maskPtr.pointee.sa_family) == AF_INET {
            var maskSin = sockaddr_in()
            memcpy(&maskSin, maskPtr, MemoryLayout<sockaddr_in>.size)
            let maskHost = UInt32(bigEndian: maskSin.sin_addr.s_addr)
            prefix = maskHost.nonzeroBitCount
        }

        results.append(EngineIPv4Interface(
            interfaceName: name,
            address: ipString,
            prefixLength: prefix,
            isWifiOrEthernet: name.hasPrefix("en") || name.hasPrefix("bridge"),
            isCellular: name.hasPrefix("pdp_ip"),
            isVpn: name.hasPrefix("utun") || name.hasPrefix("ipsec") || name.hasPrefix("ppp")
        ))
    }
    return results
}

// MARK: - Internal WebSocket Handle & Delegate

private final class ActiveWebSocket {
    let task: URLSessionWebSocketTask
    let wsSession: URLSession
    let prepared: PhoneNetworkClient.PreparedRoute
    let session: GatewaySession
    let attempt: PhoneAttemptBinder.BoundAttempt
    let directFallback: Bool
    var opened = false

    init(
        task: URLSessionWebSocketTask,
        wsSession: URLSession,
        prepared: PhoneNetworkClient.PreparedRoute,
        session: GatewaySession,
        attempt: PhoneAttemptBinder.BoundAttempt,
        directFallback: Bool
    ) {
        self.task = task
        self.wsSession = wsSession
        self.prepared = prepared
        self.session = session
        self.attempt = attempt
        self.directFallback = directFallback
    }

    func closeAndInvalidate(code: URLSessionWebSocketTask.CloseCode = .normalClosure, reason: String? = nil) {
        let reasonData = reason?.data(using: .utf8)
        task.cancel(with: code, reason: reasonData)
        wsSession.invalidateAndCancel()
        prepared.session.invalidateAndCancel()
    }
}

private final class SocketSessionDelegate: NSObject, URLSessionWebSocketDelegate {
    private let tlsDelegate: PinnedURLSessionDelegate
    private let onOpen: (URLSessionWebSocketTask) -> Void
    private let onClose: (URLSessionWebSocketTask, URLSessionWebSocketTask.CloseCode, Data?) -> Void
    private let onComplete: (URLSessionTask, Error?) -> Void

    init(
        tlsDelegate: PinnedURLSessionDelegate,
        onOpen: @escaping (URLSessionWebSocketTask) -> Void,
        onClose: @escaping (URLSessionWebSocketTask, URLSessionWebSocketTask.CloseCode, Data?) -> Void,
        onComplete: @escaping (URLSessionTask, Error?) -> Void
    ) {
        self.tlsDelegate = tlsDelegate
        self.onOpen = onOpen
        self.onClose = onClose
        self.onComplete = onComplete
        super.init()
    }

    func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        tlsDelegate.urlSession(session, didReceive: challenge, completionHandler: completionHandler)
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        tlsDelegate.urlSession(session, task: task, didReceive: challenge, completionHandler: completionHandler)
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }

    func urlSession(
        _ session: URLSession,
        webSocketTask: URLSessionWebSocketTask,
        didOpenWithProtocol protocol: String?
    ) {
        onOpen(webSocketTask)
    }

    func urlSession(
        _ session: URLSession,
        webSocketTask: URLSessionWebSocketTask,
        didCloseWith closeCode: URLSessionWebSocketTask.CloseCode,
        reason: Data?
    ) {
        onClose(webSocketTask, closeCode, reason)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        onComplete(task, error)
    }
}

private final class ResumeCheckState {
    let call: CAPPluginCall
    weak var socket: ActiveWebSocket?
    let epoch: Int64
    let startedAtMs: Int64
    var timer: DispatchWorkItem?
    var retry: DispatchWorkItem?

    init(call: CAPPluginCall, socket: ActiveWebSocket, epoch: Int64, startedAtMs: Int64) {
        self.call = call
        self.socket = socket
        self.epoch = epoch
        self.startedAtMs = startedAtMs
    }

    func cancelTimers() {
        timer?.cancel()
        timer = nil
        retry?.cancel()
        retry = nil
    }
}

private struct AddressRefreshResult {
    let session: GatewaySession
    let needsLanPairing: Bool?
    let succeeded: Bool
}

// MARK: - GatewayConnectionEngine

/// Process-level single owner of all AgentRelay iOS networking, routing, WebSocket lifecycle,
/// async HTTP provider RPCs, media transfers, and background notification integration.
public final class GatewayConnectionEngine {
    public static let shared = GatewayConnectionEngine()

    public static let chatMethods: Set<String> = [
        "account/rateLimits/read",
        "thread/start", "thread/name/set", "thread/resume", "turn/start",
        "thread/queue/add", "turn/steer", "turn/interrupt",
        "provider/antigravity/send",
        "provider/antigravity/queue/update",
        "provider/antigravity/stopNext",
        "provider/antigravity/create",
        "provider/antigravity/control/submit",
        "provider/antigravity/operation/get",
        "provider/antigravity/control/operation/get",
        "provider/claude/create",
        "provider/claude/send",
        "provider/claude/stop",
        "provider/claude/respond",
        "provider/claude/desktop",
        "provider/claude/release",
        "provider/claude/operation/get",
    ]

    public static let claudeTextMethods: Set<String> = [
        "provider/claude/create",
        "provider/claude/send",
        "provider/claude/respond",
    ]

    private static let routeVerifyTimeoutMs: Int64 = 12_000
    private static let pingDedupMs: Int64 = 1_000
    private static let stalePoolMs: Int64 = 15_000
    private static let dayMs: Int64 = 24 * 60 * 60 * 1_000
    private static let asyncRecoveryTimeoutMs: Int64 = 45_000

    private let log = OSLog(subsystem: "local.deskduo.app", category: "GatewayEngine")
    private let actor = DispatchQueue(label: "local.deskduo.app.actor")
    private let coordQueue = DispatchQueue(label: "local.deskduo.app.coord", qos: .userInitiated, attributes: .concurrent)
    private let mediaQueue = DispatchQueue(label: "local.deskduo.app.media", qos: .userInitiated, attributes: .concurrent)
    private let pathMonitorQueue = DispatchQueue(label: "local.deskduo.app.pathmonitor", qos: .utility)

    private let pathMonitor = NWPathMonitor()
    private let secureStore = SecureTokenStore.shared
    private let routeMemory = PhoneRouteMemory()
    private let lanDiscovery = LanDiscovery()
    private let reconnectCoordinator = PhoneReconnectCoordinator()
    private let roamingCoordinator = PhoneRoamingCoordinator()
    private lazy var attemptBinder = PhoneAttemptBinder(coordinator: reconnectCoordinator)
    private let heartbeat = LinkHeartbeat()
    private let retention = ForegroundSocketRetention()
    private let watchGate = SyncWatchGate()

    private lazy var phoneNetwork: PhoneNetworkClient = PhoneNetworkClient(
        currentSession: { [weak self] in
            self?.secureStore.session()
        },
        onAccessNotice: { [weak self] session, notice in
            self?.actor.async {
                guard let self else { return }
                if self.secureStore.session()?.cookie == session.cookie {
                    self.reportAccessRefusalLocked(notice)
                }
            }
        },
        localNetworkAvailable: {
            currentPhoneRouteNetworkKey() != CELLULAR_NETWORK_KEY
        }
    )

    public let mediaTransferRecorder = MediaTransferRecorder()

    // Thread-safe diagnostics storage (UserDefaults + lock).
    private let diagnosticsLock = NSLock()
    private let diagnosticsDefaults = UserDefaults.standard
    private let diagCountsKey = "agentrelay_network_counts_v1"
    private let diagLinkHistoryKey = "agentrelay_link_history_v1"
    private let diagReadFailuresKey = "agentrelay_read_failures_v1"
    private let diagHistoryTimingPrefix = "agentrelay_history_timing_"

    // Thread-safe snapshot state read outside actor queue.
    private let stateLock = NSLock()
    private var _uiForeground = true
    private var _connection = "offline"
    private var _pairingGeneration: Int64 = 0
    private var _lastHttpSuccessAtMs: Int64 = 0
    private var _currentPathUsesWifi = false
    private var _currentPathUsesCellular = false
    private var _currentPathSatisfied = true
    private var _activeHttpWrites: Int = 0
    private var _activeUpgradeGeneration: Int64 = 0

    private func incrementActiveHttpWrites() {
        stateLock.locked { _activeHttpWrites += 1 }
    }

    private func decrementActiveHttpWrites() {
        stateLock.locked { _activeHttpWrites = max(0, _activeHttpWrites - 1) }
    }

    private func activeHttpWriteCount() -> Int {
        stateLock.locked { _activeHttpWrites }
    }

    private func publishUpgradeGeneration(_ generation: Int64) {
        stateLock.locked { _activeUpgradeGeneration = generation }
    }

    private func activeUpgradeGenerationSnapshot() -> Int64 {
        stateLock.locked { _activeUpgradeGeneration }
    }

    private var uiForeground: Bool {
        get { stateLock.locked { _uiForeground } }
        set { stateLock.locked { _uiForeground = newValue } }
    }

    private var pairingGeneration: Int64 {
        get { stateLock.locked { _pairingGeneration } }
        set { stateLock.locked { _pairingGeneration = newValue } }
    }

    private var lastHttpSuccessAtMs: Int64 {
        get { stateLock.locked { _lastHttpSuccessAtMs } }
        set { stateLock.locked { _lastHttpSuccessAtMs = newValue } }
    }

    // Running read tasks cancelled on topology switch.
    private let runningTasksLock = NSLock()
    private var runningReadTasks = Set<URLSessionTask>()

    // Discovered LAN cache.
    private let lanCacheLock = NSLock()
    private var discoveredLanCache: (networkKey: String, urls: [String])?

    // Route refresh dedupe flag.
    private let routeRefreshLock = NSLock()
    private var routeRefreshRunning = false

    // Actor-owned mutable state.
    private weak var foregroundBridge: GatewayForegroundBridge?
    private var connection = "offline"
    private var connectionVersion: Int = 0
    private var foregroundSocketWanted = false
    private var activeSocket: ActiveWebSocket?
    private var connectedRoute: String?
    private var connectedRouteKind: String?
    private var accessNotice: String?
    private var accessNoticeWorkItem: DispatchWorkItem?
    private var disconnectedAtMs: Int64?
    private var connectedAtMs: Int64?
    private var checkedRoutesAtMs: Int64?
    private var lastSocketFrameAtMs: Int64?
    private var lastPingSentAtMs: Int64?
    private weak var lastPingSocket: ActiveWebSocket?
    private var lanEligibleAtMs: Int64 = Int64.max
    private var reconnectCause = "started"
    private var failedRoute: GatewaySession?
    private var backgroundSecurityError: GatewayError?
    private var needsLanPairing = false
    private var defaultNetworkBlocked = false
    private var topology = ""

    private var resumeCheck: ResumeCheckState?
    private var networkDebounceWorkItem: DispatchWorkItem?
    private var routeVerifyWorkItem: DispatchWorkItem?
    private weak var routeVerifySocket: ActiveWebSocket?
    private var routeVerifyScheduleLanUpgrade = false
    private var roamStandbyWorkItem: DispatchWorkItem?
    private var roamStandbyCancelled: (() -> Void)?
    private var roamStandbyRoute: GatewaySession?
    private var roamStandbyGeneration: Int64 = 0
    private var lanUpgradeWorkItem: DispatchWorkItem?
    private let lanUpgradeSlot = LanUpgradeProbeSlot()
    private var probeWorkItem: DispatchWorkItem?
    private var probeGeneration: Int64 = 0
    private var backgroundSinceMs: Int64?
    private var lastReturnAtMs: Int64?
    private var previousBackgroundMs: Int64 = 0
    private var maxProbeLagMs: Int64 = 0

    // Single coalesced route-selection attempt.
    private var connectInFlight: [(GatewaySession?, Error?, PhoneAttemptBinder.BoundAttempt) -> Void]?
    private var connectInFlightAttempt: PhoneAttemptBinder.BoundAttempt?
    private var connectInFlightCancelled: (() -> Void)?

    // Recovery coalescing (1.5s post-completion cooldown).
    private var recoveryInFlight: [(GatewaySession?, Error?) -> Void]?
    private var lastRecoveryCompletedAtMs: Int64 = Int64.min / 2

    private init() {
        topology = computePathSignature()
        startPathMonitor()
    }

    // MARK: - Monotonic & Wall Clocks

    private static func elapsedRealtimeMs() -> Int64 {
        SystemPhoneClock.shared.elapsedRealtime()
    }

    private static func currentTimeMillis() -> Int64 {
        SystemPhoneClock.shared.currentTimeMillis()
    }

    // MARK: - Public Status Queries

    public func currentDisplayedGateway() -> String? {
        guard let session = secureStore.session() else { return nil }
        return displayedGateway(session)
    }

    public func isConnected() -> Bool {
        stateLock.locked { _connection == "connected" }
    }

    // MARK: - Foreground Bridge & App Lifecycle

    public func attachForeground(_ bridge: GatewayForegroundBridge) {
        actor.async { [weak self, weak bridge] in
            guard let self, let bridge else { return }
            self.foregroundBridge = bridge
            if !self.retention.isBackground() {
                self.uiForeground = true
                self.foregroundSocketWanted = true
            }
        }
    }

    public func detachForeground(_ bridge: GatewayForegroundBridge) {
        actor.async { [weak self, weak bridge] in
            guard let self else { return }
            if let bridge, self.foregroundBridge !== bridge { return }
            self.foregroundBridge = nil
            if self.uiForeground {
                self.uiForeground = false
                _ = self.retention.background(now: Self.elapsedRealtimeMs())
            }
            self.parkForegroundLocked()
        }
    }

    public func onAppDidBecomeActive() {
        let resumedAt = Self.elapsedRealtimeMs()
        let backgroundMs = retention.foreground(now: resumedAt)
        uiForeground = true
        let resumeEpoch = retention.epoch()
        recordNetwork("foreground_return")
        actor.async { [weak self] in
            guard let self else { return }
            guard self.retention.isCurrentForeground(expected: resumeEpoch) else { return }
            self.foregroundSocketWanted = true
            self.defaultNetworkBlocked = false
            if backgroundMs > 0 {
                self.lastReturnAtMs = resumedAt
                self.previousBackgroundMs = backgroundMs
            }
            self.backgroundSinceMs = nil
            self.heartbeat.reset()
            self.reconnectCoordinator.onForegroundEntered()
            let now = Self.elapsedRealtimeMs()
            let staleFrame = self.lastSocketFrameAtMs.map { now - $0 > Self.stalePoolMs } ?? false
            if backgroundMs >= Self.stalePoolMs || staleFrame {
                // Only evict idle pools if no live socket is currently active.
                if self.activeSocket == nil {
                    self.phoneNetwork.evictAll()
                }
            }
            if let current = self.activeSocket, self.connection == "connected",
               self.retention.resume(connectedSocket: true, lastFrameAt: self.lastSocketFrameAtMs, now: now) == .ping,
               self.recentPingAgeLocked(current, nowMs: now) == nil {
                if self.sendPingLocked(current, nowMs: now) {
                    self.heartbeat.probed(now: now)
                }
            }
            if self.activeSocket != nil && self.connection == "connected" && self.connectedRouteKind != "lan" {
                self.scheduleLanUpgradeCheckLocked(trigger: "foreground_return")
            }
            self.armProbeTimerLocked()
        }
    }

    public func onAppDidEnterBackground() {
        let pausedAt = Self.elapsedRealtimeMs()
        uiForeground = false
        let epoch = retention.background(now: pausedAt)
        recordNetwork("foreground_departure")
        actor.async { [weak self] in
            guard let self else { return }
            if !self.uiForeground && self.retention.isCurrentBackground(expected: epoch) {
                self.parkForegroundLocked()
            }
        }
    }

    private func parkForegroundLocked() {
        foregroundSocketWanted = false
        reconnectCoordinator.onBackgroundEntered()
        cancelResumeLocked()
        cancelLanUpgradeLocked()
        watchGate.parkPendingSync()
        let now = Self.elapsedRealtimeMs()
        if backgroundSinceMs == nil {
            backgroundSinceMs = now
            maxProbeLagMs = 0
            heartbeat.backgroundEntered(now: now)
        }
        armProbeTimerLocked()
    }

    private func shouldMaintainSocketLocked() -> Bool {
        uiForeground && foregroundSocketWanted
    }

    // MARK: - Network Path Monitoring

    private func startPathMonitor() {
        pathMonitor.pathUpdateHandler = { [weak self] path in
            guard let self else { return }
            let usesWifi = path.usesInterfaceType(.wifi) || path.usesInterfaceType(.wiredEthernet)
            let usesCell = path.usesInterfaceType(.cellular)
            let satisfied = path.status == .satisfied
            self.stateLock.locked {
                self._currentPathUsesWifi = usesWifi
                self._currentPathUsesCellular = usesCell
                self._currentPathSatisfied = satisfied
            }
            self.scheduleRoutesChanged(reason: satisfied ? "network_changed" : "transport_lost")
        }
        pathMonitor.start(queue: pathMonitorQueue)
    }

    private func computePathSignature() -> String {
        let links = currentEngineIPv4Interfaces()
        let addrPart = links
            .map { "\($0.interfaceName):\($0.address)/\($0.prefixLength)" }
            .sorted()
            .joined(separator: ",")
        let (wifi, cell, sat) = stateLock.locked {
            (_currentPathUsesWifi, _currentPathUsesCellular, _currentPathSatisfied)
        }
        let netKey = currentPhoneRouteNetworkKey()
        let vpn = isVpnTransportActive()
        return "\(addrPart):netKey=\(netKey):wifi=\(wifi):cell=\(cell):vpn=\(vpn):sat=\(sat)"
    }

    private func scheduleRoutesChanged(reason: String) {
        actor.async { [weak self] in
            guard let self else { return }
            self.networkDebounceWorkItem?.cancel()
            let item = DispatchWorkItem { [weak self] in
                guard let self else { return }
                let next = self.computePathSignature()
                if next == self.topology { return }
                self.topology = next
                self.onNetworkTopologyChangedLocked(reason: reason)
            }
            self.networkDebounceWorkItem = item
            self.actor.asyncAfter(deadline: .now() + 0.45, execute: item)
        }
    }

    private func isVpnTransportActive() -> Bool {
        currentEngineIPv4Interfaces().contains { $0.isVpn }
    }

    private func hasInFlightProtectedWorkLocked(nowMs: Int64 = GatewayConnectionEngine.elapsedRealtimeMs()) -> Bool {
        activeHttpWriteCount() > 0
            || watchGate.hasPendingReceipts(nowMs: nowMs)
            || resumeCheck != nil
            || watchGate.holdJournal()
    }

    private func cancelRouteVerifyAndStandbyLocked() {
        routeVerifyWorkItem?.cancel()
        routeVerifyWorkItem = nil
        routeVerifySocket = nil
        routeVerifyScheduleLanUpgrade = false
        roamStandbyWorkItem?.cancel()
        roamStandbyWorkItem = nil
        roamStandbyCancelled?()
        roamStandbyCancelled = nil
        roamStandbyRoute = nil
        roamStandbyGeneration += 1
    }

    private func cancelLanUpgradeLocked() {
        lanUpgradeWorkItem?.cancel()
        lanUpgradeWorkItem = nil
        lanUpgradeSlot.cancelAll()
        let gen = roamingCoordinator.invalidateUpgrade()
        publishUpgradeGeneration(gen)
    }

    private func onNetworkTopologyChangedLocked(reason: String) {
        recordNetwork(reason)
        checkedRoutesAtMs = nil
        clearLanCache()
        phoneNetwork.evictAll()
        cancelLanUpgradeLocked()

        let current = activeSocket
        let activeSession = current?.session
        let networkKey = currentPhoneRouteNetworkKey()
        let activeLanOnSubnet = activeSession?.lanRoute.map { isIPv4OnLocalSubnet($0) } == true
        let allowsRemote: Bool
        if let activeSession, activeSession.routeMode != .lanOnly {
            allowsRemote = ((try? phoneCandidates(activeSession)) ?? []).contains(where: { $0.routeKind != .lan })
        } else {
            allowsRemote = false
        }
        let decision = roamingCoordinator.evaluateTopologyChange(
            hasConnectedSocket: current != nil && connection == "connected",
            activeRouteKind: activeSession?.routeKind,
            routeMode: activeSession?.routeMode ?? .auto,
            currentNetworkKey: networkKey,
            isActiveLanOnCurrentSubnet: activeLanOnSubnet,
            reason: reason,
            allowsRemoteFallback: allowsRemote
        )

        switch decision {
        case .tearDownAndReconnect(let tearDownReason):
            tearDownAfterNetworkChangeLocked(reason: tearDownReason, immediateReconnect: false)

        case .immediateCutoffAndReconnect(let cutoffReason):
            recordNetwork("lan_cellular_cutoff")
            cancelAllRunningReads()
            tearDownAfterNetworkChangeLocked(reason: cutoffReason, immediateReconnect: true)

        case .verifyExistingLan(let timeoutMs):
            guard !defaultNetworkBlocked, let current else { return }
            verifyRouteAfterNetworkChangeLocked(
                current,
                budgetMs: timeoutMs,
                standbyDelayMs: nil,
                scheduleLanUpgrade: false
            )
            scheduleAddressRefresh(current.session)
            emitConnectionStateLocked()

        case .verifyRemoteWithParallelStandby(let standbyDelayMs, let maxWaitMs, let scheduleLanUpgradeOnConfirm):
            guard !defaultNetworkBlocked, let current else { return }
            if connectedRouteKind != "lan" {
                lanEligibleAtMs = Self.elapsedRealtimeMs() + PhoneRoamingCoordinator.lanUpgradeSettleMs
            }
            verifyRouteAfterNetworkChangeLocked(
                current,
                budgetMs: maxWaitMs,
                standbyDelayMs: standbyDelayMs,
                scheduleLanUpgrade: scheduleLanUpgradeOnConfirm
            )
            scheduleAddressRefresh(current.session)
            if scheduleLanUpgradeOnConfirm && connectedRouteKind != "lan" {
                scheduleLanUpgradeCheckLocked(trigger: "wifi_topology_entered")
            }
            emitConnectionStateLocked()
        }
    }

    private func verifyRouteAfterNetworkChangeLocked(
        _ current: ActiveWebSocket,
        budgetMs: Int64,
        standbyDelayMs: Int64?,
        scheduleLanUpgrade: Bool
    ) {
        cancelRouteVerifyAndStandbyLocked()
        let routeTag = connectedRouteKind ?? connectedRoute ?? "unknown"
        recordNetwork("\(routeTag)_roam_probe")
        let now = Self.elapsedRealtimeMs()
        if !sendPingLocked(current, nowMs: now) {
            tearDownAfterNetworkChangeLocked(reason: "roam_send_failed", immediateReconnect: true)
            return
        }
        routeVerifySocket = current
        routeVerifyScheduleLanUpgrade = scheduleLanUpgrade
        updateLinkIndicatorLocked()

        roamStandbyGeneration += 1
        let standbyGen = roamStandbyGeneration
        if let standbyDelayMs {
            let standbyItem = DispatchWorkItem { [weak self, weak current] in
                guard let self, let current,
                      self.roamStandbyGeneration == standbyGen,
                      self.routeVerifySocket === current,
                      self.activeSocket === current,
                      self.connection == "connected",
                      !self.defaultNetworkBlocked else { return }
                self.roamStandbyWorkItem = nil
                self.startParallelRoamStandbyProbeLocked(sourceSocket: current, standbyGen: standbyGen)
            }
            roamStandbyWorkItem = standbyItem
            actor.asyncAfter(deadline: .now() + .milliseconds(Int(standbyDelayMs)), execute: standbyItem)
        }

        let verifyStartedAt = now
        func scheduleVerifyExpiry(_ waitMs: Int64) {
            let clamped = max(100, waitMs)
            let work = DispatchWorkItem { [weak self, weak current] in
                guard let self, let current,
                      self.routeVerifySocket === current,
                      self.activeSocket === current,
                      self.connection == "connected" else { return }
                if self.defaultNetworkBlocked {
                    self.cancelRouteVerifyAndStandbyLocked()
                    return
                }
                let elapsed = max(0, Self.elapsedRealtimeMs() - verifyStartedAt)
                let isRemote = current.session.routeKind != .lan
                if isRemote && self.hasInFlightProtectedWorkLocked()
                    && elapsed < PhoneRoamingCoordinator.remoteRoamInflightHardCapMs
                {
                    self.recordNetwork("\(routeTag)_roam_inflight_grace")
                    let remaining = PhoneRoamingCoordinator.remoteRoamInflightHardCapMs - elapsed
                    scheduleVerifyExpiry(min(PhoneRoamingCoordinator.remoteRoamInflightGraceMs, remaining))
                    return
                }
                let verifiedStandby = self.roamStandbyRoute
                self.cancelRouteVerifyAndStandbyLocked()
                self.recordNetwork("\(routeTag)_roam_timeout")
                let latest = self.secureStore.session()
                let revalidated = verifiedStandby.flatMap {
                    revalidateStandbyCandidate(
                        latest: latest,
                        verified: $0,
                        currentNetworkKey: currentPhoneRouteNetworkKey()
                    )
                }
                if let revalidated {
                    self.commitVerifiedRoamStandbyLocked(revalidated, cause: "roam_timeout_standby")
                } else {
                    self.tearDownAfterNetworkChangeLocked(reason: "roam_timeout", immediateReconnect: true)
                }
            }
            routeVerifyWorkItem = work
            actor.asyncAfter(deadline: .now() + .milliseconds(Int(clamped)), execute: work)
        }
        scheduleVerifyExpiry(budgetMs)
    }

    private func startParallelRoamStandbyProbeLocked(sourceSocket: ActiveWebSocket, standbyGen: Int64) {
        guard let saved = secureStore.session() else { return }
        let generation = pairingGeneration
        roamingCoordinator.recordStandbyProbeStarted()
        recordNetwork("remote_roam_standby_start")
        var stable = saved
        stable.identityOrigin = displayedGateway(saved)
        let cancelLock = NSLock()
        var cancelled = false
        var activeProbe: PhoneRouteProbe?
        roamStandbyCancelled = {
            let probeToCancel: PhoneRouteProbe? = cancelLock.locked {
                cancelled = true
                return activeProbe
            }
            probeToCancel?.cancel()
        }

        coordQueue.async { [weak self, weak sourceSocket] in
            guard let self else { return }
            let candidate: GatewaySession? = try? self.chooseRouteBlocking(stable, avoid: nil, remember: false) { route, probe in
                let shouldCancel = cancelLock.locked { () -> Bool in
                    activeProbe = probe
                    return cancelled
                }
                if shouldCancel {
                    probe.cancel()
                    throw URLError(.cancelled)
                }
                return try self.isAuthenticatedBlocking(route, timeoutSeconds: 2.5, probe: probe)
            }
            self.actor.async { [weak self, weak sourceSocket] in
                guard let self, let sourceSocket,
                      self.roamStandbyGeneration == standbyGen,
                      self.pairingGeneration == generation,
                      self.routeVerifySocket === sourceSocket,
                      self.activeSocket === sourceSocket,
                      self.connection == "connected" else { return }
                self.roamStandbyCancelled = nil
                guard let candidate else { return }
                self.roamStandbyRoute = candidate
                if !self.hasInFlightProtectedWorkLocked() {
                    self.recordNetwork("remote_roam_standby_cutover")
                    self.commitVerifiedRoamStandbyLocked(candidate, cause: "remote_roam_standby")
                }
            }
        }
    }

    private func commitVerifiedRoamStandbyLocked(_ verified: GatewaySession, cause: String) {
        let networkKey = currentPhoneRouteNetworkKey()
        let latest = secureStore.session()
        guard let updated = revalidateStandbyCandidate(
            latest: latest,
            verified: verified,
            currentNetworkKey: networkKey
        ) else {
            recordNetwork("standby_revalidation_rejected", detail: cause)
            tearDownAfterNetworkChangeLocked(reason: cause, immediateReconnect: true)
            return
        }
        cancelRouteVerifyAndStandbyLocked()
        cancelLanUpgradeLocked()
        cancelConnectInFlightLocked(error: URLError(.networkConnectionLost))
        failedRoute = nil
        secureStore.saveSession(updated)
        routeMemory.remember(networkKey: networkKey, routeKey: phoneRouteKey(updated))
        watchGate.park()
        reconnectCause = cause
        stopSocketLocked(reason: cause)
        var managedSwitch = false
        if shouldMaintainSocketLocked() && !defaultNetworkBlocked {
            let attempt = attemptBinder.captureAttempt()
            startSocketLocked(updated, directFallback: true, attempt: attempt)
            managedSwitch = true
        }
        emitConnectionStateLocked(buildStateLocked(updated))
        emitRouteChanged([
            "interrupted": true,
            "reason": cause,
            "reselect": !managedSwitch,
            "managedSwitch": managedSwitch,
            "connectionVersion": connectionVersion,
        ])
    }

    private func tearDownAfterNetworkChangeLocked(reason: String = "network_changed", immediateReconnect: Bool = false) {
        cancelRouteVerifyAndStandbyLocked()
        cancelLanUpgradeLocked()
        reconnectCause = reason
        cancelConnectInFlightLocked(error: URLError(.networkConnectionLost))
        failedRoute = nil
        lanEligibleAtMs = Int64.max
        if activeSocket != nil { watchGate.park() }
        stopSocketLocked(reason: reason)
        _ = reconnectCoordinator.onNetworkChanged()
        var managedReconnectStarted = false
        if immediateReconnect && shouldMaintainSocketLocked() && !defaultNetworkBlocked && backgroundSecurityError == nil {
            managedReconnectStarted = true
            connectGatewayAsyncLocked(force: false) { [weak self] _, _, _ in
                guard let self else { return }
                if self.activeSocket == nil { self.emitConnectionStateLocked() }
            }
        }
        cancelAllRunningReads()
        emitConnectionStateLocked()
        emitRouteChanged([
            "interrupted": true,
            "reason": reason,
            "reselect": !managedReconnectStarted,
            "managedSwitch": managedReconnectStarted,
            "connectionVersion": connectionVersion,
        ])
    }

    private func probeKind(_ session: GatewaySession) -> String {
        switch session.routeKind {
        case .relay: return "relay"
        case .lan: return "lan"
        case .tailscale: return session.useFallback ? "tailnet_ip" : "tailnet_dns"
        }
    }

    // MARK: - Pairing

    public func pair(call: CAPPluginCall) {
        let raw = call.getString("qr") ?? ""
        let routes: GatewaySession
        let code: String
        do {
            guard raw.count <= 4096,
                  let data = raw.trimmingCharacters(in: .whitespacesAndNewlines).data(using: .utf8),
                  let pairing = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
                throw invalidPairingError()
            }
            let name = ((pairing["name"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let parsedCode = (pairing["code"] as? String) ?? ""
            guard strictJSONInt64(pairing["v"]) == 1,
                  !name.isEmpty, name.count <= 100,
                  matchesFullRegex(parsedCode, pattern: "^[A-Za-z0-9_-]{32}$") else {
                throw invalidPairingError()
            }
            code = parsedCode
            var parsedRoutes = try readPhoneRoutes(pairing, saved: nil, name: name, allowLoopback: false)
            if let fp = parsedRoutes.fingerprint {
                parsedRoutes.routeMode = secureStore.routeModeFor(fingerprint: fp)
            }
            routes = parsedRoutes
        } catch {
            rejectGatewayError(call, error)
            return
        }

        let generation = pairingGeneration
        coordQueue.async { [weak self] in
            guard let self else { return }
            let redeemed: GatewaySession
            do {
                guard let route = try self.chooseRouteBlocking(routes, avoid: nil, remember: false, check: { candidate, probe in
                    try self.probeHealthBlocking(candidate, probe: probe)
                }) else {
                    throw URLError(.cannotConnectToHost)
                }
                guard generation == self.pairingGeneration else {
                    throw GatewayError("OFFLINE", "连接设置已更新，请重试。")
                }
                redeemed = try self.redeemBlocking(route: route, code: code)
            } catch {
                self.rejectGatewayError(call, error)
                return
            }

            self.actor.async { [weak self] in
                guard let self else { return }
                guard generation == self.pairingGeneration else {
                    call.reject("连接设置已更新，请重试。", "OFFLINE")
                    return
                }
                self.backgroundSecurityError = nil
                self.reconnectCoordinator.resetForNewPairing()
                self.roamingCoordinator.resetForPairingChange()
                self.publishUpgradeGeneration(self.roamingCoordinator.upgradeGeneration)
                self.watchGate.resetPairing()
                self.resetRecoveryCoalescerLocked()
                self.cancelConnectInFlightLocked(error: nil)
                self.pairingGeneration += 1
                self.routeMemory.clear()
                self.clearLanCache()
                self.stopSocketLocked()
                self.phoneNetwork.evictAll()
                let savedSession = self.secureStore.savePairedSession(redeemed)
                self.clearAccessRefusalLocked()
                self.routeMemory.remember(networkKey: currentPhoneRouteNetworkKey(), routeKey: phoneRouteKey(savedSession))
                self.topology = self.computePathSignature()
                self.checkedRoutesAtMs = Self.elapsedRealtimeMs()
                self.needsLanPairing = false
                if self.uiForeground {
                    self.foregroundSocketWanted = true
                    self.startSocketLocked(savedSession)
                }
                call.resolve(self.buildStateLocked(savedSession))
            }
        }
    }

    private func probeHealthBlocking(_ candidate: GatewaySession, probe: PhoneRouteProbe? = nil) throws -> Bool {
        let timeout: TimeInterval = candidate.routeKind == .lan ? 1.5 : 15.0
        let prepared = try phoneNetwork.prepare(
            session: candidate,
            path: "health",
            queryItems: nil,
            schemeOverride: nil,
            timeoutSeconds: timeout,
            pairing: candidate.routeKind == .relay ? true : nil,
            policyOnly: false
        )
        defer { prepared.invalidate() }
        var request = URLRequest(url: prepared.url)
        request.httpMethod = "GET"
        request.setValue(AGENTRELAY_IOS_USER_AGENT, forHTTPHeaderField: "User-Agent")
        let (data, http) = try performSyncRequest(prepared: prepared, request: request, timeout: timeout + 2, probe: probe)
        guard (200...299).contains(http.statusCode),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              strictJSONBool(obj["ok"]) == true else {
            throw URLError(.badServerResponse)
        }
        return true
    }

    private func redeemBlocking(route: GatewaySession, code: String) throws -> GatewaySession {
        let prepared = try phoneNetwork.prepare(
            session: route,
            path: "api/app/pair",
            queryItems: nil,
            schemeOverride: nil,
            timeoutSeconds: 20.0,
            pairing: route.routeKind == .relay ? true : nil,
            policyOnly: false
        )
        defer { prepared.invalidate() }
        var request = URLRequest(url: prepared.url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(secureStore.installId(), forHTTPHeaderField: "X-DeskDuo-Install")
        request.setValue(AGENTRELAY_IOS_USER_AGENT, forHTTPHeaderField: "User-Agent")
        // Body strictly 1 key: {"code":"..."} — NEVER send an Origin header.
        request.httpBody = try JSONSerialization.data(withJSONObject: ["code": code])

        let (data, http) = try performSyncRequest(prepared: prepared, request: request, timeout: 22.0)
        guard (200...299).contains(http.statusCode) else {
            switch http.statusCode {
            case 410:
                throw GatewayError("PAIR_USED", "二维码已使用或过期，请在电脑上生成一个新的。")
            case 429:
                throw GatewayError("RATE_LIMIT", "尝试次数过多，请稍后再试。")
            default:
                throw invalidPairingError()
            }
        }
        let cookie = try parseStrictSessionCookie(response: http, route: route)
        var upgraded = try applyRedeemedRelays(route: route, bodyData: data)
        upgraded.cookie = cookie
        upgraded.issuedAt = Self.currentTimeMillis()
        return upgraded
    }

    /// Parses `Set-Cookie: codex_remote_session=...` strictly validating `Secure`, `HttpOnly`,
    /// `Path=/`, HTTPS transport (or RelayTunnel inner TLS), no Domain override, and non-expired lifetime.
    private func parseStrictSessionCookie(response: HTTPURLResponse, route: GatewaySession) throws -> String {
        let secureTransport = route.routeKind == .relay || response.url?.scheme?.lowercased() == "https"
        guard secureTransport else {
            throw GatewayError("COOKIE_MISSING", "网关没有返回安全的会话 Cookie。")
        }

        var rawSetCookies: [String] = []
        for (rawKey, rawVal) in response.allHeaderFields {
            guard let keyStr = rawKey as? String, keyStr.lowercased() == "set-cookie",
                  let valStr = rawVal as? String else { continue }
            rawSetCookies.append(contentsOf: splitSetCookieHeader(valStr))
        }

        var matchedCookies: [String] = []
        for cookieLine in rawSetCookies {
            let parts = cookieLine.split(separator: ";").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            guard let first = parts.first,
                  let eqIdx = first.firstIndex(of: "=") else { continue }
            let name = String(first[..<eqIdx]).trimmingCharacters(in: .whitespaces)
            let value = String(first[first.index(after: eqIdx)...]).trimmingCharacters(in: .whitespaces)
            guard name == "codex_remote_session", !value.isEmpty else { continue }

            var hasSecure = false
            var hasHttpOnly = false
            var pathValue: String?
            var hasDomainAttr = false
            var isExpired = false

            for attr in parts.dropFirst() {
                let lower = attr.lowercased()
                if lower == "secure" {
                    hasSecure = true
                } else if lower == "httponly" {
                    hasHttpOnly = true
                } else if let eq = attr.firstIndex(of: "=") {
                    let attrName = attr[..<eq].trimmingCharacters(in: .whitespaces).lowercased()
                    let attrVal = attr[attr.index(after: eq)...].trimmingCharacters(in: .whitespaces)
                    switch attrName {
                    case "path":
                        pathValue = attrVal
                    case "domain":
                        if !attrVal.isEmpty { hasDomainAttr = true }
                    case "max-age":
                        if let seconds = Int64(attrVal), seconds <= 0 { isExpired = true }
                    case "expires":
                        if let date = Self.parseHttpDate(attrVal), date <= Date() { isExpired = true }
                    default:
                        break
                    }
                }
            }

            if hasSecure && hasHttpOnly && !hasDomainAttr && pathValue == "/" && !isExpired {
                matchedCookies.append("\(name)=\(value)")
            }
        }

        guard matchedCookies.count == 1, let cookie = matchedCookies.first else {
            throw GatewayError("COOKIE_MISSING", "网关没有返回可用的会话，请检查电脑端版本。")
        }
        return cookie
    }

    private func splitSetCookieHeader(_ combined: String) -> [String] {
        var result: [String] = []
        var current = ""
        let chars = Array(combined)
        var i = 0
        while i < chars.count {
            let ch = chars[i]
            if ch == "," {
                let rest = String(chars[(i + 1)...]).trimmingCharacters(in: .whitespaces)
                let nextChunk = rest.split(separator: ";", maxSplits: 1).first.map(String.init) ?? ""
                let beforeComma = nextChunk.split(separator: ",", maxSplits: 1).first.map(String.init) ?? ""
                if beforeComma.contains("=") {
                    result.append(current)
                    current = ""
                    i += 1
                    continue
                }
            }
            current.append(ch)
            i += 1
        }
        if !current.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            result.append(current)
        }
        return result
    }

    private static func parseHttpDate(_ value: String) -> Date? {
        let formats = [
            "EEE, dd MMM yyyy HH:mm:ss zzz",
            "EEEE, dd-MMM-yy HH:mm:ss zzz",
            "EEE MMM d HH:mm:ss yyyy",
        ]
        for fmt in formats {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = TimeZone(secondsFromGMT: 0)
            formatter.dateFormat = fmt
            if let d = formatter.date(from: value) { return d }
        }
        return nil
    }

    // MARK: - Restore, Connect, Resume, Disconnect, Forget, Route Settings

    public func restorePairing(call: CAPPluginCall) {
        actor.async { [weak self] in
            guard let self else { return }
            let session = self.secureStore.session()
            let recovery = self.secureStore.recoveryReason()
            if session == nil && recovery != nil {
                self.forgetSessionLocked(forgetPairing: false)
            }
            if let session {
                do {
                    try requireSecurePhoneSession(session)
                } catch is PairingUpgradeRequiredError {
                    var payload = self.buildStateLocked(nil)
                    payload["recoveryReason"] = "PAIRING_UPGRADE_REQUIRED"
                    call.resolve(payload)
                    return
                } catch {
                    self.rejectGatewayError(call, error)
                    return
                }
            }
            var payload = self.buildStateLocked(session)
            if let recovery {
                payload["recoveryReason"] = recovery
            }
            call.resolve(payload)
        }
    }

    public func connect(call: CAPPluginCall) {
        let reselect = call.getBool("reselect") ?? false
        actor.async { [weak self] in
            guard let self else { return }
            if reselect {
                self.backgroundSecurityError = nil
                self.reconnectCoordinator.clearSecurityBlock()
            }
            if let secError = self.backgroundSecurityError {
                call.reject(secError.message, secError.kind)
                return
            }
            self.foregroundSocketWanted = true
            self.connectGatewayAsyncLocked(force: reselect) { [weak self] session, error, _ in
                guard let self else { return }
                self.resolveSessionCallLocked(call, session: session, error: error)
            }
        }
    }

    public func resumeConnection(call: CAPPluginCall) {
        actor.async { [weak self] in
            guard let self else { return }
            self.cancelResumeLocked()
            let started = Self.elapsedRealtimeMs()
            let epoch = self.retention.epoch()
            guard self.uiForeground && self.retention.isCurrentForeground(expected: epoch) else {
                call.reject("应用已切到后台。", "OFFLINE")
                return
            }
            if let secError = self.backgroundSecurityError {
                call.reject(secError.message, secError.kind)
                return
            }
            self.foregroundSocketWanted = true
            if self.activeSocket != nil && self.connection == "connecting" {
                self.resolveSessionCallLocked(call, session: self.secureStore.session(), error: nil)
                return
            }
            let current = self.activeSocket
            switch self.retention.resume(
                connectedSocket: current != nil && self.connection == "connected",
                lastFrameAt: self.lastSocketFrameAtMs,
                now: started
            ) {
            case .reuse:
                self.resumeReusedLocked(call: call, startedMs: started)
            case .reselect:
                self.reselectAfterResumeLocked(call: call, epoch: epoch, startedMs: started)
            case .ping:
                guard let current else {
                    self.reselectAfterResumeLocked(call: call, epoch: epoch, startedMs: started)
                    return
                }
                let awaiting = ResumeCheckState(call: call, socket: current, epoch: epoch, startedAtMs: started)
                self.resumeCheck = awaiting
                let pingAge = self.recentPingAgeLocked(current, nowMs: started)
                let sentOrInFlight = pingAge != nil || self.sendPingLocked(current, nowMs: started)
                if !sentOrInFlight {
                    self.resumeCheck = nil
                    self.reselectAfterResumeLocked(call: call, epoch: epoch, startedMs: started)
                } else {
                    let tailnet = current.session.lanRoute == nil
                    let timeoutMs = ForegroundSocketRetention.resumeBudget(tailnet: tailnet, pingAgeMs: pingAge)
                    self.updateLinkIndicatorLocked()
                    let retryItem = DispatchWorkItem { [weak self, weak awaiting, weak current] in
                        guard let self, let awaiting, let current,
                              self.resumeCheck === awaiting,
                              self.activeSocket === current,
                              self.uiForeground,
                              self.retention.isCurrentForeground(expected: epoch),
                              !self.defaultNetworkBlocked else { return }
                        _ = self.sendPingLocked(current, nowMs: Self.elapsedRealtimeMs())
                    }
                    awaiting.retry = retryItem
                    self.actor.asyncAfter(deadline: .now() + .milliseconds(Int(timeoutMs / 2)), execute: retryItem)

                    let timeoutItem = DispatchWorkItem { [weak self, weak awaiting] in
                        guard let self, let awaiting, self.resumeCheck === awaiting else { return }
                        awaiting.cancelTimers()
                        self.resumeCheck = nil
                        self.reselectAfterResumeLocked(call: awaiting.call, epoch: epoch, startedMs: started)
                    }
                    awaiting.timer = timeoutItem
                    self.actor.asyncAfter(deadline: .now() + .milliseconds(Int(timeoutMs)), execute: timeoutItem)
                }
            }
        }
    }

    private func resumeReusedLocked(call: CAPPluginCall, startedMs: Int64) {
        let session = secureStore.session()
        if let session, checkedRoutesAtMs == nil || (startedMs - checkedRoutesAtMs!) >= 45_000 {
            scheduleAddressRefresh(session)
        }
        recordNetwork("resume_reuse \(connectedRoute ?? "unknown")", elapsedMs: Self.elapsedRealtimeMs() - startedMs)
        call.resolve(buildStateLocked(session))
    }

    private func reselectAfterResumeLocked(call: CAPPluginCall, epoch: Int64, startedMs: Int64) {
        guard uiForeground && retention.isCurrentForeground(expected: epoch) else {
            call.reject("应用已切到后台。", "OFFLINE")
            return
        }
        recordNetwork("resume_reselect \(connectedRoute ?? "unknown")", elapsedMs: Self.elapsedRealtimeMs() - startedMs)
        if activeSocket != nil {
            stopSocketLocked(reason: "resume_reselect")
            emitConnectionStateLocked()
        }
        reconnectCause = "resume_reselect"
        connectGatewayAsyncLocked(force: false, attemptStartedMs: startedMs) { [weak self] session, error, _ in
            guard let self else { return }
            self.resolveSessionCallLocked(call, session: session, error: error)
        }
    }

    private func cancelResumeLocked() {
        guard let check = resumeCheck else { return }
        resumeCheck = nil
        check.cancelTimers()
        updateLinkIndicatorLocked()
        check.call.reject("连接正在恢复。", "OFFLINE")
    }

    public func disconnect(call: CAPPluginCall) {
        let backgroundOnly = call.getBool("backgroundOnly") ?? false
        actor.async { [weak self] in
            guard let self else { return }
            if backgroundOnly && !self.retention.shouldRelease(bridgeAttached: self.foregroundBridge != nil, serviceActive: false) {
                call.resolve(self.buildStateLocked(self.secureStore.session()))
                return
            }
            self.foregroundSocketWanted = false
            self.stopSocketLocked(reason: "background")
            let next = self.buildStateLocked(self.secureStore.session())
            self.emitConnectionStateLocked(next)
            call.resolve(next)
        }
    }

    public func setVisibleThread(call: CAPPluginCall) {
        let provider = call.getString("provider") ?? "codex"
        let gateway = call.getString("gateway")
        if let gateway {
            let active = secureStore.session()
            if active == nil || displayedGateway(active!) != gateway {
                call.resolve()
                return
            }
        }
        let sanitized = sanitizeVisibleThreadId(provider: provider, threadId: call.getString("threadId"))
        BackgroundNotificationsManager.shared.setVisibleConversation(provider: provider, threadId: sanitized)
        call.resolve()
    }

    public func forget(call: CAPPluginCall) {
        coordQueue.async { [weak self] in
            guard let self else { return }
            if let session = self.secureStore.session(),
               let prepared = try? self.phoneNetwork.prepare(
                session: session,
                path: "api/auth/logout",
                queryItems: nil,
                schemeOverride: nil,
                timeoutSeconds: 6.0,
                pairing: nil,
                policyOnly: false
               ) {
                var req = URLRequest(url: prepared.url)
                req.httpMethod = "POST"
                req.setValue(session.cookie, forHTTPHeaderField: "Cookie")
                req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                req.setValue(AGENTRELAY_IOS_USER_AGENT, forHTTPHeaderField: "User-Agent")
                req.httpBody = Data("{}".utf8)
                _ = try? self.performSyncRequest(prepared: prepared, request: req, timeout: 6.0)
                prepared.invalidate()
            }
            self.actor.async { [weak self] in
                guard let self else { return }
                self.forgetSessionLocked(forgetPairing: true)
                call.resolve(self.buildStateLocked(nil))
            }
        }
    }

    public func setRouteMode(call: CAPPluginCall) {
        actor.async { [weak self] in
            guard let self else { return }
            do {
                guard let mode = PhoneRouteMode.parse(call.getString("mode")) else {
                    throw GatewayError("INVALID_ROUTE_MODE", "请选择有效的连接方式。")
                }
                guard let session = self.secureStore.session() else {
                    throw GatewayError("SESSION_EXPIRED", "请先配对电脑。")
                }
                try requireSecurePhoneSession(session)
                guard call.getString("origin") == displayedGateway(session) else {
                    throw GatewayError("OFFLINE", "配对已更新，请重新选择。")
                }
                var updated = session
                updated.routeMode = mode
                if updated != session {
                    self.secureStore.saveSession(updated)
                    self.reselectForNewPolicyLocked()
                }
                call.resolve(self.buildStateLocked(updated))
            } catch {
                self.rejectGatewayError(call, error)
            }
        }
    }

    private func reselectForNewPolicyLocked() {
        pairingGeneration += 1
        roamingCoordinator.onManualReconnect()
        publishUpgradeGeneration(roamingCoordinator.upgradeGeneration)
        resetRecoveryCoalescerLocked()
        routeMemory.clear()
        checkedRoutesAtMs = nil
        clearLanCache()
        lastHttpSuccessAtMs = 0
        cancelAllRunningReads()
        phoneNetwork.evictAll()
        tearDownAfterNetworkChangeLocked(reason: "route_policy", immediateReconnect: false)
    }

    public func probeLanAddress(call: CAPPluginCall) {
        let rawIp = call.getString("ip") ?? ""
        let port: Int
        if let rawOptions = call.options as? [String: Any], hasNonNullKey(rawOptions, "port") {
            port = call.getInt("port") ?? -1
        } else {
            port = 4547
        }
        guard let lanOrigin = normalizeManualLanOrigin(rawIp, port: port),
              URL(string: lanOrigin) != nil else {
            call.reject("请输入有效的局域网 IPv4 地址。", "INVALID_IP")
            return
        }

        let session: GatewaySession
        do {
            guard let existing = secureStore.session() else {
                throw GatewayError("SESSION_EXPIRED", "会话已失效，请重新扫码配对。")
            }
            try requireSecurePhoneSession(existing)
            guard existing.allowsRoute(.lan) else {
                throw GatewayError("ROUTE_DISABLED", "当前设置不允许局域网连接。")
            }
            if currentPhoneRouteNetworkKey() == CELLULAR_NETWORK_KEY {
                throw GatewayError("OFFLINE", "请先连接电脑所在的局域网。")
            }
            session = existing
        } catch {
            rejectGatewayError(call, error)
            return
        }

        let generation = pairingGeneration
        let started = Self.elapsedRealtimeMs()
        var candidate = session
        candidate.identityOrigin = displayedGateway(session)
        candidate.lanRoute = lanOrigin
        candidate.relayRoute = nil
        candidate.lanUrls = Array(([lanOrigin] + session.lanUrls).reduce(into: [String]()) { acc, url in
            if !acc.contains(url) { acc.append(url) }
        }.prefix(12))

        coordQueue.async { [weak self] in
            guard let self else { return }
            let authenticated: Bool
            do {
                authenticated = try self.isAuthenticatedBlocking(candidate, timeoutSeconds: 3.0)
            } catch {
                if isPinMismatchError(error) {
                    self.recordNetwork("manual_lan_probe_fail pin", elapsedMs: Self.elapsedRealtimeMs() - started)
                    call.reject("该地址的电脑证书指纹与已配对电脑不符，连接已拒绝。", "LAN_PIN_MISMATCH")
                } else if error is URLError {
                    self.recordNetwork("manual_lan_probe_fail \(self.failureReason(error))", elapsedMs: Self.elapsedRealtimeMs() - started)
                    call.reject("无法连接该局域网地址，请确认电脑 AgentRelay 已启动且在同一网络。", "OFFLINE")
                } else {
                    self.rejectGatewayError(call, error)
                }
                return
            }

            guard authenticated else {
                self.recordNetwork("manual_lan_probe_fail rejected", elapsedMs: Self.elapsedRealtimeMs() - started)
                call.reject("该电脑已拒绝当前登录状态，请重新扫码配对。", "SESSION_EXPIRED")
                return
            }

            self.recordNetwork("manual_lan_probe_ok", elapsedMs: Self.elapsedRealtimeMs() - started)
            let refreshed = self.fetchAddressesBlocking(candidate)

            self.actor.async { [weak self] in
                guard let self else { return }
                guard self.pairingGeneration == generation else {
                    call.reject("配对已更新，请重试。", "OFFLINE")
                    return
                }
                guard let latest = self.secureStore.session(), latest.cookie == session.cookie else {
                    call.reject("会话已失效，请重新扫码配对。", "SESSION_EXPIRED")
                    return
                }
                let mergedLanUrls = Array(([lanOrigin] + refreshed.session.lanUrls + latest.lanUrls).reduce(into: [String]()) { acc, url in
                    if !acc.contains(url) { acc.append(url) }
                }.prefix(12))

                var updated = latest
                updated.identityOrigin = displayedGateway(latest)
                updated.tailnetOrigin = refreshed.session.tailnetOrigin
                updated.fallbackIp = refreshed.session.fallbackIp
                updated.useFallback = (refreshed.session.tailnetOrigin != latest.tailnetOrigin || refreshed.session.fallbackIp == nil)
                    ? refreshed.session.useFallback
                    : latest.useFallback
                updated.lanUrls = mergedLanUrls
                updated.lanRoute = lanOrigin
                updated.routePolicy = refreshed.session.routePolicy
                updated.relays = refreshed.session.relays
                updated.knownRelays = refreshed.session.knownRelays
                updated.relayRoute = nil

                if !updated.allowsRoute(.lan) {
                    self.secureStore.saveSession(updated)
                    self.reselectForNewPolicyLocked()
                    call.reject("电脑已关闭局域网连接，请调整连接方式。", "ROUTE_DISABLED")
                    return
                }

                self.backgroundSecurityError = nil
                self.reconnectCoordinator.clearSecurityBlock()
                self.failedRoute = nil
                if refreshed.succeeded {
                    self.checkedRoutesAtMs = Self.elapsedRealtimeMs()
                    if let needs = refreshed.needsLanPairing { self.needsLanPairing = needs }
                }

                let pendingCallbacks = self.connectInFlight
                self.connectInFlight = nil
                self.connectInFlightAttempt = nil
                self.connectInFlightCancelled?()
                self.connectInFlightCancelled = nil

                if self.uiForeground { self.foregroundSocketWanted = true }
                self.secureStore.saveSession(updated)
                self.routeMemory.remember(networkKey: currentPhoneRouteNetworkKey(), routeKey: phoneRouteKey(updated))
                self.reconnectCause = "manual_lan_probe"
                if self.activeSocket != nil {
                    self.stopSocketLocked(reason: self.reconnectCause)
                    self.emitConnectionStateLocked(self.buildStateLocked(updated))
                }
                let manualAttempt = self.attemptBinder.captureAttempt()
                self.startSocketLocked(updated, attemptStartedMs: started, attempt: manualAttempt)
                let nextState = self.buildStateLocked(updated)
                self.emitConnectionStateLocked(nextState)
                pendingCallbacks?.forEach { $0(updated, nil, manualAttempt) }
                call.resolve(nextState)
            }
        }
    }

    // MARK: - Non-Blocking Route Selection & Recovery

    private func connectGatewayAsyncLocked(
        force: Bool,
        attemptStartedMs: Int64 = GatewayConnectionEngine.elapsedRealtimeMs(),
        allowPolicyRecovery: Bool = true,
        onComplete: @escaping (GatewaySession?, Error?, PhoneAttemptBinder.BoundAttempt) -> Void
    ) {
        let initialAttempt = connectInFlightAttempt ?? attemptBinder.captureAttempt()
        if let secError = backgroundSecurityError {
            onComplete(nil, secError, initialAttempt)
            return
        }
        guard let saved = secureStore.session() else {
            onComplete(nil, nil, initialAttempt)
            return
        }
        do {
            try requireSecurePhoneSession(saved)
        } catch {
            onComplete(nil, error, initialAttempt)
            return
        }

        if let current = activeSocket {
            if !force || connection == "connecting" {
                onComplete(saved, nil, current.attempt)
                return
            }
            reconnectCause = "manual_reconnect"
            stopSocketLocked(reason: reconnectCause)
            emitConnectionStateLocked(buildStateLocked(saved))
        }

        if connectInFlight != nil {
            connectInFlight?.append(onComplete)
            return
        }

        let attempt = attemptBinder.captureAttempt()
        var stable = saved
        stable.identityOrigin = displayedGateway(saved)
        if force {
            roamingCoordinator.onManualReconnect()
            publishUpgradeGeneration(roamingCoordinator.upgradeGeneration)
            checkedRoutesAtMs = nil
            clearLanCache()
        }

        let networkKey = currentPhoneRouteNetworkKey()
        let cellular = networkKey == CELLULAR_NETWORK_KEY
        let vpnActive = isVpnTransportActive()
        if (!force || cellular) && (failedRoute == nil || (force && cellular))
            && (Self.currentTimeMillis() - stable.issuedAt) < Self.dayMs {
            let preferred = routeMemory.remembered(networkKey)
            let candidates = (try? phoneCandidates(stable)) ?? []
            let ordered = orderPhoneRoutes(
                candidates: candidates,
                remembered: preferred,
                preferredLan: stable.lanRoute,
                avoid: failedRoute,
                onCellular: cellular,
                vpnActive: vpnActive
            ) { isIPv4OnLocalSubnet($0) }
            let direct = selectDirectRouteShortcut(
                ordered: ordered,
                networkKey: networkKey,
                remembered: preferred,
                vpnActive: vpnActive
            ) { isIPv4OnLocalSubnet($0) }
            if let direct {
                recordNetwork("route_direct \(phoneRouteDisplayName(direct))", detail: probeKind(direct))
                if direct != saved {
                    secureStore.saveSession(direct)
                }
                if activeSocket == nil && shouldMaintainSocketLocked() {
                    startSocketLocked(direct, attemptStartedMs: attemptStartedMs, directFallback: true, attempt: attempt)
                }
                onComplete(direct, nil, attempt)
                return
            }
        }

        connectInFlight = [onComplete]
        connectInFlightAttempt = attempt
        let generation = pairingGeneration
        let avoid = failedRoute
        let cancelFlagLock = NSLock()
        var isCancelled = false
        connectInFlightCancelled = {
            cancelFlagLock.locked { isCancelled = true }
        }

        coordQueue.async { [weak self] in
            guard let self else { return }
            var selected: GatewaySession?
            var failure: Error?
            var recoveredPolicy: GatewaySession?

            do {
                selected = try self.chooseRouteBlocking(stable, avoid: avoid, remember: true) { candidate, probe in
                    try self.isAuthenticatedBlocking(candidate, probe: probe)
                }
                if let route = selected, (Self.currentTimeMillis() - route.issuedAt) >= Self.dayMs {
                    selected = try self.renewBlocking(route)
                }
            } catch {
                failure = error
                let cancelledNow = cancelFlagLock.locked { isCancelled }
                let canRecover = allowPolicyRecovery
                    && !isPinMismatchError(error)
                    && (error is URLError || (error as? GatewayError)?.kind == "RELAY_AUTH_FAILED")
                    && !cancelledNow
                    && self.pairingGeneration == generation
                if canRecover {
                    do {
                        recoveredPolicy = try self.recoverListenerPolicyBlocking(stable, generation: generation)
                    } catch {
                        if isPinMismatchError(error) { failure = error }
                    }
                }
            }

            self.actor.async { [weak self] in
                guard let self else { return }
                guard let callbacks = self.connectInFlight, self.connectInFlightAttempt?.generation == attempt.generation else {
                    return
                }
                self.connectInFlight = nil
                self.connectInFlightAttempt = nil
                self.connectInFlightCancelled = nil

                let cancelledNow = cancelFlagLock.locked { isCancelled }
                if cancelledNow || self.pairingGeneration != generation || !attempt.isCurrent() {
                    callbacks.forEach { $0(nil, nil, attempt) }
                    return
                }

                if let update = recoveredPolicy, self.secureStore.session() == saved {
                    self.secureStore.saveSession(update)
                    self.failedRoute = nil
                    self.emitConnectionStateLocked(self.buildStateLocked(update))
                    self.connectGatewayAsyncLocked(
                        force: true,
                        attemptStartedMs: attemptStartedMs,
                        allowPolicyRecovery: false
                    ) { next, err, nextAttempt in
                        callbacks.forEach { $0(next, err, nextAttempt) }
                    }
                    return
                }

                if let failure {
                    callbacks.forEach { $0(nil, failure, attempt) }
                    return
                }

                guard let resolved = selected else {
                    let hadUsable = ((try? phoneCandidates(stable)) ?? []).isEmpty == false
                    if !hadUsable {
                        let noRouteErr = GatewayError(
                            "NO_AVAILABLE_ROUTE",
                            "已配对，暂无可用线路，请更新连接地址或重新扫码。"
                        )
                        callbacks.forEach { $0(nil, noRouteErr, attempt) }
                        return
                    }
                    self.forgetSessionLocked(forgetPairing: false)
                    self.emitConnectionStateLocked(self.buildStateLocked(nil))
                    callbacks.forEach { $0(nil, nil, attempt) }
                    return
                }

                let latest = self.secureStore.session()
                let discoveredNewLan = resolved.lanUrls != saved.lanUrls
                if let latest, latest.cookie == saved.cookie, resolved != latest {
                    self.secureStore.saveSession(resolved)
                }
                if self.activeSocket == nil && self.shouldMaintainSocketLocked() {
                    if discoveredNewLan { self.checkedRoutesAtMs = nil }
                    self.startSocketLocked(resolved, attemptStartedMs: attemptStartedMs, attempt: attempt)
                } else if force || discoveredNewLan {
                    self.scheduleAddressRefresh(resolved)
                }
                callbacks.forEach { $0(resolved, nil, attempt) }
            }
        }
    }

    private func cancelConnectInFlightLocked(error: Error?) {
        let callbacks = connectInFlight
        let cancelledAttempt = connectInFlightAttempt ?? attemptBinder.captureAttempt()
        connectInFlight = nil
        connectInFlightAttempt = nil
        connectInFlightCancelled?()
        connectInFlightCancelled = nil
        _ = attemptBinder.invalidate()
        callbacks?.forEach { $0(nil, error, cancelledAttempt) }
    }

    private func clearLanCache() {
        lanCacheLock.locked { discoveredLanCache = nil }
    }

    private func discoverLanUrlsForNetwork(
        networkKey: String,
        fingerprint: String,
        avoid: GatewaySession?,
        timeoutMs: Int64 = 2_200
    ) -> [String] {
        let avoidedLan = avoid?.lanRoute
        if let cached = lanCacheLock.locked({ discoveredLanCache }),
           cached.networkKey == networkKey,
           avoidedLan == nil || !cached.urls.contains(avoidedLan!) {
            return cached.urls
        }
        if let active = secureStore.session(),
           active.fingerprint == fingerprint,
           !active.routeMode.allows(.lan) {
            return []
        }
        let genBefore = pairingGeneration
        let started = Self.elapsedRealtimeMs()
        let clampedTimeout = max(300, min(timeoutMs, 2_200))
        let rawDiscovered = lanDiscovery.discoverMatchingUrls(expectedFingerprint: fingerprint, timeoutMs: clampedTimeout)
        var discovered: [String] = []
        for raw in rawDiscovered {
            guard let url = parseSafeHttpsOriginURL(raw) else { continue }
            let canonical = canonicalHttpsOriginString(url)
            guard isIPv4OnLocalSubnet(canonical) else { continue }
            if !discovered.contains(canonical) { discovered.append(canonical) }
        }
        let elapsed = max(0, Self.elapsedRealtimeMs() - started)
        recordNetwork(discovered.isEmpty ? "lan_mdns_miss" : "lan_mdns_found", elapsedMs: elapsed)
        if !discovered.isEmpty && pairingGeneration == genBefore && currentPhoneRouteNetworkKey() == networkKey {
            lanCacheLock.locked { discoveredLanCache = (networkKey, discovered) }
        }
        return discovered
    }

    private func chooseRouteBlocking(
        _ session: GatewaySession,
        avoid: GatewaySession?,
        remember: Bool,
        check: @escaping (GatewaySession, PhoneRouteProbe) throws -> Bool
    ) throws -> GatewaySession? {
        let networkKey = currentPhoneRouteNetworkKey()
        let local = networkKey != CELLULAR_NETWORK_KEY
        let vpnActive = isVpnTransportActive()
        let nearbyList = local
            ? (session.lanUrls + (session.lanRoute.map { [$0] } ?? [])).filter { isIPv4OnLocalSubnet($0) }
            : []
        let nearby = Set(nearbyList)
        let preferred = remember ? routeMemory.remembered(networkKey) : nil
        let rawCandidates = try phoneCandidates(session)
        let ordered = orderPhoneRoutes(
            candidates: rawCandidates,
            remembered: preferred,
            preferredLan: session.lanRoute,
            avoid: avoid,
            onCellular: !local,
            vpnActive: vpnActive
        ) { nearby.contains($0) }
        let runnable = filterProbingCandidatesForNetwork(candidates: ordered, networkKey: networkKey)
        if runnable.isEmpty && !local && ordered.contains(where: { $0.routeKind == .lan }) {
            recordNetwork("route_skip_lan_on_cellular")
            throw URLError(.networkConnectionLost)
        }

        let discoverBlock: (() -> [GatewaySession])? = (local && session.allowsRoute(.lan) && session.fingerprint != nil)
            ? { [weak self] in
                guard let self, let fp = session.fingerprint else { return [] }
                let urls = self.discoverLanUrlsForNetwork(networkKey: networkKey, fingerprint: fp, avoid: avoid)
                let refreshed = Array((urls + session.lanUrls).reduce(into: [String]()) { acc, u in
                    if !acc.contains(u) { acc.append(u) }
                }.prefix(12))
                return urls.filter { !nearby.contains($0) }.map { url in
                    var copy = session
                    copy.lanRoute = url
                    copy.relayRoute = nil
                    copy.lanUrls = refreshed
                    return copy
                }
            }
            : nil

        if let first = runnable.first {
            recordNetwork("route_select \(phoneRouteDisplayName(first))", detail: probeKind(first))
        }
        let allowRemoteOnLanPin = session.routeMode != .lanOnly
            && runnable.contains(where: { $0.routeKind != .lan })

        let winner: GatewaySession?
        do {
            winner = try selectVerifiedPairedRoute(
                ordered: runnable,
                nearby: { $0.routeKind == .lan && $0.lanRoute.map { nearby.contains($0) } == true },
                discover: discoverBlock,
                allowRemoteFallbackOnLanPinMismatch: allowRemoteOnLanPin,
                check: check,
                observe: { [weak self] candidate, accepted, error, elapsed in
                    guard let self else { return }
                    let name = phoneRouteDisplayName(candidate)
                    if accepted == true {
                        self.recordNetwork("probe_ok \(name)", elapsedMs: elapsed, detail: self.probeKind(candidate))
                    } else {
                        self.recordNetwork(
                            "probe_fail \(name) \(error.map { self.failureReason($0) } ?? "rejected")",
                            elapsedMs: elapsed,
                            detail: self.probeKind(candidate)
                        )
                    }
                },
                onForeignLanPinMismatch: { [weak self] badCandidate, _ in
                    guard let self else { return }
                    self.recordNetwork("lan_foreign_host_pin_skipped", detail: badCandidate.lanRoute)
                    self.actor.async {
                        self.roamingCoordinator.recordForeignLanPinObserved(networkKey)
                    }
                }
            )
        } catch {
            if lanCacheLock.locked({ discoveredLanCache?.networkKey == networkKey }) {
                clearLanCache()
            }
            if isPinMismatchError(error) {
                throw GatewayError("LAN_PIN_MISMATCH", "电脑证书指纹不符，连接已拒绝。请核对电脑并重新扫描配对码。", error)
            }
            if isRelayAuthUnauthorizedError(error) {
                throw GatewayError("RELAY_AUTH_FAILED", "自建中继暂未授权此设备（可能已被电脑暂停或移除），恢复权限后将自动重连。", error)
            }
            throw error
        }

        if remember, let winner {
            routeMemory.remember(networkKey: networkKey, routeKey: phoneRouteKey(winner))
        }
        return winner
    }

    // MARK: - Auth Status, Daily Renewal, Route Policy Refresh

    private func isAuthenticatedBlocking(
        _ session: GatewaySession,
        timeoutSeconds: TimeInterval? = nil,
        probe: PhoneRouteProbe? = nil
    ) throws -> Bool {
        let timeout = timeoutSeconds ?? (session.routeKind == .lan ? 1.5 : 18.0)
        let prepared = try phoneNetwork.prepare(
            session: session,
            path: "api/auth/status",
            queryItems: nil,
            schemeOverride: nil,
            timeoutSeconds: timeout,
            pairing: nil,
            policyOnly: false
        )
        defer { prepared.invalidate() }
        var req = URLRequest(url: prepared.url)
        req.httpMethod = "GET"
        req.setValue(session.cookie, forHTTPHeaderField: "Cookie")
        req.setValue(AGENTRELAY_IOS_USER_AGENT, forHTTPHeaderField: "User-Agent")
        let (data, http) = try performSyncRequest(prepared: prepared, request: req, timeout: timeout + 2, probe: probe)
        if http.statusCode == 401 { return false }
        if phoneAccessNotice(statusCode: http.statusCode, bodyData: data) == "paused" {
            throw GatewayError("DEVICE_PAUSED", "电脑暂停了这台手机的访问，请在电脑的设备管理中恢复。")
        }
        guard (200...299).contains(http.statusCode) else {
            throw URLError(.badServerResponse)
        }
        let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        return strictJSONBool(obj?["authenticated"]) == true
    }

    private func renewBlocking(_ session: GatewaySession) throws -> GatewaySession? {
        let prepared = try phoneNetwork.prepare(
            session: session,
            path: "api/app/renew",
            queryItems: nil,
            schemeOverride: nil,
            timeoutSeconds: 15.0,
            pairing: nil,
            policyOnly: false
        )
        defer { prepared.invalidate() }
        var req = URLRequest(url: prepared.url)
        req.httpMethod = "POST"
        req.setValue(session.cookie, forHTTPHeaderField: "Cookie")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(AGENTRELAY_IOS_USER_AGENT, forHTTPHeaderField: "User-Agent")
        req.httpBody = Data("{}".utf8)
        let (_, http) = try performSyncRequest(prepared: prepared, request: req, timeout: 18.0)
        if http.statusCode == 401 { return nil }
        guard (200...299).contains(http.statusCode) else {
            throw URLError(.badServerResponse)
        }
        let cookie = try parseStrictSessionCookie(response: http, route: session)
        var renewed = session
        renewed.cookie = cookie
        renewed.issuedAt = Self.currentTimeMillis()
        return renewed
    }

    private func recoverListenerPolicyBlocking(_ session: GatewaySession, generation: Int64) throws -> GatewaySession? {
        let policy = session.routePolicy
        let hasPolicyDisabled = policy != nil && (!policy!.lanEnabled || !policy!.tailscaleEnabled || !policy!.relayEnabled)
        let hasKnownRelays = !session.knownRelays.isEmpty && session.routeMode.allows(.relay)
        guard hasPolicyDisabled || hasKnownRelays else { return nil }

        let key = currentPhoneRouteNetworkKey()
        let local = key != CELLULAR_NETWORK_KEY
        var options = ((try? policyRefreshCandidates(session)) ?? []).filter { $0.routeKind != .lan || local }
        if local, let policy, !policy.lanEnabled, session.routeMode.allows(.lan), let fp = session.fingerprint {
            let found = discoverLanUrlsForNetwork(networkKey: key, fingerprint: fp, avoid: nil)
            let discovered = found.map { url -> GatewaySession in
                var copy = session
                copy.lanRoute = url
                copy.relayRoute = nil
                return copy
            }
            options.insert(contentsOf: discovered, at: 0)
        }

        var seenKeys = Set<String>()
        for candidate in options {
            guard seenKeys.insert(phoneRouteKey(candidate)).inserted else { continue }
            guard generation == pairingGeneration else { return nil }
            let budget: TimeInterval = candidate.routeKind == .relay ? 10.0 : 3.0
            let fresh: GatewaySession?
            do {
                let prepared = try phoneNetwork.prepare(
                    session: candidate,
                    path: "api/app/routes",
                    queryItems: nil,
                    schemeOverride: nil,
                    timeoutSeconds: budget,
                    pairing: nil,
                    policyOnly: true
                )
                defer { prepared.invalidate() }
                var req = URLRequest(url: prepared.url)
                req.httpMethod = "GET"
                req.setValue(candidate.cookie, forHTTPHeaderField: "Cookie")
                req.setValue(AGENTRELAY_IOS_USER_AGENT, forHTTPHeaderField: "User-Agent")
                let (data, http) = try performSyncRequest(prepared: prepared, request: req, timeout: budget + 2)
                if (200...299).contains(http.statusCode) {
                    fresh = try parseAddressRefresh(session: candidate, statusCode: http.statusCode, data: data).session
                } else {
                    fresh = nil
                }
            } catch {
                if isPinMismatchError(error) { throw error }
                fresh = nil
            }
            guard let fresh else { continue }
            let relayRestored = candidate.routeKind == .relay
                && candidate.relayRoute != nil
                && fresh.allowsRoute(.relay)
                && fresh.relays.contains(where: { $0.id == candidate.relayRoute!.id })
                && !session.relays.contains(where: { $0.id == candidate.relayRoute!.id })
            if (policy != nil && fresh.routePolicy != policy && fresh.allowsRoute(candidate.routeKind)) || relayRestored {
                return fresh
            }
        }
        return nil
    }

    private func fetchAddressesBlocking(
        _ session: GatewaySession,
        timeoutSeconds: TimeInterval = 6.0,
        probe: PhoneRouteProbe? = nil
    ) -> AddressRefreshResult {
        do {
            let clampedTimeout = max(0.3, timeoutSeconds)
            let prepared = try phoneNetwork.prepare(
                session: session,
                path: "api/app/routes",
                queryItems: nil,
                schemeOverride: nil,
                timeoutSeconds: clampedTimeout,
                pairing: nil,
                policyOnly: false
            )
            defer { prepared.invalidate() }
            var req = URLRequest(url: prepared.url)
            req.httpMethod = "GET"
            req.setValue(session.cookie, forHTTPHeaderField: "Cookie")
            req.setValue(AGENTRELAY_IOS_USER_AGENT, forHTTPHeaderField: "User-Agent")
            let syncTimeout = probe != nil ? clampedTimeout : (clampedTimeout + 2.0)
            let (data, http) = try performSyncRequest(prepared: prepared, request: req, timeout: syncTimeout, probe: probe)
            return try parseAddressRefresh(session: session, statusCode: http.statusCode, data: data)
        } catch {
            return AddressRefreshResult(session: session, needsLanPairing: nil, succeeded: false)
        }
    }

    private func parseAddressRefresh(session: GatewaySession, statusCode: Int, data: Data) throws -> AddressRefreshResult {
        guard (200...299).contains(statusCode) else {
            return AddressRefreshResult(
                session: session,
                needsLanPairing: statusCode == 404 && session.fingerprint == nil,
                succeeded: true
            )
        }
        guard let payload = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return AddressRefreshResult(session: session, needsLanPairing: nil, succeeded: false)
        }
        let pin = (payload["fingerprint"] as? String) ?? ""
        if let savedPin = session.fingerprint, !pin.isEmpty, pin != savedPin {
            return AddressRefreshResult(session: session, needsLanPairing: true, succeeded: true)
        }
        let updated = try readPhoneRoutes(payload, saved: session, name: session.name, allowLoopback: false)
        return AddressRefreshResult(session: updated, needsLanPairing: false, succeeded: true)
    }

    private func scheduleAddressRefresh(_ session: GatewaySession) {
        let shouldStart = routeRefreshLock.locked { () -> Bool in
            if routeRefreshRunning { return false }
            routeRefreshRunning = true
            return true
        }
        guard shouldStart else { return }
        let generation = pairingGeneration
        coordQueue.async { [weak self] in
            guard let self else { return }
            let result = self.fetchAddressesBlocking(session)
            self.routeRefreshLock.locked { self.routeRefreshRunning = false }
            self.actor.async { [weak self] in
                guard let self, self.pairingGeneration == generation else { return }
                guard let saved = self.secureStore.session(), saved.cookie == session.cookie else { return }
                if result.succeeded {
                    self.checkedRoutesAtMs = Self.elapsedRealtimeMs()
                }
                var changed = false
                if let nextNeeds = result.needsLanPairing, self.needsLanPairing != nextNeeds {
                    self.needsLanPairing = nextNeeds
                    changed = true
                }
                let refreshed = result.session
                var updated = saved
                updated.tailnetOrigin = refreshed.tailnetOrigin
                updated.fallbackIp = refreshed.fallbackIp
                updated.useFallback = (refreshed.tailnetOrigin != saved.tailnetOrigin || refreshed.fallbackIp == nil)
                    ? refreshed.useFallback
                    : saved.useFallback
                updated.lanUrls = refreshed.lanUrls
                updated.routePolicy = refreshed.routePolicy
                updated.relays = refreshed.relays
                updated.knownRelays = refreshed.knownRelays
                updated.relayRoute = refreshed.relayRoute
                if updated != saved {
                    let lanChanged = updated.lanUrls != saved.lanUrls
                    self.secureStore.saveSession(updated)
                    if saved.needsPolicyReconnect(updated: updated) {
                        self.reselectForNewPolicyLocked()
                        return
                    }
                    if lanChanged {
                        self.roamingCoordinator.onNewLanAddressesAvailable(currentPhoneRouteNetworkKey())
                    }
                    changed = true
                }
                if changed {
                    self.emitConnectionStateLocked()
                }
                if self.activeSocket != nil && self.connection == "connected" && self.connectedRouteKind != "lan" {
                    self.scheduleLanUpgradeCheckLocked(trigger: "routes_refreshed")
                }
            }
        }
    }

    // MARK: - Single WebSocket Ownership & Heartbeat

    private func startSocketLocked(
        _ session: GatewaySession,
        attemptStartedMs: Int64 = GatewayConnectionEngine.elapsedRealtimeMs(),
        directFallback: Bool = false,
        attempt: PhoneAttemptBinder.BoundAttempt? = nil
    ) {
        let boundAttempt = attempt ?? attemptBinder.captureAttempt()
        let prepared: PhoneNetworkClient.PreparedRoute
        do {
            prepared = try phoneNetwork.prepare(
                session: session,
                path: "ws",
                queryItems: nil,
                schemeOverride: "wss",
                timeoutSeconds: 20.0,
                pairing: nil,
                policyOnly: false
            )
        } catch {
            recordNetwork("socket_prepare_fail \(phoneRouteDisplayName(session)) \(failureReason(error))")
            updateConnectionLocked("offline")
            emitConnectionStateLocked()
            return
        }

        var request = URLRequest(url: prepared.url)
        request.setValue(session.cookie, forHTTPHeaderField: "Cookie")
        request.setValue(AGENTRELAY_IOS_USER_AGENT, forHTTPHeaderField: "User-Agent")
        // NEVER attach an Origin header to WebSocket upgrades.

        var createdBox: ActiveWebSocket?
        let socketDelegate = SocketSessionDelegate(
            tlsDelegate: prepared.delegate,
            onOpen: { [weak self] _ in
                self?.actor.async {
                    guard let self, let box = createdBox, self.activeSocket === box else { return }
                    self.handleSocketOpenLocked(box, attemptStartedMs: attemptStartedMs)
                }
            },
            onClose: { [weak self] _, closeCode, reasonData in
                let reasonStr = reasonData.flatMap { String(data: $0, encoding: .utf8) } ?? ""
                let unauthorized = closeCode == .policyViolation // 1008
                let category: String
                if closeCode == .policyViolation {
                    category = "auth"
                } else if closeCode.rawValue == 1013 && reasonStr == "Device paused" {
                    category = "device_paused"
                } else {
                    category = "closed"
                }
                self?.actor.async {
                    guard let self, let box = createdBox else { return }
                    self.endSocketLocked(box, unauthorized: unauthorized, reason: category)
                }
            },
            onComplete: { [weak self] task, error in
                self?.actor.async {
                    guard let self, let box = createdBox, self.activeSocket === box else { return }
                    let httpStatus = (task.response as? HTTPURLResponse)?.statusCode
                    let checked = error.map { box.prepared.checkError($0) }
                    let unauthorized = httpStatus == 401
                    let reason = checked.map { self.failureReason($0) } ?? "closed"
                    self.recordNetwork("socket_fail \(phoneRouteDisplayName(box.session)) \(reason)")
                    self.endSocketLocked(box, unauthorized: unauthorized, reason: reason)
                }
            }
        )

        let wsConfig = prepared.session.configuration
        let opQueue = OperationQueue()
        opQueue.maxConcurrentOperationCount = 1
        let wsSession = URLSession(configuration: wsConfig, delegate: socketDelegate, delegateQueue: opQueue)
        let wsTask = wsSession.webSocketTask(with: request)
        wsTask.maximumMessageSize = MAX_PHONE_INBOUND_FRAME + 4096

        let box = ActiveWebSocket(
            task: wsTask,
            wsSession: wsSession,
            prepared: prepared,
            session: session,
            attempt: boundAttempt,
            directFallback: directFallback
        )
        createdBox = box
        activeSocket = box
        updateConnectionLocked("connecting")
        wsTask.resume()
        receiveNextSocketMessage(box)
    }

    private func handleSocketOpenLocked(_ box: ActiveWebSocket, attemptStartedMs: Int64) {
        guard activeSocket === box, box.attempt.onOpen() else { return }
        box.opened = true
        clearAccessRefusalLocked()
        let previousRoute = connectedRoute
        updateConnectionLocked("connected")
        let route = phoneRouteDisplayName(box.session)
        let routeKind = phoneRouteKindWire(box.session)
        connectedRoute = route
        connectedRouteKind = routeKind
        heartbeat.reset()
        let now = Self.elapsedRealtimeMs()
        lastSocketFrameAtMs = now
        maxProbeLagMs = 0
        if !uiForeground { heartbeat.backgroundEntered(now: now) }
        armProbeTimerLocked()
        lastPingSentAtMs = nil
        lastPingSocket = nil
        routeMemory.remember(networkKey: currentPhoneRouteNetworkKey(), routeKey: phoneRouteKey(box.session))
        if routeKind != "lan" && (previousRoute != route || lanEligibleAtMs == Int64.max) {
            lanEligibleAtMs = now + 60_000
        }
        if let previousRoute, previousRoute != route {
            recordNetwork("route_switch \(previousRoute) \(route)")
        }
        let downtime = disconnectedAtMs.map { max(0, now - $0) }
        recordLink(kind: "up", route: route, reason: reconnectCause, durationMs: downtime, routeKind: routeKind)
        reconnectCause = "recovered"
        failedRoute = nil
        connectedAtMs = now
        disconnectedAtMs = nil
        recordNetwork("socket_ok \(route)", elapsedMs: max(0, now - attemptStartedMs))
        emitConnectionStateLocked()
        if checkedRoutesAtMs == nil || (now - checkedRoutesAtMs!) >= 45_000 {
            scheduleAddressRefresh(box.session)
        }
        if routeKind != "lan" && currentPhoneRouteNetworkKey() != CELLULAR_NETWORK_KEY {
            scheduleLanUpgradeCheckLocked(trigger: "connected_remote_on_wifi")
        }
    }

    private func receiveNextSocketMessage(_ box: ActiveWebSocket) {
        box.task.receive { [weak self, weak box] result in
            guard let self, let box else { return }
            switch result {
            case .success(let message):
                let text: String?
                switch message {
                case .string(let str):
                    text = str
                case .data(let data):
                    text = String(data: data, encoding: .utf8)
                @unknown default:
                    text = nil
                }
                if let text {
                    if !phoneFrameWithinLimit(text) {
                        self.recordNetwork("frame_too_large")
                        self.actor.async {
                            guard self.activeSocket === box else { return }
                            box.task.cancel(with: .messageTooBig, reason: Data("Frame exceeds phone limit".utf8))
                            self.endSocketLocked(box, unauthorized: false, reason: "frame_too_large")
                        }
                        return
                    }
                    self.actor.async {
                        guard self.activeSocket === box else { return }
                        self.handleIncomingSocketTextLocked(box, text: text)
                    }
                }
                self.receiveNextSocketMessage(box)

            case .failure(let error):
                self.actor.async {
                    guard self.activeSocket === box else { return }
                    let checked = box.prepared.checkError(error)
                    let httpStatus = (box.task.response as? HTTPURLResponse)?.statusCode
                    let reason = self.failureReason(checked)
                    self.recordNetwork("socket_fail \(phoneRouteDisplayName(box.session)) \(reason)")
                    self.endSocketLocked(box, unauthorized: httpStatus == 401, reason: reason)
                }
            }
        }
    }

    private func handleIncomingSocketTextLocked(_ box: ActiveWebSocket, text: String) {
        guard let data = text.data(using: .utf8),
              let message = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return }
        observeSocketFrameLocked(box)
        let type = message["type"] as? String ?? ""
        if (type == "rpc.error" || type == "server.request.failed") && phoneReadOnlyRefusal(frame: message) {
            reportAccessRefusalLocked("readonly")
        }
        if type == "pong" {
            recordNetwork("heartbeat_ok \(phoneRouteDisplayName(box.session))")
            return
        }

        let gateway = displayedGateway(box.session)
        switch routeDirectButlerSocketFrame(message: message, uiForeground: uiForeground) {
        case .forwardForegroundOnly:
            if let stripped = stripJournalCursor(message: message) {
                emitChatFrame(stripped)
            }
            return
        case .dispatchWatchAndForwardForeground:
            BackgroundNotificationsManager.shared.handleIncomingSocketFrame(message, gateway: gateway, uiForeground: true)
            if let stripped = stripJournalCursor(message: message) {
                emitChatFrame(stripped)
            }
            return
        case .dispatchWatchBackgroundOnly:
            BackgroundNotificationsManager.shared.handleIncomingSocketFrame(message, gateway: gateway, uiForeground: false)
            return
        case .drop:
            return
        case .notApplicable:
            break
        }

        switch routeGatedSocketFrame(
            watchGate: watchGate,
            message: message,
            uiForeground: uiForeground,
            onBackgroundParkedFrame: { parked in
                BackgroundNotificationsManager.shared.handleIncomingSocketFrame(parked, gateway: gateway, uiForeground: false)
            }
        ) {
        case .drop:
            return
        case .forwardReceiptWithoutCursor:
            if let stripped = stripJournalCursor(message: message) {
                emitChatFrame(stripped)
            }
            return
        case .forwardFull:
            break
        }

        BackgroundNotificationsManager.shared.handleIncomingSocketFrame(message, gateway: gateway, uiForeground: uiForeground)
        emitChatFrame(text)
    }

    private func sendPingLocked(_ box: ActiveWebSocket, nowMs: Int64) -> Bool {
        guard box.task.state == .running else { return false }
        lastPingSentAtMs = nowMs
        lastPingSocket = box
        box.task.send(.string("{\"type\":\"ping\"}")) { [weak self, weak box] error in
            guard let self, let box, error != nil else { return }
            self.actor.async {
                guard self.activeSocket === box else { return }
                self.recordNetwork("socket_fail \(phoneRouteDisplayName(box.session)) send_rejected")
                self.endSocketLocked(box, unauthorized: false, reason: "send_rejected")
            }
        }
        return true
    }

    private func recentPingAgeLocked(_ box: ActiveWebSocket, nowMs: Int64) -> Int64? {
        guard lastPingSocket === box, let sentAt = lastPingSentAtMs else { return nil }
        let age = nowMs - sentAt
        return (age >= 0 && age < Self.pingDedupMs) ? age : nil
    }

    private func observeSocketFrameLocked(_ box: ActiveWebSocket) {
        lastSocketFrameAtMs = Self.elapsedRealtimeMs()
        if lastPingSocket === box {
            lastPingSentAtMs = nil
            lastPingSocket = nil
        }
        heartbeat.reply()
        if routeVerifySocket === box {
            let shouldCheckLan = routeVerifyScheduleLanUpgrade
            cancelRouteVerifyAndStandbyLocked()
            recordNetwork("\(connectedRoute ?? "unknown")_roam_ok")
            if shouldCheckLan && connectedRouteKind != "lan" {
                scheduleLanUpgradeCheckLocked(trigger: "remote_roam_confirmed")
            }
        }
        guard let check = resumeCheck, check.socket === box else {
            updateLinkIndicatorLocked()
            return
        }
        if !uiForeground || !retention.isCurrentForeground(expected: check.epoch) {
            cancelResumeLocked()
            return
        }
        resumeCheck = nil
        check.cancelTimers()
        updateLinkIndicatorLocked()
        resumeReusedLocked(call: check.call, startedMs: check.startedAtMs)
    }

    private func endSocketLocked(_ box: ActiveWebSocket, unauthorized: Bool, reason: String) {
        guard activeSocket === box else { return }
        if reason == "heartbeat" && (!heartbeat.isConfirming() || defaultNetworkBlocked) { return }
        let wasOpened = box.opened
        let fallbackDirect = box.directFallback && !wasOpened && !unauthorized && reason != "pin"
        reconnectCause = unauthorized ? "auth" : reason
        let decision = box.attempt.onSocketClosed(
            unauthorizedHttp: unauthorized,
            closeCode: nil,
            closeReason: reason,
            socketWasOpened: wasOpened,
            error: nil
        )
        if case .ignoreStale = decision { return }
        if case .retryAfter(_, let markFailed, _, _) = decision, markFailed {
            failedRoute = box.session
        } else if fallbackDirect {
            failedRoute = box.session
        }
        if roamingCoordinator.onSocketDisconnected(
            routeKind: box.session.routeKind,
            networkKey: currentPhoneRouteNetworkKey(),
            reason: reason
        ) {
            recordNetwork("lan_upgrade_flap_backoff")
        }

        stopSocketLocked(reason: reason)
        if reason == "device_paused" {
            reportAccessRefusalLocked("paused")
        }

        if case .clearUnauthorizedSession = decision {
            if secureStore.session()?.cookie == box.session.cookie {
                secureStore.clearSession(forgetPairing: false)
                routeMemory.clear()
            }
            BackgroundNotificationsManager.shared.onSessionCleared()
            emitConnectionStateLocked(buildStateLocked(nil))
            return
        }

        if fallbackDirect && !defaultNetworkBlocked && shouldMaintainSocketLocked() {
            recordNetwork("route_direct_fallback \(phoneRouteDisplayName(box.session)) \(reason)")
            connectGatewayAsyncLocked(force: false) { [weak self] _, _, _ in
                guard let self else { return }
                if self.activeSocket == nil { self.emitConnectionStateLocked() }
            }
            return
        }

        if case .blockSecurity(let kind, let message, _) = decision {
            backgroundSecurityError = GatewayError(kind, message)
        }
        emitConnectionStateLocked()
        if reason == "frame_too_large" {
            emitRouteChanged([
                "interrupted": true,
                "reason": "FRAME_TOO_LARGE",
                "reselect": true,
                "managedSwitch": false,
                "connectionVersion": connectionVersion,
            ])
        }
    }

    private func stopSocketLocked(reason: String = "route_switch") {
        if activeSocket != nil && reason == "manual_reconnect" {
            recordNetwork("socket_stop \(connectedRoute ?? "unknown") \(reason)")
        }
        if activeSocket != nil && connection == "connected" {
            recordDisconnectionLocked(reason: reason, atMs: Self.elapsedRealtimeMs())
        }
        cancelResumeLocked()
        cancelRouteVerifyAndStandbyLocked()
        if reason != "lan_upgrade" {
            cancelLanUpgradeLocked()
        }
        cancelProbeTimerLocked()
        heartbeat.reset()
        activeSocket?.closeAndInvalidate()
        activeSocket = nil
        _ = attemptBinder.invalidate()
        lastPingSentAtMs = nil
        lastPingSocket = nil
        watchGate.clear()
        lastSocketFrameAtMs = nil
        updateConnectionLocked("offline")
    }

    private func updateConnectionLocked(_ phase: String) {
        connection = phase
        connectionVersion += 1
        stateLock.locked { _connection = phase }
        updateLinkIndicatorLocked()
    }

    private func updateLinkIndicatorLocked() {
        let linkState: String
        if defaultNetworkBlocked {
            linkState = "blocked"
        } else if connection != "connected" {
            linkState = "reconnecting"
        } else if heartbeat.isConfirming() || resumeCheck != nil || routeVerifySocket != nil {
            linkState = "checking"
        } else {
            linkState = "connected"
        }
        BackgroundNotificationsManager.shared.updateConnectionState(
            connected: connection == "connected",
            linkState: linkState
        )
    }

    private func cancelProbeTimerLocked() {
        probeGeneration += 1
        probeWorkItem?.cancel()
        probeWorkItem = nil
    }

    private func armProbeTimerLocked() {
        cancelProbeTimerLocked()
        updateLinkIndicatorLocked()
        guard let owner = activeSocket, !defaultNetworkBlocked, connection == "connected" else { return }
        let now = Self.elapsedRealtimeMs()
        let delayMs = max(
            100,
            heartbeat.dueIn(
                now: now,
                lastFrameAt: lastSocketFrameAtMs,
                background: !uiForeground,
                tailnet: connectedRouteKind != "lan",
                maintained: false
            )
        )
        let deadline = now + delayMs
        let generation = probeGeneration
        let item = DispatchWorkItem { [weak self, weak owner] in
            guard let self, let owner, generation == self.probeGeneration, self.activeSocket === owner else { return }
            self.probeWorkItem = nil
            let lag = max(0, Self.elapsedRealtimeMs() - deadline)
            if lag > 2_000 {
                self.maxProbeLagMs = max(self.maxProbeLagMs, lag)
                self.recordNetwork("probe_delayed")
            }
            self.checkLinkLocked()
            if generation == self.probeGeneration && self.activeSocket === owner {
                self.armProbeTimerLocked()
            }
        }
        probeWorkItem = item
        actor.asyncAfter(deadline: .now() + .milliseconds(Int(delayMs)), execute: item)
    }

    private func checkLinkLocked() {
        let now = Self.elapsedRealtimeMs()
        guard !defaultNetworkBlocked, let current = activeSocket, connection == "connected" else { return }
        switch heartbeat.check(
            now: now,
            lastFrameAt: lastSocketFrameAtMs,
            background: !uiForeground,
            networkBlocked: defaultNetworkBlocked,
            tailnet: connectedRouteKind != "lan",
            maintained: false
        ) {
        case .skip:
            break
        case .ping:
            if heartbeat.isConfirming() {
                recordNetwork("heartbeat_retry \(phoneRouteDisplayName(current.session))")
            }
            if !sendPingLocked(current, nowMs: now) {
                recordNetwork("socket_fail \(phoneRouteDisplayName(current.session)) send_rejected")
                endSocketLocked(current, unauthorized: false, reason: "send_rejected")
                return
            }
        case .expired:
            recordNetwork("socket_fail \(phoneRouteDisplayName(current.session)) heartbeat")
            endSocketLocked(current, unauthorized: false, reason: "heartbeat")
            return
        }

        if checkedRoutesAtMs == nil || (now - checkedRoutesAtMs!) >= 60_000 {
            checkedRoutesAtMs = now
            scheduleAddressRefresh(current.session)
        } else if uiForeground && connectedRouteKind != "lan" && now >= lanEligibleAtMs && current.session.allowsRoute(.lan) {
            if currentPhoneRouteNetworkKey() != CELLULAR_NETWORK_KEY {
                lanEligibleAtMs = now + 60_000
                scheduleAddressRefresh(current.session)
                scheduleLanUpgradeCheckLocked(trigger: "periodic_lan_check")
            }
        }
    }

    // MARK: - Controlled Non-Disruptive LAN Upgrade

    private func scheduleLanUpgradeCheckLocked(trigger: String) {
        guard let current = activeSocket,
              connection == "connected",
              current.opened,
              shouldMaintainSocketLocked() else { return }
        let activeSession = secureStore.session().flatMap { latest in
            latest.cookie == current.session.cookie ? latest : nil
        } ?? current.session
        let networkKey = currentPhoneRouteNetworkKey()
        let plan = roamingCoordinator.planLanUpgrade(
            session: activeSession,
            connectedRouteKind: current.session.routeKind,
            networkKey: networkKey,
            pairingGeneration: pairingGeneration,
            defaultNetworkBlocked: defaultNetworkBlocked,
            hasSecurityBlock: backgroundSecurityError != nil,
            hasInFlightProtectedWork: hasInFlightProtectedWorkLocked()
        )
        switch plan {
        case .skip:
            break

        case .delay(let delayMs, let reason):
            if reason == "inflight_write" { recordNetwork("lan_upgrade_deferred_inflight_write") }
            if reason == "flap_backoff" { recordNetwork("lan_upgrade_flap_backoff") }
            lanUpgradeWorkItem?.cancel()
            let item = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.lanUpgradeWorkItem = nil
                self.scheduleLanUpgradeCheckLocked(trigger: "delayed_\(reason)")
            }
            lanUpgradeWorkItem = item
            actor.asyncAfter(deadline: .now() + .milliseconds(Int(max(100, delayMs))), execute: item)

        case .probeNow(let token):
            lanUpgradeWorkItem?.cancel()
            lanUpgradeWorkItem = nil
            recordNetwork("lan_upgrade_probe_start", detail: trigger)
            runControlledLanUpgradePreflightLocked(
                token: token,
                sourceSession: activeSession,
                sourceSocket: current
            )
        }
    }

    private func runControlledLanUpgradePreflightLocked(
        token: UpgradeProbeToken,
        sourceSession: GatewaySession,
        sourceSocket: ActiveWebSocket
    ) {
        let probe = PhoneRouteProbe { _ in
            // Opportunistic LAN upgrade never aborts primary pairing on pin mismatch.
        }
        lanUpgradeSlot.register(probe: probe, generation: token.upgradeGeneration)
        publishUpgradeGeneration(token.upgradeGeneration)
        coordQueue.async { [weak self, weak sourceSocket] in
            guard let self else { return }
            let outcome = self.executeLanUpgradePreflightBlocking(
                token: token,
                sourceSession: sourceSession,
                sourceRouteKind: sourceSocket?.session.routeKind ?? sourceSession.routeKind,
                probe: probe
            )
            self.actor.async { [weak self, weak sourceSocket] in
                guard let self else { return }
                self.lanUpgradeSlot.releaseIfOwned(probe: probe, generation: token.upgradeGeneration)
                let latest = self.secureStore.session()
                let currentNetKey = currentPhoneRouteNetworkKey()
                let sameSocket = sourceSocket != nil && self.activeSocket === sourceSocket && self.connection == "connected"
                let decision = self.roamingCoordinator.evaluateLanUpgradeOutcome(
                    token: token,
                    outcome: outcome,
                    currentPairingGeneration: self.pairingGeneration,
                    currentNetworkKey: currentNetKey,
                    currentSession: latest,
                    connectedRouteKind: self.activeSocket?.session.routeKind,
                    sameSourceSocket: sameSocket,
                    hasInFlightProtectedWork: self.hasInFlightProtectedWorkLocked()
                )
                self.publishUpgradeGeneration(self.roamingCoordinator.upgradeGeneration)
                switch decision {
                case .ignoreStale(let reason):
                    switch outcome {
                    case .pinMismatchSkipped:
                        self.recordNetwork("lan_upgrade_skip_pin_mismatch")
                    case .authRejected, .unreachable:
                        self.recordNetwork("lan_upgrade_probe_fail", detail: reason)
                    default:
                        self.recordNetwork("lan_upgrade_stale_ignored", detail: reason)
                    }
                    if let active = self.activeSocket,
                       shouldRescheduleLanUpgradeAfterIgnoreStale(
                        socketConnected: self.connection == "connected",
                        socketOpened: active.opened,
                        shouldMaintainSocket: self.shouldMaintainSocketLocked(),
                        defaultNetworkBlocked: self.defaultNetworkBlocked,
                        hasSecurityBlock: self.backgroundSecurityError != nil,
                        connectedRouteKind: active.session.routeKind,
                        activeSocketCookie: active.session.cookie,
                        latestSession: latest ?? active.session,
                        currentNetworkKey: currentNetKey,
                        hasScheduledTimer: self.lanUpgradeWorkItem != nil,
                        upgradeInFlight: self.roamingCoordinator.upgradeInFlight
                       )
                    {
                        self.scheduleLanUpgradeCheckLocked(trigger: "retry_after_\(reason)")
                    }

                case .deferInFlight(let delayMs, _):
                    self.recordNetwork("lan_upgrade_deferred_inflight_write")
                    self.lanUpgradeWorkItem?.cancel()
                    let item = DispatchWorkItem { [weak self] in
                        guard let self else { return }
                        self.lanUpgradeWorkItem = nil
                        self.scheduleLanUpgradeCheckLocked(trigger: "post_inflight_write")
                    }
                    self.lanUpgradeWorkItem = item
                    self.actor.asyncAfter(deadline: .now() + .milliseconds(Int(max(100, delayMs))), execute: item)

                case .commitSwitch(let target):
                    self.recordNetwork("lan_upgrade_probe_ok")
                    self.commitLanUpgradeSwitchLocked(target, networkKey: token.networkKey)
                }
            }
        }
    }

    private func executeLanUpgradePreflightBlocking(
        token: UpgradeProbeToken,
        sourceSession: GatewaySession,
        sourceRouteKind: RouteKind,
        probe: PhoneRouteProbe
    ) -> LanUpgradeProbeOutcome {
        let deadlineElapsed = Self.elapsedRealtimeMs() + PhoneRoamingCoordinator.lanUpgradeTotalBudgetMs
        func remainingBudgetMs() -> Int64 {
            deadlineElapsed - Self.elapsedRealtimeMs()
        }
        func isAborted() -> Bool {
            probe.isCancelled
                || pairingGeneration != token.pairingGeneration
                || activeUpgradeGenerationSnapshot() != token.upgradeGeneration
                || currentPhoneRouteNetworkKey() != token.networkKey
        }

        if isAborted() { return .cancelled }
        var working = sourceSession
        working.identityOrigin = displayedGateway(sourceSession)
        let initialCandidates = lanUpgradeCandidateUrls(session: working) { isIPv4OnLocalSubnet($0) }
        let routesStale = checkedRoutesAtMs == nil || (Self.elapsedRealtimeMs() - checkedRoutesAtMs!) >= 5_000
        if initialCandidates.sameSubnetUrls.isEmpty && routesStale {
            let refreshBudgetMs = min(PhoneRoamingCoordinator.lanUpgradeRouteRefreshBudgetMs, remainingBudgetMs())
            if refreshBudgetMs > 250 && !isAborted() {
                let refreshed = fetchAddressesBlocking(
                    working,
                    timeoutSeconds: TimeInterval(refreshBudgetMs) / 1000.0,
                    probe: probe
                )
                if refreshed.succeeded && refreshed.needsLanPairing != true && refreshed.session.allowsRoute(.lan) {
                    working.lanUrls = refreshed.session.lanUrls
                    working.routePolicy = refreshed.session.routePolicy
                }
            }
        }
        if isAborted() { return .cancelled }
        if let latest = secureStore.session(), latest.cookie == working.cookie {
            var mergedLan: [String] = []
            var seen = Set<String>()
            for u in latest.lanUrls + working.lanUrls where seen.insert(u).inserted {
                mergedLan.append(u)
                if mergedLan.count >= 12 { break }
            }
            working.lanUrls = mergedLan
            working.routeMode = latest.routeMode
            working.routePolicy = latest.routePolicy ?? working.routePolicy
        }
        if !isLanUpgradeDesired(session: working, connectedRouteKind: sourceRouteKind, networkKey: token.networkKey) {
            return .cancelled
        }

        let candidates = lanUpgradeCandidateUrls(session: working) { isIPv4OnLocalSubnet($0) }
        var sawPinMismatch = false
        var sawAuthRejected = false
        var attempts = 0
        var triedUrls = Set<String>()

        func probeUrl(_ url: String, requestedBudgetMs: Int64) -> GatewaySession? {
            if isAborted() || attempts >= PhoneRoamingCoordinator.lanUpgradeMaxCandidates { return nil }
            guard triedUrls.insert(url).inserted else { return nil }
            let remaining = remainingBudgetMs()
            guard remaining > 150 else { return nil }
            attempts += 1
            let budgetMs = min(requestedBudgetMs, remaining)
            var candidate = working
            candidate.lanRoute = url
            candidate.relayRoute = nil
            candidate.lanUrls = Array(([url] + working.lanUrls).reduce(into: [String]()) { acc, u in
                if !acc.contains(u) { acc.append(u) }
            }.prefix(12))
            do {
                let ok = try isAuthenticatedBlocking(
                    candidate,
                    timeoutSeconds: TimeInterval(budgetMs) / 1000.0,
                    probe: probe
                )
                if ok { return candidate }
                sawAuthRejected = true
                return nil
            } catch {
                if isPinMismatchError(error) { sawPinMismatch = true }
                return nil
            }
        }

        for url in candidates.sameSubnetUrls {
            if isAborted() || attempts >= PhoneRoamingCoordinator.lanUpgradeMaxCandidates || remainingBudgetMs() <= 150 { break }
            if let hit = probeUrl(url, requestedBudgetMs: PhoneRoamingCoordinator.lanUpgradeProbeBudgetMs) {
                return .authenticated(session: hit)
            }
        }
        if let fp = working.fingerprint,
           !isAborted(),
           attempts < PhoneRoamingCoordinator.lanUpgradeMaxCandidates,
           remainingBudgetMs() > 350
        {
            let mdnsTimeout = min(1_500, remainingBudgetMs() - 150)
            let discovered = discoverLanUrlsForNetwork(
                networkKey: token.networkKey,
                fingerprint: fp,
                avoid: nil,
                timeoutMs: mdnsTimeout
            ).filter { !triedUrls.contains($0) }
            for url in discovered {
                if isAborted() || attempts >= PhoneRoamingCoordinator.lanUpgradeMaxCandidates || remainingBudgetMs() <= 150 { break }
                if let hit = probeUrl(url, requestedBudgetMs: PhoneRoamingCoordinator.lanUpgradeProbeBudgetMs) {
                    return .authenticated(session: hit)
                }
            }
        }
        for url in candidates.routedFallbackUrls {
            if isAborted() || attempts >= PhoneRoamingCoordinator.lanUpgradeMaxCandidates || remainingBudgetMs() <= 150 { break }
            if let hit = probeUrl(url, requestedBudgetMs: PhoneRoamingCoordinator.lanUpgradeRoutedBudgetMs) {
                return .authenticated(session: hit)
            }
        }

        if isAborted() { return .cancelled }
        if sawPinMismatch { return .pinMismatchSkipped }
        if sawAuthRejected { return .authRejected(reason: "auth_rejected") }
        return .unreachable(reason: "unreachable")
    }

    private func commitLanUpgradeSwitchLocked(_ verifiedLan: GatewaySession, networkKey: String) {
        let latest = secureStore.session()
        guard let upgraded = revalidateStandbyCandidate(
            latest: latest,
            verified: verifiedLan,
            currentNetworkKey: networkKey
        ) else {
            return
        }
        secureStore.saveSession(upgraded)
        routeMemory.remember(networkKey: networkKey, routeKey: phoneRouteKey(upgraded))
        watchGate.park()
        reconnectCause = "lan_upgrade"
        recordNetwork("lan_upgrade_switch")
        stopSocketLocked(reason: "lan_upgrade")
        var managedSwitch = false
        if shouldMaintainSocketLocked() && !defaultNetworkBlocked {
            let attempt = attemptBinder.captureAttempt()
            startSocketLocked(upgraded, directFallback: true, attempt: attempt)
            managedSwitch = true
        }
        emitConnectionStateLocked(buildStateLocked(upgraded))
        emitRouteChanged([
            "interrupted": false,
            "reason": "lan_upgrade",
            "reselect": !managedSwitch,
            "managedSwitch": managedSwitch,
            "connectionVersion": connectionVersion,
        ])
    }

    // MARK: - Outgoing WebSocket Frame Sending

    public func sendChatFrame(call: CAPPluginCall) {
        let raw = call.getString("frame") ?? ""
        actor.async { [weak self] in
            guard let self else { return }
            do {
                if !self.uiForeground || self.retention.isBackground() {
                    throw GatewayError("NOT_SENT", "应用已切到后台，操作没有发出。")
                }
                let frame = try validateChatFrame(raw)
                guard self.connection == "connected", let current = self.activeSocket, current.task.state == .running else {
                    throw GatewayError("NOT_SENT", "当前连接不可用，本次操作没有发出。")
                }
                let sendBlock: () -> Bool = {
                    current.task.send(.string(raw)) { [weak self, weak current] error in
                        guard let self, let current, error != nil else { return }
                        self.actor.async {
                            guard self.activeSocket === current else { return }
                            self.failedRoute = current.session
                            self.stopSocketLocked(reason: "send_rejected")
                            self.emitConnectionStateLocked()
                        }
                    }
                    return true
                }
                let accepted: Bool
                if (frame["type"] as? String) == "sync.resume" {
                    accepted = self.watchGate.send(background: false, perform: sendBlock)
                } else {
                    accepted = sendBlock()
                }
                guard accepted else {
                    self.failedRoute = current.session
                    self.stopSocketLocked(reason: "send_rejected")
                    self.emitConnectionStateLocked()
                    throw GatewayError("NOT_SENT", "当前连接不可用，本次操作没有发出。")
                }
                self.watchGate.sent(frame: frame)
                call.resolve([:])
            } catch {
                self.rejectGatewayError(call, error)
            }
        }
    }

    // MARK: - Async HTTP Execution & Route Recovery

    private func requestRouteRecovery(session: GatewaySession, generation: Int64, completion: @escaping (GatewaySession?, Error?) -> Void) {
        actor.async { [weak self] in
            guard let self else {
                completion(nil, nil)
                return
            }
            guard generation == self.pairingGeneration,
                  let current = self.secureStore.session(),
                  displayedGateway(current) == displayedGateway(session) else {
                completion(nil, nil)
                return
            }
            if self.recoveryInFlight != nil {
                self.recoveryInFlight?.append(completion)
                return
            }
            let now = Self.elapsedRealtimeMs()
            let recent = (now - self.lastRecoveryCompletedAtMs) >= 0 && (now - self.lastRecoveryCompletedAtMs) < 1_500
            if recent || self.activeSocket != nil || !self.uiForeground {
                completion(current, nil)
                return
            }
            self.recoveryInFlight = [completion]
            self.failedRoute = session
            self.connectGatewayAsyncLocked(force: true) { [weak self] recovered, error, _ in
                guard let self else { return }
                self.lastRecoveryCompletedAtMs = Self.elapsedRealtimeMs()
                let waiters = self.recoveryInFlight ?? []
                self.recoveryInFlight = nil
                if let error {
                    self.recordNetwork("route_recovery_fail \(self.failureReason(error))")
                    if isPinMismatchError(error) || isRelayAuthUnauthorizedError(error) || error is PairingUpgradeRequiredError {
                        if let gw = error as? GatewayError {
                            self.backgroundSecurityError = gw
                        } else if isPinMismatchError(error) {
                            self.backgroundSecurityError = GatewayError("LAN_PIN_MISMATCH", "电脑证书指纹不符，连接已拒绝。", error)
                        } else if error is PairingUpgradeRequiredError {
                            self.backgroundSecurityError = GatewayError("PAIRING_UPGRADE_REQUIRED", "请重新扫码配对。", error)
                        }
                    }
                    self.emitConnectionStateLocked()
                    let fatal = (isPinMismatchError(error) || isRelayAuthUnauthorizedError(error)) ? error : nil
                    waiters.forEach { $0(nil, fatal) }
                } else {
                    waiters.forEach { $0(recovered, nil) }
                }
            }
        }
    }

    private func resetRecoveryCoalescerLocked() {
        let waiters = recoveryInFlight
        recoveryInFlight = nil
        lastRecoveryCompletedAtMs = Int64.min / 2
        waiters?.forEach { $0(nil, nil) }
    }

    private func recoverableRequestAsync<T>(
        session: GatewaySession,
        readOnly: Bool,
        timeoutSeconds: TimeInterval = 20.0,
        path: String,
        queryItems: [URLQueryItem] = [],
        buildRequest: @escaping (_ route: GatewaySession, _ url: URL) throws -> URLRequest,
        consume: @escaping (_ route: GatewaySession, _ statusCode: Int, _ headers: [AnyHashable: Any], _ data: Data) throws -> T,
        onSuccess: @escaping (T) -> Void,
        onFailure: @escaping (Error) -> Void
    ) {
        let generation = pairingGeneration
        let writeTracked = !readOnly
        let writeLock = NSLock()
        var writeFinished = false
        if writeTracked { incrementActiveHttpWrites() }
        func releaseWrite() {
            guard writeTracked else { return }
            let shouldDecrement = writeLock.locked { () -> Bool in
                if writeFinished { return false }
                writeFinished = true
                return true
            }
            if shouldDecrement { decrementActiveHttpWrites() }
        }
        let finishSuccess: (T) -> Void = { value in
            releaseWrite()
            onSuccess(value)
        }
        let finishFailure: (Error) -> Void = { error in
            releaseWrite()
            onFailure(error)
        }

        func executeAttempt(route: GatewaySession, isRetry: Bool, ok: @escaping (T) -> Void, fail: @escaping (Error) -> Void) {
            let prepared: PhoneNetworkClient.PreparedRoute
            var request: URLRequest
            do {
                prepared = try self.phoneNetwork.prepare(
                    session: route,
                    path: path,
                    queryItems: queryItems.isEmpty ? nil : queryItems,
                    schemeOverride: nil,
                    timeoutSeconds: timeoutSeconds,
                    pairing: nil,
                    policyOnly: false
                )
                request = try buildRequest(route, prepared.url)
                if request.value(forHTTPHeaderField: "User-Agent") == nil {
                    request.setValue(AGENTRELAY_IOS_USER_AGENT, forHTTPHeaderField: "User-Agent")
                }
            } catch {
                fail(error)
                return
            }

            let started = Self.elapsedRealtimeMs()
            var taskRef: URLSessionDataTask?
            let task = prepared.session.dataTask(with: request) { [weak self] data, response, error in
                defer {
                    prepared.invalidate()
                    if let taskRef { self?.untrackReadTask(taskRef) }
                }
                guard let self else { return }

                if let error {
                    let checked = prepared.checkError(error)
                    let reason = self.failureReason(checked)
                    self.recordNetwork("\(readOnly ? "read_fail" : "write_fail") \(phoneRouteDisplayName(route)) \(reason)")
                    if readOnly {
                        self.recordReadFailure(session: route, error: checked, reason: reason, durationMs: Self.elapsedRealtimeMs() - started)
                    }
                    fail(checked)
                    return
                }

                guard let http = response as? HTTPURLResponse else {
                    fail(URLError(.badServerResponse))
                    return
                }
                let bodyData = data ?? Data()
                self.phoneNetwork.notifyAccessIfNeeded(session: route, statusCode: http.statusCode, bodyData: bodyData)
                do {
                    let value = try consume(route, http.statusCode, http.allHeaderFields, bodyData)
                    self.lastHttpSuccessAtMs = Self.elapsedRealtimeMs()
                    if isRetry {
                        self.recordNetwork("retry_ok \(phoneRouteDisplayName(route))")
                    }
                    ok(value)
                } catch {
                    self.lastHttpSuccessAtMs = Self.elapsedRealtimeMs()
                    fail(error)
                }
            }
            taskRef = task
            if readOnly { trackReadTask(task) }
            task.resume()
        }

        executeAttempt(route: session, isRetry: false, ok: finishSuccess) { [weak self] initialError in
            guard let self else {
                finishFailure(initialError)
                return
            }
            let isTransportError = initialError is URLError
            guard isTransportError,
                  !isPinMismatchError(initialError),
                  !isRelayAuthUnauthorizedError(initialError),
                  (readOnly || self.requestDefinitelyNotSent(initialError)) else {
                finishFailure(initialError)
                return
            }
            let settleLock = NSLock()
            var settled = false
            let timeoutItem = DispatchWorkItem {
                let shouldFail = settleLock.locked { () -> Bool in
                    if settled { return false }
                    settled = true
                    return true
                }
                if shouldFail { finishFailure(initialError) }
            }
            self.actor.asyncAfter(deadline: .now() + .milliseconds(Int(Self.asyncRecoveryTimeoutMs)), execute: timeoutItem)

            self.requestRouteRecovery(session: session, generation: generation) { recovered, recoveryError in
                timeoutItem.cancel()
                let shouldProceed = settleLock.locked { () -> Bool in
                    if settled { return false }
                    settled = true
                    return true
                }
                guard shouldProceed else { return }
                if let recoveryError {
                    if generation == self.pairingGeneration && isPinMismatchError(recoveryError) {
                        finishFailure(recoveryError)
                    } else {
                        finishFailure(initialError)
                    }
                    return
                }
                guard let recovered, generation == self.pairingGeneration else {
                    finishFailure(initialError)
                    return
                }
                executeAttempt(route: recovered, isRetry: true, ok: finishSuccess, fail: finishFailure)
            }
        }
    }

    private func requestDefinitelyNotSent(_ error: Error) -> Bool {
        if isPinMismatchError(error) || isRelayAuthUnauthorizedError(error) { return false }
        if error is RelayAuthError { return true }
        let ns = error as NSError
        guard ns.domain == NSURLErrorDomain else { return false }
        switch ns.code {
        case NSURLErrorCannotFindHost, NSURLErrorDNSLookupFailed,
             NSURLErrorCannotConnectToHost, NSURLErrorNotConnectedToInternet,
             NSURLErrorInternationalRoamingOff:
            return true
        default:
            return false
        }
    }

    private func performSyncRequest(
        prepared: PhoneNetworkClient.PreparedRoute,
        request: URLRequest,
        timeout: TimeInterval,
        probe: PhoneRouteProbe? = nil
    ) throws -> (Data, HTTPURLResponse) {
        let semaphore = DispatchSemaphore(value: 0)
        var capturedData: Data?
        var capturedResponse: HTTPURLResponse?
        var capturedError: Error?

        let task = prepared.session.dataTask(with: request) { data, response, error in
            capturedData = data
            capturedResponse = response as? HTTPURLResponse
            capturedError = error.map { prepared.checkError($0) }
            semaphore.signal()
        }
        probe?.onCancel {
            task.cancel()
        }
        task.resume()
        if semaphore.wait(timeout: .now() + timeout) == .timedOut {
            task.cancel()
            throw URLError(.timedOut)
        }
        if let err = capturedError { throw err }
        guard let http = capturedResponse else { throw URLError(.badServerResponse) }
        return (capturedData ?? Data(), http)
    }

    private func trackReadTask(_ task: URLSessionTask) {
        runningTasksLock.locked { _ = runningReadTasks.insert(task) }
    }

    private func untrackReadTask(_ task: URLSessionTask) {
        runningTasksLock.locked { _ = runningReadTasks.remove(task) }
    }

    private func cancelAllRunningReads() {
        let tasks = runningTasksLock.locked { () -> [URLSessionTask] in
            let list = Array(runningReadTasks)
            runningReadTasks.removeAll()
            return list
        }
        tasks.forEach { $0.cancel() }
    }

    // MARK: - Provider RPCs: Antigravity, Claude, Butler

    public func antigravityCall(call: CAPPluginCall, action: AntigravityAction) {
        func reject(_ failure: AntigravityFailure) {
            var data: [String: Any] = ["definite": failure.definite]
            if let httpStatus = failure.httpStatus { data["httpStatus"] = httpStatus }
            call.reject(failure.message, failure.code, nil, data)
        }

        let request: AntigravityRequest
        let session: GatewaySession
        do {
            let options = (call.options as? [String: Any]) ?? [:]
            request = try AntigravityRequest(action: action, options: options)
            if (request.writes || action == .uploadImage) && (!uiForeground || retention.isBackground()) {
                throw AntigravityFailure(code: "NOT_SENT", message: "应用已切到后台，操作没有发出。")
            }
            guard let existing = secureStore.session() else {
                throw AntigravityFailure(code: "SESSION_EXPIRED", message: "会话已失效，请重新配对。")
            }
            if displayedGateway(existing) != request.gateway {
                throw AntigravityFailure(code: "GATEWAY_CHANGED", message: "配对电脑已变化，请重新打开原对话。")
            }
            session = existing
        } catch let failure as AntigravityFailure {
            reject(failure)
            return
        } catch {
            reject(AntigravityFailure(code: "READ_FAILED", message: "暂时无法读取 Antigravity。"))
            return
        }

        let trackHistory = action == .history && call.getString("before") == nil && call.getInt("limit") != 1
        let startedAt = trackHistory ? Self.elapsedRealtimeMs() : 0

        recoverableRequestAsync(
            session: session,
            readOnly: !request.writes,
            path: request.path,
            queryItems: request.queryItems,
            buildRequest: { route, url in
                try request.buildURLRequest(url: url, cookie: route.cookie)
            },
            consume: { usedSession, statusCode, _, data in
                if !(200...299).contains(statusCode) {
                    let errPayload: [String: Any]? = data.count <= 16 * 1024
                        ? (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
                        : nil
                    if statusCode == 401 { self.clearExpiredSessionAsync(usedSession.cookie) }
                    throw request.httpError(status: statusCode, payload: errPayload)
                }
                guard data.count <= 4 * 1024 * 1024,
                      let payload = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                      request.validates(payload) else {
                    if request.writes { throw request.unknownOperation(status: statusCode) }
                    throw AntigravityFailure(code: "READ_FAILED", message: "Antigravity 返回了无法识别的数据。", httpStatus: statusCode)
                }
                if self.currentDisplayedGateway() != displayedGateway(session) {
                    if request.writes { throw request.unknownOperation(status: statusCode) }
                    throw AntigravityFailure(code: "GATEWAY_CHANGED", message: "配对电脑已变化，请重新打开原对话。")
                }
                return payload
            },
            onSuccess: { payload in
                if trackHistory { self.recordHistoryTiming(provider: "antigravity", startedAtMs: startedAt) }
                call.resolve(payload)
            },
            onFailure: { error in
                if trackHistory { self.recordHistoryTiming(provider: "antigravity", startedAtMs: startedAt) }
                if let failure = error as? AntigravityFailure {
                    reject(failure)
                } else if isPinMismatchError(error) {
                    reject(AntigravityFailure(code: "LAN_PIN_MISMATCH", message: "电脑证书指纹不符，操作没有发出。请核对后重新扫码。"))
                } else if isRelayAuthUnauthorizedError(error) {
                    reject(AntigravityFailure(code: "RELAY_AUTH_FAILED", message: "自建中继认证失败，操作没有发出。请检查设备权限或重新扫码。"))
                } else if error is URLError {
                    if request.writes && !self.requestDefinitelyNotSent(error) {
                        reject(request.unknownOperation())
                    } else {
                        reject(AntigravityFailure(
                            code: "OFFLINE",
                            message: request.writes ? "连接暂不可用，操作没有发出。" : "连接正在恢复。"
                        ))
                    }
                } else {
                    reject(AntigravityFailure(code: "READ_FAILED", message: "暂时无法读取 Antigravity。"))
                }
            }
        )
    }

    public func claudeCall(call: CAPPluginCall, action: ClaudeAction) {
        func reject(_ failure: ClaudeFailure) {
            var data: [String: Any] = ["definite": failure.definite]
            if let httpStatus = failure.httpStatus { data["httpStatus"] = httpStatus }
            call.reject(failure.message, failure.code, nil, data)
        }

        let request: ClaudeRequest
        let session: GatewaySession
        do {
            let options = (call.options as? [String: Any]) ?? [:]
            request = try ClaudeRequest(action: action, options: options)
            if request.writes && (!uiForeground || retention.isBackground()) {
                throw ClaudeFailure(code: "NOT_SENT", message: "应用已切到后台，操作没有发出。")
            }
            guard let existing = secureStore.session() else {
                throw ClaudeFailure(code: "SESSION_EXPIRED", message: "会话已失效，请重新配对。")
            }
            if displayedGateway(existing) != request.gateway {
                throw ClaudeFailure(code: "GATEWAY_CHANGED", message: "配对电脑已变化，请重新打开对话。")
            }
            session = existing
        } catch let failure as ClaudeFailure {
            reject(failure)
            return
        } catch {
            reject(ClaudeFailure(code: "INVALID_REQUEST", message: "Claude 请求无法处理，尚未发送。"))
            return
        }

        let trackHistory = action == .history && call.getString("before") == nil && call.getInt("limit") != 1
        let startedAt = trackHistory ? Self.elapsedRealtimeMs() : 0

        recoverableRequestAsync(
            session: session,
            readOnly: !request.writes,
            path: request.path,
            queryItems: request.queryItems,
            buildRequest: { route, url in
                try request.buildURLRequest(url: url, cookie: route.cookie)
            },
            consume: { usedSession, statusCode, _, data in
                if !(200...299).contains(statusCode) {
                    let errPayload: [String: Any]? = data.count <= 16 * 1024
                        ? (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
                        : nil
                    if statusCode == 401 { self.clearExpiredSessionAsync(usedSession.cookie) }
                    throw request.httpError(status: statusCode, payload: errPayload)
                }
                guard data.count <= request.maxResponseBytes,
                      var payload = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                      request.validates(payload) else {
                    if request.writes { throw request.unknownOperation(status: statusCode) }
                    throw ClaudeFailure(code: "READ_FAILED", message: "Claude 返回了无法识别的数据。", httpStatus: statusCode)
                }
                if self.currentDisplayedGateway() != displayedGateway(session) {
                    if request.writes { throw request.unknownOperation(status: statusCode) }
                    throw ClaudeFailure(code: "GATEWAY_CHANGED", message: "配对电脑已变化，请重新打开对话。")
                }
                if request.action == .file && (payload["kind"] as? String) == "image" {
                    try ClaudeRequest.validateAndDownscaleImagePayload(&payload)
                }
                return payload
            },
            onSuccess: { payload in
                if trackHistory { self.recordHistoryTiming(provider: "claude", startedAtMs: startedAt) }
                call.resolve(payload)
            },
            onFailure: { error in
                if trackHistory { self.recordHistoryTiming(provider: "claude", startedAtMs: startedAt) }
                if let failure = error as? ClaudeFailure {
                    reject(failure)
                } else if isPinMismatchError(error) {
                    reject(ClaudeFailure(code: "LAN_PIN_MISMATCH", message: "电脑证书指纹不符，操作没有发出。请核对后重新扫码。"))
                } else if isRelayAuthUnauthorizedError(error) {
                    reject(ClaudeFailure(code: "RELAY_AUTH_FAILED", message: "自建中继认证失败，操作没有发出。请检查设备权限或重新扫码。"))
                } else if error is URLError {
                    if request.writes && !self.requestDefinitelyNotSent(error) {
                        reject(request.unknownOperation())
                    } else {
                        reject(ClaudeFailure(code: "OFFLINE", message: "暂时无法连接电脑，请确认 AgentRelay 网关在线。"))
                    }
                } else {
                    reject(request.writes
                        ? request.unknownOperation()
                        : ClaudeFailure(code: "READ_FAILED", message: "暂时无法读取 Claude 会话。"))
                }
            }
        )
    }

    public func butlerCall(_ call: CAPPluginCall) {
        butlerCall(call: call)
    }

    public func butlerCall(call: CAPPluginCall) {
        let options = (call.options as? [String: Any]) ?? [:]
        guard let request = try? ButlerRequest(options: options) else {
            call.reject("管家请求无效。", "invalid_input")
            return
        }
        guard let session = secureStore.session() else {
            call.reject("请先配对电脑。", "unpaired")
            return
        }
        guard displayedGateway(session) == request.gateway else {
            call.reject("配对电脑已变化，请重新打开管家。", "gateway_changed")
            return
        }
        guard uiForeground else {
            call.reject("请回到已连接的管家页面。", "backgrounded")
            return
        }

        let generation = pairingGeneration
        let timeout: TimeInterval = request.modelCall ? BUTLER_MODEL_TIMEOUT_SECONDS : 20.0

        recoverableRequestAsync(
            session: session,
            readOnly: request.readOnly,
            timeoutSeconds: timeout,
            path: request.spec.path,
            queryItems: [],
            buildRequest: { route, url in
                request.buildURLRequest(url: url, cookie: route.cookie)
            },
            consume: { route, statusCode, _, data in
                let parsed: [String: Any]
                do {
                    parsed = try request.consume(statusCode: statusCode, data: data)
                } catch let error as ButlerError {
                    if shouldClearPairedSession(httpStatus: error.httpStatus, errorCode: error.code) {
                        self.clearExpiredSessionAsync(route.cookie)
                    }
                    throw error
                }
                if generation != self.pairingGeneration || self.currentDisplayedGateway() != request.gateway {
                    throw ButlerError(code: "gateway_changed", message: "配对电脑已变化，请重新打开管家。")
                }
                return parsed
            },
            onSuccess: { payload in
                call.resolve(payload)
            },
            onFailure: { error in
                let (message, code) = butlerFailurePayload(error)
                call.reject(message, code)
            }
        )
    }

    // MARK: - Codex & Local Usage HTTP APIs

    public func readLocalUsage(call: CAPPluginCall) {
        guard let origin = call.getString("gateway") else {
            call.reject("用量统计请求无效。", "INVALID_USAGE")
            return
        }
        let from = call.getString("from")
        let hours = call.getInt("hours")
        let mismatch = (from == nil) != (hours == nil)
        let invalidRange = from != nil && (
            !matchesFullRegex(from!, pattern: "^[0-9]{1,16}$") || hours == nil || hours! < 1 || hours! > 26
        )
        if mismatch || invalidRange {
            call.reject("用量统计日期无效。", "INVALID_USAGE")
            return
        }
        var items: [URLQueryItem] = []
        if let from { items.append(URLQueryItem(name: "from", value: from)) }
        if let hours { items.append(URLQueryItem(name: "hours", value: String(hours))) }
        if call.getBool("refresh") == true { items.append(URLQueryItem(name: "refresh", value: "1")) }

        readPageAsync(
            call: call,
            endpoint: "api/local-usage",
            queryItems: items,
            errorMessage: "暂时无法读取用量统计。",
            origin: origin
        )
    }

    public func listThreads(call: CAPPluginCall) {
        let cursor = call.getString("cursor")
        if let cursor, cursor.isEmpty || cursor.count > 2048 {
            call.reject("对话列表分页标记无效，请刷新。", "INVALID_CURSOR")
            return
        }
        var items: [URLQueryItem] = []
        if let cursor { items.append(URLQueryItem(name: "cursor", value: cursor)) }
        if cursor == nil && call.getBool("fresh") == true {
            items.append(URLQueryItem(name: "fresh", value: "1"))
        }
        readPageAsync(
            call: call,
            endpoint: "api/threads",
            queryItems: items,
            errorMessage: "暂时无法读取 Codex 对话列表。"
        )
    }

    public func readHistory(call: CAPPluginCall) {
        let threadId = call.getString("threadId") ?? ""
        let before = call.getString("before")
        guard matchesFullRegex(threadId, pattern: "^[A-Za-z0-9_-]{1,180}$"),
              before == nil || (!before!.isEmpty && before!.count <= 4096) else {
            call.reject("对话或分页标记无效。", "INVALID_HISTORY")
            return
        }
        let rawOptions = (call.options as? [String: Any]) ?? [:]
        let limit = min(max(call.getInt("limit") ?? 40, 1), 100)
        let trackHistory = before == nil && !rawOptions.keys.contains("limit")
        var items: [URLQueryItem] = [
            URLQueryItem(name: "threadId", value: threadId),
            URLQueryItem(name: "limit", value: String(limit)),
        ]
        if let before {
            items.append(URLQueryItem(name: "before", value: before))
            items.append(URLQueryItem(name: "conversation", value: "1"))
        }
        readPageAsync(
            call: call,
            endpoint: "api/thread/history",
            queryItems: items,
            errorMessage: "暂时无法读取这条 Codex 对话。",
            historyProvider: trackHistory ? "codex" : nil
        )
    }

    public func readHistoryItem(call: CAPPluginCall) {
        let threadId = call.getString("threadId") ?? ""
        let turnId = call.getString("turnId") ?? ""
        let itemId = call.getString("itemId") ?? ""
        guard matchesFullRegex(threadId, pattern: "^[A-Za-z0-9_-]{1,180}$"),
              !turnId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !itemId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              turnId.count <= 512, itemId.count <= 512 else {
            call.reject("对话或记录标识无效。", "INVALID_HISTORY")
            return
        }
        readPageAsync(
            call: call,
            endpoint: "api/thread/item",
            queryItems: [
                URLQueryItem(name: "threadId", value: threadId),
                URLQueryItem(name: "turnId", value: turnId),
                URLQueryItem(name: "itemId", value: itemId),
            ],
            errorMessage: "暂时无法读取这条活动的详情。"
        )
    }

    public func listCodexModels(call: CAPPluginCall) {
        var items = [URLQueryItem(name: "kind", value: "models")]
        if call.getBool("fresh") == true {
            items.append(URLQueryItem(name: "fresh", value: "1"))
        }
        readPageAsync(
            call: call,
            endpoint: "api/metadata",
            queryItems: items,
            errorMessage: "暂时无法读取 Codex 模型列表。"
        )
    }

    public func readCodexModelDefaults(call: CAPPluginCall) {
        let cwd = call.getString("cwd")
        if let cwd, cwd.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || cwd.count > 4096 || cwd.contains("\u{0000}") {
            call.reject("对话目录无效，无法读取桌面默认设置。", "INVALID_DIRECTORY")
            return
        }
        var items: [URLQueryItem] = []
        if let cwd { items.append(URLQueryItem(name: "cwd", value: cwd)) }
        readPageAsync(
            call: call,
            endpoint: "api/permissions",
            queryItems: items,
            errorMessage: "暂时无法读取 Codex 桌面默认设置。",
            transform: { result in
                if let defaults = result["defaults"] {
                    return ["defaults": defaults]
                }
                return [:]
            }
        )
    }

    private func readPageAsync(
        call: CAPPluginCall,
        endpoint: String,
        queryItems: [URLQueryItem],
        errorMessage: String,
        origin: String? = nil,
        historyProvider: String? = nil,
        transform: @escaping ([String: Any]) -> [String: Any] = { $0 }
    ) {
        guard let session = secureStore.session() else {
            rejectGatewayError(call, GatewayError("SESSION_EXPIRED", "请重新配对。"))
            return
        }
        if let origin, displayedGateway(session) != origin {
            call.reject("连接已切换，请刷新。", "SESSION_CHANGED")
            return
        }
        let startedAt = historyProvider != nil ? Self.elapsedRealtimeMs() : 0

        recoverableRequestAsync(
            session: session,
            readOnly: true,
            path: endpoint,
            queryItems: queryItems,
            buildRequest: { candidate, url in
                var req = URLRequest(url: url)
                req.httpMethod = "GET"
                req.setValue(candidate.cookie, forHTTPHeaderField: "Cookie")
                req.setValue("application/json", forHTTPHeaderField: "Accept")
                req.setValue(AGENTRELAY_IOS_USER_AGENT, forHTTPHeaderField: "User-Agent")
                return req
            },
            consume: { candidate, statusCode, _, data in
                if statusCode == 401 {
                    self.clearExpiredSessionAsync(candidate.cookie)
                    throw GatewayError("SESSION_EXPIRED", "会话已失效，请重新配对。")
                }
                guard (200...299).contains(statusCode) else {
                    throw GatewayError("READ_FAILED", errorMessage)
                }
                if data.count > 4 * 1024 * 1024 {
                    throw GatewayError("PAGE_TOO_LARGE", "这页对话数据过大，请在电脑端查看。")
                }
                guard let parsed = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
                    throw GatewayError("READ_FAILED", errorMessage)
                }
                return transform(parsed)
            },
            onSuccess: { result in
                if let historyProvider {
                    self.recordHistoryTiming(provider: historyProvider, startedAtMs: startedAt)
                }
                call.resolve(result)
            },
            onFailure: { error in
                if let historyProvider {
                    self.recordHistoryTiming(provider: historyProvider, startedAtMs: startedAt)
                }
                self.rejectGatewayError(call, error)
            }
        )
    }

    // MARK: - History Image & Document Media APIs

    public func readHistoryImage(call: CAPPluginCall) {
        let gateway = call.getString("gateway") ?? ""
        let path = call.getString("path") ?? ""
        let mediaRequest: HistoryMediaRequest
        let session: GatewaySession
        do {
            mediaRequest = try HistoryMediaRequest(gateway: gateway, path: path, media: .image)
            guard let existing = secureStore.session() else {
                throw HistoryMediaFailure(code: "SESSION_EXPIRED", message: "会话已失效，请重新配对。", reason: HistoryMediaReason.network.wire)
            }
            if displayedGateway(existing) != gateway {
                throw HistoryMediaFailure(code: "GATEWAY_CHANGED", message: "配对电脑已变化，请重新打开对话。", reason: HistoryMediaReason.network.wire)
            }
            session = existing
        } catch let failure as HistoryMediaFailure {
            rejectMediaFailure(call, failure)
            return
        } catch {
            call.reject("暂时无法显示这张图片。", "ATTACHMENT_READ_FAILED", nil, ["reason": HistoryMediaReason.network.wire])
            return
        }

        let generation = pairingGeneration
        let rawTransferId = call.getString("transferId")
        let transferId = (rawTransferId != nil && matchesFullRegex(rawTransferId!, pattern: "^[A-Za-z0-9_-]{1,64}$"))
            ? rawTransferId!
            : mediaProgressKey(gateway: gateway, path: path)

        let sink = MemoryMediaSink(maxCapacity: Int64(MAX_HISTORY_IMAGE_BYTES))
        let policy = MediaTransferPolicy(progressMinBytesDelta: 32 * 1024)
        let transfer = ResumableMediaTransfer(
            transferId: transferId,
            media: .image,
            initialRoute: session,
            sink: sink,
            policy: policy,
            recorder: mediaTransferRecorder,
            validateMime: historyImageMime,
            requiredPrefix: nil,
            prepareRequest: { [weak self] route, _, _ in
                guard let self else {
                    throw HistoryMediaFailure(code: "CANCELLED", message: "已关闭预览。")
                }
                guard displayedGateway(route) == gateway else {
                    throw HistoryMediaFailure(code: "GATEWAY_CHANGED", message: "配对电脑已变化，请重新打开对话。", reason: HistoryMediaReason.network.wire)
                }
                let prepared = try self.phoneNetwork.prepare(
                    session: route,
                    path: mediaRequest.requestPath,
                    queryItems: mediaRequest.queryItems,
                    schemeOverride: nil,
                    timeoutSeconds: 20.0,
                    pairing: nil,
                    policyOnly: false
                )
                var req = mediaRequest.buildURLRequest(url: prepared.url, cookie: route.cookie)
                req.setValue(AGENTRELAY_IOS_USER_AGENT, forHTTPHeaderField: "User-Agent")
                return (prepared, req)
            },
            onUnauthorized: { [weak self] route in
                self?.clearExpiredSessionAsync(route.cookie)
            },
            recoverRoute: { [weak self] route, _, done in
                guard let self else { done(nil); return }
                self.requestRouteRecovery(session: route, generation: generation) { recovered, _ in
                    done(recovered)
                }
            },
            onProgress: { [weak self] progress in
                self?.foregroundBridge?.onMediaProgress(progress.toJSObject())
            }
        )

        mediaQueue.async { [weak self] in
            guard let self else { return }
            _ = transfer.start { result in
                switch result {
                case .success(let (completedSink, mime)):
                    let data = (completedSink as? MemoryMediaSink)?.snapshotData() ?? Data()
                    do {
                        guard let info = historyImageBoundsAndMime(data: data), info.mime == mime else {
                            throw MediaTransferError(
                                media: .image,
                                stage: .decode,
                                reason: .decodeFailed,
                                bytesRead: Int64(data.count),
                                totalBytes: Int64(data.count),
                                legacyCode: "IMAGE_FORMAT"
                            )
                        }
                        guard historyImageWithinDecodeBounds(width: info.width, height: info.height) else {
                            throw MediaTransferError(
                                media: .image,
                                stage: .decode,
                                reason: .tooLarge,
                                bytesRead: Int64(data.count),
                                totalBytes: Int64(data.count),
                                legacyCode: "IMAGE_TOO_LARGE"
                            )
                        }
                        let preview = try historyImagePreview(data: data, mime: mime, width: info.width, height: info.height)
                        if generation != self.pairingGeneration || self.currentDisplayedGateway() != displayedGateway(session) {
                            call.reject(
                                "配对电脑已变化，请重新打开对话。",
                                "GATEWAY_CHANGED",
                                nil,
                                ["reason": HistoryMediaReason.network.wire, "stage": MediaTransferStage.decode.wire]
                            )
                        } else {
                            self.lastHttpSuccessAtMs = Self.elapsedRealtimeMs()
                            call.resolve(preview)
                        }
                    } catch let err as MediaTransferError {
                        self.rejectMediaTransferError(call, err)
                    } catch let failure as HistoryMediaFailure {
                        self.rejectMediaFailure(call, failure)
                    } catch {
                        call.reject("暂时无法显示这张图片。", "ATTACHMENT_READ_FAILED", nil, ["reason": HistoryMediaReason.network.wire])
                    }

                case .failure(let error):
                    self.rejectMediaTransferError(call, error)
                }
            }
        }
    }

    public func readHistoryDocument(call: CAPPluginCall) {
        let gateway = call.getString("gateway") ?? ""
        let path = call.getString("path") ?? ""
        let mediaRequest: HistoryMediaRequest
        let session: GatewaySession
        do {
            mediaRequest = try HistoryMediaRequest(gateway: gateway, path: path, media: .document)
            guard let existing = secureStore.session() else {
                throw HistoryMediaFailure(code: "SESSION_EXPIRED", message: "会话已失效，请重新配对。", reason: HistoryMediaReason.network.wire)
            }
            if displayedGateway(existing) != gateway {
                throw HistoryMediaFailure(code: "GATEWAY_CHANGED", message: "配对电脑已变化，请重新打开对话。", reason: HistoryMediaReason.network.wire)
            }
            session = existing
        } catch let failure as HistoryMediaFailure {
            rejectMediaFailure(call, failure)
            return
        } catch {
            call.reject("暂时无法显示这个附件。", "ATTACHMENT_READ_FAILED", nil, ["reason": HistoryMediaReason.network.wire])
            return
        }

        recoverableRequestAsync(
            session: session,
            readOnly: true,
            path: mediaRequest.requestPath,
            queryItems: mediaRequest.queryItems,
            buildRequest: { route, url in
                guard displayedGateway(route) == gateway else {
                    throw HistoryMediaFailure(code: "GATEWAY_CHANGED", message: "配对电脑已变化，请重新打开对话。", reason: HistoryMediaReason.network.wire)
                }
                var req = mediaRequest.buildURLRequest(url: url, cookie: route.cookie)
                req.setValue(AGENTRELAY_IOS_USER_AGENT, forHTTPHeaderField: "User-Agent")
                return req
            },
            consume: { route, statusCode, headers, data in
                if statusCode == 401 {
                    self.clearExpiredSessionAsync(route.cookie)
                    throw HistoryMediaFailure(code: "SESSION_EXPIRED", message: "会话已失效，请重新配对。", reason: HistoryMediaReason.network.wire, httpStatus: 401)
                }
                if statusCode != 200 {
                    let contentType = Self.headerValue(headers, named: "content-type")?.lowercased() ?? ""
                    let errPayload: [String: Any]? = (contentType.contains("json") && data.count <= 16 * 1024)
                        ? (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
                        : nil
                    throw historyHttpFailure(status: statusCode, payload: errPayload)
                }
                let contentType = Self.headerValue(headers, named: "content-type")?.lowercased() ?? ""
                guard contentType.contains("application/json") else {
                    throw HistoryMediaFailure(code: "DOCUMENT_FORMAT", message: "电脑返回的附件不是可预览的文本。", reason: HistoryMediaReason.format.wire)
                }
                if data.count > mediaRequest.maxResponseBytes {
                    throw HistoryMediaFailure(code: "DOCUMENT_TOO_LARGE", message: "文件过大，请在电脑查看。", reason: HistoryMediaReason.tooLarge.wire)
                }
                let doc = try mediaRequest.parseDocument(data: data)
                return doc.toJSObject()
            },
            onSuccess: { result in
                if self.currentDisplayedGateway() != displayedGateway(session) {
                    call.reject("配对电脑已变化，请重新打开对话。", "GATEWAY_CHANGED", nil, ["reason": HistoryMediaReason.network.wire])
                } else {
                    call.resolve(result)
                }
            },
            onFailure: { error in
                if let failure = error as? HistoryMediaFailure {
                    self.rejectMediaFailure(call, failure)
                } else if isPinMismatchError(error) {
                    call.reject("电脑证书指纹不符，请核对后重新扫码。", "LAN_PIN_MISMATCH", nil, ["reason": HistoryMediaReason.forbidden.wire])
                } else if error is URLError {
                    call.reject("暂时无法读取附件，请检查网关连接后重试。", "OFFLINE", nil, ["reason": HistoryMediaReason.network.wire])
                } else {
                    call.reject("暂时无法显示这个附件。", "ATTACHMENT_READ_FAILED", nil, ["reason": HistoryMediaReason.network.wire])
                }
            }
        )
    }

    private func rejectMediaFailure(_ call: CAPPluginCall, _ failure: HistoryMediaFailure) {
        var data: [String: Any] = ["reason": failure.reason]
        if let httpStatus = failure.httpStatus { data["httpStatus"] = httpStatus }
        call.reject(failure.message, failure.code, nil, data)
    }

    private func rejectMediaTransferError(_ call: CAPPluginCall, _ error: MediaTransferError) {
        var data: [String: Any] = [
            "reason": mapMediaReasonToHistoryReason(error.reason),
            "stage": error.stage.wire,
            "failureReason": error.reason.wire,
            "bytesRead": error.bytesRead,
        ]
        if let totalBytes = error.totalBytes { data["totalBytes"] = totalBytes }
        if let httpStatus = error.httpStatus { data["httpStatus"] = httpStatus }
        call.reject(error.message, error.legacyCode, nil, data)
    }

    // MARK: - Viewer & Background Refresh Bridges

    /// Downloads a PDF from the paired gateway to a temporary file with HTTP Range resume,
    /// `%PDF-` magic header check, free-space check, and stale `pdf-*.tmp` cleanup.
    public func downloadPdfToTempFile(
        gateway: String,
        path: String,
        transferId: String? = nil,
        onProgress: @escaping (MediaTransferProgress) -> Void,
        completion: @escaping (Result<URL, Error>) -> Void
    ) -> URLSessionTask? {
        let mediaRequest: HistoryMediaRequest
        let session: GatewaySession
        do {
            mediaRequest = try HistoryMediaRequest(gateway: gateway, path: path, media: .pdf)
            guard let existing = secureStore.session() else {
                throw MediaTransferError(
                    media: .pdf,
                    stage: .request,
                    reason: .authExpired,
                    customMessage: "请先配对电脑。"
                )
            }
            guard displayedGateway(existing) == gateway else {
                throw MediaTransferError(
                    media: .pdf,
                    stage: .request,
                    reason: .authExpired,
                    customMessage: "配对电脑已变化，请重新打开对话。"
                )
            }
            session = existing
        } catch {
            completion(.failure(error))
            return nil
        }

        let tempDir = FileManager.default.temporaryDirectory
        sweepStalePdfTemps(in: tempDir)
        let freeBytes = max(0, availableVolumeBytes(at: tempDir) - 16 * 1024 * 1024)
        let tempURL = tempDir.appendingPathComponent("pdf-\(UUID().uuidString).tmp")
        let sink: TempFileMediaSink
        do {
            sink = try TempFileMediaSink(fileURL: tempURL, maxCapacity: max(freeBytes, 1))
        } catch {
            completion(.failure(MediaTransferError(
                media: .pdf,
                stage: .request,
                reason: .storageFull,
                customMessage: "临时文件创建失败，请检查手机存储空间。"
            )))
            return nil
        }

        let generation = pairingGeneration
        let resolvedTransferId = transferId ?? mediaProgressKey(gateway: gateway, path: path)
        let transfer = ResumableMediaTransfer(
            transferId: resolvedTransferId,
            media: .pdf,
            initialRoute: session,
            sink: sink,
            policy: MediaTransferPolicy(),
            recorder: mediaTransferRecorder,
            validateMime: pdfMediaMime,
            requiredPrefix: PDF_MAGIC_PREFIX,
            prepareRequest: { [weak self] route, _, _ in
                guard let self else {
                    throw HistoryMediaFailure(code: "CANCELLED", message: "已关闭预览。")
                }
                guard displayedGateway(route) == gateway else {
                    throw HistoryMediaFailure(code: "GATEWAY_CHANGED", message: "配对电脑已变化，请重新打开对话。")
                }
                let prepared = try self.phoneNetwork.prepare(
                    session: route,
                    path: mediaRequest.requestPath,
                    queryItems: mediaRequest.queryItems.isEmpty ? nil : mediaRequest.queryItems,
                    schemeOverride: nil,
                    timeoutSeconds: 20.0,
                    pairing: nil,
                    policyOnly: false
                )
                var req = mediaRequest.buildURLRequest(url: prepared.url, cookie: route.cookie)
                req.setValue(AGENTRELAY_IOS_USER_AGENT, forHTTPHeaderField: "User-Agent")
                return (prepared, req)
            },
            onUnauthorized: { [weak self] route in
                self?.clearExpiredSessionAsync(route.cookie)
            },
            recoverRoute: { [weak self] route, _, done in
                guard let self else { done(nil); return }
                self.requestRouteRecovery(session: route, generation: generation) { recovered, _ in
                    done(recovered)
                }
            },
            onProgress: { [weak self] progress in
                onProgress(progress)
                self?.foregroundBridge?.onMediaProgress(progress.toJSObject())
            }
        )

        return transfer.start { [weak self] result in
            sink.close()
            guard let self else {
                try? FileManager.default.removeItem(at: tempURL)
                return
            }
            switch result {
            case .success:
                if generation != self.pairingGeneration || self.currentDisplayedGateway() != gateway {
                    try? FileManager.default.removeItem(at: tempURL)
                    completion(.failure(MediaTransferError(
                        media: .pdf,
                        stage: .decode,
                        reason: .authExpired,
                        customMessage: "配对电脑已变化，请重新打开对话。"
                    )))
                } else {
                    self.lastHttpSuccessAtMs = Self.elapsedRealtimeMs()
                    completion(.success(tempURL))
                }
            case .failure(let error):
                try? FileManager.default.removeItem(at: tempURL)
                completion(.failure(error))
            }
        }
    }

    /// Proxies a single localhost computer web-preview resource via `POST /api/phone/web-preview`.
    public func fetchComputerPageResource(
        gateway: String,
        origin: String,
        resource: String,
        completion: @escaping (ComputerResource) -> Void
    ) -> URLSessionDataTask? {
        let generation = pairingGeneration
        guard let session = secureStore.session(),
              displayedGateway(session) == gateway else {
            completion(ComputerResource(status: 401))
            return nil
        }
        let prepared: PhoneNetworkClient.PreparedRoute
        let bodyData: Data
        do {
            prepared = try phoneNetwork.prepare(
                session: session,
                path: "api/phone/web-preview",
                queryItems: nil,
                schemeOverride: nil,
                timeoutSeconds: 14.0,
                pairing: nil,
                policyOnly: false
            )
            bodyData = try JSONSerialization.data(withJSONObject: [
                "origin": origin,
                "resource": resource,
            ])
        } catch {
            completion(ComputerResource(status: 503))
            return nil
        }

        var request = URLRequest(url: prepared.url)
        request.httpMethod = "POST"
        request.timeoutInterval = 14.0
        request.setValue(session.cookie, forHTTPHeaderField: "Cookie")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(AGENTRELAY_IOS_USER_AGENT, forHTTPHeaderField: "User-Agent")
        request.httpBody = bodyData

        let maxBytes = 5 * 1024 * 1024
        let task = prepared.session.dataTask(with: request) { [weak self] data, response, error in
            defer { prepared.invalidate() }
            guard let self else {
                completion(ComputerResource(status: 410))
                return
            }
            if error != nil {
                completion(ComputerResource(status: 503))
                return
            }
            guard let http = response as? HTTPURLResponse else {
                completion(ComputerResource(status: 502))
                return
            }
            if http.statusCode != 200 {
                if http.statusCode == 401 {
                    self.clearExpiredSessionAsync(session.cookie)
                }
                completion(ComputerResource(status: http.statusCode))
                return
            }
            guard let mime = Self.headerValue(http.allHeaderFields, named: "x-relay-preview-type"),
                  !mime.isEmpty else {
                completion(ComputerResource(status: 502))
                return
            }
            let payload = data ?? Data()
            if payload.count > maxBytes {
                completion(ComputerResource(status: 413))
                return
            }
            if generation != self.pairingGeneration || self.currentDisplayedGateway() != gateway {
                completion(ComputerResource(status: 401))
                return
            }
            completion(ComputerResource(status: 200, mimeType: mime, data: payload))
        }
        task.resume()
        return task
    }

    /// Fetches a read-only `GET /api/butler/radar` snapshot for `BGAppRefreshTask` background polling.
    public func fetchButlerRadarSnapshot(completion: @escaping ([String: Any]?) -> Void) {
        guard let session = secureStore.session(),
              (try? requireSecurePhoneSession(session)) != nil else {
            completion(nil)
            return
        }
        let prepared: PhoneNetworkClient.PreparedRoute
        do {
            prepared = try phoneNetwork.prepare(
                session: session,
                path: "api/butler/radar",
                queryItems: nil,
                schemeOverride: nil,
                timeoutSeconds: 12.0,
                pairing: nil,
                policyOnly: false
            )
        } catch {
            completion(nil)
            return
        }
        var req = URLRequest(url: prepared.url)
        req.httpMethod = "GET"
        req.setValue(session.cookie, forHTTPHeaderField: "Cookie")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue(AGENTRELAY_IOS_USER_AGENT, forHTTPHeaderField: "User-Agent")

        let task = prepared.session.dataTask(with: req) { [weak self] data, response, error in
            defer { prepared.invalidate() }
            guard error == nil,
                  let http = response as? HTTPURLResponse else {
                completion(nil)
                return
            }
            if http.statusCode == 401 {
                self?.clearExpiredSessionAsync(session.cookie)
                completion(nil)
                return
            }
            guard (200...299).contains(http.statusCode),
                  let data, data.count <= MAX_BUTLER_RESPONSE_BYTES,
                  let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
                completion(nil)
                return
            }
            completion(json)
        }
        task.resume()
    }

    // MARK: - Diagnostics

    public func networkDiagnostics(call: CAPPluginCall) {
        let payload = diagnosticsLock.locked { () -> [String: Any] in
            let counts = (diagnosticsDefaults.dictionary(forKey: diagCountsKey) as? [String: Int]) ?? [:]
            let events = loadDiagArrayLocked(forKey: diagLinkHistoryKey)
            let readFailures = loadDiagArrayLocked(forKey: diagReadFailuresKey)
            var timings: [[String: Any]] = []
            for provider in ["codex", "antigravity", "claude"] {
                if let raw = diagnosticsDefaults.string(forKey: diagHistoryTimingPrefix + provider),
                   let data = raw.data(using: .utf8),
                   let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
                    timings.append(obj)
                }
            }
            return [
                "counts": counts,
                "events": events,
                "readFailures": readFailures,
                "historyTimings": timings,
                "mediaTransfers": mediaTransferRecorder.toJSArray(),
                "roaming": roamingCoordinator.diagnosticsDictionary(
                    networkKey: currentPhoneRouteNetworkKey(),
                    vpnActive: isVpnTransportActive(),
                    connectedRouteKind: connectedRouteKind
                ),
            ]
        }
        call.resolve(payload)
    }

    private func recordNetwork(_ event: String, elapsedMs: Int64? = nil, detail: String? = nil) {
        diagnosticsLock.locked {
            var counts = (diagnosticsDefaults.dictionary(forKey: diagCountsKey) as? [String: Int]) ?? [:]
            counts[event] = (counts[event] ?? 0) + 1
            diagnosticsDefaults.set(counts, forKey: diagCountsKey)
        }
        let suffix = (detail.map { " \($0)" } ?? "") + (elapsedMs.map { " \($0)ms" } ?? "")
        os_log("%{public}@%{public}@", log: log, type: .info, event, suffix)
    }

    private func recordLink(kind: String, route: String, reason: String, durationMs: Int64?, routeKind: String? = nil) {
        let now = Self.elapsedRealtimeMs()
        let resolvedKind = routeKind ?? (route == "lan" ? "lan" : (route == "tailscale" ? "tailscale" : (route == "自建中继" || route == "relay" ? "relay" : "")))
        var entry: [String: Any] = [
            "at": Self.currentTimeMillis(),
            "kind": kind,
            "route": route,
            "routeKind": resolvedKind,
            "reason": reason,
            "background": !uiForeground,
        ]
        if let durationMs { entry["durationMs"] = durationMs }
        if kind == "down" {
            if let lastFrame = lastSocketFrameAtMs { entry["lastFrameAgeMs"] = max(0, now - lastFrame) }
            if let lastPing = lastPingSentAtMs { entry["lastPingAgeMs"] = max(0, now - lastPing) }
            if let bgSince = backgroundSinceMs { entry["backgroundMs"] = max(0, now - bgSince) }
            if uiForeground, let ret = lastReturnAtMs, (now - ret) >= 0 && (now - ret) <= 10_000 {
                entry["previousBackgroundMs"] = previousBackgroundMs
            }
            if maxProbeLagMs > 0 { entry["probeLagMs"] = maxProbeLagMs }
            entry["networkBlocked"] = defaultNetworkBlocked
        }
        diagnosticsLock.locked {
            var history = loadDiagArrayLocked(forKey: diagLinkHistoryKey)
            if history.count >= 50 { history.removeFirst(history.count - 49) }
            history.append(entry)
            saveDiagArrayLocked(history, forKey: diagLinkHistoryKey)
        }
    }

    private func recordDisconnectionLocked(reason: String, atMs: Int64) {
        guard disconnectedAtMs == nil else { return }
        let dur = connectedAtMs.map { max(0, atMs - $0) }
        recordLink(kind: "down", route: connectedRoute ?? "", reason: reason, durationMs: dur, routeKind: connectedRouteKind)
        connectedAtMs = nil
        disconnectedAtMs = atMs
        maxProbeLagMs = 0
    }

    private func recordReadFailure(session: GatewaySession, error: Error, reason: String, durationMs: Int64) {
        let phone = currentEngineIPv4Interfaces().map { $0.address }.joined(separator: ", ")
        let rawMsg = error.localizedDescription
            .replacingOccurrences(of: "https?://[^\\s]+", with: "[URL]", options: .regularExpression)
            .replacingOccurrences(of: "[\\r\\n\\t]", with: " ", options: .regularExpression)
        let message = String(rawMsg.prefix(160))
        let endpoint = (try? gatewayEndpointURL(session).host) ?? ""
        let address: String
        switch session.routeKind {
        case .relay:
            address = session.relayRoute?.host ?? ""
        case .tailscale:
            address = session.useFallback ? (session.fallbackIp ?? endpoint) : endpoint
        case .lan:
            address = endpoint
        }
        let entry: [String: Any] = [
            "at": Self.currentTimeMillis(),
            "route": phoneRouteDisplayName(session),
            "routeKind": phoneRouteKindWire(session),
            "reason": reason,
            "durationMs": max(0, durationMs),
            "type": String(describing: type(of: error)),
            "message": message,
            "phone": phone,
            "computer": address,
        ]
        diagnosticsLock.locked {
            var history = loadDiagArrayLocked(forKey: diagReadFailuresKey)
            if history.count >= 50 { history.removeFirst(history.count - 49) }
            history.append(entry)
            saveDiagArrayLocked(history, forKey: diagReadFailuresKey)
        }
    }

    private func recordHistoryTiming(provider: String, startedAtMs: Int64) {
        let readMs = max(0, Self.elapsedRealtimeMs() - startedAtMs)
        let timing: [String: Any] = [
            "provider": provider,
            "at": Self.currentTimeMillis(),
            "queueMs": 0,
            "readMs": readMs,
        ]
        if let data = try? JSONSerialization.data(withJSONObject: timing),
           let str = String(data: data, encoding: .utf8) {
            diagnosticsLock.locked {
                diagnosticsDefaults.set(str, forKey: diagHistoryTimingPrefix + provider)
            }
        }
    }

    private func loadDiagArrayLocked(forKey key: String) -> [[String: Any]] {
        guard let raw = diagnosticsDefaults.string(forKey: key),
              let data = raw.data(using: .utf8),
              let arr = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] else {
            return []
        }
        return arr
    }

    private func saveDiagArrayLocked(_ array: [[String: Any]], forKey key: String) {
        if let data = try? JSONSerialization.data(withJSONObject: array),
           let str = String(data: data, encoding: .utf8) {
            diagnosticsDefaults.set(str, forKey: key)
        }
    }

    private func clearDiagnostics() {
        diagnosticsLock.locked {
            diagnosticsDefaults.removeObject(forKey: diagCountsKey)
            diagnosticsDefaults.removeObject(forKey: diagLinkHistoryKey)
            diagnosticsDefaults.removeObject(forKey: diagReadFailuresKey)
            for provider in ["codex", "antigravity", "claude"] {
                diagnosticsDefaults.removeObject(forKey: diagHistoryTimingPrefix + provider)
            }
        }
        mediaTransferRecorder.clear()
    }

    // MARK: - Session Clearing, Access Refusals & GatewayState Builder

    private func clearAccessRefusalLocked() {
        accessNoticeWorkItem?.cancel()
        accessNoticeWorkItem = nil
        accessNotice = nil
    }

    private func reportAccessRefusalLocked(_ reason: String) {
        clearAccessRefusalLocked()
        accessNotice = reason
        emitConnectionStateLocked()
        if reason == "readonly" {
            let item = DispatchWorkItem { [weak self] in
                guard let self, self.accessNotice == "readonly" else { return }
                self.clearAccessRefusalLocked()
                self.emitConnectionStateLocked()
            }
            accessNoticeWorkItem = item
            actor.asyncAfter(deadline: .now() + 20.0, execute: item)
        }
    }

    private func clearExpiredSessionAsync(_ expiredCookie: String) {
        actor.async { [weak self] in
            guard let self else { return }
            if self.secureStore.session()?.cookie == expiredCookie {
                self.forgetSessionLocked(forgetPairing: false)
                self.emitConnectionStateLocked(self.buildStateLocked(nil))
            }
        }
    }

    private func forgetSessionLocked(forgetPairing: Bool) {
        clearAccessRefusalLocked()
        backgroundSecurityError = nil
        watchGate.resetPairing()
        resetRecoveryCoalescerLocked()
        cancelConnectInFlightLocked(error: nil)
        stopSocketLocked()
        phoneNetwork.evictAll()
        pairingGeneration += 1
        reconnectCoordinator.resetForNewPairing()
        roamingCoordinator.resetForPairingChange()
        publishUpgradeGeneration(roamingCoordinator.upgradeGeneration)
        routeMemory.clear()
        secureStore.clearSession(forgetPairing: forgetPairing)
        clearDiagnostics()
        connectedRoute = nil
        connectedRouteKind = nil
        checkedRoutesAtMs = nil
        clearLanCache()
        lastHttpSuccessAtMs = 0
        needsLanPairing = false
        BackgroundNotificationsManager.shared.onSessionCleared()
    }

    private func buildStateLocked(_ session: GatewaySession?) -> [String: Any] {
        var payload: [String: Any] = [
            "phase": session == nil ? "unpaired" : connection,
            "connectionVersion": connectionVersion,
        ]
        if watchGate.needsForegroundSync {
            payload["resumeSyncNeeded"] = true
        }
        guard let session else { return payload }

        payload["name"] = session.name
        payload["origin"] = displayedGateway(session)
        payload["routeMode"] = session.routeMode.wire
        if let accessNotice { payload["accessNotice"] = accessNotice }
        if let policy = session.routePolicy { payload["routePolicy"] = policy.toJSON() }

        var links: [String] = []
        for candidate in ([session.origin, session.tailnetOrigin, session.lanRoute].compactMap { $0 } + session.lanUrls) {
            if !links.contains(candidate) { links.append(candidate) }
        }
        payload["linkOrigins"] = links
        payload["route"] = connectedRoute ?? phoneRouteDisplayName(session)
        payload["routeKind"] = connectedRouteKind ?? phoneRouteKindWire(session)
        payload["hasRelays"] = !session.relays.isEmpty
        payload["quarantinedRelayCount"] = session.quarantinedRelays.count
        let usableCandidates = (try? phoneCandidates(session)) ?? []
        payload["noAvailableRoutes"] = usableCandidates.isEmpty
        payload["needsLanPairing"] = needsLanPairing

        if connection != "connected" {
            let allLinks = currentEngineIPv4Interfaces()
            let phoneIps = allLinks.filter { $0.isWifiOrEthernet && !$0.isVpn && isPrivateIp($0.address) }.map { $0.address }
            let hasMatchingLan = session.lanUrls.contains { isIPv4OnLocalSubnet($0) }
            let hasUsableRelay = !session.relays.isEmpty && session.allowsRoute(.relay)
            if !phoneIps.isEmpty && !hasMatchingLan && session.allowsRoute(.lan) {
                payload["lanMismatch"] = true
                payload["phoneIp"] = phoneIps.first!
                let savedHosts = session.lanUrls.map { gatewayHost($0) }.filter { !$0.isEmpty }
                payload["savedLanHosts"] = Array(NSOrderedSet(array: savedHosts).array.compactMap { $0 as? String })
            } else if phoneIps.isEmpty && !hasUsableRelay && session.allowsRoute(.tailscale) {
                let usesCell = stateLock.locked { _currentPathUsesCellular } || allLinks.contains { $0.isCellular }
                if usesCell {
                    let hasTailnet = session.tailnetOrigin != nil
                        || (session.origin != RELAY_SYNTHETIC_ORIGIN && !isPrivateIp(gatewayHost(session.origin)))
                    let hasVpn = allLinks.contains { $0.isVpn }
                    payload["cellularStatus"] = !hasTailnet ? "no-route" : (hasVpn ? "vpn" : "no-vpn")
                }
            }
        }
        return payload
    }

    private func emitConnectionStateLocked(_ payload: [String: Any]? = nil) {
        let state = payload ?? buildStateLocked(secureStore.session())
        foregroundBridge?.onConnectionState(state)
    }

    private func emitRouteChanged(_ payload: [String: Any]) {
        foregroundBridge?.onRouteChanged(payload)
    }

    private func emitChatFrame(_ frame: String) {
        foregroundBridge?.onChatFrame(frame)
    }

    // MARK: - Error Helpers

    private func invalidPairingError() -> GatewayError {
        GatewayError("INVALID_QR", "请扫描电脑管理页上的 AgentRelay 配对二维码。")
    }

    private func failureReason(_ error: Error) -> String {
        if isPinMismatchError(error) { return "pin" }
        if isRelayAuthUnauthorizedError(error) { return "relay_auth" }
        if let relayErr = error as? RelayAuthError {
            if relayErr.code == "gateway_offline" { return "relay_offline" }
            if relayErr.code == "rate_limited" { return "rate_limited" }
        }
        let ns = error as NSError
        if ns.domain == NSURLErrorDomain {
            switch ns.code {
            case NSURLErrorTimedOut: return "timeout"
            case NSURLErrorCannotFindHost, NSURLErrorDNSLookupFailed: return "dns"
            case NSURLErrorCannotConnectToHost, NSURLErrorNotConnectedToInternet: return "unreachable"
            default: return "io"
            }
        }
        return "io"
    }

    private func resolveSessionCallLocked(_ call: CAPPluginCall, session: GatewaySession?, error: Error?) {
        if let error {
            rejectGatewayError(call, error)
        } else {
            call.resolve(buildStateLocked(session))
        }
    }

    private func rejectGatewayError(_ call: CAPPluginCall, _ failure: Error) {
        if let gw = failure as? GatewayError {
            call.reject(gw.message, gw.kind)
        } else if let upgrade = failure as? PairingUpgradeRequiredError {
            call.reject(upgrade.message, "PAIRING_UPGRADE_REQUIRED")
        } else if isPinMismatchError(failure) {
            call.reject("电脑证书指纹不符，请核对后重新扫码。", "LAN_PIN_MISMATCH")
        } else if isRelayAuthUnauthorizedError(failure) {
            call.reject("自建中继暂未授权此设备（可能已被电脑暂停或移除），恢复权限后将自动重连。", "RELAY_AUTH_FAILED")
        } else if failure is URLError || failure is RelayAuthError {
            call.reject("连接正在恢复。", "OFFLINE")
        } else {
            call.reject("无法恢复本机配对，请清除配对后重新扫码。", "LOCAL_STATE")
        }
    }

    private static func headerValue(_ headers: [AnyHashable: Any], named name: String) -> String? {
        let lower = name.lowercased()
        for (k, v) in headers {
            if let key = k as? String, key.lowercased() == lower {
                return v as? String
            }
        }
        return nil
    }
}

private extension NSLock {
    func locked<T>(_ body: () throws -> T) rethrows -> T {
        lock()
        defer { unlock() }
        return try body()
    }
}
