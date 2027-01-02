package local.deskduo.app

import android.app.NotificationManager
import android.content.Context
import android.graphics.BitmapFactory
import android.net.ConnectivityManager
import android.net.LinkAddress
import android.net.LinkProperties
import android.net.Network
import android.net.NetworkCapabilities
import android.net.NetworkRequest
import android.os.Build
import android.os.SystemClock
import android.util.Base64
import android.util.Log
import com.getcapacitor.JSObject
import com.getcapacitor.PluginCall
import okhttp3.Call
import okhttp3.Callback
import okhttp3.ConnectionPool
import okhttp3.Cookie
import okhttp3.HttpUrl.Companion.toHttpUrlOrNull
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.RequestBody.Companion.toRequestBody
import okhttp3.Response
import okhttp3.WebSocket
import okhttp3.WebSocketListener
import org.json.JSONArray
import org.json.JSONObject
import java.io.IOException
import java.io.InterruptedIOException
import java.net.ConnectException
import java.net.NoRouteToHostException
import java.net.SocketTimeoutException
import java.net.UnknownHostException
import java.util.UUID
import java.util.concurrent.CompletableFuture
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.Executors
import java.util.concurrent.Future
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.RejectedExecutionException
import java.util.concurrent.ScheduledFuture
import java.util.concurrent.ThreadPoolExecutor
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicReference

/**
 * Process-level single owner of all AgentRelay networking, routing, WebSocket lifecycle,
 * async HTTP execution, and background task watching.
 */
internal class GatewayConnectionEngine private constructor(context: Context) {
    interface ForegroundBridge {
        fun onConnectionState(state: JSObject)
        fun onRouteChanged(payload: JSObject)
        fun onChatFrame(frame: String)
        fun onMediaProgress(payload: JSObject) {}
    }

    private class ResumeCheck(val call: PluginCall, val socket: WebSocket, val epoch: Long, val started: Long) {
        var timer: ScheduledFuture<*>? = null
        var retry: ScheduledFuture<*>? = null
    }

    private data class AddressRefreshResult(
        val session: GatewaySession,
        val needsLanPairing: Boolean?,
        val succeeded: Boolean,
    )

    private data class WorkRead(
        val thread: String,
        val turns: Boolean,
        val revision: Long = 0,
        val issued: Long = 0,
    )

    private val appContext = context.applicationContext
    private val actor = Executors.newSingleThreadExecutor { runnable ->
        Thread(runnable, "AgentRelay-Actor").apply { isDaemon = true }
    }
    private val scheduler = Executors.newSingleThreadScheduledExecutor { runnable ->
        Thread(runnable, "AgentRelay-Timer").apply { isDaemon = true }
    }
    private val coordPool = ThreadPoolExecutor(
        4,
        4,
        30L,
        TimeUnit.SECONDS,
        LinkedBlockingQueue(),
    ) { runnable ->
        Thread(runnable, "AgentRelay-Coord").apply { isDaemon = true }
    }.apply { allowCoreThreadTimeOut(true) }
    private val probePool = ThreadPoolExecutor(
        6,
        6,
        30L,
        TimeUnit.SECONDS,
        LinkedBlockingQueue(),
    ) { runnable ->
        Thread(runnable, "AgentRelay-Probe").apply { isDaemon = true }
    }.apply { allowCoreThreadTimeOut(true) }
    private val mediaPool = ThreadPoolExecutor(
        4,
        4,
        30L,
        TimeUnit.SECONDS,
        LinkedBlockingQueue(),
    ) { runnable ->
        Thread(runnable, "AgentRelay-Media").apply { isDaemon = true }
    }.apply { allowCoreThreadTimeOut(true) }

    internal val mediaTransferRecorder = MediaTransferRecorder { entry ->
        Log.i("AgentRelayMedia", entry.toSanitizedLogLine())
    }

    private val json = "application/json".toMediaType()
    private val client: OkHttpClient = newGatewayHttpClient()
    private val secureStore = SecureTokenStore(appContext)
    private val phoneNetwork = PhoneNetwork(client, denied = { session, reason ->
        submit {
            if (secureStore.session()?.cookie == session.cookie) reportAccessRefusal(reason)
        }
    }, localNetworkAvailable = { routeNetworkKey() != CELLULAR_NETWORK_KEY }, currentSession = secureStore::session)
    private val diagnostics = appContext.getSharedPreferences("agentrelay_network_counts", 0)
    private val diagnosticsLock = Any()
    private val timerLock = Any()
    private val connectivity = appContext.getSystemService(ConnectivityManager::class.java)
    private val routeMemory = PhoneRouteMemory(appContext.getSharedPreferences("agentrelay_route_memory", 0))
    private val lanDiscovery by lazy { LanDiscovery(appContext) }
    private val lanDiscoveryLock = Any()
    private val runningReads = ConcurrentHashMap.newKeySet<Call>()
    private val knownNetworks = ConcurrentHashMap.newKeySet<Network>()
    private val notificationLookup = NotificationThreadLookup()
    private val phoneClock: PhoneClock = SystemPhoneClock
    private val reconnectCoordinator = PhoneReconnectCoordinator(phoneClock)
    private val roamingCoordinator = PhoneRoamingCoordinator(phoneClock)
    private val attemptBinder = PhoneAttemptBinder(reconnectCoordinator)
    private val heartbeat = LinkHeartbeat()
    private val retention = ForegroundSocketRetention()
    private val watchGate = SyncWatchGate { phoneClock.elapsedRealtime() }
    private val recoveryCoalescer = RecoveryCoalescer<GatewaySession>(1_500L) { phoneClock.elapsedRealtime() }
    private val activeHttpWrites = AtomicInteger(0)

    @Volatile private var foregroundBridge: ForegroundBridge? = null
    @Volatile private var uiForeground = false
    @Volatile private var backgroundServiceActive = false
    @Volatile private var topology = ""
    @Volatile private var pairingGeneration = 0
    @Volatile private var defaultNetworkBlocked = false
    @Volatile private var needsLanPairing = false
    @Volatile private var socket: WebSocket? = null
    @Volatile private var lastHttpSuccessAt = 0L
    @Volatile private var discoveredLanCache: Pair<String, List<String>>? = null

    private val routeRefreshRunning = AtomicBoolean(false)

    // Actor-owned mutable state.
    private var connection = "offline"
    private var connectionVersion = 0
    private var foregroundSocketWanted = false
    private var socketSession: GatewaySession? = null
    private var socketOpened = false
    private var connectedRoute: String? = null
    private var connectedRouteKind: String? = null
    private var accessNotice: String? = null
    private var accessNoticeTimer: ScheduledFuture<*>? = null
    private var disconnectedAt: Long? = null
    private var connectedAt: Long? = null
    private var checkedRoutesAt: Long? = null
    private var lastSocketFrameAt: Long? = null
    private var lastPingSentAt: Long? = null
    private var lastPingSocket: WebSocket? = null
    private var lanEligibleAt = Long.MAX_VALUE
    private var reconnectCause = "started"
    private var failedRoute: GatewaySession? = null
    private val backgroundBackoff: Long
        get() = reconnectCoordinator.backgroundBackoffMs
    private var backgroundSecurityError: GatewayError? = null
    private var resumeCheck: ResumeCheck? = null
    private var networkDebounce: ScheduledFuture<*>? = null
    private var routeVerifyTimer: ScheduledFuture<*>? = null
    private var routeVerifySocket: WebSocket? = null
    private var routeVerifyScheduleLanUpgrade = false
    private var roamStandbyTimer: ScheduledFuture<*>? = null
    private var roamStandbyTask: Future<*>? = null
    private var roamStandbyRoute: GatewaySession? = null
    private var roamStandbyGeneration = 0L
    private var lanUpgradeTimer: ScheduledFuture<*>? = null
    private val lanUpgradeSlot = LanUpgradeProbeSlot<Future<*>>()
    private var backgroundRetry: ScheduledFuture<*>? = null
    private var connectInFlight: MutableList<(GatewaySession?, Throwable?, PhoneAttemptBinder.BoundAttempt) -> Unit>? = null
    private var connectInFlightAttempt: PhoneAttemptBinder.BoundAttempt? = null
    private var connectInFlightTask: Future<*>? = null
    private var activeSocketAttempt: PhoneAttemptBinder.BoundAttempt? = null

    // Unified background watcher state (actor-owned).
    private var backgroundWatcherActive = false
    private var bgWatched = linkedSetOf<String>()
    private var bgEpoch: String? = null
    private var bgSequence = 0L
    private var bgSynced = false
    private var bgApprovalSnapshot: JSONObject? = null
    private var bgReconcile = false
    private val bgStatusChecks = mutableMapOf<String, WorkRead>()
    private var bgRecheckTask: ScheduledFuture<*>? = null
    private var bgClaudeRefreshTask: ScheduledFuture<*>? = null
    private var claudeReading = false
    private var claudeReadGeneration = 0

    private val changes = object : ConnectivityManager.NetworkCallback() {
        override fun onAvailable(network: Network) {
            submit {
                if (connectivity.activeNetwork == network && defaultNetworkBlocked) {
                    defaultNetworkBlocked = false
                    heartbeat.reset()
                    armProbeTimer()
                    if (socket == null) scheduleBackgroundConnect(0)
                }
            }
            routesChanged("network_changed")
        }

        override fun onLost(network: Network) {
            routesChanged("network_changed")
        }

        override fun onBlockedStatusChanged(network: Network, blocked: Boolean) {
            submit {
                if (connectivity.activeNetwork != network) return@submit
                if (defaultNetworkBlocked == blocked) return@submit
                defaultNetworkBlocked = blocked
                reconnectCoordinator.setDefaultNetworkBlocked(blocked)
                recordNetwork(if (blocked) "network_blocked" else "network_unblocked")
                if (blocked) {
                    cancelResume()
                    cancelRouteVerifyAndStandby()
                    cancelLanUpgrade()
                } else {
                    heartbeat.reset()
                    val current = socket
                    if (current != null && connection == "connected") {
                        val now = phoneClock.elapsedRealtime()
                        if (sendPing(current, now)) {
                            heartbeat.probed(now)
                        } else {
                            val session = secureStore.session()
                            if (session != null) {
                                recordNetwork("socket_fail " + routeName(session) + " send_rejected")
                                endSocket(current, session, false, "send_rejected", attempt = activeSocketAttempt)
                            }
                        }
                    } else if (current == null && !uiForeground && backgroundActive()) {
                        backgroundRetry?.cancel(false)
                        backgroundRetry = null
                        scheduleBackgroundConnect(0)
                    }
                }
                armProbeTimer()
            }
        }
    }

    private val underlyingChanges = object : ConnectivityManager.NetworkCallback() {
        override fun onAvailable(network: Network) {
            knownNetworks.add(network)
            routesChanged("transport_available")
        }

        override fun onLost(network: Network) {
            knownNetworks.remove(network)
            routesChanged("transport_lost")
        }

        override fun onLinkPropertiesChanged(network: Network, linkProperties: LinkProperties) {
            routesChanged("network_changed")
        }
    }

    init {
        topology = pathSignature()
        connectivity.registerDefaultNetworkCallback(changes)
        connectivity.registerNetworkCallback(
            NetworkRequest.Builder()
                .addCapability(NetworkCapabilities.NET_CAPABILITY_NOT_VPN)
                .build(),
            underlyingChanges,
        )
        BackgroundMonitor.listen { submit { onBackgroundMonitorChanged() } }
        // The probe timer starts with an open socket. Background retry owns disconnected periods.
    }

    // --- Lifecycle & Bridge Attachment ---

    fun attachForeground(bridge: ForegroundBridge) {
        foregroundBridge = bridge
        submit {
            if (foregroundBridge !== bridge) return@submit
            if (!retention.isBackground()) {
                uiForeground = true
                foregroundSocketWanted = true
            }
        }
    }

    fun detachForeground(bridge: ForegroundBridge) {
        if (foregroundBridge !== bridge) return
        foregroundBridge = null
        submit {
            if (foregroundBridge != null) return@submit
            if (uiForeground) {
                uiForeground = false
                retention.background(SystemClock.elapsedRealtime())
                BackgroundMonitor.activity(appContext, false)
            }
            parkForeground()
        }
    }

    private fun parkForeground() {
        foregroundSocketWanted = false
        reconnectCoordinator.onBackgroundEntered()
        reconnectCoordinator.setBackgroundActive(backgroundActive())
        cancelResume()
        watchGate.parkPendingSync()
        val now = SystemClock.elapsedRealtime()
        if (backgroundSince == null) {
            backgroundSince = now
            maxProbeLagMs = 0
            heartbeat.backgroundEntered(now)
        }
        if (backgroundActive()) onBackgroundMonitorChanged() else releaseIfUnused()
        armProbeTimer()
    }

    private fun releaseIfUnused() {
        if (socket != null && retention.shouldRelease(foregroundBridge != null, backgroundActive())) {
            stopSocket("background")
            emitConnectionState()
        }
    }

    fun onActivityResume() {
        val resumedAt = SystemClock.elapsedRealtime()
        val backgroundMs = retention.foreground(resumedAt)
        uiForeground = true
        defaultNetworkBlocked = false
        recordNetwork("foreground_return")
        val resumeEpoch = retention.epoch()
        submit {
            if (!retention.isCurrentForeground(resumeEpoch)) return@submit
            foregroundSocketWanted = true
            if (backgroundMs > 0) {
                lastReturnAt = resumedAt
                previousBackgroundMs = backgroundMs
            }
            backgroundSince = null
            heartbeat.reset()
            backgroundRetry?.cancel(false)
            backgroundRetry = null
            reconnectCoordinator.setBackgroundActive(backgroundActive())
            reconnectCoordinator.onForegroundEntered()
            defaultNetworkBlocked = false
            deactivateBackgroundWatcher()
            val now = phoneClock.elapsedRealtime()
            val staleFrame = lastSocketFrameAt?.let { now - it > STALE_POOL_MS } == true
            if (backgroundMs >= STALE_POOL_MS || staleFrame) {
                phoneNetwork.evictPools()
            }
            val current = socket
            if (current != null && connection == "connected" &&
                retention.resume(true, lastSocketFrameAt, now) == ForegroundSocketRetention.Resume.PING &&
                recentPingAge(current, now) == null
            ) {
                if (sendPing(current, now)) heartbeat.probed(now)
            }
            if (current != null && connection == "connected" && connectedRouteKind != "lan") {
                scheduleLanUpgradeCheck("foreground_return")
            }
            armProbeTimer()
        }
        BackgroundMonitor.activity(appContext, true)
    }

    fun onActivityPause() {
        val pausedAt = SystemClock.elapsedRealtime()
        uiForeground = false
        val epoch = retention.background(pausedAt)
        recordNetwork("foreground_departure")
        BackgroundMonitor.activity(appContext, false)
        submit {
            if (!uiForeground && retention.isCurrentBackground(epoch)) parkForeground()
        }
    }

    fun setBackgroundServiceActive(active: Boolean, persistent: Boolean) {
        backgroundServiceActive = active
        if (active) recordNetwork(if (persistent) "bg_service_messaging" else "bg_service_sync")
        submit {
            reconnectCoordinator.setBackgroundActive(backgroundActive())
            if (backgroundServiceActive) {
                onBackgroundMonitorChanged()
            } else {
                backgroundRetry?.cancel(false)
                backgroundRetry = null
                deactivateBackgroundWatcher()
                releaseIfUnused()
            }
            armProbeTimer()
        }
    }

    private fun backgroundActive(): Boolean =
        backgroundServiceActive && BackgroundMonitor.needsService(appContext)

    private fun shouldMaintainSocket(): Boolean =
        (uiForeground && foregroundSocketWanted) || (!uiForeground && backgroundActive())

    private fun onBackgroundMonitorChanged() {
        if (uiForeground) return
        if (backgroundActive()) {
            val current = socket
            if (current != null && connection == "connected") {
                if (!backgroundWatcherActive) activateBackgroundWatcher()
                else updateBackgroundWatch()
            } else if (current == null) {
                scheduleBackgroundConnect(0)
            }
        }
    }

    // --- Network Topology & Reachability ---

    private fun hasLocalTransport(caps: NetworkCapabilities): Boolean =
        caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) ||
            caps.hasTransport(NetworkCapabilities.TRANSPORT_ETHERNET) ||
            (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S && caps.hasTransport(NetworkCapabilities.TRANSPORT_USB))

    private fun localLinks(lanOnly: Boolean = false): List<LinkAddress> {
        val available = buildSet {
            addAll(knownNetworks)
            addAll(connectivity.allNetworks)
            connectivity.activeNetwork?.let(::add)
        }
        val networks = available.mapNotNull { network ->
            val caps = connectivity.getNetworkCapabilities(network) ?: return@mapNotNull null
            if (!caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_NOT_VPN)) return@mapNotNull null
            val isLocal = hasLocalTransport(caps)
            if (lanOnly) {
                if (!isLocal) return@mapNotNull null
            } else {
                if (!isLocal && !caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET)) return@mapNotNull null
            }
            val priority = if (isLocal) 1 else 0
            priority to connectivity.getLinkProperties(network)?.linkAddresses.orEmpty()
        }
        if (lanOnly) return networks.flatMap { it.second }.distinct()
        val ipv4 = networks.filter { (_, addresses) -> addresses.any { it.address.address.size == 4 } }
        val priority = ipv4.maxOfOrNull { it.first }
        return ipv4.filter { it.first == priority }.flatMap { it.second }.filter { it.address.address.size == 4 }.distinct()
    }

    private fun pathSignature(): String =
        localLinks().map { it.address.hostAddress.orEmpty() + "/" + it.prefixLength }
            .distinct().sorted().joinToString(",") +
            ":netKey=" + routeNetworkKey() +
            ":active=" + connectivity.activeNetwork?.toString() +
            ":vpn=" + connectivity.activeNetwork?.let {
                connectivity.getNetworkCapabilities(it)?.hasTransport(NetworkCapabilities.TRANSPORT_VPN)
            }

    private fun routesChanged(reason: String) {
        synchronized(timerLock) {
            networkDebounce?.cancel(false)
            if (scheduler.isShutdown) return
            val delayMs = if (socketSession?.routeKind == RouteKind.LAN && routeNetworkKey() == CELLULAR_NETWORK_KEY) {
                250L
            } else {
                450L
            }
            try {
                networkDebounce = scheduler.schedule({
                    submit {
                        val next = pathSignature()
                        if (next == topology) return@submit
                        topology = next
                        onNetworkTopologyChanged(reason)
                    }
                }, delayMs, TimeUnit.MILLISECONDS)
            } catch (_: RejectedExecutionException) {
                /* Engine shutting down. */
            }
        }
    }

    private fun isVpnTransportActive(): Boolean = runCatching {
        val active = connectivity.activeNetwork?.let(connectivity::getNetworkCapabilities)
        if (active?.hasTransport(NetworkCapabilities.TRANSPORT_VPN) == true) return@runCatching true
        connectivity.allNetworks.any { network ->
            connectivity.getNetworkCapabilities(network)?.hasTransport(NetworkCapabilities.TRANSPORT_VPN) == true
        }
    }.getOrDefault(false)

    private fun hasInFlightProtectedWork(now: Long = phoneClock.elapsedRealtime()): Boolean =
        activeHttpWrites.get() > 0 || watchGate.hasPendingReceipts(now) || resumeCheck != null || watchGate.holdJournal()

    private fun cancelRouteVerifyAndStandby() {
        routeVerifyTimer?.cancel(false)
        routeVerifyTimer = null
        routeVerifySocket = null
        routeVerifyScheduleLanUpgrade = false
        roamStandbyTimer?.cancel(false)
        roamStandbyTimer = null
        roamStandbyTask?.cancel(true)
        roamStandbyTask = null
        roamStandbyRoute = null
        roamStandbyGeneration++
    }

    private fun cancelLanUpgrade() {
        lanUpgradeTimer?.cancel(false)
        lanUpgradeTimer = null
        lanUpgradeSlot.cancelAll { it.cancel(true) }
        roamingCoordinator.invalidateUpgrade()
    }

    private fun onNetworkTopologyChanged(reason: String) {
        recordNetwork(reason)
        checkedRoutesAt = null
        discoveredLanCache = null
        phoneNetwork.evictPools()
        cancelLanUpgrade()
        val current = socket
        val activeSession = socketSession
        val networkKey = routeNetworkKey()
        val activeLanOnSubnet = activeSession?.lanRoute?.let { sameSubnet(gatewayHost(it)) } == true
        val allowsRemote = activeSession != null &&
            activeSession.routeMode != PhoneRouteMode.LAN_ONLY &&
            runCatching { phoneCandidates(activeSession).any { it.routeKind != RouteKind.LAN } }.getOrDefault(false)
        val decision = roamingCoordinator.evaluateTopologyChange(
            hasConnectedSocket = current != null && connection == "connected",
            activeRouteKind = activeSession?.routeKind,
            routeMode = activeSession?.routeMode ?: PhoneRouteMode.AUTO,
            currentNetworkKey = networkKey,
            isActiveLanOnCurrentSubnet = activeLanOnSubnet,
            reason = reason,
            allowsRemoteFallback = allowsRemote,
        )
        when (decision) {
            is TopologyChangeDecision.TearDownAndReconnect -> {
                tearDownAfterNetworkChange(decision.reason)
            }
            is TopologyChangeDecision.ImmediateCutoffAndReconnect -> {
                recordNetwork("lan_cellular_cutoff")
                client.dispatcher.cancelAll()
                tearDownAfterNetworkChange(decision.reason, immediateReconnect = true)
            }
            is TopologyChangeDecision.VerifyExistingLan -> {
                if (defaultNetworkBlocked || current == null) return
                verifyRouteAfterNetworkChange(current, budgetMs = decision.timeoutMs, standbyDelayMs = null, scheduleLanUpgrade = false)
                activeSession?.let(::scheduleAddressRefresh)
                emitConnectionState()
            }
            is TopologyChangeDecision.VerifyRemoteWithParallelStandby -> {
                if (defaultNetworkBlocked || current == null) return
                if (connectedRouteKind != "lan") {
                    lanEligibleAt = SystemClock.elapsedRealtime() + PhoneRoamingCoordinator.LAN_UPGRADE_SETTLE_MS
                }
                verifyRouteAfterNetworkChange(
                    current = current,
                    budgetMs = decision.maxWaitMs,
                    standbyDelayMs = decision.standbyDelayMs,
                    scheduleLanUpgrade = decision.scheduleLanUpgradeOnConfirm,
                )
                activeSession?.let(::scheduleAddressRefresh)
                if (decision.scheduleLanUpgradeOnConfirm && connectedRouteKind != "lan") {
                    // Schedule Wi-Fi settle + bounded LAN preflight immediately in parallel instead of
                    // waiting up to 4.5s for the previous 5G remote socket to reply to ping first.
                    scheduleLanUpgradeCheck("wifi_topology_entered")
                }
                emitConnectionState()
            }
        }
    }

    private fun verifyRouteAfterNetworkChange(
        current: WebSocket,
        budgetMs: Long,
        standbyDelayMs: Long?,
        scheduleLanUpgrade: Boolean,
    ) {
        cancelRouteVerifyAndStandby()
        val routeTag = connectedRouteKind ?: connectedRoute
        recordNetwork("${routeTag}_roam_probe")
        val now = phoneClock.elapsedRealtime()
        if (!sendPing(current, now)) {
            tearDownAfterNetworkChange("roam_send_failed", immediateReconnect = true)
            return
        }
        routeVerifySocket = current
        routeVerifyScheduleLanUpgrade = scheduleLanUpgrade
        updateLinkIndicator()
        val standbyGen = ++roamStandbyGeneration
        if (standbyDelayMs != null) {
            roamStandbyTimer = scheduleOnActor(standbyDelayMs) {
                if (roamStandbyGeneration != standbyGen || routeVerifySocket !== current ||
                    socket !== current || connection != "connected" || defaultNetworkBlocked
                ) return@scheduleOnActor
                roamStandbyTimer = null
                startParallelRoamStandbyProbe(current, standbyGen)
            }
        }
        val verifyStartedAt = now
        fun scheduleVerifyExpiry(waitMs: Long) {
            routeVerifyTimer = scheduleOnActor(waitMs.coerceAtLeast(100L)) {
                if (routeVerifySocket !== current || socket !== current || connection != "connected") return@scheduleOnActor
                if (defaultNetworkBlocked) {
                    cancelRouteVerifyAndStandby()
                    return@scheduleOnActor
                }
                val elapsed = (phoneClock.elapsedRealtime() - verifyStartedAt).coerceAtLeast(0L)
                val isRemote = socketSession?.routeKind != RouteKind.LAN
                if (isRemote && hasInFlightProtectedWork() &&
                    elapsed < PhoneRoamingCoordinator.REMOTE_ROAM_INFLIGHT_HARD_CAP_MS
                ) {
                    recordNetwork("${routeTag}_roam_inflight_grace")
                    val remaining = PhoneRoamingCoordinator.REMOTE_ROAM_INFLIGHT_HARD_CAP_MS - elapsed
                    scheduleVerifyExpiry(minOf(PhoneRoamingCoordinator.REMOTE_ROAM_INFLIGHT_GRACE_MS, remaining))
                    return@scheduleOnActor
                }
                val verifiedStandby = roamStandbyRoute
                cancelRouteVerifyAndStandby()
                recordNetwork("${routeTag}_roam_timeout")
                val latest = runCatching { secureStore.session() }.getOrNull()
                val revalidated = verifiedStandby?.let {
                    revalidateStandbyCandidate(latest, it, routeNetworkKey())
                }
                if (revalidated != null) {
                    commitVerifiedRoamStandby(revalidated, "roam_timeout_standby")
                } else {
                    tearDownAfterNetworkChange("roam_timeout", immediateReconnect = true)
                }
            }
        }
        scheduleVerifyExpiry(budgetMs)
    }

    private fun startParallelRoamStandbyProbe(sourceSocket: WebSocket, standbyGen: Long) {
        val saved = runCatching { secureStore.session() }.getOrNull() ?: return
        val generation = pairingGeneration
        roamingCoordinator.recordStandbyProbeStarted()
        recordNetwork("remote_roam_standby_start")
        val stable = saved.copy(identityOrigin = displayedGateway(saved))
        try {
            roamStandbyTask = coordPool.submit {
                val candidate = runCatching {
                    chooseRoute(stable, avoid = null, remember = false) { route, probe ->
                        isAuthenticated(route, budget = 2_500L, probe = probe)
                    }
                }.getOrNull()
                submit {
                    if (roamStandbyGeneration != standbyGen || pairingGeneration != generation ||
                        routeVerifySocket !== sourceSocket || socket !== sourceSocket || connection != "connected"
                    ) return@submit
                    roamStandbyTask = null
                    if (candidate == null) return@submit
                    roamStandbyRoute = candidate
                    if (!hasInFlightProtectedWork()) {
                        recordNetwork("remote_roam_standby_cutover")
                        commitVerifiedRoamStandby(candidate, "remote_roam_standby")
                    }
                }
            }
        } catch (_: RejectedExecutionException) {
            /* Pool shutting down. */
        }
    }

    private fun commitVerifiedRoamStandby(verified: GatewaySession, cause: String) {
        val networkKey = routeNetworkKey()
        val latest = runCatching { secureStore.session() }.getOrNull()
        val updated = revalidateStandbyCandidate(latest, verified, networkKey)
        if (updated == null) {
            recordNetwork("standby_revalidation_rejected", detail = cause)
            tearDownAfterNetworkChange(cause, immediateReconnect = true)
            return
        }
        cancelRouteVerifyAndStandby()
        cancelLanUpgrade()
        cancelConnectInFlight(IOException("Route switched"))
        failedRoute = null
        secureStore.saveSession(updated)
        routeMemory.remember(networkKey, phoneRouteKey(updated))
        watchGate.park()
        reconnectCause = cause
        stopSocket(cause)
        var managedSwitch = false
        if (shouldMaintainSocket() && !defaultNetworkBlocked) {
            val attempt = attemptBinder.captureAttempt()
            startSocket(updated, directFallback = true, attempt = attempt)
            managedSwitch = true
        }
        emitConnectionState(state(updated))
        emitRouteChanged(
            JSObject()
                .put("interrupted", true)
                .put("reason", cause)
                .put("reselect", !managedSwitch)
                .put("managedSwitch", managedSwitch)
                .put("connectionVersion", connectionVersion),
        )
    }

    private fun tearDownAfterNetworkChange(reason: String = "network_changed", immediateReconnect: Boolean = false) {
        cancelRouteVerifyAndStandby()
        cancelLanUpgrade()
        reconnectCause = reason
        // A probe on the old network must not hold up the new VPN or commit a stale route.
        cancelConnectInFlight(IOException("Network changed"))
        failedRoute = null
        lanEligibleAt = Long.MAX_VALUE
        if (socket != null) watchGate.park()
        stopSocket(reason)
        reconnectCoordinator.setBackgroundActive(backgroundActive())
        val netDecision = reconnectCoordinator.onNetworkChanged()
        backgroundRetry?.cancel(false)
        backgroundRetry = null
        var managedReconnectStarted = false
        if (immediateReconnect && shouldMaintainSocket() && !defaultNetworkBlocked && backgroundSecurityError == null) {
            if (uiForeground) {
                managedReconnectStarted = true
                connectGatewayWithAttemptAsync(force = false) { _, error, attempt ->
                    if (error != null) handleBackgroundConnectError(error, attempt)
                    if (socket == null) emitConnectionState()
                }
            } else if (netDecision is PhoneReconnectDecision.RetryAfter) {
                scheduleBackgroundConnect(netDecision.delayMs)
            }
        } else if (netDecision is PhoneReconnectDecision.RetryAfter) {
            scheduleBackgroundConnect(netDecision.delayMs)
        }
        runningReads.forEach(Call::cancel)
        emitConnectionState()
        emitRouteChanged(
            JSObject()
                .put("interrupted", true)
                .put("reason", reason)
                .put("reselect", !managedReconnectStarted)
                .put("managedSwitch", managedReconnectStarted)
                .put("connectionVersion", connectionVersion),
        )
    }

    private fun routeName(session: GatewaySession): String = phoneRouteDisplayName(session)

    private fun routeKindWire(session: GatewaySession): String = phoneRouteKindWire(session)

    private fun probeKind(session: GatewaySession) = when (session.routeKind) {
        RouteKind.RELAY -> "relay"
        RouteKind.LAN -> "lan"
        RouteKind.TAILSCALE -> if (session.useFallback) "tailnet_ip" else "tailnet_dns"
    }

    private fun routeNetworkKey() = phoneRouteNetworkKey(localLinks(lanOnly = true).map { it.address to it.prefixLength })

    private fun gatewayHost(url: String): String = url.toHttpUrlOrNull()?.host.orEmpty()

    private fun sameSubnet(host: String): Boolean {
        if (!isPrivateIp(host)) return false
        val target = host.split('.').fold(0) { value, byte -> (value shl 8) or byte.toInt() }
        return localLinks(lanOnly = true).any { address ->
            if (address.address.address.size != 4) return@any false
            val prefix = address.prefixLength
            if (prefix !in 1..32) return@any false
            val local = address.address.address.fold(0) { value, byte -> (value shl 8) or (byte.toInt() and 255) }
            (local xor target) ushr (32 - prefix) == 0
        }
    }

    // --- Diagnostics (Lock Decoupled from ConnectivityManager IPC) ---

    private fun linkHistory(): JSONArray =
        runCatching { JSONArray(diagnostics.getString("linkHistory", "[]")) }.getOrDefault(JSONArray())

    private fun recordLink(kind: String, route: String, reason: String, duration: Long?, routeKind: String? = null) {
        val now = SystemClock.elapsedRealtime()
        val resolvedRouteKind = routeKind ?: when (route) {
            "lan" -> "lan"
            "tailscale" -> "tailscale"
            "自建中继", "relay" -> "relay"
            else -> ""
        }
        val entry = JSONObject().put("at", System.currentTimeMillis()).put("kind", kind).put("route", route)
            .put("routeKind", resolvedRouteKind)
            .put("reason", reason).put("durationMs", duration)
            .put("background", !uiForeground)
        if (kind == "down") {
            lastSocketFrameAt?.let { entry.put("lastFrameAgeMs", (now - it).coerceAtLeast(0L)) }
            lastPingSentAt?.let { entry.put("lastPingAgeMs", (now - it).coerceAtLeast(0L)) }
            backgroundSince?.let { entry.put("backgroundMs", (now - it).coerceAtLeast(0L)) }
            if (uiForeground && lastReturnAt?.let { now - it in 0..10_000L } == true) {
                entry.put("previousBackgroundMs", previousBackgroundMs)
            }
            if (maxProbeLagMs > 0) entry.put("probeLagMs", maxProbeLagMs)
            entry.put("networkBlocked", defaultNetworkBlocked)
        }
        synchronized(diagnosticsLock) {
            val history = linkHistory()
            val next = JSONArray()
            for (index in (history.length() - 49).coerceAtLeast(0) until history.length()) next.put(history.opt(index))
            next.put(entry)
            diagnostics.edit().putString("linkHistory", next.toString()).apply()
        }
    }

    private fun failureHistory(): JSONArray =
        runCatching { JSONArray(diagnostics.getString("readFailureHistory", "[]")) }.getOrDefault(JSONArray())

    private fun recordReadFailure(session: GatewaySession, failure: IOException, reason: String, duration: Long) {
        // Compute ConnectivityManager links OUTSIDE diagnosticsLock.
        val phone = runCatching { localLinks().joinToString(", ") { it.address.hostAddress.orEmpty() } }.getOrDefault("")
        val message = failure.message.orEmpty().replace(Regex("https?://[^\\s]+"), "[URL]")
            .replace(Regex("[\\r\\n\\t]"), " ").take(160)
        val endpoint = runCatching { gatewayEndpoint(session).host }.getOrDefault("")
        val address = when (session.routeKind) {
            RouteKind.RELAY -> session.relayRoute?.host.orEmpty()
            RouteKind.TAILSCALE -> if (session.useFallback) session.fallbackIp ?: endpoint else endpoint
            RouteKind.LAN -> endpoint
        }
        val entry = JSONObject().put("at", System.currentTimeMillis()).put("route", routeName(session))
            .put("routeKind", routeKindWire(session))
            .put("reason", reason).put("durationMs", duration).put("type", failure.javaClass.simpleName)
            .put("message", message).put("phone", phone).put("computer", address)
        synchronized(diagnosticsLock) {
            val previous = failureHistory()
            val next = JSONArray()
            for (index in (previous.length() - 49).coerceAtLeast(0) until previous.length()) next.put(previous.opt(index))
            next.put(entry)
            diagnostics.edit().putString("readFailureHistory", next.toString()).apply()
        }
    }

    private fun recordNetwork(event: String, elapsedMs: Long? = null, detail: String? = null) {
        synchronized(diagnosticsLock) {
            val value = diagnostics.getLong(event, 0)
            diagnostics.edit().putLong(event, value + 1).apply()
        }
        Log.i("AgentRelayNetwork", event + (detail?.let { " $it" } ?: "") + (elapsedMs?.let { " ${it}ms" } ?: ""))
    }

    private fun recordHistoryTiming(provider: String, startedAt: Long) {
        val readMs = (SystemClock.elapsedRealtime() - startedAt).coerceAtLeast(0L)
        val timing = JSONObject().put("provider", provider).put("at", System.currentTimeMillis())
            .put("queueMs", 0L).put("readMs", readMs)
        synchronized(diagnosticsLock) {
            diagnostics.edit().putString("historyTiming_$provider", timing.toString()).apply()
        }
        Log.i("AgentRelayHistory", "$provider queueMs=0 readMs=$readMs")
    }

    fun networkDiagnostics(call: PluginCall) {
        val reply = synchronized(diagnosticsLock) {
            val counts = JSObject()
            for ((name, value) in diagnostics.all) if (value is Long) counts.put(name, value)
            val timings = JSONArray()
            for (provider in listOf("codex", "antigravity", "claude")) {
                diagnostics.getString("historyTiming_$provider", null)?.let { raw ->
                    runCatching { timings.put(JSONObject(raw)) }
                }
            }
            JSObject().put("counts", counts).put("events", linkHistory())
                .put("readFailures", failureHistory()).put("historyTimings", timings)
                .put("mediaTransfers", mediaTransferRecorder.toJsonArray())
                .put(
                    "roaming",
                    roamingCoordinator.diagnosticsJson(
                        networkKey = routeNetworkKey(),
                        vpnActive = isVpnTransportActive(),
                        connectedRouteKind = connectedRouteKind,
                    ),
                )
        }
        call.resolve(reply)
    }

    private fun failureReason(error: Throwable) = when {
        phonePinMismatch(error) -> "pin"
        relayAuthUnauthorized(error) -> "relay_auth"
        generateSequence(error) { it.cause }.any { it is RelayAuthException && it.code == "gateway_offline" } -> "relay_offline"
        generateSequence(error) { it.cause }.any { it is RelayAuthException && it.code == "rate_limited" } -> "rate_limited"
        error is SocketTimeoutException || error is InterruptedIOException -> "timeout"
        generateSequence(error) { it.cause }.any { it is UnknownHostException } -> "dns"
        error is ConnectException || error is NoRouteToHostException -> "unreachable"
        else -> "io"
    }

    // --- Pairing, Session, Connect & Resume ---

    fun pair(call: PluginCall) {
        val raw = call.getString("qr") ?: ""
        val routes: GatewaySession
        val code: String
        try {
            if (raw.length > 4096) throw invalidPairing()
            val pairing = try { JSONObject(raw.trim()) } catch (_: Exception) { throw invalidPairing() }
            val name = pairing.optString("name").trim()
            code = pairing.optString("code")
            if (pairing.optInt("v") != 1 || name.isBlank() || name.length > 100 ||
                !code.matches(Regex("[A-Za-z0-9_-]{32}"))
            ) throw invalidPairing()
            routes = try {
                readPhoneRoutes(pairing, name = name).let {
                    it.copy(routeMode = secureStore.routeModeFor(requireNotNull(it.fingerprint)))
                }
            }
                catch (failure: PairingUpgradeRequired) { throw failure }
                catch (_: Exception) { throw invalidPairing() }
        } catch (error: Throwable) {
            rejectGatewayError(call, error)
            return
        }
        val generation = pairingGeneration
        try {
            coordPool.execute {
                val redeemed = try {
                    // Test the route before submitting the one-time code. Never retry a redemption with an uncertain result.
                    val route = chooseRoute(routes, remember = false) { candidate, probe ->
                        val request = Request.Builder()
                            .url(gatewayEndpoint(candidate).newBuilder().addPathSegment("health").build()).build()
                        val transport = phoneNetwork.forRoute(
                            candidate,
                            probe = true,
                            pairing = if (candidate.routeKind == RouteKind.RELAY) true else null,
                        )
                        val check = probe.newCall(transport, request)
                        check.execute().use {
                            if (!it.isSuccessful || !JSONObject(it.body?.string().orEmpty()).optBoolean("ok")) {
                                throw IOException()
                            }
                            true
                        }
                    } ?: throw IOException()
                    if (generation != pairingGeneration) throw IOException("Pairing changed")
                    redeem(route, code)
                } catch (error: Throwable) {
                    rejectGatewayError(call, error)
                    return@execute
                }
                submitOrReject(call) {
                    if (generation != pairingGeneration) {
                        call.reject("连接设置已更新，请重试。", "OFFLINE")
                        return@submitOrReject
                    }
                    backgroundSecurityError = null
                    reconnectCoordinator.resetForNewPairing()
                    roamingCoordinator.resetForPairingChange()
                    watchGate.resetPairing()
                    recoveryCoalescer.reset()
                    cancelConnectInFlight()
                    bgEpoch = null
                    bgSequence = 0L
                    bgWatched.clear()
                    pairingGeneration++
                    routeMemory.clear()
                    discoveredLanCache = null
                    stopSocket()
                    phoneNetwork.evictPools()
                    val session = secureStore.savePairedSession(redeemed)
                    clearAccessRefusal()
                    routeMemory.remember(routeNetworkKey(), phoneRouteKey(session))
                    BackgroundMonitor.session(appContext, null)
                    topology = pathSignature()
                    checkedRoutesAt = SystemClock.elapsedRealtime()
                    needsLanPairing = false
                    if (uiForeground) {
                        foregroundSocketWanted = true
                        startSocket(session)
                    }
                    call.resolve(state(session))
                }
            }
        } catch (_: RejectedExecutionException) {
            call.reject("连接已关闭。", "OFFLINE")
        }
    }

    private fun redeem(route: GatewaySession, code: String): GatewaySession {
        val origin = gatewayEndpoint(route)
        val request = Request.Builder().url(origin.newBuilder().addPathSegments("api/app/pair").build())
            .header("X-DeskDuo-Install", secureStore.installId())
            .post(JSONObject().put("code", code).toString().toRequestBody(json))
            .build()
        val transport = phoneNetwork.forRoute(
            route,
            pairing = if (route.routeKind == RouteKind.RELAY) true else null,
        )
        return transport.newCall(request).execute().use { response ->
            if (!response.isSuccessful) {
                throw when (response.code) {
                    410 -> GatewayError("PAIR_USED", "二维码已使用或过期，请在电脑上生成一个新的。")
                    429 -> GatewayError("RATE_LIMIT", "尝试次数过多，请稍后再试。")
                    else -> invalidPairing()
                }
            }
            val bodyText = response.body?.string().orEmpty()
            val upgraded = applyRedeemedRelays(route, bodyText)
            upgraded.copy(cookie = sessionCookie(response), issuedAt = System.currentTimeMillis())
        }
    }

    fun restorePairing(call: PluginCall) = submitOrReject(call) {
        val session = secureStore.session()
        val recovery = secureStore.recoveryReason()
        if (session == null && recovery != null) forgetSession()
        if (session != null) {
            try {
                requireSecurePhoneSession(session)
            } catch (_: PairingUpgradeRequired) {
                call.resolve(state(null).apply { put("recoveryReason", "PAIRING_UPGRADE_REQUIRED") })
                return@submitOrReject
            }
        }
        call.resolve(state(session).apply { recovery?.let { put("recoveryReason", it) } })
    }

    fun connect(call: PluginCall) {
        val reselect = call.getBoolean("reselect", false) == true
        submitOrReject(call) {
            if (reselect) {
                backgroundSecurityError = null
                reconnectCoordinator.clearSecurityBlock()
            }
            backgroundSecurityError?.let {
                call.reject(it.message, it.kind)
                return@submitOrReject
            }
            foregroundSocketWanted = true
            connectGatewayAsync(force = reselect) { session, error ->
                resolveSessionCall(call, session, error)
            }
        }
    }

    fun resumeConnection(call: PluginCall) {
        submitOrReject(call) {
            cancelResume()
            val started = SystemClock.elapsedRealtime()
            val epoch = retention.epoch()
            if (!uiForeground || !retention.isCurrentForeground(epoch)) {
                call.reject("应用已切到后台。", "OFFLINE")
                return@submitOrReject
            }
            backgroundSecurityError?.let {
                call.reject(it.message, it.kind)
                return@submitOrReject
            }
            foregroundSocketWanted = true
            // A handshake already in progress owns its timeout and connection event.
            // A second resume must not cancel it just because onOpen has not run yet.
            if (socket != null && connection == "connecting") {
                resolveSessionCall(call, secureStore.session(), null)
                return@submitOrReject
            }
            val current = socket
            when (retention.resume(current != null && connection == "connected", lastSocketFrameAt, started)) {
                ForegroundSocketRetention.Resume.REUSE -> resumeReused(call, started)
                ForegroundSocketRetention.Resume.RESELECT -> reselectAfterResume(call, epoch, started)
                ForegroundSocketRetention.Resume.PING -> {
                    val awaiting = ResumeCheck(call, checkNotNull(current), epoch, started)
                    resumeCheck = awaiting
                    val pingAge = recentPingAge(awaiting.socket, started)
                    val sentOrInFlight = pingAge != null || sendPing(awaiting.socket, started)
                    if (!sentOrInFlight) {
                        resumeCheck = null
                        reselectAfterResume(call, epoch, started)
                    } else {
                        val tailnet = socketSession?.lanRoute == null
                        val timeoutMs = ForegroundSocketRetention.resumeBudget(tailnet, pingAge)
                        updateLinkIndicator()
                        // Validate only with read-only pings. Give a delayed mobile route
                        // a second chance without replaying a command or opening two sockets.
                        awaiting.retry = scheduleOnActor(timeoutMs / 2) {
                            if (resumeCheck === awaiting && socket === current && uiForeground &&
                                retention.isCurrentForeground(epoch) && !defaultNetworkBlocked
                            ) sendPing(awaiting.socket, SystemClock.elapsedRealtime())
                        }
                        awaiting.timer = scheduleOnActor(timeoutMs) {
                            if (resumeCheck !== awaiting) return@scheduleOnActor
                            awaiting.retry?.cancel(false)
                            resumeCheck = null
                            reselectAfterResume(call, epoch, started)
                        }
                    }
                }
            }
        }
    }

    private fun resumeReused(call: PluginCall, started: Long) {
        try {
            val session = secureStore.session()
            if (session != null && (checkedRoutesAt == null || started - checkedRoutesAt!! >= 45_000L)) {
                scheduleAddressRefresh(session)
            }
            recordNetwork("resume_reuse " + (connectedRoute ?: "unknown"), SystemClock.elapsedRealtime() - started)
            call.resolve(state(session))
        } catch (error: Throwable) {
            rejectGatewayError(call, error)
        }
    }

    private fun reselectAfterResume(call: PluginCall, epoch: Long, started: Long) {
        if (!uiForeground || !retention.isCurrentForeground(epoch)) {
            call.reject("应用已切到后台。", "OFFLINE")
            return
        }
        recordNetwork("resume_reselect " + (connectedRoute ?: "unknown"), SystemClock.elapsedRealtime() - started)
        if (socket != null) {
            stopSocket("resume_reselect")
            emitConnectionState()
        }
        reconnectCause = "resume_reselect"
        connectGatewayAsync(force = false, attemptStarted = started) { session, error ->
            resolveSessionCall(call, session, error)
        }
    }

    private fun cancelResume() {
        val check = resumeCheck ?: return
        resumeCheck = null
        check.timer?.cancel(false)
        check.retry?.cancel(false)
        updateLinkIndicator()
        check.call.reject("连接正在恢复。", "OFFLINE")
    }

    fun disconnect(call: PluginCall) {
        val backgroundOnly = call.getBoolean("backgroundOnly", false) == true
        submitOrReject(call) {
            if (backgroundOnly && !retention.shouldRelease(foregroundBridge != null, backgroundActive())) {
                call.resolve(state(secureStore.session()))
                return@submitOrReject
            }
            foregroundSocketWanted = false
            stopSocket("background")
            val next = state(secureStore.session())
            emitConnectionState(next)
            call.resolve(next)
        }
    }

    fun setVisibleThread(call: PluginCall) {
        val provider = call.getString("provider", "codex")
        val gateway = call.getString("gateway")
        val session = if (gateway != null) runCatching { secureStore.session() }.getOrNull() else null
        if (gateway != null && (session == null || gateway != displayedGateway(session))) {
            call.resolve()
            return
        }
        val id = sanitizeVisibleThreadId(provider, call.getString("threadId"))
        BackgroundMonitor.visibleConversation(provider ?: "codex", id)
        call.resolve()
    }

    fun forget(call: PluginCall) {
        try {
            coordPool.execute {
                val session = runCatching { secureStore.session() }.getOrNull()
                if (session != null) {
                    runCatching {
                        val request = gatewayRequest(session, "api/auth/logout")
                            .post("{}".toRequestBody(json)).build()
                        phoneNetwork.forRoute(session).newCall(request).execute().close()
                    }
                }
                submitOrReject(call) {
                    forgetSession(forgetPairing = true)
                    call.resolve(state(null))
                }
            }
        } catch (_: RejectedExecutionException) {
            call.reject("连接已关闭。", "OFFLINE")
        }
    }

    // Persist first, including while offline. The actor invalidates all old
    // probes before foreground/background reconnect using the normal shared path.
    fun setRouteMode(call: PluginCall) = submitOrReject(call) {
        try {
            val mode = PhoneRouteMode.parse(call.getString("mode"))
                ?: throw GatewayError("INVALID_ROUTE_MODE", "请选择有效的连接方式。")
            val session = secureStore.session()
                ?: throw GatewayError("SESSION_EXPIRED", "请先配对电脑。")
            requireSecurePhoneSession(session)
            if (call.getString("origin") != displayedGateway(session)) {
                throw GatewayError("OFFLINE", "配对已更新，请重新选择。")
            }
            val updated = session.copy(routeMode = mode)
            if (updated != session) {
                secureStore.saveSession(updated)
                reselectForNewPolicy()
            }
            call.resolve(state(updated))
        } catch (error: Throwable) {
            rejectGatewayError(call, error)
        }
    }

    private fun reselectForNewPolicy() {
        pairingGeneration++
        roamingCoordinator.onManualReconnect()
        recoveryCoalescer.reset()
        routeMemory.clear()
        checkedRoutesAt = null
        discoveredLanCache = null
        lastHttpSuccessAt = 0L
        client.dispatcher.cancelAll()
        phoneNetwork.evictPools()
        tearDownAfterNetworkChange("route_policy")
    }

    fun probeLanAddress(call: PluginCall) {
        val rawIp = call.getString("ip").orEmpty()
        val port = if (call.data.has("port") && !call.data.isNull("port")) {
            call.getInt("port") ?: -1
        } else {
            4547
        }
        val normalized = normalizeManualLanOrigin(rawIp, port)
        val lanOrigin = normalized?.toHttpUrlOrNull()?.toString()
        if (lanOrigin == null) {
            call.reject("请输入有效的局域网 IPv4 地址。", "INVALID_IP")
            return
        }
        val session: GatewaySession
        try {
            session = secureStore.session()
                ?: throw GatewayError("SESSION_EXPIRED", "会话已失效，请重新扫码配对。")
            requireSecurePhoneSession(session)
            if (!session.allowsRoute(RouteKind.LAN)) throw GatewayError("ROUTE_DISABLED", "当前设置不允许局域网连接。")
            if (routeNetworkKey() == CELLULAR_NETWORK_KEY) {
                throw GatewayError("OFFLINE", "请先连接电脑所在的局域网。")
            }
        } catch (error: Throwable) {
            rejectGatewayError(call, error)
            return
        }
        val generation = pairingGeneration
        val started = SystemClock.elapsedRealtime()
        val stable = session.copy(identityOrigin = displayedGateway(session))
        val candidate = stable.copy(
            lanRoute = lanOrigin,
            relayRoute = null,
            lanUrls = (listOf(lanOrigin) + stable.lanUrls).distinct().take(12),
        )
        try {
            coordPool.execute {
                val authenticated = try {
                    isAuthenticated(candidate, budget = 3_000L)
                } catch (error: Throwable) {
                    when {
                        phonePinMismatch(error) -> {
                            recordNetwork("manual_lan_probe_fail pin", SystemClock.elapsedRealtime() - started)
                            call.reject("该地址的电脑证书指纹与已配对电脑不符，连接已拒绝。", "LAN_PIN_MISMATCH")
                        }
                        error is IOException -> {
                            recordNetwork(
                                "manual_lan_probe_fail " + failureReason(error),
                                SystemClock.elapsedRealtime() - started,
                            )
                            call.reject("无法连接该局域网地址，请确认电脑 AgentRelay 已启动且在同一网络。", "OFFLINE")
                        }
                        else -> rejectGatewayError(call, error)
                    }
                    return@execute
                }
                if (!authenticated) {
                    recordNetwork("manual_lan_probe_fail rejected", SystemClock.elapsedRealtime() - started)
                    call.reject("该电脑已拒绝当前登录状态，请重新扫码配对。", "SESSION_EXPIRED")
                    return@execute
                }
                recordNetwork("manual_lan_probe_ok", SystemClock.elapsedRealtime() - started)
                val refreshed = fetchAddresses(candidate)
                submitOrReject(call) {
                    if (pairingGeneration != generation) {
                        call.reject("配对已更新，请重试。", "OFFLINE")
                        return@submitOrReject
                    }
                    val latest = secureStore.session()
                    if (latest == null || latest.cookie != session.cookie) {
                        call.reject("会话已失效，请重新扫码配对。", "SESSION_EXPIRED")
                        return@submitOrReject
                    }
                    val mergedLanUrls = (listOf(lanOrigin) + refreshed.session.lanUrls + latest.lanUrls)
                        .distinct()
                        .take(12)
                    val updated = latest.copy(
                        identityOrigin = displayedGateway(latest),
                        tailnetOrigin = refreshed.session.tailnetOrigin,
                        fallbackIp = refreshed.session.fallbackIp,
                        useFallback = if (refreshed.session.tailnetOrigin != latest.tailnetOrigin || refreshed.session.fallbackIp == null) {
                            refreshed.session.useFallback
                        } else latest.useFallback,
                        lanUrls = mergedLanUrls,
                        lanRoute = lanOrigin,
                        routePolicy = refreshed.session.routePolicy,
                        relays = refreshed.session.relays,
                        knownRelays = refreshed.session.knownRelays,
                        relayRoute = null,
                    )
                    if (!updated.allowsRoute(RouteKind.LAN)) {
                        secureStore.saveSession(updated)
                        reselectForNewPolicy()
                        call.reject("电脑已关闭局域网连接，请调整连接方式。", "ROUTE_DISABLED")
                        return@submitOrReject
                    }
                    backgroundSecurityError = null
                    reconnectCoordinator.clearSecurityBlock()
                    failedRoute = null
                    if (refreshed.succeeded) {
                        checkedRoutesAt = SystemClock.elapsedRealtime()
                        refreshed.needsLanPairing?.let { needsLanPairing = it }
                    }
                    val pendingCallbacks = connectInFlight
                    connectInFlight = null
                    connectInFlightAttempt = null
                    connectInFlightTask?.cancel(true)
                    connectInFlightTask = null
                    if (uiForeground) {
                        foregroundSocketWanted = true
                    }
                    secureStore.saveSession(updated)
                    routeMemory.remember(routeNetworkKey(), phoneRouteKey(updated))
                    reconnectCause = "manual_lan_probe"
                    if (socket != null) {
                        stopSocket(reconnectCause)
                        emitConnectionState(state(updated))
                    }
                    val manualAttempt = attemptBinder.captureAttempt()
                    startSocket(updated, started, attempt = manualAttempt)
                    val nextState = state(updated)
                    emitConnectionState(nextState)
                    pendingCallbacks?.forEach { it(updated, null, manualAttempt) }
                    call.resolve(nextState)
                }
            }
        } catch (_: RejectedExecutionException) {
            call.reject("连接已关闭。", "OFFLINE")
        }
    }

    // --- Non-Blocking Route Selection & Recovery ---

    private fun connectGatewayAsync(
        force: Boolean,
        attemptStarted: Long = phoneClock.elapsedRealtime(),
        allowPolicyRecovery: Boolean = true,
        onComplete: (GatewaySession?, Throwable?) -> Unit,
    ) = connectGatewayWithAttemptAsync(
        force = force,
        attemptStarted = attemptStarted,
        allowPolicyRecovery = allowPolicyRecovery,
    ) { session, error, _ ->
        onComplete(session, error)
    }

    private fun connectGatewayWithAttemptAsync(
        force: Boolean,
        attemptStarted: Long = phoneClock.elapsedRealtime(),
        allowPolicyRecovery: Boolean = true,
        onComplete: (GatewaySession?, Throwable?, PhoneAttemptBinder.BoundAttempt) -> Unit,
    ) {
        val initialAttempt = connectInFlightAttempt ?: attemptBinder.captureAttempt()
        backgroundSecurityError?.let {
            onComplete(null, it, initialAttempt)
            return
        }
        val saved = try {
            secureStore.session()
        } catch (error: Throwable) {
            onComplete(null, error, initialAttempt)
            return
        } ?: run {
            onComplete(null, null, initialAttempt)
            return
        }
        try {
            requireSecurePhoneSession(saved)
        } catch (error: PairingUpgradeRequired) {
            onComplete(null, error, initialAttempt)
            return
        }
        if (socket != null) {
            // Do not cancel the current handshake when a delayed HTTP failure
            // or a second press of Reconnect arrives during TLS setup.
            if (!force || connection == "connecting") {
                onComplete(saved, null, activeSocketAttempt ?: initialAttempt)
                return
            }
            reconnectCause = "manual_reconnect"
            stopSocket(reconnectCause)
            emitConnectionState(state(saved))
        }
        connectInFlight?.let { pending ->
            pending.add(onComplete)
            return
        }
        val attempt = attemptBinder.captureAttempt()
        val stable = saved.copy(identityOrigin = displayedGateway(saved))
        // Start fresh. An idle pooled HTTPS connection may have expired while parked.
        phoneNetwork.evictPools()
        if (force) {
            roamingCoordinator.onManualReconnect()
            checkedRoutesAt = null
            discoveredLanCache = null
        }
        val networkKey = routeNetworkKey()
        val cellular = networkKey == CELLULAR_NETWORK_KEY
        val vpnActive = isVpnTransportActive()
        if ((!force || cellular) && (failedRoute == null || (force && cellular)) &&
            phoneClock.currentTimeMillis() - stable.issuedAt < TimeUnit.DAYS.toMillis(1)) {
            val preferred = routeMemory.remembered(networkKey)
            val ordered = orderPhoneRoutes(
                phoneCandidates(stable), preferred, stable.lanRoute, failedRoute,
                onCellular = cellular,
                vpnActive = vpnActive,
            ) { sameSubnet(gatewayHost(it)) }
            // Only bypass route racing when doing so cannot starve a backup route behind
            // an un-VPN'd Tailscale blackhole or stale cellular memory.
            val direct = selectDirectRouteShortcut(
                ordered = ordered,
                networkKey = networkKey,
                remembered = preferred,
                vpnActive = vpnActive,
            ) { sameSubnet(gatewayHost(it)) }
            if (direct != null) {
                recordNetwork("route_direct " + routeName(direct), detail = probeKind(direct))
                if (direct != saved) secureStore.saveSession(direct)
                if (socket == null && shouldMaintainSocket()) {
                    startSocket(direct, attemptStarted, directFallback = true, attempt = attempt)
                }
                onComplete(direct, null, attempt)
                return
            }
        }
        val callbacks = mutableListOf(onComplete)
        connectInFlight = callbacks
        connectInFlightAttempt = attempt
        val generation = pairingGeneration
        val avoid = failedRoute
        try {
            connectInFlightTask = coordPool.submit {
                var selected: GatewaySession? = null
                var failure: Throwable? = null
                var recoveredPolicy: GatewaySession? = null
                try {
                    selected = chooseRoute(stable, avoid) { candidate, probe ->
                        isAuthenticated(candidate, probe = probe)
                    }
                    if (selected != null && phoneClock.currentTimeMillis() - selected.issuedAt >= TimeUnit.DAYS.toMillis(1)) {
                        selected = renew(selected)
                    }
                } catch (error: Throwable) {
                    failure = error
                    if (allowPolicyRecovery && !phonePinMismatch(error) &&
                        (error is IOException || (error is GatewayError && error.kind == "RELAY_AUTH_FAILED")) &&
                        !Thread.currentThread().isInterrupted && pairingGeneration == generation
                    ) {
                        try {
                            recoveredPolicy = recoverListenerPolicy(stable, generation)
                        } catch (policyError: Throwable) {
                            if (phonePinMismatch(policyError)) failure = policyError
                        }
                    }
                }
                submit {
                    if (connectInFlight !== callbacks) return@submit
                    connectInFlight = null
                    connectInFlightAttempt = null
                    connectInFlightTask = null
                    if (pairingGeneration != generation || !attempt.isCurrent()) {
                        callbacks.forEach { it(null, null, attempt) }
                        return@submit
                    }
                    val update = recoveredPolicy
                    if (update != null && secureStore.session() == saved) {
                        secureStore.saveSession(update)
                        failedRoute = null
                        emitConnectionState(state(update))
                        connectGatewayWithAttemptAsync(
                            force = true,
                            attemptStarted = attemptStarted,
                            allowPolicyRecovery = false,
                        ) { next, error, nextAttempt ->
                            callbacks.forEach { it(next, error, nextAttempt) }
                        }
                        return@submit
                    }
                    if (failure != null) {
                        callbacks.forEach { it(null, failure, attempt) }
                        return@submit
                    }
                    val resolved = selected
                    if (resolved == null) {
                        val hadUsableCandidates = runCatching { phoneCandidates(stable).isNotEmpty() }.getOrDefault(false)
                        if (!hadUsableCandidates) {
                            callbacks.forEach {
                                it(
                                    null,
                                    GatewayError(
                                        "NO_AVAILABLE_ROUTE",
                                        "已配对，暂无可用线路，请更新连接地址或重新扫码。",
                                    ),
                                    attempt,
                                )
                            }
                            return@submit
                        }
                        forgetSession()
                        emitConnectionState(state(null))
                        callbacks.forEach { it(null, null, attempt) }
                        return@submit
                    }
                    val latest = secureStore.session()
                    val discoveredNewLan = resolved.lanUrls != saved.lanUrls
                    if (latest != null && latest.cookie == saved.cookie && resolved != latest) {
                        secureStore.saveSession(resolved)
                    }
                    if (socket == null && shouldMaintainSocket()) {
                        if (discoveredNewLan) checkedRoutesAt = null
                        startSocket(resolved, attemptStarted, attempt = attempt)
                    } else if (force || discoveredNewLan) {
                        scheduleAddressRefresh(resolved)
                    }
                    callbacks.forEach { it(resolved, null, attempt) }
                }
            }
        } catch (error: RejectedExecutionException) {
            if (connectInFlight === callbacks) {
                connectInFlight = null
                connectInFlightAttempt = null
                connectInFlightTask = null
            }
            callbacks.forEach { it(null, IOException("Route probe pool unavailable", error), attempt) }
        }
    }

    private fun cancelConnectInFlight(failure: IOException? = null) {
        val callbacks = connectInFlight
        val cancelledAttempt = connectInFlightAttempt ?: attemptBinder.captureAttempt()
        connectInFlight = null
        connectInFlightAttempt = null
        connectInFlightTask?.cancel(true)
        connectInFlightTask = null
        attemptBinder.invalidate()
        callbacks?.forEach { it(null, failure, cancelledAttempt) }
    }

    private fun discoverLanUrlsForNetwork(
        networkKey: String,
        fingerprint: String,
        avoid: GatewaySession?,
        timeoutMs: Long = 2_200L,
    ): List<String> {
        val avoidedLan = avoid?.lanRoute
        discoveredLanCache?.takeIf { (key, urls) ->
            key == networkKey && (avoidedLan == null || avoidedLan !in urls)
        }?.let { return it.second }
        return synchronized(lanDiscoveryLock) {
            // A queued discovery may have been waiting while the user switched to Tailscale/Relay only.
            val active = secureStore.session()
            if (Thread.currentThread().isInterrupted ||
                active?.fingerprint == fingerprint && !active.routeMode.allows(RouteKind.LAN)
            ) return@synchronized emptyList()
            discoveredLanCache?.takeIf { (key, urls) ->
                key == networkKey && (avoidedLan == null || avoidedLan !in urls)
            }?.let { return@synchronized it.second }
            val generationBefore = pairingGeneration
            val startedAt = SystemClock.elapsedRealtime()
            val discovered = lanDiscovery.discoverMatchingUrls(fingerprint, timeoutMs.coerceIn(300L, 2_200L))
                .mapNotNull { it.toHttpUrlOrNull()?.toString() }
                .filter { sameSubnet(gatewayHost(it)) }
                .distinct()
            val elapsed = (SystemClock.elapsedRealtime() - startedAt).coerceAtLeast(0L)
            recordNetwork(if (discovered.isNotEmpty()) "lan_mdns_found" else "lan_mdns_miss", elapsed)
            if (discovered.isNotEmpty() && pairingGeneration == generationBefore && routeNetworkKey() == networkKey) {
                discoveredLanCache = networkKey to discovered
            }
            discovered
        }
    }

    private fun chooseRoute(
        session: GatewaySession,
        avoid: GatewaySession? = null,
        remember: Boolean = true,
        check: (GatewaySession, PhoneRouteProbe) -> Boolean,
    ): GatewaySession? {
        val networkKey = routeNetworkKey()
        val local = networkKey != CELLULAR_NETWORK_KEY
        val vpnActive = isVpnTransportActive()
        // One topology snapshot for the entire selection. Old leases only
        // influence priority; actual availability is verified by pinned TLS.
        val nearby = if (local) (session.lanUrls + listOfNotNull(session.lanRoute))
            .filter { sameSubnet(gatewayHost(it)) }.toSet() else emptySet()
        val preferred = if (remember) routeMemory.remembered(networkKey) else null
        val ordered = orderPhoneRoutes(
            phoneCandidates(session), preferred, session.lanRoute, avoid,
            onCellular = !local,
            vpnActive = vpnActive,
        ) { it in nearby }
        val runnable = filterProbingCandidatesForNetwork(ordered, networkKey)
        if (runnable.isEmpty() && !local && ordered.any { it.routeKind == RouteKind.LAN }) {
            recordNetwork("route_skip_lan_on_cellular")
            throw IOException("Local network unavailable on cellular")
        }
        val discovery: (() -> List<GatewaySession>)? = if (local && session.allowsRoute(RouteKind.LAN) && session.fingerprint != null) {
            {
                val urls = discoverLanUrlsForNetwork(networkKey, session.fingerprint, avoid)
                val refreshed = (urls + session.lanUrls).distinct().take(12)
                urls.filterNot { it in nearby }.map { session.copy(lanRoute = it, relayRoute = null, lanUrls = refreshed) }
            }
        } else null
        val first = runnable.firstOrNull()
        val allowRemoteOnLanPin = session.routeMode != PhoneRouteMode.LAN_ONLY &&
            runnable.any { it.routeKind != RouteKind.LAN }
        recordNetwork("route_select " + (first?.let(::routeName) ?: "unknown"), detail = first?.let(::probeKind))
        val route = try {
            selectVerifiedPairedRoute(
                ordered = runnable,
                executor = probePool,
                nearby = { it.routeKind == RouteKind.LAN && it.lanRoute in nearby },
                discover = discovery,
                allowRemoteFallbackOnLanPinMismatch = allowRemoteOnLanPin,
                check = check,
                observe = { candidate, accepted, error, elapsed ->
                    val name = routeName(candidate)
                    if (accepted == true) recordNetwork("probe_ok $name", elapsed, probeKind(candidate))
                    else recordNetwork(
                        "probe_fail $name " + (error?.let(::failureReason) ?: "rejected"),
                        elapsed,
                        probeKind(candidate),
                    )
                },
                onForeignLanPinMismatch = { badCandidate, _ ->
                    recordNetwork("lan_foreign_host_pin_skipped", detail = badCandidate.lanRoute)
                    submit { roamingCoordinator.recordForeignLanPinObserved(networkKey) }
                },
            )
        } catch (error: IOException) {
            if (discoveredLanCache?.first == networkKey) discoveredLanCache = null
            if (phonePinMismatch(error)) {
                throw GatewayError("LAN_PIN_MISMATCH", "电脑证书指纹不符，连接已拒绝。请核对电脑并重新扫描配对码。", error)
            }
            if (relayAuthUnauthorized(error)) {
                throw GatewayError("RELAY_AUTH_FAILED", "自建中继暂未授权此设备（可能已被电脑暂停或移除），恢复权限后将自动重连。", error)
            }
            throw error
        }
        if (remember && route != null) routeMemory.remember(networkKey, phoneRouteKey(route))
        return route
    }

    private fun clearAccessRefusal() {
        accessNoticeTimer?.cancel(false)
        accessNoticeTimer = null
        accessNotice = null
    }

    private fun reportAccessRefusal(reason: String) {
        clearAccessRefusal()
        accessNotice = reason
        emitConnectionState()
        // Read-only is a refusal of the last action, not a permanent local lock.
        // A paused phone is allowed to reconnect once the PC restores access.
        if (reason == "readonly") {
            accessNoticeTimer = scheduleOnActor(20_000L) {
                if (accessNotice == "readonly") {
                    clearAccessRefusal()
                    emitConnectionState()
                }
            }
        }
    }

    private fun isAuthenticated(session: GatewaySession, budget: Long? = null, probe: PhoneRouteProbe? = null): Boolean {
        val transport = phoneNetwork.forRoute(session, probe = true, budgetMs = budget)
        val request = gatewayRequest(session, "api/auth/status").build()
        val call = probe?.newCall(transport, request) ?: transport.newCall(request)
        return call.execute().use { response ->
            if (response.code == 401) return false
            if (phoneAccessNotice(response) == "paused") {
                throw GatewayError("DEVICE_PAUSED", "电脑暂停了这台手机的访问，请在电脑的设备管理中恢复。")
            }
            if (!response.isSuccessful) throw IOException()
            JSONObject(response.body?.string() ?: "").optBoolean("authenticated")
        }
    }

    private fun renew(session: GatewaySession): GatewaySession? {
        val request = gatewayRequest(session, "api/app/renew").post("{}".toRequestBody(json)).build()
        return phoneNetwork.forRoute(session).newCall(request).execute().use { response ->
            if (response.code == 401) return null
            if (!response.isSuccessful) throw IOException()
            session.copy(cookie = sessionCookie(response), issuedAt = System.currentTimeMillis())
        }
    }

    // The desktop may have closed its only listener while the phone was offline.
    // Re-check the old listener with pinned GET only. Never override a phone-only
    // restriction, send a user action or accept a changed certificate here.
    private fun recoverListenerPolicy(session: GatewaySession, generation: Int): GatewaySession? {
        val policy = session.routePolicy
        val hasPolicyDisabled = policy != null && (!policy.lanEnabled || !policy.tailscaleEnabled || !policy.relayEnabled)
        val hasKnownRelays = session.knownRelays.isNotEmpty() && session.routeMode.allows(RouteKind.RELAY)
        if (!hasPolicyDisabled && !hasKnownRelays) return null
        val key = routeNetworkKey()
        val local = key != CELLULAR_NETWORK_KEY
        val options = policyRefreshCandidates(session).filter { it.routeKind != RouteKind.LAN || local }.toMutableList()
        if (local && policy != null && !policy.lanEnabled && session.routeMode.allows(RouteKind.LAN) && session.fingerprint != null) {
            val found = discoverLanUrlsForNetwork(key, session.fingerprint, null)
            options.addAll(0, found.map { session.copy(lanRoute = it, relayRoute = null) })
        }
        for (candidate in options.distinctBy(::phoneRouteKey)) {
            if (generation != pairingGeneration || Thread.currentThread().isInterrupted) return null
            val budgetMs = if (candidate.routeKind == RouteKind.RELAY) 10_000L else 3_000L
            val fresh = try {
                phoneNetwork.forRoute(candidate, probe = true, budgetMs = budgetMs, policyOnly = true)
                    .newCall(gatewayRequest(candidate, "api/app/routes").build()).execute().use {
                        if (!it.isSuccessful) null else parseAddressRefresh(candidate, it).session
                    }
            } catch (error: IOException) {
                if (phonePinMismatch(error)) throw error
                null
            } ?: continue
            val relayRestored = candidate.routeKind == RouteKind.RELAY &&
                candidate.relayRoute != null &&
                fresh.allowsRoute(RouteKind.RELAY) &&
                fresh.relays.any { it.id == candidate.relayRoute.id } &&
                session.relays.none { it.id == candidate.relayRoute.id }
            if ((policy != null && fresh.routePolicy != policy && fresh.allowsRoute(candidate.routeKind)) || relayRestored) {
                return fresh
            }
        }
        return null
    }

    private fun fetchAddresses(
        session: GatewaySession,
        budgetMs: Long? = null,
        probe: PhoneRouteProbe? = null,
    ): AddressRefreshResult {
        return try {
            val transport = phoneNetwork.forRoute(session, probe = true, budgetMs = budgetMs)
            val request = gatewayRequest(session, "api/app/routes").build()
            val call = probe?.newCall(transport, request) ?: transport.newCall(request)
            call.execute().use { parseAddressRefresh(session, it) }
        } catch (_: IOException) {
            AddressRefreshResult(session, null, succeeded = false)
        } catch (_: IllegalArgumentException) {
            AddressRefreshResult(session, null, succeeded = false)
        } catch (_: org.json.JSONException) {
            AddressRefreshResult(session, null, succeeded = false)
        }
    }

    private fun parseAddressRefresh(session: GatewaySession, response: Response): AddressRefreshResult {
        if (!response.isSuccessful) {
            return AddressRefreshResult(session, response.code == 404 && session.fingerprint == null, succeeded = true)
        }
        val payload = JSONObject(response.body?.string().orEmpty())
        val pin = payload.optString("fingerprint")
        val lanPairingNeeded = session.fingerprint != null && pin.isNotEmpty() && pin != session.fingerprint
        if (lanPairingNeeded) {
            return AddressRefreshResult(session, true, succeeded = true)
        }
        return AddressRefreshResult(readPhoneRoutes(payload, session), false, succeeded = true)
    }

    private fun scheduleAddressRefresh(session: GatewaySession) {
        if (!routeRefreshRunning.compareAndSet(false, true)) return
        val generation = pairingGeneration
        val call = try {
            phoneNetwork.forRoute(session, probe = true).newCall(gatewayRequest(session, "api/app/routes").build())
        } catch (_: Exception) {
            routeRefreshRunning.set(false)
            return
        }
        call.enqueue(object : Callback {
            override fun onFailure(call: Call, e: IOException) {
                routeRefreshRunning.set(false)
            }

            override fun onResponse(call: Call, response: Response) {
                val result = try {
                    response.use { parseAddressRefresh(session, it) }
                } catch (_: Exception) {
                    AddressRefreshResult(session, null, succeeded = false)
                } finally {
                    routeRefreshRunning.set(false)
                }
                submit {
                    if (pairingGeneration != generation) return@submit
                    val saved = secureStore.session() ?: return@submit
                    if (saved.cookie != session.cookie) return@submit
                    if (result.succeeded) checkedRoutesAt = SystemClock.elapsedRealtime()
                    var changed = false
                    result.needsLanPairing?.let { nextNeeds ->
                        if (needsLanPairing != nextNeeds) {
                            needsLanPairing = nextNeeds
                            changed = true
                        }
                    }
                    val refreshed = result.session
                    val updated = saved.copy(
                        tailnetOrigin = refreshed.tailnetOrigin,
                        fallbackIp = refreshed.fallbackIp,
                        useFallback = if (refreshed.tailnetOrigin != saved.tailnetOrigin || refreshed.fallbackIp == null) {
                            refreshed.useFallback
                        } else saved.useFallback,
                        lanUrls = refreshed.lanUrls,
                        routePolicy = refreshed.routePolicy,
                        relays = refreshed.relays,
                        knownRelays = refreshed.knownRelays,
                        relayRoute = refreshed.relayRoute,
                    )
                    if (updated != saved) {
                        val lanChanged = updated.lanUrls != saved.lanUrls
                        secureStore.saveSession(updated)
                        if (saved.needsPolicyReconnect(updated)) {
                            reselectForNewPolicy()
                            return@submit
                        }
                        if (socketSession?.cookie == saved.cookie) socketSession = updated
                        if (lanChanged) {
                            roamingCoordinator.onNewLanAddressesAvailable(routeNetworkKey())
                        }
                        changed = true
                    }
                    if (changed) emitConnectionState()
                    if (socket != null && connection == "connected" && connectedRouteKind != "lan") {
                        scheduleLanUpgradeCheck("routes_refreshed")
                    }
                }
            }
        })
    }

    private fun requestRouteRecovery(session: GatewaySession, generation: Int): CompletableFuture<GatewaySession?> {
        val result = CompletableFuture<GatewaySession?>()
        if (!submit {
            val current = secureStore.session()
            if (generation != pairingGeneration || current == null || displayedGateway(current) != displayedGateway(session)) {
                result.complete(null)
                return@submit
            }
            val coalesced = recoveryCoalescer.request(
                current = current,
                shouldReuseWithoutRecovery = {
                    socket != null || (!uiForeground && !backgroundActive())
                },
                startRecovery = { done ->
                    failedRoute = session
                    connectGatewayWithAttemptAsync(force = true) { recovered, error, attempt ->
                        if (error != null) {
                            recordNetwork("route_recovery_fail " + failureReason(error))
                            if (phonePinMismatch(error) || relayAuthUnauthorized(error) || error is PairingUpgradeRequired) {
                                handleBackgroundConnectError(error, attempt)
                            }
                            emitConnectionState()
                            if (phonePinMismatch(error) || relayAuthUnauthorized(error)) done(null, error) else done(null, null)
                        } else {
                            done(recovered, null)
                        }
                    }
                },
            )
            coalesced.whenComplete { route, error ->
                if (error != null) result.completeExceptionally(error) else result.complete(route)
            }
        }) {
            result.complete(null)
        }
        return result
    }

    private fun <T> recoverableRequestAsync(
        session: GatewaySession,
        readOnly: Boolean,
        modelCall: Boolean = false,
        onStart: ((Call) -> Unit)? = null,
        cancelled: () -> Boolean = { false },
        requestBuilder: (GatewaySession) -> Request,
        consume: (GatewaySession, Response) -> T,
        onSuccess: (T) -> Unit,
        onFailure: (Throwable) -> Unit,
    ) {
        val generation = pairingGeneration
        val writeTracked = !readOnly
        val writeFinished = AtomicBoolean(false)
        if (writeTracked) activeHttpWrites.incrementAndGet()
        fun releaseWrite() {
            if (writeTracked && writeFinished.compareAndSet(false, true)) {
                activeHttpWrites.decrementAndGet()
            }
        }
        fun attemptAsync(route: GatewaySession, retry: Boolean, ok: (T) -> Unit, fail: (Throwable) -> Unit) {
            val httpRequest = try { requestBuilder(route) } catch (error: Throwable) {
                if (error is IOException && !readOnly) phoneNetwork.evictPools()
                fail(error)
                return
            }
            val transport = try {
                val base = phoneNetwork.forRoute(route, readOnly = readOnly)
                if (modelCall) base.newBuilder().readTimeout(90, TimeUnit.SECONDS)
                    .callTimeout(95, TimeUnit.SECONDS).retryOnConnectionFailure(false).build() else base
            } catch (error: Throwable) {
                if (error is IOException && !readOnly) phoneNetwork.evictPools()
                fail(error)
                return
            }
            enqueuePoolGuardedAttempt(
                transport = transport,
                pool = transport.connectionPool,
                httpRequest = httpRequest,
                readOnly = readOnly,
                evictIfStaleBeforeSend = !retry,
                stalePoolMs = writeStalePoolMs(route.routeKind),
                evictPool = phoneNetwork::evictPools,
                lastHttpSuccessAt = { lastHttpSuccessAt },
                recordHttpSuccessAt = { lastHttpSuccessAt = it },
                clock = SystemClock::elapsedRealtime,
                onCallStarted = { call ->
                    if (readOnly) runningReads.add(call)
                    onStart?.invoke(call)
                },
                onCallFinished = { call -> runningReads.remove(call) },
                onIoFailure = { call, error, started ->
                    val reason = if (call.isCanceled()) "network_change" else failureReason(error)
                    recordNetwork((if (readOnly) "read_fail " else "write_fail ") + routeName(route) + " " + reason)
                    if (readOnly) recordReadFailure(route, error, reason, SystemClock.elapsedRealtime() - started)
                },
                consume = { response -> consume(route, response) },
                ok = { value ->
                    if (retry) recordNetwork("retry_ok " + routeName(route))
                    ok(value)
                },
                fail = fail,
            )
        }
        try {
            recoverPhoneRequestAsync(
                readOnly = readOnly,
                scheduler = scheduler,
                pairingStillCurrent = { generation == pairingGeneration },
                initialAttempt = { ok, fail -> attemptAsync(session, retry = false, ok = ok, fail = fail) },
                recoverRoute = {
                    if (cancelled()) CompletableFuture.completedFuture<GatewaySession?>(null)
                    else requestRouteRecovery(session, generation)
                },
                retryAttempt = { route, ok, fail -> attemptAsync(route, retry = true, ok = ok, fail = fail) },
                onResult = { value ->
                    releaseWrite()
                    onSuccess(value)
                },
                onFailure = { error ->
                    releaseWrite()
                    onFailure(error)
                },
                timeoutMs = ASYNC_RECOVERY_TIMEOUT_MS,
            )
        } catch (error: Throwable) {
            releaseWrite()
            throw error
        }
    }

    // --- Provider & Codex Async HTTP APIs ---

    fun butlerCall(call: PluginCall) {
        val request = runCatching { ButlerRequest(call) }.getOrNull()
            ?: return call.reject("管家请求无效。", "invalid_input")
        val session = secureStore.session()
            ?: return call.reject("请先配对电脑。", "unpaired")
        if (displayedGateway(session) != request.gateway) {
            call.reject("配对电脑已变化，请重新打开管家。", "gateway_changed")
            return
        }
        if (!uiForeground) {
            call.reject("请回到已连接的管家页面。", "backgrounded")
            return
        }
        val generation = pairingGeneration
        recoverableRequestAsync(
            session = session,
            readOnly = request.readOnly,
            modelCall = request.modelCall,
            requestBuilder = request::request,
            consume = { route, response ->
                val data = try {
                    request.consume(response)
                } catch (error: ButlerError) {
                    if (shouldClearPairedSession(error.httpStatus, error.code)) {
                        clearExpiredSessionAsync(route.cookie)
                    }
                    throw error
                }
                if (generation != pairingGeneration || secureStore.session()?.let(::displayedGateway) != request.gateway) {
                    throw ButlerError("gateway_changed", "配对电脑已变化，请重新打开管家。")
                }
                data
            },
            onSuccess = { call.resolve(it) },
            onFailure = { error ->
                val (message, code) = butlerFailurePayload(error)
                call.reject(message, code)
            },
        )
    }

    fun antigravityCall(call: PluginCall, action: AntigravityAction) {
        fun reject(failure: AntigravityFailure) {
            call.reject(failure.message, failure.code, JSObject().apply {
                put("definite", failure.definite)
                failure.httpStatus?.let { put("httpStatus", it) }
            })
        }
        val request: AntigravityRequest
        val session: GatewaySession
        try {
            request = AntigravityRequest(action, call.data)
            if ((request.writes || action == AntigravityAction.UPLOAD_IMAGE) && (!uiForeground || retention.isBackground())) {
                throw AntigravityFailure("NOT_SENT", "应用已切到后台，操作没有发出。")
            }
            session = secureStore.session()
                ?: throw AntigravityFailure("SESSION_EXPIRED", "会话已失效，请重新配对。")
            if (displayedGateway(session) != request.gateway) {
                throw AntigravityFailure("GATEWAY_CHANGED", "配对电脑已变化，请重新打开原对话。")
            }
        } catch (error: AntigravityFailure) {
            reject(error)
            return
        } catch (_: Exception) {
            reject(AntigravityFailure("READ_FAILED", "暂时无法读取 Antigravity。"))
            return
        }
        val trackHistory = action == AntigravityAction.HISTORY &&
            call.getString("before") == null && call.getInt("limit") != 1
        val startedAt = if (trackHistory) SystemClock.elapsedRealtime() else 0L
        recoverableRequestAsync(
            session = session,
            readOnly = !request.writes,
            requestBuilder = request::request,
            consume = { usedSession, response ->
                val source = response.body?.source()
                if (!response.isSuccessful) {
                    val payload = runCatching {
                        source?.takeUnless { it.request(16L * 1024 + 1) }?.let { JSONObject(it.readUtf8()) }
                    }.getOrNull()
                    if (response.code == 401) clearExpiredSessionAsync(usedSession.cookie)
                    throw request.httpError(response.code, payload)
                }
                val payload = source?.takeUnless { it.request(4L * 1024 * 1024 + 1) }?.let {
                    runCatching { JSObject(it.readUtf8()) }.getOrNull()
                }
                if (payload == null || !request.validates(payload)) {
                    if (request.writes) throw request.unknownOperation(response.code)
                    throw AntigravityFailure("READ_FAILED", "Antigravity 返回了无法识别的数据。", httpStatus = response.code)
                }
                if (runCatching { secureStore.session()?.let(::displayedGateway) }.getOrNull() != displayedGateway(session)) {
                    if (request.writes) throw request.unknownOperation(response.code)
                    throw AntigravityFailure("GATEWAY_CHANGED", "配对电脑已变化，请重新打开原对话。")
                }
                payload
            },
            onSuccess = { payload ->
                if (trackHistory) recordHistoryTiming("antigravity", startedAt)
                call.resolve(payload)
            },
            onFailure = { error ->
                if (trackHistory) recordHistoryTiming("antigravity", startedAt)
                when (error) {
                    is AntigravityFailure -> reject(error)
                    is IOException -> reject(
                        when {
                            phonePinMismatch(error) ->
                                AntigravityFailure("LAN_PIN_MISMATCH", "电脑证书指纹不符，操作没有发出。请核对后重新扫码。")
                            relayAuthUnauthorized(error) ->
                                AntigravityFailure("RELAY_AUTH_FAILED", "自建中继认证失败，操作没有发出。请检查设备权限或重新扫码。")
                            request.writes && !phoneRequestDefinitelyNotSent(error) -> request.unknownOperation()
                            else -> AntigravityFailure(
                                "OFFLINE",
                                if (request.writes) "连接暂不可用，操作没有发出。" else "连接正在恢复。",
                            )
                        },
                    )
                    else -> reject(AntigravityFailure("READ_FAILED", "暂时无法读取 Antigravity。"))
                }
            },
        )
    }

    fun claudeCall(call: PluginCall, action: ClaudeAction) {
        fun reject(failure: ClaudeFailure) = call.reject(failure.message, failure.code, JSObject().apply {
            put("definite", failure.definite)
            failure.httpStatus?.let { put("httpStatus", it) }
        })
        val request: ClaudeRequest
        val session: GatewaySession
        try {
            request = ClaudeRequest(action, call.data)
            if (request.writes && (!uiForeground || retention.isBackground())) {
                throw ClaudeFailure("NOT_SENT", "应用已切到后台，操作没有发出。")
            }
            session = secureStore.session() ?: throw ClaudeFailure("SESSION_EXPIRED", "会话已失效，请重新配对。")
            if (displayedGateway(session) != request.gateway) {
                throw ClaudeFailure("GATEWAY_CHANGED", "配对电脑已变化，请重新打开对话。")
            }
        } catch (error: ClaudeFailure) {
            reject(error)
            return
        } catch (_: Exception) {
            reject(ClaudeFailure("INVALID_REQUEST", "Claude 请求无法处理，尚未发送。"))
            return
        }
        val trackHistory = action == ClaudeAction.HISTORY &&
            call.getString("before") == null && call.getInt("limit") != 1
        val startedAt = if (trackHistory) SystemClock.elapsedRealtime() else 0L
        recoverableRequestAsync(
            session = session,
            readOnly = !request.writes,
            requestBuilder = request::request,
            consume = { usedSession, response ->
                val source = response.body?.source()
                if (!response.isSuccessful) {
                    val payload = runCatching {
                        source?.takeUnless { it.request(16L * 1024 + 1) }?.let { JSONObject(it.readUtf8()) }
                    }.getOrNull()
                    if (response.code == 401) clearExpiredSessionAsync(usedSession.cookie)
                    throw request.httpError(response.code, payload)
                }
                val payload = source?.takeUnless { it.request(request.maxResponseBytes + 1) }?.let {
                    runCatching { JSObject(it.readUtf8()) }.getOrNull()
                }
                if (payload == null || !request.validates(payload)) {
                    if (request.writes) throw request.unknownOperation(response.code)
                    throw ClaudeFailure("READ_FAILED", "Claude 返回了无法识别的数据。", httpStatus = response.code)
                }
                if (runCatching { secureStore.session()?.let(::displayedGateway) }.getOrNull() != displayedGateway(session)) {
                    if (request.writes) throw request.unknownOperation(response.code)
                    throw ClaudeFailure("GATEWAY_CHANGED", "配对电脑已变化，请重新打开对话。")
                }
                if (request.action == ClaudeAction.FILE && payload.opt("kind") == "image") validateClaudeImage(payload)
                BackgroundMonitor.readClaudePayload(appContext, payload)
                payload
            },
            onSuccess = { payload ->
                if (trackHistory) recordHistoryTiming("claude", startedAt)
                call.resolve(payload)
            },
            onFailure = { error ->
                if (trackHistory) recordHistoryTiming("claude", startedAt)
                when (error) {
                    is ClaudeFailure -> reject(error)
                    is IOException -> reject(
                        when {
                            phonePinMismatch(error) ->
                                ClaudeFailure("LAN_PIN_MISMATCH", "电脑证书指纹不符，操作没有发出。请核对后重新扫码。")
                            relayAuthUnauthorized(error) ->
                                ClaudeFailure("RELAY_AUTH_FAILED", "自建中继认证失败，操作没有发出。请检查设备权限或重新扫码。")
                            request.writes && !phoneRequestDefinitelyNotSent(error) -> request.unknownOperation()
                            else -> ClaudeFailure("OFFLINE", "暂时无法连接电脑，请确认 AgentRelay 网关在线。")
                        },
                    )
                    else -> reject(
                        if (request.writes) request.unknownOperation()
                        else ClaudeFailure("READ_FAILED", "暂时无法读取 Claude 会话。"),
                    )
                }
            },
        )
    }

    private fun validateClaudeImage(payload: JSObject) {
        val url = payload.optString("url")
        val mime = historyImageMime(url.substringAfter("data:").substringBefore(';'))
            ?: throw ClaudeFailure("IMAGE_FORMAT", "图片格式无效。")
        val bytes = try { Base64.decode(url.substringAfter(','), Base64.NO_WRAP) }
            catch (_: IllegalArgumentException) { throw ClaudeFailure("IMAGE_FORMAT", "图片编码无效。") }
        if (bytes.size > MAX_HISTORY_IMAGE_BYTES) throw ClaudeFailure("IMAGE_TOO_LARGE", "图片太大，请在电脑查看。")
        val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
        BitmapFactory.decodeByteArray(bytes, 0, bytes.size, bounds)
        if (historyImageMime(bounds.outMimeType) != mime) throw ClaudeFailure("IMAGE_FORMAT", "图片格式与内容不符。")
        if (!historyImageWithinDecodeBounds(bounds.outWidth, bounds.outHeight)) {
            throw ClaudeFailure("IMAGE_TOO_LARGE", "图片尺寸超出预览上限，请在电脑查看。")
        }
        val preview = historyImagePreview(bytes, mime, bounds.outWidth, bounds.outHeight)
        payload.put("url", preview.getString("url"))
        payload.put("preview", preview.optBoolean("preview"))
    }

    fun readLocalUsage(call: PluginCall) {
        val origin = call.getString("gateway")
            ?: return call.reject("用量统计请求无效。", "INVALID_USAGE")
        val from = call.getString("from")
        val hours = call.getInt("hours")
        if ((from == null) != (hours == null) || from != null &&
            (!from.matches(Regex("[0-9]{1,16}")) || hours == null || hours !in 1..26)
        ) {
            return call.reject("用量统计日期无效。", "INVALID_USAGE")
        }
        readPageAsync(
            call = call,
            endpoint = "api/local-usage",
            query = mapOf(
                "from" to from,
                "hours" to hours?.toString(),
                "refresh" to if (call.getBoolean("refresh", false) == true) "1" else null,
            ),
            errorMessage = "暂时无法读取用量统计。",
            origin = origin,
        )
    }

    fun listThreads(call: PluginCall) {
        val cursor = call.getString("cursor")
        if (cursor != null && cursor.length !in 1..2048) {
            return call.reject("对话列表分页标记无效，请刷新。", "INVALID_CURSOR")
        }
        readPageAsync(
            call = call,
            endpoint = "api/threads",
            query = mapOf(
                "cursor" to cursor,
                "fresh" to if (cursor == null && call.getBoolean("fresh", false) == true) "1" else null,
            ),
            errorMessage = "暂时无法读取 Codex 对话列表。",
        )
    }

    fun readHistory(call: PluginCall) {
        val threadId = call.getString("threadId") ?: ""
        val before = call.getString("before")
        if (!threadId.matches(Regex("[A-Za-z0-9_-]{1,180}")) || (before != null && before.length !in 1..4096)) {
            return call.reject("对话或分页标记无效。", "INVALID_HISTORY")
        }
        val limit = call.getInt("limit", 40)?.coerceIn(1, 100) ?: 40
        val trackHistory = before == null && !call.data.has("limit")
        readPageAsync(
            call = call,
            endpoint = "api/thread/history",
            query = mapOf(
                "threadId" to threadId,
                "before" to before,
                "limit" to limit.toString(),
                "conversation" to if (before == null) null else "1",
            ),
            errorMessage = "暂时无法读取这条 Codex 对话。",
            historyProvider = if (trackHistory) "codex" else null,
        )
    }

    fun readHistoryItem(call: PluginCall) {
        val threadId = call.getString("threadId") ?: ""
        val turnId = call.getString("turnId") ?: ""
        val itemId = call.getString("itemId") ?: ""
        if (!threadId.matches(Regex("[A-Za-z0-9_-]{1,180}")) || turnId.isBlank() || itemId.isBlank() ||
            turnId.length > 512 || itemId.length > 512
        ) {
            return call.reject("对话或记录标识无效。", "INVALID_HISTORY")
        }
        readPageAsync(
            call = call,
            endpoint = "api/thread/item",
            query = mapOf("threadId" to threadId, "turnId" to turnId, "itemId" to itemId),
            errorMessage = "暂时无法读取这条活动的详情。",
        )
    }

    fun listCodexModels(call: PluginCall) {
        readPageAsync(
            call = call,
            endpoint = "api/metadata",
            query = mapOf("kind" to "models", "fresh" to if (call.getBoolean("fresh", false) == true) "1" else null),
            errorMessage = "暂时无法读取 Codex 模型列表。",
        )
    }

    fun readCodexModelDefaults(call: PluginCall) {
        val cwd = call.getString("cwd")
        if (cwd != null && (cwd.isBlank() || cwd.length > 4096 || '\u0000' in cwd)) {
            return call.reject("对话目录无效，无法读取桌面默认设置。", "INVALID_DIRECTORY")
        }
        readPageAsync(
            call = call,
            endpoint = "api/permissions",
            query = mapOf("cwd" to cwd),
            errorMessage = "暂时无法读取 Codex 桌面默认设置。",
            transform = { result -> JSObject().apply { put("defaults", result.optJSONObject("defaults")) } },
        )
    }

    private fun readPageAsync(
        call: PluginCall,
        endpoint: String,
        query: Map<String, String?>,
        errorMessage: String,
        origin: String? = null,
        historyProvider: String? = null,
        transform: (JSObject) -> JSObject = { it },
    ) {
        val session = try {
            secureStore.session() ?: throw GatewayError("SESSION_EXPIRED", "请重新配对。")
        } catch (error: Throwable) {
            rejectGatewayError(call, error)
            return
        }
        if (origin != null && displayedGateway(session) != origin) {
            call.reject("连接已切换，请刷新。", "SESSION_CHANGED")
            return
        }
        val observed = BackgroundMonitor.revision()
        val startedAt = if (historyProvider != null) SystemClock.elapsedRealtime() else 0L
        recoverableRequestAsync(
            session = session,
            readOnly = true,
            requestBuilder = { candidate ->
                val url = gatewayEndpoint(candidate).newBuilder().addPathSegments(endpoint)
                for ((key, value) in query) if (value != null) url.addQueryParameter(key, value)
                Request.Builder().url(url.build()).header("Cookie", candidate.cookie).build()
            },
            consume = { candidate, response ->
                if (response.code == 401) {
                    clearExpiredSessionAsync(candidate.cookie)
                    throw GatewayError("SESSION_EXPIRED", "会话已失效，请重新配对。")
                }
                if (!response.isSuccessful) throw GatewayError("READ_FAILED", errorMessage)
                val source = response.body?.source() ?: throw GatewayError("READ_FAILED", errorMessage)
                if (source.request(4L * 1024 * 1024 + 1)) {
                    throw GatewayError("PAGE_TOO_LARGE", "这页对话数据过大，请在电脑端查看。")
                }
                val result = JSObject(source.readUtf8())
                if (endpoint == "api/threads" && result.optJSONObject("snapshot")?.optBoolean("stale") != true) {
                    result.optJSONArray("data")?.let { BackgroundMonitor.readList(appContext, it, observed) }
                }
                if (endpoint == "api/thread/history" && query["before"] == null) {
                    val id = query["threadId"]
                    val turn = result.opt("activeTurnId") as? String
                    if (id != null && turn != null) BackgroundMonitor.activeTurn(appContext, id, turn, observed)
                }
                transform(result)
            },
            onSuccess = { result ->
                if (historyProvider != null) recordHistoryTiming(historyProvider, startedAt)
                call.resolve(result)
            },
            onFailure = { error ->
                if (historyProvider != null) recordHistoryTiming(historyProvider, startedAt)
                rejectGatewayError(call, error)
            },
        )
    }

    private fun recoverMediaRouteBlocking(
        session: GatewaySession,
        generation: Int,
        cancelled: () -> Boolean,
    ): GatewaySession? {
        if (cancelled() || generation != pairingGeneration) return null
        val recovery = requestRouteRecovery(session, generation)
        return try {
            val next = recovery.get(18, TimeUnit.SECONDS)
            if (cancelled() || generation != pairingGeneration) null else next
        } catch (error: java.util.concurrent.ExecutionException) {
            val cause = error.cause
            if (cause != null && generation == pairingGeneration && phonePinMismatch(cause)) {
                throw IOException(cause)
            }
            null
        } catch (_: java.util.concurrent.TimeoutException) {
            null
        } catch (_: InterruptedException) {
            Thread.currentThread().interrupt()
            null
        }
    }

    internal fun computerPageReader(gateway: String, page: ComputerPage): ComputerPageReader {
        val generation = pairingGeneration
        fun current() = secureStore.session()?.takeIf { generation == pairingGeneration && displayedGateway(it) == gateway }
        requireNotNull(current())
        return ComputerPageReader(page, ::current) { route -> phoneNetwork.forRoute(route, readOnly = true) }
    }

    internal fun downloadPdf(
        load: PdfDownload, progress: (Int) -> Unit,
        ready: (android.os.ParcelFileDescriptor) -> Unit, fail: (String) -> Unit,
    ) {
        downloadPdfRich(
            load = load,
            progress = { update -> if (update.percentInt >= 0) progress(update.percentInt) },
            ready = ready,
            fail = { error -> fail(error.message ?: "无法读取 PDF，请检查与电脑的连接后重试。") },
        )
    }

    internal fun downloadPdfRich(
        load: PdfDownload,
        progress: (MediaTransferProgress) -> Unit,
        ready: (android.os.ParcelFileDescriptor) -> Unit,
        fail: (MediaTransferException) -> Unit,
    ) {
        val generation = pairingGeneration
        val session = secureStore.session() ?: return fail(
            MediaTransferException(
                media = MediaTransferKind.PDF,
                stage = MediaTransferStage.REQUEST,
                reason = MediaFailureReason.AUTH_EXPIRED,
                customMessage = "请先配对电脑。",
            ),
        )
        try {
            mediaPool.execute {
                val activeRead = AtomicReference<Call?>(null)
                fun trackRead(next: Call?) {
                    activeRead.getAndSet(next)?.let(runningReads::remove)
                    if (next != null) runningReads.add(next)
                }
                try {
                    val file = load.downloadResumableFd(
                        directory = appContext.cacheDir,
                        initialRoute = session,
                        recorder = mediaTransferRecorder,
                        scheduler = scheduler,
                        onUnauthorized = { route -> clearExpiredSessionAsync(route.cookie) },
                        recoverRoute = { route, _ -> recoverMediaRouteBlocking(route, generation) { load.cancelled } },
                        onCallChanged = ::trackRead,
                        clientForRoute = { route -> phoneNetwork.forRoute(route, readOnly = true) },
                        requestForRoute = { route ->
                            load.checkActive()
                            load.request.request(route)
                        },
                        onProgress = progress,
                    )
                    val current = runCatching { secureStore.session()?.let(::displayedGateway) }.getOrNull()
                    if (load.cancelled || generation != pairingGeneration || current != load.gateway) {
                        file.close()
                        if (!load.cancelled) {
                            fail(
                                MediaTransferException(
                                    media = MediaTransferKind.PDF,
                                    stage = MediaTransferStage.DECODE,
                                    reason = MediaFailureReason.AUTH_EXPIRED,
                                    customMessage = "配对电脑已变化，请重新打开对话。",
                                ),
                            )
                        }
                    } else {
                        lastHttpSuccessAt = SystemClock.elapsedRealtime()
                        ready(file)
                    }
                } catch (error: MediaTransferException) {
                    if (!load.cancelled && error.reason != MediaFailureReason.CANCELLED) fail(error)
                } catch (error: Throwable) {
                    if (!load.cancelled) {
                        fail(
                            MediaTransferException(
                                media = MediaTransferKind.PDF,
                                stage = MediaTransferStage.TRANSFER,
                                reason = if (phonePinMismatch(error)) MediaFailureReason.PIN_MISMATCH else MediaFailureReason.IO_ERROR,
                                bytesRead = load.lastBytesRead,
                                totalBytes = load.lastTotalBytes,
                                cause = error,
                            ),
                        )
                    }
                } finally {
                    trackRead(null)
                }
            }
        } catch (_: RejectedExecutionException) {
            fail(
                MediaTransferException(
                    media = MediaTransferKind.PDF,
                    stage = MediaTransferStage.REQUEST,
                    reason = MediaFailureReason.IO_ERROR,
                    customMessage = "连接已关闭，请重试。",
                ),
            )
        }
    }

    fun readHistoryMedia(call: PluginCall, media: HistoryMedia) {
        fun rejectMedia(failure: HistoryMediaFailure) = call.reject(failure.message, failure.code, JSObject().apply {
            put("reason", failure.reason)
            failure.httpStatus?.let { put("httpStatus", it) }
        })
        val mediaRequest: HistoryMediaRequest
        val session: GatewaySession
        try {
            mediaRequest = HistoryMediaRequest(
                call.getString("gateway").orEmpty(),
                call.getString("path").orEmpty(),
                media,
            )
            session = secureStore.session()
                ?: throw HistoryMediaFailure("SESSION_EXPIRED", "会话已失效，请重新配对。", HistoryMediaReason.NETWORK.wire)
        } catch (failure: HistoryMediaFailure) {
            rejectMedia(failure)
            return
        } catch (_: Exception) {
            call.reject("暂时无法显示这个附件。", "ATTACHMENT_READ_FAILED", JSObject().put("reason", HistoryMediaReason.NETWORK.wire))
            return
        }
        if (media == HistoryMedia.IMAGE) {
            readHistoryImageResumable(call, session, mediaRequest)
            return
        }
        recoverableRequestAsync(
            session = session,
            readOnly = true,
            requestBuilder = mediaRequest::request,
            consume = { current, response -> readHistoryMediaData(current, mediaRequest, response) },
            onSuccess = { result ->
                if (runCatching { secureStore.session()?.let(::displayedGateway) }.getOrNull() != displayedGateway(session)) {
                    call.reject("配对电脑已变化，请重新打开对话。", "GATEWAY_CHANGED", JSObject().put("reason", HistoryMediaReason.NETWORK.wire))
                } else {
                    call.resolve(result)
                }
            },
            onFailure = { error ->
                when (error) {
                    is HistoryMediaFailure -> rejectMedia(error)
                    is IOException -> if (phonePinMismatch(error)) {
                        call.reject("电脑证书指纹不符，请核对后重新扫码。", "LAN_PIN_MISMATCH", JSObject().put("reason", HistoryMediaReason.FORBIDDEN.wire))
                    } else {
                        call.reject("暂时无法读取附件，请检查网关连接后重试。", "OFFLINE", JSObject().put("reason", HistoryMediaReason.NETWORK.wire))
                    }
                    else -> call.reject("暂时无法显示这个附件。", "ATTACHMENT_READ_FAILED", JSObject().put("reason", HistoryMediaReason.NETWORK.wire))
                }
            },
        )
    }

    private fun readHistoryImageResumable(call: PluginCall, session: GatewaySession, mediaRequest: HistoryMediaRequest) {
        val generation = pairingGeneration
        val transferId = call.getString("transferId")?.takeIf { it.matches(Regex("[A-Za-z0-9_-]{1,64}")) }
            ?: mediaProgressKey(call.getString("gateway").orEmpty(), call.getString("path").orEmpty())
        try {
            mediaPool.execute {
                val activeRead = AtomicReference<Call?>(null)
                fun trackRead(next: Call?) {
                    activeRead.getAndSet(next)?.let(runningReads::remove)
                    if (next != null) runningReads.add(next)
                }
                try {
                    val result = downloadResumableImage(
                        initialRoute = session,
                        recorder = mediaTransferRecorder,
                        scheduler = scheduler,
                        onUnauthorized = { route -> clearExpiredSessionAsync(route.cookie) },
                        recoverRoute = { route, _ -> recoverMediaRouteBlocking(route, generation) { false } },
                        onBindCall = ::trackRead,
                        clientForRoute = { route -> phoneNetwork.forRoute(route, readOnly = true) },
                        requestForRoute = mediaRequest::request,
                        onProgress = { progress ->
                            foregroundBridge?.onMediaProgress(
                                JSObject().apply {
                                    put("transferId", transferId)
                                    put("stage", progress.stage.wire)
                                    put("bytesRead", progress.bytesRead)
                                    progress.totalBytes?.let { put("totalBytes", it) }
                                    put("attempt", progress.attempt)
                                    put("resumedBytes", progress.resumedBytes)
                                    put("retrying", progress.retrying)
                                    put("statusText", progress.formatStatus())
                                },
                            )
                        },
                        decode = { data, mime ->
                            val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
                            BitmapFactory.decodeByteArray(data, 0, data.size, bounds)
                            if (historyImageMime(bounds.outMimeType) != mime) {
                                throw MediaTransferException(
                                    media = MediaTransferKind.IMAGE,
                                    stage = MediaTransferStage.DECODE,
                                    reason = MediaFailureReason.DECODE_FAILED,
                                    bytesRead = data.size.toLong(),
                                    totalBytes = data.size.toLong(),
                                    legacyCode = "IMAGE_FORMAT",
                                )
                            }
                            if (!historyImageWithinDecodeBounds(bounds.outWidth, bounds.outHeight)) {
                                throw MediaTransferException(
                                    media = MediaTransferKind.IMAGE,
                                    stage = MediaTransferStage.DECODE,
                                    reason = MediaFailureReason.TOO_LARGE,
                                    bytesRead = data.size.toLong(),
                                    totalBytes = data.size.toLong(),
                                    legacyCode = "IMAGE_TOO_LARGE",
                                )
                            }
                            historyImagePreview(data, mime, bounds.outWidth, bounds.outHeight)
                        },
                    )
                    if (generation != pairingGeneration ||
                        runCatching { secureStore.session()?.let(::displayedGateway) }.getOrNull() != displayedGateway(session)
                    ) {
                        call.reject(
                            "配对电脑已变化，请重新打开对话。",
                            "GATEWAY_CHANGED",
                            JSObject().put("reason", HistoryMediaReason.NETWORK.wire).put("stage", MediaTransferStage.DECODE.wire),
                        )
                    } else {
                        lastHttpSuccessAt = SystemClock.elapsedRealtime()
                        call.resolve(result)
                    }
                } catch (error: MediaTransferException) {
                    val data = JSObject().apply {
                        put("reason", mapMediaReasonToHistoryReason(error.reason))
                        put("stage", error.stage.wire)
                        put("failureReason", error.reason.wire)
                        put("bytesRead", error.bytesRead)
                        error.totalBytes?.let { put("totalBytes", it) }
                        error.httpStatus?.let { put("httpStatus", it) }
                    }
                    call.reject(error.message ?: "图片加载失败。", error.legacyCode, data)
                } catch (error: HistoryMediaFailure) {
                    call.reject(
                        error.message,
                        error.code,
                        JSObject().apply {
                            put("reason", error.reason)
                            error.httpStatus?.let { put("httpStatus", it) }
                        },
                    )
                } catch (_: Throwable) {
                    call.reject(
                        "暂时无法显示这张图片。",
                        "ATTACHMENT_READ_FAILED",
                        JSObject().put("reason", HistoryMediaReason.NETWORK.wire),
                    )
                } finally {
                    trackRead(null)
                }
            }
        } catch (_: RejectedExecutionException) {
            call.reject("连接已关闭。", "OFFLINE", JSObject().put("reason", HistoryMediaReason.NETWORK.wire))
        }
    }

    private fun readHistoryMediaData(session: GatewaySession, request: HistoryMediaRequest, response: Response): JSObject {
        if (response.code == 401) {
            clearExpiredSessionAsync(session.cookie)
            throw HistoryMediaFailure("SESSION_EXPIRED", "会话已失效，请重新配对。", HistoryMediaReason.NETWORK.wire, 401)
        }
        if (response.code != 200) {
            val errorBody = runCatching {
                val errBody = response.body
                val errSource = errBody?.source()
                if (errBody?.contentType()?.subtype == "json" && errSource != null && !errSource.request(16L * 1024 + 1)) {
                    JSONObject(errSource.readUtf8())
                } else null
            }.getOrNull()
            throw historyHttpFailure(response.code, errorBody)
        }
        val body = response.body ?: throw HistoryMediaFailure("NETWORK_TRANSIENT", "电脑没有返回附件。", HistoryMediaReason.NETWORK.wire)
        if (request.media == HistoryMedia.DOCUMENT) {
            val source = body.source()
            if (body.contentType()?.type != "application" || body.contentType()?.subtype != "json") {
                throw HistoryMediaFailure("DOCUMENT_FORMAT", "电脑返回的附件不是可预览的文本。", HistoryMediaReason.FORMAT.wire)
            }
            if (body.contentLength() > request.maxResponseBytes || source.request(request.maxResponseBytes + 1)) {
                throw HistoryMediaFailure("DOCUMENT_TOO_LARGE", "文件过大，请在电脑查看。", HistoryMediaReason.TOO_LARGE.wire)
            }
            val document = request.parseDocument(source.readUtf8())
            return JSObject().apply {
                put("name", document.name)
                put("text", document.text)
                put("truncated", document.truncated)
                put("kind", document.kind)
                document.sanitizedNulls?.let { nulls ->
                    put("sanitizedNulls", JSObject().apply {
                        put("count", nulls.count)
                        put("firstOffset", nulls.firstOffset)
                        put("firstLine", nulls.firstLine)
                        put("firstColumn", nulls.firstColumn)
                    })
                }
            }
        }
        val mime = historyImageMime(body.contentType()?.toString())
            ?: throw HistoryMediaFailure("IMAGE_FORMAT", "不支持这张图片的格式。")
        val source = body.source()
        if (body.contentLength() > MAX_HISTORY_IMAGE_BYTES || source.request(MAX_HISTORY_IMAGE_BYTES + 1)) {
            throw HistoryMediaFailure("IMAGE_TOO_LARGE", "图片太大，请在电脑上查看原图。")
        }
        val data = source.readByteArray()
        val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
        BitmapFactory.decodeByteArray(data, 0, data.size, bounds)
        if (historyImageMime(bounds.outMimeType) != mime) {
            throw HistoryMediaFailure("IMAGE_FORMAT", "图片格式有误，暂时无法显示。")
        }
        if (!historyImageWithinDecodeBounds(bounds.outWidth, bounds.outHeight)) {
            throw HistoryMediaFailure("IMAGE_TOO_LARGE", "图片尺寸太大，请在电脑上查看原图。")
        }
        return historyImagePreview(data, mime, bounds.outWidth, bounds.outHeight)
    }

    // --- Chat WebSocket Frame Sending ---

    fun sendChatFrame(call: PluginCall) = submitOrReject(call) {
        try {
            if (!uiForeground || retention.isBackground()) {
                throw GatewayError("NOT_SENT", "应用已切到后台，操作没有发出。")
            }
            val raw = call.getString("frame") ?: ""
            val frame = validateChatFrame(raw)
            val connectionSocket = socket
            if (connection != "connected" || connectionSocket == null) {
                throw GatewayError("NOT_SENT", "当前连接不可用，本次操作没有发出。")
            }
            val sent = if (frame.optString("type") == "sync.resume") {
                watchGate.send(false) { connectionSocket.send(raw) }
            } else {
                connectionSocket.send(raw)
            }
            if (!sent) {
                failedRoute = socketSession
                stopSocket("send_rejected")
                emitConnectionState()
                throw GatewayError("NOT_SENT", "当前连接不可用，本次操作没有发出。")
            }
            watchGate.sent(frame)
            call.resolve(JSObject())
        } catch (error: Throwable) {
            rejectGatewayError(call, error)
        }
    }

    // --- Heartbeat, LAN Return & Background Reconnect ---

    private fun sendPing(current: WebSocket, now: Long): Boolean {
        if (!current.send("""{"type":"ping"}""")) return false
        lastPingSentAt = now
        lastPingSocket = current
        return true
    }

    private fun recentPingAge(current: WebSocket, now: Long): Long? {
        if (lastPingSocket !== current) return null
        val sentAt = lastPingSentAt ?: return null
        val age = now - sentAt
        return age.takeIf { it in 0 until PING_DEDUP_MS }
    }

    private fun observeSocketFrame(current: WebSocket) {
        lastSocketFrameAt = SystemClock.elapsedRealtime()
        if (lastPingSocket === current) {
            lastPingSentAt = null
            lastPingSocket = null
        }
        heartbeat.reply()
        if (routeVerifySocket === current) {
            val shouldCheckLan = routeVerifyScheduleLanUpgrade
            cancelRouteVerifyAndStandby()
            recordNetwork("${connectedRoute}_roam_ok")
            if (shouldCheckLan && connectedRouteKind != "lan") {
                scheduleLanUpgradeCheck("remote_roam_confirmed")
            }
        }
        val check = resumeCheck
        if (check == null || check.socket !== current) {
            updateLinkIndicator()
            return
        }
        if (!uiForeground || !retention.isCurrentForeground(check.epoch)) {
            cancelResume()
            return
        }
        resumeCheck = null
        check.timer?.cancel(false)
        check.retry?.cancel(false)
        updateLinkIndicator()
        resumeReused(check.call, check.started)
    }

    private fun scheduleBackgroundConnect(delay: Long = backgroundBackoff) {
        if (defaultNetworkBlocked || uiForeground || !backgroundActive() || socket != null ||
            backgroundSecurityError != null || backgroundRetry != null || connectInFlight != null ||
            scheduler.isShutdown
        ) return
        backgroundRetry = scheduleOnActor(delay) {
            backgroundRetry = null
            if (defaultNetworkBlocked || uiForeground || !backgroundActive() || socket != null ||
                backgroundSecurityError != null
            ) return@scheduleOnActor
            connectGatewayWithAttemptAsync(force = false) { _, error, attempt ->
                if (error != null) handleBackgroundConnectError(error, attempt)
            }
        }
    }

    private fun handleBackgroundConnectError(
        error: Throwable,
        attempt: PhoneAttemptBinder.BoundAttempt,
    ) {
        reconnectCoordinator.setBackgroundActive(backgroundActive())
        when (val decision = attempt.onConnectError(error)) {
            is PhoneReconnectDecision.BlockSecurity -> {
                val security = GatewayError(decision.kind, decision.message, error)
                backgroundSecurityError = security
                if (decision.blockBackgroundUntilForeground) {
                    BackgroundMonitor.blockUntilForeground(appContext, security.kind)
                    BackgroundMonitor.reevaluate(appContext)
                }
            }
            is PhoneReconnectDecision.HoldNoAvailableRoute -> {
                // Keep pairing intact without spinning tight background reconnect loops.
            }
            is PhoneReconnectDecision.RetryAfter -> {
                scheduleBackgroundConnect(decision.delayMs)
            }
            PhoneReconnectDecision.ClearUnauthorizedSession,
            PhoneReconnectDecision.IgnoreStale,
            PhoneReconnectDecision.NoAction,
            -> Unit
        }
    }

    // Only the actor schedules probes. A delayed timer from an old connection or
    // a previous foreground/background phase must never act on the current socket.
    private var probeTimer: ScheduledFuture<*>? = null
    private var probeGeneration = 0L
    private var backgroundSince: Long? = null
    private var lastReturnAt: Long? = null
    private var previousBackgroundMs = 0L
    private var maxProbeLagMs = 0L

    private fun cancelProbeTimer() {
        probeGeneration++
        probeTimer?.cancel(false)
        probeTimer = null
    }

    private fun updateLinkIndicator() {
        BackgroundMonitor.reportLink(
            when {
                defaultNetworkBlocked -> ServiceLink.BLOCKED
                connection != "connected" -> ServiceLink.RECONNECTING
                heartbeat.isConfirming() || resumeCheck != null || routeVerifySocket != null -> ServiceLink.CHECKING
                else -> ServiceLink.CONNECTED
            },
        )
    }

    private fun armProbeTimer() {
        cancelProbeTimer()
        updateLinkIndicator()
        val owner = socket ?: return
        if (defaultNetworkBlocked || connection != "connected") return
        val now = SystemClock.elapsedRealtime()
        val delay = heartbeat.dueIn(now, lastSocketFrameAt, !uiForeground,
            connectedRouteKind != "lan", backgroundServiceActive).coerceAtLeast(100L)
        val deadline = now + delay
        val generation = probeGeneration
        probeTimer = scheduleOnActor(delay) {
            if (generation != probeGeneration || socket !== owner) return@scheduleOnActor
            probeTimer = null
            val lag = (SystemClock.elapsedRealtime() - deadline).coerceAtLeast(0L)
            if (lag > 2_000L) {
                maxProbeLagMs = maxOf(maxProbeLagMs, lag)
                recordNetwork("probe_delayed")
            }
            try {
                checkLink()
            } finally {
                if (generation == probeGeneration && socket === owner) armProbeTimer()
            }
        }
    }

    private fun checkLink() {
        val now = phoneClock.elapsedRealtime()
        if (defaultNetworkBlocked) return
        scheduleBackgroundConnect()
        val current = socket ?: return
        if (connection != "connected") return
        if (!uiForeground && backgroundActive() && socketSession?.let {
                phoneClock.currentTimeMillis() - it.issuedAt >= TimeUnit.DAYS.toMillis(1)
            } == true
        ) {
            stopSocket("renewal")
            scheduleBackgroundConnect(0)
            return
        }
        val activeSession = socketSession ?: return
        when (heartbeat.check(now, lastSocketFrameAt, !uiForeground, defaultNetworkBlocked,
            connectedRouteKind != "lan", backgroundServiceActive)) {
            LinkHeartbeat.Action.SKIP -> Unit
            LinkHeartbeat.Action.PING -> {
                if (heartbeat.isConfirming()) recordNetwork("heartbeat_retry " + routeName(activeSession))
                if (!sendPing(current, now)) {
                    recordNetwork("socket_fail " + routeName(activeSession) + " send_rejected")
                    endSocket(current, activeSession, false, "send_rejected", attempt = activeSocketAttempt)
                    return
                }
            }
            LinkHeartbeat.Action.EXPIRED -> {
                recordNetwork("socket_fail " + routeName(activeSession) + " heartbeat")
                endSocket(current, activeSession, false, "heartbeat", attempt = activeSocketAttempt)
                return
            }
        }
        if (checkedRoutesAt == null || now - checkedRoutesAt!! >= 60_000L) {
            checkedRoutesAt = now
            scheduleAddressRefresh(activeSession)
        } else if (connectedRouteKind != "lan" && now >= lanEligibleAt && activeSession.allowsRoute(RouteKind.LAN)) {
            refreshNearbyRoutes(activeSession, now)
        }
    }

    // Refresh candidate addresses and run controlled background LAN upgrade preflight when policy allows.
    private fun refreshNearbyRoutes(session: GatewaySession, now: Long) {
        if (localLinks(lanOnly = true).isEmpty()) return
        lanEligibleAt = now + TimeUnit.MINUTES.toMillis(1)
        scheduleAddressRefresh(session)
        scheduleLanUpgradeCheck("periodic_lan_check")
    }

    private fun scheduleLanUpgradeCheck(trigger: String) {
        val current = socket ?: return
        val rawSocketSession = socketSession ?: return
        if (connection != "connected" || !socketOpened || !shouldMaintainSocket()) return
        val activeSession = runCatching { secureStore.session() }.getOrNull()
            ?.takeIf { it.cookie == rawSocketSession.cookie }
            ?: rawSocketSession
        val networkKey = routeNetworkKey()
        val plan = roamingCoordinator.planLanUpgrade(
            session = activeSession,
            connectedRouteKind = rawSocketSession.routeKind,
            networkKey = networkKey,
            pairingGeneration = pairingGeneration,
            defaultNetworkBlocked = defaultNetworkBlocked,
            hasSecurityBlock = backgroundSecurityError != null,
            hasInFlightProtectedWork = hasInFlightProtectedWork(),
        )
        when (plan) {
            is LanUpgradePlan.Skip -> Unit
            is LanUpgradePlan.Delay -> {
                if (plan.reason == "inflight_write") recordNetwork("lan_upgrade_deferred_inflight_write")
                if (plan.reason == "flap_backoff") recordNetwork("lan_upgrade_flap_backoff")
                lanUpgradeTimer?.cancel(false)
                lanUpgradeTimer = scheduleOnActor(plan.delayMs.coerceAtLeast(100L)) {
                    lanUpgradeTimer = null
                    scheduleLanUpgradeCheck("delayed_${plan.reason}")
                }
            }
            is LanUpgradePlan.ProbeNow -> {
                lanUpgradeTimer?.cancel(false)
                lanUpgradeTimer = null
                recordNetwork("lan_upgrade_probe_start", detail = trigger)
                runControlledLanUpgradePreflight(plan.token, activeSession, current)
            }
        }
    }

    private fun runControlledLanUpgradePreflight(
        token: UpgradeProbeToken,
        sourceSession: GatewaySession,
        sourceSocket: WebSocket,
    ) {
        val probe = PhoneRouteProbe { /* Opportunistic upgrade never aborts primary pairing with pin error. */ }
        lanUpgradeSlot.register(probe, token.upgradeGeneration)
        try {
            val submitted = coordPool.submit {
                val outcome = try {
                    executeLanUpgradePreflightBlocking(token, sourceSession, probe)
                } catch (_: Throwable) {
                    LanUpgradeProbeOutcome.Unreachable("exception")
                }
                submit {
                    lanUpgradeSlot.releaseIfOwned(probe, token.upgradeGeneration)
                    val latest = runCatching { secureStore.session() }.getOrNull()
                    val currentNetKey = routeNetworkKey()
                    val decision = roamingCoordinator.evaluateLanUpgradeOutcome(
                        token = token,
                        outcome = outcome,
                        currentPairingGeneration = pairingGeneration,
                        currentNetworkKey = currentNetKey,
                        currentSession = latest,
                        connectedRouteKind = socketSession?.routeKind,
                        sameSourceSocket = socket === sourceSocket && connection == "connected",
                        hasInFlightProtectedWork = hasInFlightProtectedWork(),
                    )
                    when (decision) {
                        is LanUpgradeCommitDecision.IgnoreStale -> {
                            when (outcome) {
                                is LanUpgradeProbeOutcome.PinMismatchSkipped -> recordNetwork("lan_upgrade_skip_pin_mismatch")
                                is LanUpgradeProbeOutcome.AuthRejected,
                                is LanUpgradeProbeOutcome.Unreachable,
                                -> recordNetwork("lan_upgrade_probe_fail", detail = decision.reason)
                                else -> recordNetwork("lan_upgrade_stale_ignored", detail = decision.reason)
                            }
                            val active = socketSession
                            if (shouldRescheduleLanUpgradeAfterIgnoreStale(
                                    socketConnected = socket != null && connection == "connected",
                                    socketOpened = socketOpened,
                                    shouldMaintainSocket = shouldMaintainSocket(),
                                    defaultNetworkBlocked = defaultNetworkBlocked,
                                    hasSecurityBlock = backgroundSecurityError != null,
                                    connectedRouteKind = active?.routeKind,
                                    activeSocketCookie = active?.cookie,
                                    latestSession = latest ?: active,
                                    currentNetworkKey = currentNetKey,
                                    hasScheduledTimer = lanUpgradeTimer != null,
                                    upgradeInFlight = roamingCoordinator.upgradeInFlight,
                                )
                            ) {
                                scheduleLanUpgradeCheck("retry_after_${decision.reason}")
                            }
                        }
                        is LanUpgradeCommitDecision.DeferInFlight -> {
                            recordNetwork("lan_upgrade_deferred_inflight_write")
                            lanUpgradeTimer?.cancel(false)
                            lanUpgradeTimer = scheduleOnActor(decision.delayMs) {
                                lanUpgradeTimer = null
                                scheduleLanUpgradeCheck("post_inflight_write")
                            }
                        }
                        is LanUpgradeCommitDecision.CommitSwitch -> {
                            recordNetwork("lan_upgrade_probe_ok")
                            commitLanUpgradeSwitch(decision.target, token.networkKey)
                        }
                    }
                }
            }
            lanUpgradeSlot.attachTaskIfOwned(probe, token.upgradeGeneration, submitted)
        } catch (_: RejectedExecutionException) {
            lanUpgradeSlot.releaseIfOwned(probe, token.upgradeGeneration)
            roamingCoordinator.invalidateUpgrade()
        }
    }

    private fun executeLanUpgradePreflightBlocking(
        token: UpgradeProbeToken,
        sourceSession: GatewaySession,
        probe: PhoneRouteProbe,
    ): LanUpgradeProbeOutcome {
        val deadlineElapsed = phoneClock.elapsedRealtime() + PhoneRoamingCoordinator.LAN_UPGRADE_TOTAL_BUDGET_MS
        fun remainingBudgetMs(): Long = deadlineElapsed - phoneClock.elapsedRealtime()
        fun isAborted(): Boolean =
            probe.isCancelled() ||
                Thread.currentThread().isInterrupted ||
                pairingGeneration != token.pairingGeneration ||
                roamingCoordinator.upgradeGeneration != token.upgradeGeneration ||
                routeNetworkKey() != token.networkKey

        if (isAborted()) return LanUpgradeProbeOutcome.Cancelled
        var working = sourceSession.copy(identityOrigin = displayedGateway(sourceSession))
        val initialCandidates = lanUpgradeCandidateUrls(working) { sameSubnet(gatewayHost(it)) }
        val routesStale = checkedRoutesAt == null || (phoneClock.elapsedRealtime() - checkedRoutesAt!!) >= 5_000L
        if (initialCandidates.sameSubnetUrls.isEmpty() && routesStale) {
            val refreshBudget = minOf(PhoneRoamingCoordinator.LAN_UPGRADE_ROUTE_REFRESH_BUDGET_MS, remainingBudgetMs())
            if (refreshBudget > 250L && !isAborted()) {
                val refreshed = fetchAddresses(working, budgetMs = refreshBudget, probe = probe)
                if (refreshed.succeeded && refreshed.needsLanPairing != true &&
                    refreshed.session.allowsRoute(RouteKind.LAN)
                ) {
                    working = working.copy(
                        lanUrls = refreshed.session.lanUrls,
                        routePolicy = refreshed.session.routePolicy,
                    )
                }
            }
        }
        if (isAborted()) return LanUpgradeProbeOutcome.Cancelled
        runCatching { secureStore.session() }.getOrNull()?.takeIf { it.cookie == working.cookie }?.let { latest ->
            working = working.copy(
                lanUrls = (latest.lanUrls + working.lanUrls).distinct().take(12),
                routeMode = latest.routeMode,
                routePolicy = latest.routePolicy ?: working.routePolicy,
            )
        }
        if (!isLanUpgradeDesired(working, working.routeKind, token.networkKey)) {
            return LanUpgradeProbeOutcome.Cancelled
        }
        val candidates = lanUpgradeCandidateUrls(working) { sameSubnet(gatewayHost(it)) }

        var sawPinMismatch = false
        var sawAuthRejected = false
        var attempts = 0
        val triedUrls = LinkedHashSet<String>()
        fun probeUrl(url: String, requestedBudgetMs: Long): GatewaySession? {
            if (isAborted() || attempts >= PhoneRoamingCoordinator.LAN_UPGRADE_MAX_CANDIDATES) return null
            if (!triedUrls.add(url)) return null
            val remaining = remainingBudgetMs()
            if (remaining <= 150L) return null
            attempts++
            val budgetMs = minOf(requestedBudgetMs, remaining)
            val candidate = working.copy(
                lanRoute = url,
                relayRoute = null,
                lanUrls = (listOf(url) + working.lanUrls).distinct().take(12),
            )
            return try {
                val ok = isAuthenticated(candidate, budget = budgetMs, probe = probe)
                if (ok) candidate else {
                    sawAuthRejected = true
                    null
                }
            } catch (error: Throwable) {
                if (phonePinMismatch(error)) sawPinMismatch = true
                null
            }
        }

        for (url in candidates.sameSubnetUrls) {
            if (isAborted() || attempts >= PhoneRoamingCoordinator.LAN_UPGRADE_MAX_CANDIDATES || remainingBudgetMs() <= 150L) break
            probeUrl(url, PhoneRoamingCoordinator.LAN_UPGRADE_PROBE_BUDGET_MS)?.let {
                return LanUpgradeProbeOutcome.Authenticated(it)
            }
        }
        val fp = working.fingerprint
        if (fp != null && !isAborted() &&
            attempts < PhoneRoamingCoordinator.LAN_UPGRADE_MAX_CANDIDATES &&
            remainingBudgetMs() > 350L
        ) {
            val mdnsTimeout = minOf(1_500L, remainingBudgetMs() - 150L)
            val discovered = discoverLanUrlsForNetwork(token.networkKey, fp, avoid = null, timeoutMs = mdnsTimeout)
                .filterNot { it in triedUrls }
            for (url in discovered) {
                if (isAborted() || attempts >= PhoneRoamingCoordinator.LAN_UPGRADE_MAX_CANDIDATES || remainingBudgetMs() <= 150L) break
                probeUrl(url, PhoneRoamingCoordinator.LAN_UPGRADE_PROBE_BUDGET_MS)?.let {
                    return LanUpgradeProbeOutcome.Authenticated(it)
                }
            }
        }
        for (url in candidates.routedFallbackUrls) {
            if (isAborted() || attempts >= PhoneRoamingCoordinator.LAN_UPGRADE_MAX_CANDIDATES || remainingBudgetMs() <= 150L) break
            probeUrl(url, PhoneRoamingCoordinator.LAN_UPGRADE_ROUTED_BUDGET_MS)?.let {
                return LanUpgradeProbeOutcome.Authenticated(it)
            }
        }
        return when {
            isAborted() -> LanUpgradeProbeOutcome.Cancelled
            sawPinMismatch -> LanUpgradeProbeOutcome.PinMismatchSkipped
            sawAuthRejected -> LanUpgradeProbeOutcome.AuthRejected("auth_rejected")
            else -> LanUpgradeProbeOutcome.Unreachable("unreachable")
        }
    }

    private fun commitLanUpgradeSwitch(verifiedLan: GatewaySession, networkKey: String) {
        val latest = runCatching { secureStore.session() }.getOrNull() ?: return
        val upgraded = revalidateStandbyCandidate(latest, verifiedLan, networkKey) ?: return
        secureStore.saveSession(upgraded)
        routeMemory.remember(networkKey, phoneRouteKey(upgraded))
        watchGate.park()
        reconnectCause = "lan_upgrade"
        recordNetwork("lan_upgrade_switch")
        stopSocket("lan_upgrade")
        var managedSwitch = false
        if (shouldMaintainSocket() && !defaultNetworkBlocked) {
            val attempt = attemptBinder.captureAttempt()
            startSocket(upgraded, directFallback = true, attempt = attempt)
            managedSwitch = true
        }
        emitConnectionState(state(upgraded))
        emitRouteChanged(
            JSObject()
                .put("interrupted", false)
                .put("reason", "lan_upgrade")
                .put("reselect", !managedSwitch)
                .put("managedSwitch", managedSwitch)
                .put("connectionVersion", connectionVersion),
        )
    }

    // --- Single WebSocket Ownership ---

    private fun startSocket(
        session: GatewaySession,
        attemptStarted: Long = phoneClock.elapsedRealtime(),
        directFallback: Boolean = false,
        attempt: PhoneAttemptBinder.BoundAttempt = attemptBinder.captureAttempt(),
    ) {
        BackgroundMonitor.session(appContext, session.origin)
        socketSession = session
        socketOpened = false
        val boundAttempt = attempt
        activeSocketAttempt = boundAttempt
        socket = phoneNetwork.forRoute(session).newWebSocket(
            gatewayRequest(session, "ws").build(),
            object : WebSocketListener() {
                override fun onOpen(webSocket: WebSocket, response: Response) {
                    submit {
                        if (socket !== webSocket || !boundAttempt.onOpen()) return@submit
                        socketOpened = true
                        clearAccessRefusal()
                        val previousRoute = connectedRoute
                        updateConnection("connected")
                        val route = routeName(session)
                        val routeKind = routeKindWire(session)
                        connectedRoute = route
                        connectedRouteKind = routeKind
                        heartbeat.reset()
                        val now = phoneClock.elapsedRealtime()
                        lastSocketFrameAt = now
                        maxProbeLagMs = 0L
                        if (!uiForeground) heartbeat.backgroundEntered(now)
                        armProbeTimer()
                        lastPingSentAt = null
                        lastPingSocket = null
                        routeMemory.remember(routeNetworkKey(), phoneRouteKey(session))
                        if (!uiForeground && backgroundActive()) {
                            activateBackgroundWatcher()
                        }
                        if (routeKind != "lan" && (previousRoute != route || lanEligibleAt == Long.MAX_VALUE)) {
                            lanEligibleAt = now + TimeUnit.MINUTES.toMillis(1)
                        }
                        if (previousRoute != null && previousRoute != route) {
                            recordNetwork("route_switch $previousRoute $route")
                        }
                        recordLink("up", route, reconnectCause, disconnectedAt?.let { now - it }, routeKind)
                        reconnectCause = "recovered"
                        failedRoute = null
                        connectedAt = now
                        disconnectedAt = null
                        recordNetwork("socket_ok " + routeName(session), now - attemptStarted)
                        emitConnectionState()
                        if (checkedRoutesAt == null || now - checkedRoutesAt!! >= 45_000L) {
                            scheduleAddressRefresh(session)
                        }
                        if (routeKind != "lan" && routeNetworkKey() != CELLULAR_NETWORK_KEY) {
                            scheduleLanUpgradeCheck("connected_remote_on_wifi")
                        }
                    }
                }

                override fun onMessage(webSocket: WebSocket, text: String) {
                    if (!phoneFrameWithinLimit(text)) {
                        recordNetwork("frame_too_large")
                        webSocket.close(1009, "Frame exceeds phone limit")
                        endSocket(webSocket, session, false, "frame_too_large", attempt = boundAttempt)
                        return
                    }
                    submit {
                        if (socket !== webSocket) return@submit
                        val message = runCatching { JSONObject(text) }.getOrNull() ?: return@submit
                        observeSocketFrame(webSocket)
                        val type = message.optString("type")
                        if ((type == "rpc.error" || type == "server.request.failed") && phoneReadOnlyRefusal(message)) {
                            reportAccessRefusal("readonly")
                        }
                        if (type == "pong") {
                            recordNetwork("heartbeat_ok " + routeName(session))
                            return@submit
                        }
                        when (routeDirectButlerSocketFrame(message, uiForeground)) {
                            DirectButlerFrameDisposition.FORWARD_FOREGROUND_ONLY -> {
                                emitChatFrame(stripJournalCursor(message))
                                return@submit
                            }
                            DirectButlerFrameDisposition.DISPATCH_WATCH_AND_FORWARD_FOREGROUND -> {
                                BackgroundMonitor.readButlerWatchFrame(appContext, message)
                                emitChatFrame(stripJournalCursor(message))
                                return@submit
                            }
                            DirectButlerFrameDisposition.DISPATCH_WATCH_BACKGROUND_ONLY -> {
                                BackgroundMonitor.readButlerWatchFrame(appContext, message)
                                return@submit
                            }
                            DirectButlerFrameDisposition.DROP -> return@submit
                            DirectButlerFrameDisposition.NOT_APPLICABLE -> Unit
                        }
                        when (
                            routeGatedSocketFrame(
                                watchGate = watchGate,
                                message = message,
                                uiForeground = uiForeground,
                                onBackgroundParkedFrame = { parkedMessage ->
                                    if (backgroundServiceActive && backgroundWatcherActive) {
                                        handleBackgroundFrame(webSocket, parkedMessage)
                                    } else if (BackgroundMonitor.enabled(appContext)) {
                                        BackgroundMonitor.readFrame(appContext, parkedMessage)
                                    }
                                },
                            )
                        ) {
                            GatedFrameDisposition.DROP -> return@submit
                            GatedFrameDisposition.FORWARD_RECEIPT_WITHOUT_CURSOR -> {
                                emitChatFrame(stripJournalCursor(message))
                                return@submit
                            }
                            GatedFrameDisposition.FORWARD_FULL -> Unit
                        }
                        if (notificationLookup.receive(appContext, message)) {
                            if (BackgroundMonitor.enabled(appContext) && BackgroundMonitor.hasPermission(appContext)) {
                                notificationLookup.request(webSocket)
                            }
                            return@submit
                        }
                        val provider = message.optString("provider")
                        if ((provider.isNotEmpty() && provider != "codex") || message.optString("method").startsWith("provider/")) {
                            if (provider == "claude") BackgroundMonitor.readFrame(appContext, message)
                            emitChatFrame(text)
                            return@submit
                        }
                        if (type != "server.request.snapshot" || !BackgroundMonitor.connected) {
                            if (BackgroundMonitor.readFrame(appContext, message) &&
                                BackgroundMonitor.enabled(appContext) && BackgroundMonitor.hasPermission(appContext)
                            ) {
                                notificationLookup.request(webSocket)
                            }
                        }
                        emitChatFrame(text)
                    }
                }

                override fun onClosing(webSocket: WebSocket, code: Int, reason: String) {
                    webSocket.close(1000, null)
                    val category = when {
                        code == 1008 -> "auth"
                        code == 1013 && reason == "Device paused" -> "device_paused"
                        else -> "closed"
                    }
                    endSocket(webSocket, session, code == 1008, category, directFallback, boundAttempt)
                }

                override fun onFailure(webSocket: WebSocket, error: Throwable, response: Response?) {
                    if (socket === webSocket) recordNetwork("socket_fail " + routeName(session) + " " + failureReason(error))
                    endSocket(webSocket, session, response?.code == 401, failureReason(error), directFallback, boundAttempt)
                }
            },
        )
        updateConnection("connecting")
    }

    private fun endSocket(
        openSocket: WebSocket,
        session: GatewaySession,
        unauthorized: Boolean,
        reason: String,
        directFallback: Boolean = false,
        attempt: PhoneAttemptBinder.BoundAttempt? = null,
    ) {
        submit {
            if (socket !== openSocket) return@submit
            if (reason == "frame_too_large") {
                bgEpoch = null
                bgSequence = 0L
            }
            // A late frame, wake-up or network restriction can race a queued expiry.
            if (reason == "heartbeat" && (!heartbeat.isConfirming() || defaultNetworkBlocked)) return@submit
            val wasOpened = socketOpened
            val fallbackDirect = directFallback && !wasOpened && !unauthorized && reason != "pin"
            reconnectCause = if (unauthorized) "auth" else reason
            reconnectCoordinator.setBackgroundActive(backgroundActive())
            val decision = attempt?.onSocketClosed(
                unauthorizedHttp = unauthorized,
                closeReason = reason,
                socketWasOpened = wasOpened,
            ) ?: PhoneReconnectDecision.IgnoreStale
            if (decision is PhoneReconnectDecision.IgnoreStale) return@submit
            // One established socket going away in the background is not a failed
            // connection attempt. The same pinned route gets a single direct retry.
            val markFailed = (decision as? PhoneReconnectDecision.RetryAfter)?.markFailedRoute ?: false
            if (fallbackDirect || markFailed) {
                failedRoute = session
            }
            if (roamingCoordinator.onSocketDisconnected(session.routeKind, routeNetworkKey(), reason)) {
                recordNetwork("lan_upgrade_flap_backoff")
            }
            stopSocket(reason)
            if (reason == "device_paused") reportAccessRefusal("paused")
            if (decision is PhoneReconnectDecision.ClearUnauthorizedSession) {
                if (secureStore.session()?.cookie == session.cookie) {
                    secureStore.clearSession()
                    routeMemory.clear()
                }
                BackgroundMonitor.session(appContext, null)
                emitConnectionState(state(null))
                return@submit
            }
            if (fallbackDirect && !defaultNetworkBlocked && shouldMaintainSocket()) {
                recordNetwork("route_direct_fallback " + routeName(session) + " " + reason)
                connectGatewayWithAttemptAsync(force = false) { _, error, retryAttempt ->
                    if (error != null) handleBackgroundConnectError(error, retryAttempt)
                    if (socket == null) emitConnectionState()
                }
                return@submit
            }
            when (decision) {
                is PhoneReconnectDecision.BlockSecurity -> {
                    backgroundSecurityError = GatewayError(decision.kind, decision.message)
                    if (decision.blockBackgroundUntilForeground) {
                        BackgroundMonitor.blockUntilForeground(appContext, decision.kind)
                        BackgroundMonitor.reevaluate(appContext)
                    }
                }
                is PhoneReconnectDecision.RetryAfter -> {
                    scheduleBackgroundConnect(decision.delayMs)
                }
                is PhoneReconnectDecision.HoldNoAvailableRoute,
                PhoneReconnectDecision.ClearUnauthorizedSession,
                PhoneReconnectDecision.IgnoreStale,
                PhoneReconnectDecision.NoAction,
                -> Unit
            }
            emitConnectionState()
            if (reason == "frame_too_large") {
                emitRouteChanged(
                    JSObject()
                        .put("interrupted", true)
                        .put("reason", "FRAME_TOO_LARGE")
                        .put("reselect", true)
                        .put("managedSwitch", false)
                        .put("connectionVersion", connectionVersion),
                )
            }
        }
    }

    private fun stopSocket(reason: String = "route_switch") {
        if (socket != null && reason == "manual_reconnect") {
            recordNetwork("socket_stop ${connectedRoute ?: "unknown"} $reason")
        }
        if (socket != null && connection == "connected") {
            recordDisconnection(reason, phoneClock.elapsedRealtime())
        }
        deactivateBackgroundWatcher()
        notificationLookup.clear()
        cancelResume()
        cancelRouteVerifyAndStandby()
        if (reason != "lan_upgrade") cancelLanUpgrade()
        cancelProbeTimer()
        heartbeat.reset()
        socket?.cancel()
        socket = null
        socketSession = null
        socketOpened = false
        activeSocketAttempt = null
        attemptBinder.invalidate()
        lastPingSentAt = null
        lastPingSocket = null
        watchGate.clear()
        lastSocketFrameAt = null
        updateConnection("offline")
    }

    private fun updateConnection(phase: String) {
        connection = phase
        connectionVersion++
        updateLinkIndicator()
    }

    private fun recordDisconnection(reason: String, at: Long) {
        if (disconnectedAt != null) return
        recordLink("down", connectedRoute ?: "", reason, connectedAt?.let { (at - it).coerceAtLeast(0) }, connectedRouteKind)
        connectedAt = null
        disconnectedAt = at
        maxProbeLagMs = 0
    }

    // --- Unified Background Watcher (Runs on the SAME Single WebSocket) ---

    private fun activateBackgroundWatcher() {
        val current = socket ?: return
        if (connection != "connected" || uiForeground || !backgroundActive()) return
        if (backgroundWatcherActive) return
        backgroundWatcherActive = true
        watchGate.park()
        bgSynced = false
        bgApprovalSnapshot = null
        bgStatusChecks.clear()
        refreshBgWatched()
        sendBgWatch(current, resume = true)
        if (BackgroundMonitor.enabled(appContext)) readClaudeTasksAsync()
        scheduleClaudeRefresh()
    }

    private fun deactivateBackgroundWatcher() {
        backgroundWatcherActive = false
        bgSynced = false
        bgApprovalSnapshot = null
        bgStatusChecks.clear()
        bgRecheckTask?.cancel(false)
        bgRecheckTask = null
        bgClaudeRefreshTask?.cancel(false)
        bgClaudeRefreshTask = null
        BackgroundMonitor.connection(false)
    }

    private fun handleBackgroundFrame(current: WebSocket, message: JSONObject) {
        if (!BackgroundMonitor.isCurrentOrigin(socketSession?.origin)) return
        if (notificationLookup.receive(appContext, message)) {
            notificationLookup.request(current)
            updateBackgroundWatch()
            return
        }
        val type = message.optString("type")
        val eventEpoch = message.optString("epoch").takeIf { it.isNotBlank() }
        if (eventEpoch != null && eventEpoch != bgEpoch) {
            if (bgSynced) {
                bgSynced = false
                bgStatusChecks.clear()
                BackgroundMonitor.connection(false)
                sendBgWatch(current, resume = true)
            }
            bgEpoch = eventEpoch
            bgSequence = 0
        }
        bgSequence = maxOf(bgSequence, message.optLong("sequence", 0))
        when (type) {
            "server.request.snapshot" -> {
                if (bgSynced) deliverBackgroundFrame(current, message) else bgApprovalSnapshot = message
            }
            "server.request", "server.request.resolved" -> {
                if (bgSynced) deliverBackgroundFrame(current, message)
            }
            "sync.ready" -> {
                bgSynced = true
                BackgroundMonitor.connection(true)
                BackgroundMonitor.readFrame(appContext, message)
                bgApprovalSnapshot?.let { deliverBackgroundFrame(current, it) }
                bgApprovalSnapshot = null
                bgReconcile = !message.optBoolean("resumed")
                readActiveStatus(current)
                updateBackgroundWatch()
            }
            "bridge.status" -> if (bgSynced && bgReconcile && message.optString("status") == "ready") {
                readActiveStatus(current)
            }
            "rpc.result", "rpc.error" -> {
                val check = bgStatusChecks.remove(message.optString("id")) ?: return
                handleWorkRead(current, check, message.optJSONObject("result"))
            }
            "event" -> {
                if (deliverBackgroundFrame(current, message)) updateBackgroundWatch()
            }
        }
    }

    private fun deliverBackgroundFrame(current: WebSocket, message: JSONObject): Boolean {
        if (!BackgroundMonitor.readFrame(appContext, message)) return false
        notificationLookup.request(current)
        return true
    }

    private fun refreshBgWatched(): Boolean {
        val next = LinkedHashSet(BackgroundMonitor.threadIds())
        if (next == bgWatched) return false
        bgWatched = next
        return true
    }

    private fun sendBgWatch(current: WebSocket, resume: Boolean) {
        val message = JSONObject()
            .put("type", if (resume) "sync.resume" else "thread.watch")
            .put("threadId", JSONObject.NULL)
            .put("additionalThreadIds", JSONArray(bgWatched.toList()))
            .put("background", true)
        if (resume) {
            message.put("epoch", bgEpoch ?: JSONObject.NULL).put("after", bgSequence)
            watchGate.send(background = true) { current.send(message.toString()) }
        } else {
            current.send(message.toString())
        }
    }

    private fun updateBackgroundWatch() {
        if (uiForeground || !backgroundActive() || !backgroundWatcherActive) return
        val current = socket ?: return
        val previous = bgWatched
        if (bgSynced && refreshBgWatched()) {
            sendBgWatch(current, resume = false)
            for (id in (bgWatched - previous).intersect(BackgroundMonitor.activeThreads())) {
                readWork(current, WorkRead(id, turns = true))
            }
        }
        if (bgSynced && BackgroundMonitor.settlingThreads().isNotEmpty() && bgRecheckTask == null) {
            bgRecheckTask = scheduleOnActor(RECHECK_DELAY_MS) {
                bgRecheckTask = null
                val sock = socket
                if (!uiForeground && backgroundWatcherActive && sock != null && bgSynced) {
                    for (id in BackgroundMonitor.settlingThreads()) {
                        readWork(sock, WorkRead(id, turns = true))
                    }
                }
                updateBackgroundWatch()
            }
        }
    }

    private fun readActiveStatus(current: WebSocket) {
        for (thread in BackgroundMonitor.activeThreads().intersect(bgWatched)) {
            readWork(current, WorkRead(thread, turns = true))
        }
    }

    private fun readWork(current: WebSocket, check: WorkRead) {
        val now = SystemClock.elapsedRealtime()
        if (bgStatusChecks.values.any { it.thread == check.thread && now - it.issued < 16_000 }) return
        val id = "background-status-" + UUID.randomUUID()
        val params = JSONObject().put("threadId", check.thread)
        val method = if (check.turns) {
            params.put("limit", 20).put("itemsView", "notLoaded")
            "thread/turns/list"
        } else {
            params.put("includeTurns", false)
            "thread/read"
        }
        val message = JSONObject().put("type", "rpc").put("id", id).put("method", method).put("params", params)
        bgStatusChecks.entries.removeAll { it.value.thread == check.thread }
        val revision = BackgroundMonitor.revision()
        if (current.send(message.toString())) bgStatusChecks[id] = check.copy(revision = revision, issued = now)
    }

    private fun handleWorkRead(current: WebSocket, check: WorkRead, result: JSONObject?) {
        if (check.turns) {
            val turns = result?.optJSONArray("data")
            if (turns == null || turns.length() == 0) {
                readWork(current, check.copy(turns = false))
            } else {
                BackgroundMonitor.readTurns(appContext, check.thread, turns, check.revision)
            }
        } else {
            val thread = result?.optJSONObject("thread") ?: return
            if (thread.optString("id") == check.thread) {
                BackgroundMonitor.readStatus(appContext, check.thread, thread.optJSONObject("status"), check.revision)
            }
        }
    }

    private fun scheduleClaudeRefresh() {
        if (bgClaudeRefreshTask != null) return
        bgClaudeRefreshTask = scheduleOnActor(CLAUDE_REFRESH_MS) {
            bgClaudeRefreshTask = null
            if (!uiForeground && backgroundActive() && backgroundWatcherActive) {
                if (BackgroundMonitor.enabled(appContext)) readClaudeTasksAsync()
                scheduleClaudeRefresh()
            }
        }
    }

    /** Non-blocking read-only Claude task reconciliation on the shared root OkHttpClient. */
    private fun readClaudeTasksAsync() {
        val session = socketSession ?: return
        val ids = BackgroundMonitor.claudeTargets().take(100)
        if (claudeReading || ids.isEmpty() || uiForeground || !backgroundActive()) return
        val transport = runCatching { phoneNetwork.forRoute(session, readOnly = true) }.getOrNull() ?: return
        claudeReading = true
        val readGen = ++claudeReadGeneration
        val generation = pairingGeneration
        val unavailable = mutableListOf<String>()
        val snapshots = mutableListOf<JSONObject>()

        fun finish() = submit {
            if (claudeReadGeneration == readGen) claudeReading = false
            if (!uiForeground && backgroundActive() && pairingGeneration == generation &&
                socketSession == session && BackgroundMonitor.isCurrentOrigin(session.origin)
            ) {
                BackgroundMonitor.removeClaudeTargets(appContext, unavailable)
                snapshots.forEach { BackgroundMonitor.readClaudePayload(appContext, it) }
                updateBackgroundWatch()
            }
        }

        fun fetchNext(index: Int) {
            if (index >= ids.size || uiForeground || !backgroundActive() || pairingGeneration != generation) {
                finish()
                return
            }
            val id = ids[index]
            val request = runCatching {
                ClaudeRequest(
                    ClaudeAction.HISTORY,
                    JSONObject().put("gateway", displayedGateway(session)).put("conversationId", id).put("limit", 1),
                )
            }.getOrNull()
            val httpRequest = request?.let { runCatching { it.request(session) }.getOrNull() }
            if (request == null || httpRequest == null) {
                fetchNext(index + 1)
                return
            }
            transport.newCall(httpRequest).enqueue(object : Callback {
                override fun onFailure(call: Call, e: IOException) {
                    fetchNext(index + 1)
                }

                override fun onResponse(call: Call, response: Response) {
                    try {
                        response.use {
                            if (it.code == 403 || it.code == 404) unavailable.add(id)
                            if (it.isSuccessful) {
                                val source = it.body?.source()
                                if (source != null && !source.request(4L * 1024 * 1024 + 1)) {
                                    runCatching { JSONObject(source.readUtf8()).takeIf(request::validates) }
                                        .getOrNull()?.let(snapshots::add)
                                }
                            }
                        }
                    } catch (_: Throwable) {
                        // Body read errors mid-stream must never strand claudeReading = true.
                    } finally {
                        fetchNext(index + 1)
                    }
                }
            })
        }

        fetchNext(0)
    }

    // --- Session & Helpers ---

    private fun clearExpiredSessionAsync(expiredCookie: String) {
        submit {
            if (secureStore.session()?.cookie == expiredCookie) {
                forgetSession()
                emitConnectionState(state(null))
            }
        }
    }

    private fun forgetSession(forgetPairing: Boolean = false) {
        clearAccessRefusal()
        backgroundSecurityError = null
        watchGate.resetPairing()
        recoveryCoalescer.reset()
        cancelConnectInFlight()
        bgEpoch = null
        bgSequence = 0L
        bgWatched.clear()
        stopSocket()
        pairingGeneration++
        reconnectCoordinator.resetForNewPairing()
        roamingCoordinator.resetForPairingChange()
        routeMemory.clear()
        secureStore.clearSession(forgetPairing)
        synchronized(diagnosticsLock) { diagnostics.edit().clear().apply() }
        mediaTransferRecorder.clear()
        NotificationTargets.consume()
        appContext.getSystemService(NotificationManager::class.java).cancelAll()
        connectedRoute = null
        connectedRouteKind = null
        checkedRoutesAt = null
        discoveredLanCache = null
        lastHttpSuccessAt = 0L
        needsLanPairing = false
        BackgroundMonitor.session(appContext, null)
    }

    private fun state(session: GatewaySession?): JSObject = JSObject().apply {
        if (watchGate.needsForegroundSync) put("resumeSyncNeeded", true)
        put("phase", if (session == null) "unpaired" else connection)
        put("connectionVersion", connectionVersion)
        if (session != null) {
            put("name", session.name)
            put("origin", displayedGateway(session))
            put("routeMode", session.routeMode.wire)
            accessNotice?.let { put("accessNotice", it) }
            session.routePolicy?.let { put("routePolicy", it.json()) }
            val links = (listOfNotNull(session.origin, session.tailnetOrigin, session.lanRoute) + session.lanUrls).distinct()
            put("linkOrigins", JSONArray(links))
            put("route", connectedRoute ?: routeName(session))
            put("routeKind", connectedRouteKind ?: routeKindWire(session))
            put("hasRelays", session.relays.isNotEmpty())
            put("quarantinedRelayCount", session.quarantinedRelays.size)
            val usableCandidates = runCatching { phoneCandidates(session) }.getOrDefault(emptyList())
            val noAvailableRoutes = usableCandidates.isEmpty()
            put("noAvailableRoutes", noAvailableRoutes)
            put("needsLanPairing", needsLanPairing)
            if (connection != "connected") {
                val phoneIps = runCatching {
                    localLinks(lanOnly = true).mapNotNull { it.address.hostAddress }.filter(::isPrivateIp).distinct()
                }.getOrDefault(emptyList())
                val hasMatchingLan = session.lanUrls.any { sameSubnet(gatewayHost(it)) }
                val hasUsableRelay = session.relays.isNotEmpty() && session.allowsRoute(RouteKind.RELAY)
                if (phoneIps.isNotEmpty() && !hasMatchingLan && session.allowsRoute(RouteKind.LAN)) {
                    put("lanMismatch", true)
                    put("phoneIp", phoneIps.first())
                    put("savedLanHosts", JSONArray(session.lanUrls.map(::gatewayHost).filter { it.isNotEmpty() }.distinct()))
                } else if (phoneIps.isEmpty() && !hasUsableRelay && session.allowsRoute(RouteKind.TAILSCALE)) {
                    val active = connectivity.activeNetwork?.let(connectivity::getNetworkCapabilities)
                    val cellular = active?.hasTransport(NetworkCapabilities.TRANSPORT_CELLULAR) == true ||
                        knownNetworks.any { network ->
                            connectivity.getNetworkCapabilities(network)?.hasTransport(NetworkCapabilities.TRANSPORT_CELLULAR) == true
                        }
                    if (cellular) {
                        val hasTailnet = session.tailnetOrigin != null ||
                            (session.origin != RELAY_SYNTHETIC_ORIGIN && !isPrivateIp(gatewayHost(session.origin)))
                        put("cellularStatus", when {
                            !hasTailnet -> "no-route"
                            active?.hasTransport(NetworkCapabilities.TRANSPORT_VPN) == true -> "vpn"
                            else -> "no-vpn"
                        })
                    }
                }
            }
        }
    }

    private fun emitConnectionState(payload: JSObject = state(runCatching { secureStore.session() }.getOrNull())) {
        foregroundBridge?.onConnectionState(payload)
    }

    private fun emitRouteChanged(payload: JSObject) {
        foregroundBridge?.onRouteChanged(payload)
    }

    private fun emitChatFrame(frame: String) {
        foregroundBridge?.onChatFrame(frame)
    }

    private fun invalidPairing() = GatewayError("INVALID_QR", "请扫描电脑管理页上的 AgentRelay 配对二维码。")

    private fun sessionCookie(response: Response): String {
        val cookies = Cookie.parseAll(response.request.url, response.headers)
        val value = cookies.singleOrNull {
            it.name == "codex_remote_session" && it.secure && response.request.url.isHttps &&
                it.httpOnly && it.hostOnly && it.path == "/" && it.expiresAt > System.currentTimeMillis()
        } ?: throw GatewayError("COOKIE_MISSING", "网关没有返回可用的会话，请检查电脑端版本。")
        return value.name + "=" + value.value
    }

    private fun resolveSessionCall(call: PluginCall, session: GatewaySession?, error: Throwable?) {
        if (error != null) rejectGatewayError(call, error)
        else call.resolve(state(session))
    }

    private fun rejectGatewayError(call: PluginCall, failure: Throwable) {
        when (failure) {
            is GatewayError -> call.reject(failure.message, failure.kind)
            is PairingUpgradeRequired -> call.reject(failure.message, "PAIRING_UPGRADE_REQUIRED")
            is IOException -> when {
                phonePinMismatch(failure) ->
                    call.reject("电脑证书指纹不符，请核对后重新扫码。", "LAN_PIN_MISMATCH")
                relayAuthUnauthorized(failure) ->
                    call.reject("自建中继暂未授权此设备（可能已被电脑暂停或移除），恢复权限后将自动重连。", "RELAY_AUTH_FAILED")
                else -> call.reject("连接正在恢复。", "OFFLINE")
            }
            else -> call.reject("无法恢复本机配对，请清除配对后重新扫码。", "LOCAL_STATE")
        }
    }

    private fun submitOrReject(call: PluginCall, task: () -> Unit) {
        if (!submit(task)) call.reject("连接已关闭。", "OFFLINE")
    }

    private fun submit(task: () -> Unit): Boolean {
        return try {
            actor.execute {
                runCatching(task).onFailure {
                    Log.w("AgentRelayNetwork", "Connection callback failed: " + it.javaClass.simpleName)
                }
            }
            true
        } catch (_: RejectedExecutionException) {
            false
        }
    }

    private fun scheduleOnActor(delayMs: Long, task: () -> Unit): ScheduledFuture<*>? {
        if (scheduler.isShutdown) return null
        return try {
            scheduler.schedule({ submit(task) }, delayMs, TimeUnit.MILLISECONDS)
        } catch (_: RejectedExecutionException) {
            null
        }
    }

    companion object {
        @Volatile private var instance: GatewayConnectionEngine? = null

        fun get(context: Context): GatewayConnectionEngine =
            instance ?: synchronized(this) {
                instance ?: GatewayConnectionEngine(context.applicationContext).also { instance = it }
            }

        internal val chatMethods = setOf(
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
        )

        internal val claudeTextMethods = setOf(
            "provider/claude/create",
            "provider/claude/send",
            "provider/claude/respond",
        )

        private const val TAILNET_PING_MS = 12_000L
        private const val ROUTE_VERIFY_TIMEOUT_MS = TAILNET_PING_MS
        private const val PING_DEDUP_MS = 1_000L
        private const val STALE_POOL_MS = 15_000L
        private const val CLAUDE_REFRESH_MS = 60_000L
        private const val RECHECK_DELAY_MS = 5_000L
        private const val ASYNC_RECOVERY_TIMEOUT_MS = 45_000L
    }
}

internal class GatewayError(val kind: String, message: String, cause: Throwable? = null) : Exception(message, cause)

internal fun phoneRouteDisplayName(session: GatewaySession): String = when (session.routeKind) {
    RouteKind.LAN -> "lan"
    RouteKind.TAILSCALE -> "tailscale"
    RouteKind.RELAY -> "自建中继"
}

internal fun phoneRouteKindWire(session: GatewaySession): String = when (session.routeKind) {
    RouteKind.LAN -> "lan"
    RouteKind.TAILSCALE -> "tailscale"
    RouteKind.RELAY -> "relay"
}

internal fun applyRedeemedRelays(
    route: GatewaySession,
    bodyText: String,
    allowLoopback: Boolean = false,
): GatewaySession {
    val payload = runCatching { JSONObject(bodyText) }.getOrNull()
    val rawRelays = payload?.optJSONArray("relays")
    if (rawRelays == null) {
        val cleaned = route.relays.map { it.copy(pairId = null, pairSecret = null) }
        val cleanedRoute = route.relayRoute?.let { cur -> cleaned.firstOrNull { it.id == cur.id } }
        return route.copy(relays = cleaned, relayRoute = cleanedRoute)
    }
    require(rawRelays.length() <= MAX_RELAYS)
    val seen = mutableSetOf<String>()
    val upgradedRelays = (0 until rawRelays.length()).map { index ->
        val endpoint = RelayEndpoint.fromJson(rawRelays.getJSONObject(index), allowLoopback = allowLoopback)
        require(seen.add(endpoint.id)) { "Duplicate relay id" }
        endpoint.copy(pairId = null, pairSecret = null)
    }
    val upgradedRoute = route.relayRoute?.let { current ->
        upgradedRelays.firstOrNull { it.id == current.id }
    }
    return route.copy(relays = upgradedRelays, relayRoute = upgradedRoute)
}

internal const val MAX_CHAT_FRAME_CHARS = 65_536
internal const val MAX_CLAUDE_TEXT_CHARS = 98_304
internal const val MAX_CLAUDE_TEXT_BYTES = 131_072

internal fun validateChatFrame(raw: String): JSONObject {
    if (raw.length !in 2..MAX_IMAGE_FRAME) {
        throw GatewayError("INVALID_FRAME", "消息过大，请减少图片或文字。")
    }
    val frame = try {
        JSONObject(raw)
    } catch (error: org.json.JSONException) {
        throw GatewayError("INVALID_FRAME", "此操作不是安卓对话功能。", error)
    }
    val type = frame.optString("type")
    val method = frame.optString("method")
    val allowed = when (type) {
        "thread.watch", "sync.resume", "server.request.respond" -> true
        "rpc" -> when (method) {
            "thread/read" -> frame.optJSONObject("params")?.opt("includeTurns") == false
            "getAuthStatus" -> frame.optJSONObject("params")?.let {
                it.opt("includeToken") == false && it.opt("refreshToken") == false
            } == true
            else -> method in GatewayConnectionEngine.chatMethods
        }
        else -> false
    }
    if (!allowed) throw GatewayError("INVALID_FRAME", "此操作不是安卓对话功能。")
    val withinSizeLimit = when {
        type == "rpc" && method in GatewayConnectionEngine.claudeTextMethods ->
            raw.length <= MAX_CLAUDE_TEXT_CHARS && raw.toByteArray(Charsets.UTF_8).size <= MAX_CLAUDE_TEXT_BYTES
        raw.length <= MAX_CHAT_FRAME_CHARS -> true
        else -> raw.toByteArray(Charsets.UTF_8).size <= MAX_IMAGE_FRAME && isBoundedImageMessage(frame)
    }
    if (!withinSizeLimit) {
        throw GatewayError("INVALID_FRAME", "图片或消息过大，请减少图片或文字。")
    }
    return frame
}

internal const val WRITE_STALE_POOL_MS = 12_000L
internal const val RELAY_WRITE_STALE_POOL_MS = 45_000L

internal fun writeStalePoolMs(routeKind: RouteKind): Long =
    if (routeKind == RouteKind.RELAY) RELAY_WRITE_STALE_POOL_MS else WRITE_STALE_POOL_MS

internal fun nextRelayAuthBackgroundBackoff(currentBackoffMs: Long): Long =
    maxOf(5_000L, (currentBackoffMs * 2).coerceAtMost(60_000L))

internal fun shouldEvictStaleWritePool(
    readOnly: Boolean,
    lastHttpSuccessAt: Long,
    now: Long,
    stalePoolMs: Long = WRITE_STALE_POOL_MS,
): Boolean = !readOnly && lastHttpSuccessAt > 0L && now - lastHttpSuccessAt > stalePoolMs

internal fun <T> enqueuePoolGuardedAttempt(
    transport: OkHttpClient,
    pool: ConnectionPool,
    httpRequest: Request,
    readOnly: Boolean,
    evictIfStaleBeforeSend: Boolean = true,
    stalePoolMs: Long = WRITE_STALE_POOL_MS,
    evictPool: () -> Unit = pool::evictAll,
    lastHttpSuccessAt: () -> Long,
    recordHttpSuccessAt: (Long) -> Unit,
    clock: () -> Long,
    onCallStarted: (Call) -> Unit = {},
    onCallFinished: (Call) -> Unit = {},
    onIoFailure: (Call, IOException, Long) -> Unit = { _, _, _ -> },
    consume: (Response) -> T,
    ok: (T) -> Unit,
    fail: (Throwable) -> Unit,
) {
    if (evictIfStaleBeforeSend && shouldEvictStaleWritePool(readOnly, lastHttpSuccessAt(), clock(), stalePoolMs)) {
        evictPool()
    }
    val exchange = PhoneHttpAttempt(transport, httpRequest)
    val call = exchange.call
    val started = clock()
    onCallStarted(call)
    exchange.enqueue(
        onResponse = { response ->
            try {
                val value = response.use(consume)
                recordHttpSuccessAt(clock())
                ok(value)
            } catch (error: Throwable) {
                if (error is IOException) {
                    if (!readOnly) evictPool()
                    onIoFailure(call, error, started)
                } else {
                    recordHttpSuccessAt(clock())
                }
                fail(error)
            } finally {
                onCallFinished(call)
            }
        },
        onFailure = { failure ->
            onCallFinished(call)
            if (!readOnly) evictPool()
            onIoFailure(call, failure, started)
            fail(failure)
        },
    )
}

internal enum class DirectButlerFrameDisposition {
    NOT_APPLICABLE,
    FORWARD_FOREGROUND_ONLY,
    DISPATCH_WATCH_AND_FORWARD_FOREGROUND,
    DISPATCH_WATCH_BACKGROUND_ONLY,
    DROP,
}

internal fun routeDirectButlerSocketFrame(
    message: JSONObject,
    uiForeground: Boolean,
): DirectButlerFrameDisposition = when (message.optString("type")) {
    "butler.progress" -> if (uiForeground) {
        DirectButlerFrameDisposition.FORWARD_FOREGROUND_ONLY
    } else {
        DirectButlerFrameDisposition.DROP
    }
    "butler.watch.event", "butler.watch.snapshot", "butler.watch.muted" -> if (uiForeground) {
        DirectButlerFrameDisposition.DISPATCH_WATCH_AND_FORWARD_FOREGROUND
    } else {
        DirectButlerFrameDisposition.DISPATCH_WATCH_BACKGROUND_ONLY
    }
    else -> DirectButlerFrameDisposition.NOT_APPLICABLE
}

internal enum class GatedFrameDisposition {
    DROP,
    FORWARD_RECEIPT_WITHOUT_CURSOR,
    FORWARD_FULL,
}

internal fun routeGatedSocketFrame(
    watchGate: SyncWatchGate,
    message: JSONObject,
    uiForeground: Boolean,
    onBackgroundParkedFrame: (JSONObject) -> Unit = {},
): GatedFrameDisposition {
    val type = message.optString("type")
    // Fix P2-2: track unsolicited sync.ready following FRAME_TOO_LARGE error.
    if (type == "error" && message.optJSONObject("error")?.optString("code") == "FRAME_TOO_LARGE") {
        watchGate.expectUnsolicitedSyncReady()
    }
    val backgroundAck = type == "sync.ready" && watchGate.backgroundReply()
    val receipt = watchGate.consumeReceipt(message)
    if (!uiForeground) {
        watchGate.park()
        onBackgroundParkedFrame(message)
        // Fix P2-1: never forward ordinary streaming frames to backgrounded WebView; pass in-flight receipts only.
        return if (receipt) GatedFrameDisposition.FORWARD_RECEIPT_WITHOUT_CURSOR else GatedFrameDisposition.DROP
    }
    if (backgroundAck || watchGate.holdJournal()) {
        return if (receipt) GatedFrameDisposition.FORWARD_RECEIPT_WITHOUT_CURSOR else GatedFrameDisposition.DROP
    }
    return GatedFrameDisposition.FORWARD_FULL
}

internal fun stripJournalCursor(message: JSONObject): String {
    message.remove("epoch")
    message.remove("sequence")
    return message.toString()
}

internal enum class LanReturnAction {
    SKIP,
    REFRESH_ROUTES_ONLY,
    PROBE_LAN,
}

internal fun decideLanReturnAction(
    hasLocalLink: Boolean,
    hasSameSubnetSavedLan: Boolean,
    lastRouteRefreshAt: Long?,
    now: Long,
    refreshCooldownMs: Long = 60_000L,
): LanReturnAction {
    if (!hasLocalLink) return LanReturnAction.SKIP
    if (hasSameSubnetSavedLan) return LanReturnAction.PROBE_LAN
    if (lastRouteRefreshAt == null || now - lastRouteRefreshAt >= refreshCooldownMs) {
        return LanReturnAction.REFRESH_ROUTES_ONLY
    }
    return LanReturnAction.SKIP
}

private val manualIpv4HostRegex = Regex("""(0|[1-9]\d{0,2})\.(0|[1-9]\d{0,2})\.(0|[1-9]\d{0,2})\.(0|[1-9]\d{0,2})""")

internal fun normalizeManualLanOrigin(rawIp: String, port: Int = 4547): String? {
    if (port !in 1..65535) return null
    val trimmed = rawIp.trim()
    if (trimmed.isEmpty() || trimmed.length > 128) return null
    val withoutScheme = if (trimmed.startsWith("https://", ignoreCase = true)) {
        val rest = trimmed.substring(8)
        if (rest.endsWith("/")) rest.dropLast(1) else rest
    } else {
        if (trimmed.contains("://") || trimmed.contains('/')) return null
        trimmed
    }
    if (withoutScheme.isEmpty() ||
        withoutScheme.any { it == '/' || it == '?' || it == '#' || it == '@' || it.isWhitespace() }
    ) {
        return null
    }
    val host: String
    val resolvedPort: Int
    val colonIndex = withoutScheme.indexOf(':')
    if (colonIndex >= 0) {
        if (withoutScheme.indexOf(':', colonIndex + 1) >= 0) return null
        host = withoutScheme.substring(0, colonIndex)
        val portStr = withoutScheme.substring(colonIndex + 1)
        if (!portStr.matches(Regex("""[1-9]\d{0,4}"""))) return null
        resolvedPort = portStr.toIntOrNull() ?: return null
        if (resolvedPort !in 1..65535) return null
    } else {
        host = withoutScheme
        resolvedPort = port
    }
    if (!manualIpv4HostRegex.matches(host) || !isPrivateIp(host)) return null
    return "https://$host:$resolvedPort"
}

private val visibleCodexIdRegex = Regex("[A-Za-z0-9_-]{1,180}")

internal fun sanitizeVisibleThreadId(provider: String?, threadId: String?): String? =
    threadId?.takeIf {
        provider == "codex" && it.matches(visibleCodexIdRegex) ||
            provider == "claude" && it.matches(claudeId) ||
            provider == "antigravity" && it.matches(antigravityId)
    }
