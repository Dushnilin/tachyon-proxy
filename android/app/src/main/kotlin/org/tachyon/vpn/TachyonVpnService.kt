package org.tachyon.vpn

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.ServiceInfo
import android.net.ConnectivityManager
import android.net.IpPrefix
import android.net.LinkProperties
import android.net.Network
import android.net.NetworkCapabilities
import android.net.NetworkRequest
import android.net.VpnService
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.ParcelFileDescriptor
import android.os.PowerManager
import android.os.SystemClock
import android.system.OsConstants
import android.util.Log
import app.tachyon.tachyon_proxy.MainActivity
import app.tachyon.tachyon_proxy.R
import org.json.JSONArray
import org.json.JSONObject
import java.io.File
import java.net.Inet6Address
import java.net.InetAddress
import java.net.InetSocketAddress
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicLong

/**
 * VPN-сервис: держит TUN-интерфейс и запускает в нём ядро `tachyon-core`.
 *
 * Поддерживает фоновый режим «Домашний интернет» (авто-пауза маршрутизации
 * при подключении к доверенным Wi-Fi сетям из списка и автоматическое
 * включение туннеля при выходе из домашней сети).
 */
class TachyonVpnService : VpnService() {

    private var protectThread: Thread? = null
    private var statsThread: Thread? = null
    @Volatile
    private var wifiWatchThread: Thread? = null
    private val wifiCheckQueued = AtomicBoolean(false)

    /** Дескриптор TUN и его дубликат, переданный в ядро: оба должны закрываться в [closeTun]. */
    private val tunLock = Any()
    @Volatile
    private var tunDescriptor: ParcelFileDescriptor? = null
    @Volatile
    private var coreTunDescriptor: ParcelFileDescriptor? = null

    /** Конфигурация текущего запуска: нужна для перезапуска ядра и возврата из авто-паузы Wi-Fi. */
    private var currentConfig: String? = null
    private var currentServerName: String = ""
    private var currentAllowedPackages: List<String> = emptyList()
    private var currentDisallowedPackages: List<String> = emptyList()
    private var currentMtu: Int = MTU
    private var currentProxyOnly: Boolean = false
    private var currentTunnelMode: String = MODE_VPN
    private var currentBypassLan: Boolean = true
    private var currentRootDnsHijack: Boolean = true
    private var currentRootUdpProxy: Boolean = true
    private var currentRootFallback: Boolean = true

    /** Нативный root-помощник (eBPF / TPROXY + SOCKS5-мост). */
    private val rootDataplane = RootDataplaneController()
    @Volatile
    private var lastActiveRootMode: String = ""
    @Volatile
    private var lastBypassDynamicSig: String = ""
    @Volatile
    private var lastNetworkDispatchSig: String = ""
    @Volatile
    private var lastTunReconcileAtMs: Long = 0L
    private var tetherReceiver: BroadcastReceiver? = null
    private val reconcileRunnable = Runnable {
        lifecycleExecutor.execute {
            runCatching { reconcileNetworkAndRoutes() }
        }
    }

    /** Путь к сокету защиты и к файлу журнала. */
    private var protectPath: String? = null
    private var logPath: String? = null

    /** Следит за сетью. */
    private var networkCallback: ConnectivityManager.NetworkCallback? = null

    @Volatile
    private var activeNetworkHandle: Long? = null

    @Volatile
    private var underlyingNetwork: Network? = null

    private val mainHandler = Handler(Looper.getMainLooper())

    private val restarting = AtomicBoolean(false)
    private val stopRequested = AtomicBoolean(false)
    private val startGeneration = AtomicLong(0L)
    private val pendingStartCount = AtomicInteger(0)

    @Volatile
    private var starting = false

    @Volatile
    private var running = false

    /** Флаг активности фонового наблюдателя Wi-Fi (живёт всё время, пока сервис не остановлен пользователем). */
    @Volatile
    private var watcherActive = false

    /** Сервис находится в режиме авто-паузы в домашней Wi-Fi сети. */
    @Volatile
    private var pausedByWifi = false

    /** Если пользователь нажал «Включить принудительно» в домашней сети, игнорируем авто-паузу для этого SSID до отключения от него. */
    @Volatile
    private var forceOverrideWifiSsid: String = ""

    /** Ожидание определения SSID при ручном запуске на уже подключённом Wi-Fi. */
    @Volatile
    private var forceOverridePendingSsid = false

    @Volatile
    private var forceOverridePendingDeadlineMs = 0L

    /** Смахнутое пользователем уведомление не показывается повторно до переподключения или смены сервера. */
    @Volatile
    private var notificationDismissed = false

    /** Флаг активного startForeground: позволяет обновлять сервис через startService без повторного вывода уведомления. */
    @Volatile
    private var foregroundStarted = false

    /** Последовательный фоновый исполнитель для запуска и остановки ядра без блокировки главного потока Android. */
    private val lifecycleExecutor = java.util.concurrent.Executors.newSingleThreadExecutor { r ->
        Thread(r, "tachyon-vpn-ctl").apply { isDaemon = true }
    }

    private fun submitLifecycle(task: () -> Unit) {
        lifecycleExecutor.execute {
            try {
                task()
            } catch (t: Throwable) {
                CrashReporter.recordNonFatal(this, "lifecycleExecutor", t)
            }
        }
    }

    override fun onCreate() {
        super.onCreate()
        CrashReporter.install(applicationContext)
        TachyonCore.ensureInitialized(applicationContext)
        if (RootDataplaneController.hasStaleMarker(filesDir)) {
            lifecycleExecutor.execute {
                runCatching { RootDataplaneController.cleanupStale(this) }
            }
        }
        createNotificationChannel()
        WifiSsidHelper.ensureRegistered(applicationContext)
        WifiSsidHelper.setOnWifiEventListener {
            if (starting || watcherActive || running || pausedByWifi) {
                enqueueHomeWifiCheck()
            }
        }
    }

    private fun enqueueHomeWifiCheck(clearForceOverride: Boolean = false) {
        if (clearForceOverride) {
            lifecycleExecutor.execute {
                forceOverrideWifiSsid = ""
                forceOverridePendingSsid = false
                forceOverridePendingDeadlineMs = 0L
                wifiCheckQueued.set(false)
                if (watcherActive || running || pausedByWifi) {
                    runCatching { evaluateHomeWifiState() }
                }
            }
            return
        }
        if (!wifiCheckQueued.compareAndSet(false, true)) return
        lifecycleExecutor.execute {
            wifiCheckQueued.set(false)
            if (watcherActive || running || pausedByWifi) {
                runCatching { evaluateHomeWifiState() }
            }
        }
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        val fgRequired = intent?.getBooleanExtra(EXTRA_FOREGROUND_REQUIRED, false) == true
        when (intent?.action) {
            ACTION_STOP -> {
                if (fgRequired && !foregroundStarted) {
                    startVpnForeground(buildNotification())
                }
                val stopGen = startGeneration.incrementAndGet()
                pendingStartCount.set(0)
                starting = false
                stopRequested.set(true)
                running = false
                forceOverrideWifiSsid = ""
                forceOverridePendingSsid = false
                forceOverridePendingDeadlineMs = 0L
                pausedByWifi = false
                notificationDismissed = false
                stopWifiWatcher()
                stopNetworkWatcher()
                TunnelStateHolder.update(TunnelStateHolder.State.Stopped, null, pausedWifi = "")
                lifecycleExecutor.execute {
                    if (startGeneration.get() == stopGen) {
                        stopTunnel()
                        if (startGeneration.get() == stopGen &&
                            pendingStartCount.get() == 0 &&
                            !starting &&
                            !running &&
                            !pausedByWifi
                        ) {
                            stopSelf()
                        }
                    } else {
                        stopCoreAndTunOnly()
                    }
                }
                return START_NOT_STICKY
            }
            ACTION_NOTIFICATION_DISMISSED -> {
                notificationDismissed = true
                return START_STICKY
            }
            ACTION_NEXT_SERVER -> {
                notificationDismissed = false
                TunnelStateHolder.dispatchCommand("next_server")
                return START_STICKY
            }
            ACTION_RECHECK_WIFI -> {
                val clearOverride = intent.getBooleanExtra(EXTRA_CLEAR_FORCE_OVERRIDE, false)
                if (starting || watcherActive || running || pausedByWifi) {
                    enqueueHomeWifiCheck(clearForceOverride = clearOverride)
                    return START_STICKY
                } else {
                    stopSelf()
                    return START_NOT_STICKY
                }
            }
            ACTION_FORCE_RESUME -> {
                stopRequested.set(false)
                notificationDismissed = false
                val ssid = WifiSsidHelper.getCurrentWifiSsid(this)
                    .ifEmpty { TunnelStateHolder.pausedByWifiSsid }
                if (ssid.isNotEmpty()) {
                    forceOverrideWifiSsid = ssid
                    forceOverridePendingSsid = false
                    forceOverridePendingDeadlineMs = 0L
                } else if (WifiSsidHelper.isWifiConnected(this)) {
                    forceOverrideWifiSsid = ""
                    forceOverridePendingSsid = true
                    forceOverridePendingDeadlineMs = SystemClock.elapsedRealtime() + 15_000L
                }
                if (pausedByWifi) {
                    val resumeGen = startGeneration.incrementAndGet()
                    pendingStartCount.incrementAndGet()
                    starting = true
                    lifecycleExecutor.execute {
                        try {
                            if (startGeneration.get() == resumeGen && pausedByWifi && !stopRequested.get()) {
                                resumeFromHomeWifi(resumeGen)
                            }
                        } finally {
                            if (pendingStartCount.decrementAndGet() <= 0) {
                                pendingStartCount.set(0)
                                starting = false
                            }
                        }
                    }
                }
                return START_STICKY
            }
            else -> {
                if (intent == null) {
                    if (!CrashReporter.shouldAllowStickyRestart(this)) {
                        Log.w(TAG, "Автоперезапуск сервиса приостановлен после серии сбоев")
                        TunnelStateHolder.update(
                            TunnelStateHolder.State.Failed,
                            "Служба остановлена после серии перезапусков",
                            pausedWifi = "",
                        )
                        runCatching { TachyonAppWidget.updateAll(this) }
                        stopVpnForeground()
                        stopSelf()
                        return START_NOT_STICKY
                    }
                } else {
                    CrashReporter.resetStickyRestarts(this)
                }

                var config = intent?.getStringExtra(EXTRA_CONFIG)
                var allowedPackages =
                    intent?.getStringArrayListExtra(EXTRA_ALLOWED_PACKAGES).orEmpty()
                var disallowedPackages =
                    intent?.getStringArrayListExtra(EXTRA_DISALLOWED_PACKAGES).orEmpty()
                var serverName = intent?.getStringExtra(EXTRA_SERVER_NAME).orEmpty()
                var mtu = intent?.getIntExtra(EXTRA_MTU, MTU) ?: MTU
                var proxyOnly = intent?.getBooleanExtra(EXTRA_PROXY_ONLY, false) ?: false
                var tunnelMode = normalizeTunnelMode(intent?.getStringExtra(EXTRA_TUNNEL_MODE))
                var bypassLan = intent?.getBooleanExtra(EXTRA_BYPASS_LAN, true) ?: true
                var rootDnsHijack = intent?.getBooleanExtra(EXTRA_ROOT_DNS_HIJACK, true) ?: true
                var rootUdpProxy = intent?.getBooleanExtra(EXTRA_ROOT_UDP_PROXY, true) ?: true
                var rootFallback = intent?.getBooleanExtra(EXTRA_ROOT_FALLBACK, true) ?: true
                val forceStart = intent?.getBooleanExtra(EXTRA_FORCE_START, false) ?: false

                if (config.isNullOrBlank()) {
                    val savedFile = File(filesDir, LAST_SESSION_FILE)
                    if (savedFile.exists()) {
                        runCatching {
                            val obj = JSONObject(savedFile.readText())
                            config = obj.optString("config")
                            serverName = obj.optString("serverName")
                            mtu = obj.optInt("mtu", MTU)
                            proxyOnly = obj.optBoolean("proxyOnly", false)
                            tunnelMode = normalizeTunnelMode(obj.optString("tunnelMode", MODE_VPN))
                            bypassLan = obj.optBoolean("bypassLan", true)
                            rootDnsHijack = obj.optBoolean("rootDnsHijack", true)
                            rootUdpProxy = obj.optBoolean("rootUdpProxy", true)
                            rootFallback = obj.optBoolean("rootFallback", true)
                            allowedPackages = jsonArrayToList(obj.optJSONArray("allowed"))
                            disallowedPackages = jsonArrayToList(obj.optJSONArray("disallowed"))
                        }
                    }
                }

                if (config.isNullOrBlank()) {
                    if (fgRequired && !foregroundStarted) {
                        startVpnForeground(buildNotification())
                    }
                    Log.e(TAG, "конфигурация не передана")
                    TunnelStateHolder.update(
                        TunnelStateHolder.State.Failed,
                        "конфигурация не передана",
                        pausedWifi = "",
                    )
                    stopVpnForeground()
                    stopSelf()
                    return START_NOT_STICKY
                }

                val wasActiveOrStarting = running || starting
                val myGen = startGeneration.incrementAndGet()
                pendingStartCount.incrementAndGet()
                starting = true
                if (wasActiveOrStarting) {
                    // Просим предыдущий экземпляр остановиться; reset stopRequested выполним после этого на lifecycleExecutor.
                    stopRequested.set(true)
                }

                val resolvedConfig = config!!
                val resolvedAllowed = allowedPackages
                val resolvedDisallowed = disallowedPackages
                val resolvedServerName = serverName
                val resolvedMtu = mtu
                val resolvedProxyOnly = proxyOnly
                val resolvedTunnelMode = tunnelMode
                val resolvedBypassLan = bypassLan
                val resolvedRootDnsHijack = rootDnsHijack
                val resolvedRootUdpProxy = rootUdpProxy
                val resolvedRootFallback = rootFallback
                TunnelStateHolder.fallbackNotice = ""

                val serverChanged = !running || resolvedServerName != currentServerName
                if (serverChanged) {
                    notificationDismissed = false
                }

                currentServerName = resolvedServerName

                // Сразу переводим сервис в foreground при первом старте или при смене сервера.
                if (!foregroundStarted || !notificationDismissed) {
                    startVpnForeground(buildNotification())
                }

                lifecycleExecutor.execute {
                    try {
                        if (startGeneration.get() != myGen) {
                            return@execute
                        }
                        if (running ||
                            tunDescriptor != null ||
                            protectThread != null ||
                            lastActiveRootMode.isNotEmpty()
                        ) {
                            stopCoreAndTunOnly()
                        }
                        if (startGeneration.get() != myGen) {
                            return@execute
                        }
                        // Сбрасываем stopRequested только ПОСЛЕ остановки предыдущего экземпляра,
                        // чтобы устаревший флаг остановки никогда не прервал новый запуск.
                        stopRequested.set(false)

                        currentConfig = resolvedConfig
                        currentServerName = resolvedServerName
                        currentAllowedPackages = resolvedAllowed
                        currentDisallowedPackages = resolvedDisallowed
                        currentMtu = resolvedMtu
                        currentProxyOnly = resolvedProxyOnly
                        currentTunnelMode = resolvedTunnelMode
                        currentBypassLan = resolvedBypassLan
                        currentRootDnsHijack = resolvedRootDnsHijack
                        currentRootUdpProxy = resolvedRootUdpProxy
                        currentRootFallback = resolvedRootFallback

                        saveSessionToDisk(
                            resolvedConfig,
                            resolvedAllowed,
                            resolvedDisallowed,
                            resolvedServerName,
                            resolvedMtu,
                            resolvedProxyOnly,
                            resolvedTunnelMode,
                            resolvedBypassLan,
                            resolvedRootDnsHijack,
                            resolvedRootUdpProxy,
                            resolvedRootFallback,
                        )

                        val currentSsid = WifiSsidHelper.getCurrentWifiSsid(this)
                        val currentBssid = WifiSsidHelper.getCurrentWifiBssid(this)
                        val currentWifiKey = currentSsid.ifEmpty { currentBssid }
                        if (forceStart) {
                            if (currentWifiKey.isNotEmpty()) {
                                forceOverrideWifiSsid = currentWifiKey
                                forceOverridePendingSsid = false
                                forceOverridePendingDeadlineMs = 0L
                            } else if (WifiSsidHelper.isWifiConnected(this)) {
                                forceOverrideWifiSsid = ""
                                forceOverridePendingSsid = true
                                forceOverridePendingDeadlineMs = SystemClock.elapsedRealtime() + 15_000L
                            } else {
                                forceOverrideWifiSsid = ""
                                forceOverridePendingSsid = false
                                forceOverridePendingDeadlineMs = 0L
                            }
                        }

                        val wifiCfg = WifiSsidHelper.readHomeWifiConfig(filesDir)
                        val shouldPauseNow = !forceStart &&
                            wifiCfg.enabled &&
                            currentWifiKey.isNotEmpty() &&
                            WifiSsidHelper.matchesTrustedWifi(
                                currentSsid,
                                currentBssid,
                                wifiCfg.trustedSsids,
                                wifiCfg.trustedBssids,
                            ) &&
                            !currentWifiKey.equals(forceOverrideWifiSsid, ignoreCase = true)

                        if (shouldPauseNow) {
                            enterHomeWifiPause(currentWifiKey)
                            startWifiWatcher()
                        } else {
                            pausedByWifi = false
                            TunnelStateHolder.pausedByWifiSsid = ""
                            val started = startTunnel(
                                resolvedConfig,
                                resolvedAllowed,
                                resolvedDisallowed,
                                resolvedServerName,
                                resolvedMtu,
                                resolvedProxyOnly,
                                resolvedTunnelMode,
                                resolvedBypassLan,
                                resolvedRootDnsHijack,
                                resolvedRootUdpProxy,
                                resolvedRootFallback,
                                myGen,
                            )
                            if (started) {
                                startWifiWatcher()
                            }
                        }
                    } catch (t: Throwable) {
                        CrashReporter.recordNonFatal(this, "startCommand", t)
                        if (startGeneration.get() == myGen) {
                            running = false
                            stopWifiWatcher()
                            stopNetworkWatcher()
                            runCatching { stopCoreAndTunOnly() }
                            TunnelStateHolder.update(
                                TunnelStateHolder.State.Failed,
                                t.message ?: "Ошибка запуска службы",
                                pausedWifi = "",
                            )
                            runCatching { TachyonAppWidget.updateAll(this) }
                            stopVpnForeground()
                            stopSelf()
                        }
                    } finally {
                        if (pendingStartCount.decrementAndGet() <= 0) {
                            pendingStartCount.set(0)
                            starting = false
                        }
                    }
                }
            }
        }
        return START_STICKY
    }

    private fun saveSessionToDisk(
        config: String,
        allowedPackages: List<String>,
        disallowedPackages: List<String>,
        serverName: String,
        mtu: Int,
        proxyOnly: Boolean,
        tunnelMode: String = MODE_VPN,
        bypassLan: Boolean = true,
        rootDnsHijack: Boolean = true,
        rootUdpProxy: Boolean = true,
        rootFallback: Boolean = true,
    ) {
        runCatching {
            val sessionJson = JSONObject().apply {
                put("config", config)
                put("serverName", serverName)
                put("mtu", mtu)
                put("proxyOnly", proxyOnly)
                put("tunnelMode", tunnelMode)
                put("bypassLan", bypassLan)
                put("rootDnsHijack", rootDnsHijack)
                put("rootUdpProxy", rootUdpProxy)
                put("rootFallback", rootFallback)
                put("allowed", JSONArray(allowedPackages))
                put("disallowed", JSONArray(disallowedPackages))
            }
            File(filesDir, LAST_SESSION_FILE).writeText(sessionJson.toString())
        }
    }

    private fun jsonArrayToList(arr: JSONArray?): List<String> {
        if (arr == null) return emptyList()
        val list = ArrayList<String>(arr.length())
        for (i in 0 until arr.length()) {
            val s = arr.optString(i)
            if (s.isNotEmpty()) list.add(s)
        }
        return list
    }

    private fun startVpnForeground(notification: Notification) {
        foregroundStarted = true
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
            val types = if (WifiSsidHelper.hasLocationPermission(this)) {
                ServiceInfo.FOREGROUND_SERVICE_TYPE_SPECIAL_USE or
                    ServiceInfo.FOREGROUND_SERVICE_TYPE_LOCATION
            } else {
                ServiceInfo.FOREGROUND_SERVICE_TYPE_SPECIAL_USE
            }
            try {
                startForeground(NOTIFICATION_ID, notification, types)
                return
            } catch (_: Throwable) {
                runCatching {
                    startForeground(
                        NOTIFICATION_ID,
                        notification,
                        ServiceInfo.FOREGROUND_SERVICE_TYPE_SPECIAL_USE,
                    )
                }.onFailure {
                    Log.w(TAG, "startForeground(specialUse) не удался", it)
                    foregroundStarted = false
                }
                return
            }
        }
        runCatching { startForeground(NOTIFICATION_ID, notification) }.onFailure {
            Log.w(TAG, "startForeground не удался", it)
            foregroundStarted = false
        }
    }

    private fun stopVpnForeground() {
        foregroundStarted = false
        notificationDismissed = false
        runCatching { stopForeground(STOP_FOREGROUND_REMOVE) }
    }

    /**
     * Переводит сервис в режим ожидания домашней Wi-Fi сети:
     * закрывает TUN и останавливает ядро, но оставляет фоновый наблюдатель.
     */
    private fun enterHomeWifiPause(ssid: String) {
        startGeneration.incrementAndGet()
        stopRequested.set(true)
        stopCoreAndTunOnly()
        stopRequested.set(false)
        if (pendingStartCount.get() <= 0) {
            starting = false
        }
        pausedByWifi = true
        notificationDismissed = false
        Log.i(TAG, "Домашний Wi-Fi '$ssid': маршрутизация на паузе (paused_wifi)")
        TunnelStateHolder.serverName = currentServerName
        TunnelStateHolder.update(TunnelStateHolder.State.Stopped, null, pausedWifi = ssid)
        startVpnForeground(buildHomeWifiStandbyNotification(ssid))
        runCatching { TachyonAppWidget.updateAll(this, "Пауза в Wi-Fi: $ssid") }
    }

    /**
     * Автоматически поднимает туннель после выхода из доверенной домашней Wi-Fi сети.
     */
    private fun resumeFromHomeWifi(gen: Long = startGeneration.get()) {
        val cfg = currentConfig ?: return
        stopRequested.set(false)
        pausedByWifi = false
        notificationDismissed = false
        TunnelStateHolder.pausedByWifiSsid = ""
        val started = startTunnel(
            cfg,
            currentAllowedPackages,
            currentDisallowedPackages,
            currentServerName,
            currentMtu,
            currentProxyOnly,
            currentTunnelMode,
            currentBypassLan,
            currentRootDnsHijack,
            currentRootUdpProxy,
            currentRootFallback,
            gen,
        )
        if (started) {
            startWifiWatcher()
        }
    }

    /**
     * Фоновый наблюдатель за текущим SSID Wi-Fi и настройками «Домашнего интернета».
     */
    private fun startWifiWatcher() {
        watcherActive = true
        WifiSsidHelper.ensureRegistered(applicationContext)
        watchNetwork()
        val wifiCfg = WifiSsidHelper.readHomeWifiConfig(filesDir)
        if (!wifiCfg.enabled) {
            stopWifiWatchThread()
            return
        }
        if (wifiWatchThread?.isAlive == true) return
        wifiWatchThread = Thread({
            while (watcherActive &&
                wifiWatchThread === Thread.currentThread() &&
                !Thread.currentThread().isInterrupted
            ) {
                try {
                    Thread.sleep(4000L)
                } catch (_: InterruptedException) {
                    break
                }
                if (!watcherActive || wifiWatchThread !== Thread.currentThread()) break
                enqueueHomeWifiCheck()
            }
        }, "tachyon-wifi-watch").apply {
            isDaemon = true
            start()
        }
    }

    private fun stopWifiWatchThread() {
        val thread = wifiWatchThread ?: return
        wifiWatchThread = null
        thread.interrupt()
    }

    private fun stopWifiWatcher() {
        watcherActive = false
        stopWifiWatchThread()
        networkCallback?.let { callback ->
            val manager = getSystemService(ConnectivityManager::class.java)
            runCatching { manager?.unregisterNetworkCallback(callback) }
        }
        networkCallback = null
        activeNetworkHandle = null
    }

    @Synchronized
    private fun evaluateHomeWifiState() {
        if (starting) return
        if (!watcherActive && !running && !pausedByWifi) return
        val wifiCfg = WifiSsidHelper.readHomeWifiConfig(filesDir)
        val currentSsid = WifiSsidHelper.getCurrentWifiSsid(this)
        val currentBssid = WifiSsidHelper.getCurrentWifiBssid(this)
        val currentWifiKey = currentSsid.ifEmpty { currentBssid }

        if (forceOverridePendingSsid) {
            val now = SystemClock.elapsedRealtime()
            if (currentWifiKey.isNotEmpty()) {
                forceOverrideWifiSsid = currentWifiKey
                forceOverridePendingSsid = false
                forceOverridePendingDeadlineMs = 0L
            } else if (!WifiSsidHelper.isWifiConnected(this) || now > forceOverridePendingDeadlineMs) {
                forceOverridePendingSsid = false
                forceOverridePendingDeadlineMs = 0L
            }
        }

        if (forceOverrideWifiSsid.isNotEmpty() &&
            !currentWifiKey.equals(forceOverrideWifiSsid, ignoreCase = true)
        ) {
            forceOverrideWifiSsid = ""
        }

        val shouldPause = wifiCfg.enabled &&
            currentWifiKey.isNotEmpty() &&
            WifiSsidHelper.matchesTrustedWifi(
                currentSsid,
                currentBssid,
                wifiCfg.trustedSsids,
                wifiCfg.trustedBssids,
            ) &&
            !currentWifiKey.equals(forceOverrideWifiSsid, ignoreCase = true)

        if (shouldPause) {
            if (running || !pausedByWifi) {
                Log.i(TAG, "Домашний Wi-Fi '$currentWifiKey' обнаружен: ставим маршрутизацию на авто-паузу")
                enterHomeWifiPause(currentWifiKey)
            } else if (pausedByWifi && TunnelStateHolder.pausedByWifiSsid != currentWifiKey) {
                TunnelStateHolder.update(TunnelStateHolder.State.Stopped, null, pausedWifi = currentWifiKey)
                if (!notificationDismissed) {
                    val manager = getSystemService(NotificationManager::class.java)
                    manager?.notify(NOTIFICATION_ID, buildHomeWifiStandbyNotification(currentWifiKey))
                }
            }
        } else if (pausedByWifi) {
            Log.i(TAG, "Выход из домашнего Wi-Fi: автоматически включаем маршрутизацию")
            resumeFromHomeWifi()
        }

        if (watcherActive) {
            if (wifiCfg.enabled) {
                if (wifiWatchThread?.isAlive != true) {
                    startWifiWatcher()
                }
            } else {
                stopWifiWatchThread()
            }
        }
    }

    /**
     * Поднимает туннель.
     */
    private fun startTunnel(
        config: String,
        allowedPackages: List<String>,
        disallowedPackages: List<String>,
        serverName: String = "",
        mtu: Int = MTU,
        proxyOnly: Boolean = false,
        tunnelMode: String = MODE_VPN,
        bypassLan: Boolean = true,
        rootDnsHijack: Boolean = true,
        rootUdpProxy: Boolean = true,
        rootFallback: Boolean = true,
        gen: Long = startGeneration.get(),
    ): Boolean {
        starting = true
        try {
            if (running || stopRequested.get() || startGeneration.get() != gen) return false

            currentServerName = serverName
            TunnelStateHolder.serverName = serverName
            TunnelStateHolder.update(TunnelStateHolder.State.Starting, null, pausedWifi = "")
            runCatching { TachyonAppWidget.updateAll(this) }

            saveSessionToDisk(
                config,
                allowedPackages,
                disallowedPackages,
                serverName,
                mtu,
                proxyOnly,
                tunnelMode,
                bypassLan,
                rootDnsHijack,
                rootUdpProxy,
                rootFallback,
            )

            // Уведомление поднимается при первом запуске или если пользователь его не смахнул.
            if (!foregroundStarted || !notificationDismissed) {
                startVpnForeground(buildNotification())
            }
            currentConfig = config

            if (!TachyonCore.isAvailable && !TachyonCore.ensureInitialized(applicationContext)) {
                val loadErr = TachyonCore.loadError ?: "ядро недоступно"
                Log.e(TAG, loadErr)
                if (startGeneration.get() == gen) {
                    TunnelStateHolder.update(TunnelStateHolder.State.Failed, loadErr, pausedWifi = "")
                    runCatching { TachyonAppWidget.updateAll(this) }
                    stopVpnForeground()
                    stopSelf()
                }
                return false
            }

            val useRootDataplane = !proxyOnly && (tunnelMode == MODE_EBPF || tunnelMode == MODE_TPROXY)
            val coreTunFd: Int
            val activeProtectPath: String
            var configHasIpv6 = false
            var configAllowLan = false

            runCatching {
                val root = JSONObject(config)
                configHasIpv6 = config.contains("dns-in6") || config.contains("fc00::/18")
                val inbounds = root.optJSONArray("inbounds")
                if (inbounds != null) {
                    for (i in 0 until inbounds.length()) {
                        val inb = inbounds.optJSONObject(i) ?: continue
                        val inbType = inb.optString("type")
                        if (inbType == "mixed" || inbType == "http" || inbType == "socks") {
                            val listen = inb.optString("listen").trim()
                            if (listen == "0.0.0.0" || listen == "::") {
                                configAllowLan = true
                            }
                        } else if (inbType == "tun") {
                            val addrs = inb.optJSONArray("address")
                            if (addrs != null) {
                                for (j in 0 until addrs.length()) {
                                    val cidr = addrs.optString(j)
                                    if (cidr.contains(':')) {
                                        configHasIpv6 = true
                                    }
                                }
                            }
                        }
                    }
                }
            }

            if (proxyOnly || useRootDataplane) {
                coreTunFd = -1
                activeProtectPath = ""
                lastBypassDynamicSig = if (bypassLan || configAllowLan) {
                    NetworkRouteUtils.collectLocalBypassCidrs().dynamicSignature
                } else {
                    ""
                }
            } else {
                val builder = Builder()
                    .setMtu(mtu.coerceIn(1280, 9000))
                    .addAddress(TUN_ADDRESS, TUN_PREFIX)
                    .addDnsServer(DNS_SERVER)

                var hasIpv6 = false
                runCatching {
                    val root = JSONObject(config)
                    val inbounds = root.optJSONArray("inbounds")
                    if (inbounds != null) {
                        for (i in 0 until inbounds.length()) {
                            val inb = inbounds.optJSONObject(i) ?: continue
                            if (inb.optString("type") == "tun") {
                                val addrs = inb.optJSONArray("address")
                                if (addrs != null) {
                                    for (j in 0 until addrs.length()) {
                                        val cidr = addrs.optString(j)
                                        val slash = cidr.indexOf('/')
                                        if (slash > 0 && cidr.contains(':')) {
                                            val ip6 = cidr.substring(0, slash)
                                            val prefix6 = cidr.substring(slash + 1).toIntOrNull()
                                            if (ip6.isNotEmpty() && prefix6 != null && prefix6 in 1..128) {
                                                builder.addAddress(ip6, prefix6)
                                                hasIpv6 = true
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
                configHasIpv6 = hasIpv6

                val excludeLocal = bypassLan || configAllowLan
                if (configAllowLan) {
                    runCatching { builder.allowBypass() }
                }
                if (excludeLocal) {
                    val snapshot = NetworkRouteUtils.collectLocalBypassCidrs()
                    lastBypassDynamicSig = snapshot.dynamicSignature
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                        builder.addRoute("0.0.0.0", 0)
                        for ((exIp, exPrefix) in snapshot.v4) {
                            runCatching {
                                builder.excludeRoute(IpPrefix(InetAddress.getByName(exIp), exPrefix))
                            }.onFailure {
                                Log.w(TAG, "excludeRoute($exIp/$exPrefix) не применился", it)
                            }
                        }
                    } else {
                        for ((routeIp, routePrefix) in NetworkRouteUtils.subtractIpv4Cidrs(snapshot.v4)) {
                            builder.addRoute(routeIp, routePrefix)
                        }
                    }
                    if (hasIpv6) {
                        builder.addRoute("::", 0)
                        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                            for ((exIp6, exPrefix6) in snapshot.v6) {
                                runCatching {
                                    builder.excludeRoute(IpPrefix(InetAddress.getByName(exIp6), exPrefix6))
                                }
                            }
                        }
                    }
                } else {
                    lastBypassDynamicSig = ""
                    builder.addRoute("0.0.0.0", 0)
                    if (hasIpv6) {
                        builder.addRoute("::", 0)
                    }
                }

                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                    builder.setMetered(false)
                }

                val cm = getSystemService(ConnectivityManager::class.java)
                val physNet = if (cm != null) resolvePhysicalNetwork(cm) else null
                if (physNet != null) {
                    underlyingNetwork = physNet
                    activeNetworkHandle = physNet.networkHandle
                    runCatching { builder.setUnderlyingNetworks(arrayOf(physNet)) }
                }

                if (allowedPackages.isNotEmpty()) {
                    allowedPackages.filter { it != packageName }.forEach { name ->
                        runCatching { builder.addAllowedApplication(name) }
                            .onFailure { Log.w(TAG, "не удалось разрешить пакет $name", it) }
                    }
                } else {
                    runCatching { builder.addDisallowedApplication(packageName) }
                    disallowedPackages.forEach { name ->
                        runCatching { builder.addDisallowedApplication(name) }
                            .onFailure { Log.w(TAG, "не удалось исключить пакет $name", it) }
                    }
                }

                val descriptor = runCatching { builder.establish() }.getOrNull()
                if (descriptor == null) {
                    Log.e(TAG, "establish() не выдал дескриптор TUN")
                    if (startGeneration.get() == gen) {
                        TunnelStateHolder.update(
                            TunnelStateHolder.State.Failed,
                            "система не выдала интерфейс VPN",
                            pausedWifi = "",
                        )
                        runCatching { TachyonAppWidget.updateAll(this) }
                        stopVpnForeground()
                        stopSelf()
                    }
                    return false
                }
                if (stopRequested.get() || startGeneration.get() != gen) {
                    runCatching { descriptor.close() }
                    closeTun()
                    if (startGeneration.get() == gen) {
                        stopVpnForeground()
                        stopSelf()
                    }
                    return false
                }
                if (physNet != null) {
                    runCatching { setUnderlyingNetworks(arrayOf(physNet)) }
                } else {
                    runCatching { setUnderlyingNetworks(null) }
                }

                val corePfd = duplicateTunDescriptor(descriptor)
                if (corePfd == null) {
                    synchronized(tunLock) {
                        runCatching { descriptor.close() }
                    }
                    if (startGeneration.get() == gen) {
                        TunnelStateHolder.update(
                            TunnelStateHolder.State.Failed,
                            "не удалось подготовить дескриптор TUN",
                            pausedWifi = "",
                        )
                        runCatching { TachyonAppWidget.updateAll(this) }
                        closeTun()
                        stopVpnForeground()
                        stopSelf()
                    } else {
                        closeTun()
                    }
                    return false
                }
                synchronized(tunLock) {
                    if (stopRequested.get() || startGeneration.get() != gen) {
                        runCatching { corePfd.close() }
                        runCatching { descriptor.close() }
                        if (startGeneration.get() == gen) {
                            stopVpnForeground()
                            stopSelf()
                        }
                        return false
                    }
                    tunDescriptor = descriptor
                    coreTunDescriptor = corePfd
                }
                coreTunFd = corePfd.fd

                val protectSocket = File(filesDir, PROTECT_SOCKET_NAME)
                protectSocket.delete()
                val opened = TachyonCore.protectOpen(protectSocket.absolutePath)
                if (opened != 0) {
                    Log.e(TAG, "protectOpen вернул $opened: ${TachyonCore.lastError()}")
                    closeTun()
                    if (startGeneration.get() == gen) {
                        TunnelStateHolder.update(
                            TunnelStateHolder.State.Failed,
                            "не удалось открыть канал защиты сокетов",
                            pausedWifi = "",
                        )
                        runCatching { TachyonAppWidget.updateAll(this) }
                        stopVpnForeground()
                        stopSelf()
                    }
                    return false
                }
                activeProtectPath = protectSocket.absolutePath

                protectThread = Thread({
                    try {
                        TachyonCore.protectLoop(this)
                    } catch (error: Throwable) {
                        Log.e(TAG, "protectLoop прерван", error)
                    }
                }, "tachyon-protect").apply {
                    isDaemon = true
                    start()
                }
            }

            if (stopRequested.get() || startGeneration.get() != gen) {
                runCatching { TachyonCore.protectClose() }
                protectThread?.interrupt()
                runCatching { protectThread?.join(300) }
                protectThread = null
                closeTun()
                if (startGeneration.get() == gen) {
                    stopVpnForeground()
                    stopSelf()
                }
                return false
            }

            val logFile = File(filesDir, LOG_FILE_NAME)
            runCatching { logFile.writeText("") }
            protectPath = activeProtectPath
            logPath = logFile.absolutePath
            Log.i(
                TAG,
                "Запуск ядра: server=$currentServerName, mtu=$mtu, proxyOnly=$proxyOnly, configBytes=${config.length}",
            )

            runCatching {
                TachyonCore.updateNetworkState(WifiSsidHelper.collectNetworkStateJson(this))
                syncUidPackagesToCore()
                TachyonCore.setOwnerLookupServiceSafe(this)
            }

            val coreGen = gen
            try {
                val code = TachyonCore.start(
                    config,
                    coreTunFd,
                    activeProtectPath,
                    logFile.absolutePath,
                )
                if (code != 0) {
                    running = false
                    runCatching { TachyonCore.protectClose() }
                    protectThread?.interrupt()
                    runCatching { protectThread?.join(300) }
                    protectThread = null
                    closeTun()
                    if (startGeneration.get() == coreGen) {
                        stopWifiWatcher()
                        stopNetworkWatcher()
                        val error = TachyonCore.lastError() ?: "ядро не стартовало (код $code)"
                        Log.e(TAG, error)
                        if (stopRequested.get()) {
                            TunnelStateHolder.update(TunnelStateHolder.State.Stopped, null, pausedWifi = "")
                        } else {
                            TunnelStateHolder.update(TunnelStateHolder.State.Failed, error, pausedWifi = "")
                        }
                        runCatching { TachyonAppWidget.updateAll(this) }
                        stopVpnForeground()
                        stopSelf()
                    }
                    return false
                }
                if (stopRequested.get() || startGeneration.get() != coreGen) {
                    running = false
                    runCatching { TachyonCore.stop() }
                    runCatching { TachyonCore.protectClose() }
                    protectThread?.interrupt()
                    runCatching { protectThread?.join(300) }
                    protectThread = null
                    closeTun()
                    if (startGeneration.get() == coreGen && stopRequested.get()) {
                        stopWifiWatcher()
                        stopNetworkWatcher()
                        TunnelStateHolder.update(TunnelStateHolder.State.Stopped, null, pausedWifi = "")
                        runCatching { TachyonAppWidget.updateAll(this) }
                        stopVpnForeground()
                        stopSelf()
                    }
                    return false
                }
                if (useRootDataplane) {
                    val ok = activateRootDataplaneWithFallback(
                        config = config,
                        allowedPackages = allowedPackages,
                        disallowedPackages = disallowedPackages,
                        serverName = serverName,
                        mtu = mtu,
                        tunnelMode = tunnelMode,
                        bypassLan = bypassLan,
                        hasIpv6 = configHasIpv6,
                        rootDnsHijack = rootDnsHijack,
                        rootUdpProxy = rootUdpProxy,
                        rootFallback = rootFallback,
                        coreGen = coreGen,
                    )
                    if (!ok) return false
                } else {
                    running = true
                    pausedByWifi = false
                    lastActiveRootMode = ""
                    TunnelStateHolder.activeDataplane = if (proxyOnly) "proxy_only" else MODE_VPN
                    TunnelStateHolder.activeUdpMode = if (proxyOnly) "socks" else "tun"
                    TunnelStateHolder.update(TunnelStateHolder.State.Running, null, pausedWifi = "")
                }
                if (!foregroundStarted || !notificationDismissed) {
                    runCatching {
                        getSystemService(NotificationManager::class.java)
                            ?.notify(NOTIFICATION_ID, buildNotification())
                    }
                }
                runCatching { TachyonAppWidget.updateAll(this) }
                startStatsLoop()
                return true
            } catch (t: Throwable) {
                CrashReporter.recordNonFatal(this, "startCore", t)
                running = false
                runCatching { TachyonCore.stop() }
                runCatching { TachyonCore.protectClose() }
                protectThread?.interrupt()
                runCatching { protectThread?.join(300) }
                protectThread = null
                closeTun()
                if (startGeneration.get() == coreGen) {
                    stopWifiWatcher()
                    stopNetworkWatcher()
                    if (stopRequested.get()) {
                        TunnelStateHolder.update(TunnelStateHolder.State.Stopped, null, pausedWifi = "")
                    } else {
                        TunnelStateHolder.update(
                            TunnelStateHolder.State.Failed,
                            t.message ?: "Сбой запуска ядра",
                            pausedWifi = "",
                        )
                    }
                    runCatching { TachyonAppWidget.updateAll(this) }
                    stopVpnForeground()
                    stopSelf()
                }
                return false
            }
        } finally {
            if (pendingStartCount.get() <= 0) {
                starting = false
            }
        }
    }

    /** Фоновый поток обновления живой статистики в уведомлении (2 с при активном экране, 10 с в режиме ожидания). */
    private fun startStatsLoop() {
        statsThread?.interrupt()
        statsThread = Thread({
            var prevUp = 0L
            var prevDown = 0L
            var prevAt = System.currentTimeMillis()
            val manager = getSystemService(NotificationManager::class.java)
            val powerManager = getSystemService(PowerManager::class.java)
            while (running && !stopRequested.get() && !Thread.currentThread().isInterrupted) {
                val interactive = powerManager?.isInteractive ?: true
                val sleepMs = if (interactive) 2000L else 10_000L
                try {
                    Thread.sleep(sleepMs)
                } catch (_: InterruptedException) {
                    break
                }
                if (!running || stopRequested.get()) break
                val interactiveNow = powerManager?.isInteractive ?: true
                runCatching {
                    val raw = TachyonCore.stats()
                    TunnelStateHolder.updateStats(raw)
                    val obj = JSONObject(raw)
                    val up = obj.optLong("up", 0L)
                    val down = obj.optLong("down", 0L)
                    val conns = obj.optInt("connections", 0)
                    val now = System.currentTimeMillis()
                    val elapsedSec = ((now - prevAt) / 1000.0).coerceAtLeast(0.5)
                    val upRate = ((up - prevUp).coerceAtLeast(0L) / elapsedSec).toLong()
                    val downRate = ((down - prevDown).coerceAtLeast(0L) / elapsedSec).toLong()
                    prevUp = up
                    prevDown = down
                    prevAt = now
                    if (!running || stopRequested.get()) return@runCatching
                    val line = "↑ ${formatBytes(upRate)}/с · ↓ ${formatBytes(downRate)}/с  |  ↑ ${formatBytes(up)} ↓ ${formatBytes(down)} ($conns)"
                    if (!notificationDismissed && manager != null) {
                        val stillShown = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                            runCatching {
                                manager.activeNotifications.any { it.id == NOTIFICATION_ID }
                            }.getOrDefault(true)
                        } else {
                            true
                        }
                        if (stillShown) {
                            manager.notify(NOTIFICATION_ID, buildNotification(line))
                        } else {
                            notificationDismissed = true
                        }
                    }
                    if (interactiveNow && TachyonAppWidget.hasActiveWidgets(this@TachyonVpnService)) {
                        runCatching {
                            TachyonAppWidget.updateAll(
                                this@TachyonVpnService,
                                "↑ ${formatBytes(upRate)}/с · ↓ ${formatBytes(downRate)}/с",
                            )
                        }
                    }
                }
            }
        }, "tachyon-notif-stats").apply {
            isDaemon = true
            start()
        }
    }

    private fun formatBytes(bytes: Long): String = when {
        bytes < 1024L -> "$bytes Б"
        bytes < 1024L * 1024L -> String.format("%.1f КБ", bytes / 1024.0)
        bytes < 1024L * 1024L * 1024L -> String.format("%.1f МБ", bytes / (1024.0 * 1024.0))
        else -> String.format("%.2f ГБ", bytes / (1024.0 * 1024.0 * 1024.0))
    }

    private fun duplicateTunDescriptor(descriptor: ParcelFileDescriptor): ParcelFileDescriptor? =
        runCatching { ParcelFileDescriptor.dup(descriptor.fileDescriptor) }
            .onFailure { Log.e(TAG, "не удалось клонировать дескриптор TUN", it) }
            .getOrNull()

    /**
     * Находит активную физическую сеть (Wi-Fi / Ethernet / Cellular), строго исключая
     * виртуальный интерфейс самого VPN (`TRANSPORT_VPN`), чтобы `ConnectivityService`
     * и `SystemUI` сохраняли индикацию Wi-Fi в статус-баре Android.
     */
    @Suppress("DEPRECATION")
    private fun resolvePhysicalNetwork(
        manager: ConnectivityManager,
        exclude: Network? = null,
    ): Network? {
        underlyingNetwork?.let { cached ->
            if (cached != exclude) {
                val caps = runCatching { manager.getNetworkCapabilities(cached) }.getOrNull()
                if (caps != null &&
                    !caps.hasTransport(NetworkCapabilities.TRANSPORT_VPN) &&
                    caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET) &&
                    (caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) ||
                        caps.hasTransport(NetworkCapabilities.TRANSPORT_ETHERNET))
                ) {
                    return cached
                }
            }
        }
        var cellularFallback: Network? = null
        runCatching {
            for (net in manager.allNetworks) {
                if (net == exclude) continue
                val caps = manager.getNetworkCapabilities(net) ?: continue
                if (caps.hasTransport(NetworkCapabilities.TRANSPORT_VPN)) continue
                if (!caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET)) continue
                if (caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) ||
                    caps.hasTransport(NetworkCapabilities.TRANSPORT_ETHERNET)
                ) {
                    return net
                }
                if (cellularFallback == null &&
                    caps.hasTransport(NetworkCapabilities.TRANSPORT_CELLULAR)
                ) {
                    cellularFallback = net
                }
            }
        }
        return cellularFallback
    }

    /**
     * Следит за физической сетью (`NET_CAPABILITY_NOT_VPN`), обновляет `underlyingNetworks`
     * и мгновенно проверяет условие «Домашний интернет» и переключение списков при смене Wi-Fi / LTE.
     */
    private fun watchNetwork() {
        if (networkCallback != null) return
        val manager = getSystemService(ConnectivityManager::class.java) ?: return
        val request = NetworkRequest.Builder()
            .addCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET)
            .addCapability(NetworkCapabilities.NET_CAPABILITY_NOT_RESTRICTED)
            .addCapability(NetworkCapabilities.NET_CAPABILITY_NOT_VPN)
            .build()
        val callback = object : ConnectivityManager.NetworkCallback() {
            override fun onAvailable(network: Network) {
                val caps = runCatching { manager.getNetworkCapabilities(network) }.getOrNull()
                if (caps != null && caps.hasTransport(NetworkCapabilities.TRANSPORT_VPN)) return
                val prevHandle = activeNetworkHandle
                underlyingNetwork = network
                activeNetworkHandle = network.networkHandle
                if (running) {
                    runCatching { setUnderlyingNetworks(arrayOf(network)) }
                    if (prevHandle != network.networkHandle) {
                        TunnelStateHolder.dispatchCommand("network_restored")
                    }
                }
                TunnelStateHolder.dispatchCommand("network_changed")
                lifecycleExecutor.execute {
                    runCatching {
                        TachyonCore.updateNetworkState(WifiSsidHelper.collectNetworkStateJson(this@TachyonVpnService))
                    }
                    runCatching { evaluateHomeWifiState() }
                }
            }

            override fun onCapabilitiesChanged(
                network: Network,
                networkCapabilities: NetworkCapabilities,
            ) {
                if (networkCapabilities.hasTransport(NetworkCapabilities.TRANSPORT_VPN)) return
                underlyingNetwork = network
                activeNetworkHandle = network.networkHandle
                if (running && !currentProxyOnly && lastActiveRootMode.isEmpty()) {
                    runCatching { setUnderlyingNetworks(arrayOf(network)) }
                }
                scheduleRouteAndNetworkReconcile()
            }

            override fun onLinkPropertiesChanged(
                network: Network,
                linkProperties: LinkProperties,
            ) {
                val caps = runCatching { manager.getNetworkCapabilities(network) }.getOrNull()
                if (caps != null && caps.hasTransport(NetworkCapabilities.TRANSPORT_VPN)) return
                scheduleRouteAndNetworkReconcile()
            }

            override fun onLost(network: Network) {
                if (activeNetworkHandle == network.networkHandle) {
                    val nextPhys = resolvePhysicalNetwork(manager, exclude = network)
                    underlyingNetwork = nextPhys
                    activeNetworkHandle = nextPhys?.networkHandle
                    if (running && !currentProxyOnly && lastActiveRootMode.isEmpty()) {
                        runCatching {
                            setUnderlyingNetworks(if (nextPhys != null) arrayOf(nextPhys) else null)
                        }
                    }
                }
                scheduleRouteAndNetworkReconcile()
            }
        }
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                manager.registerBestMatchingNetworkCallback(request, callback, mainHandler)
            } else if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
                manager.requestNetwork(request, callback, mainHandler)
            } else {
                manager.registerNetworkCallback(request, callback)
            }
            networkCallback = callback
        } catch (error: Throwable) {
            runCatching {
                manager.registerNetworkCallback(request, callback)
                networkCallback = callback
            }.onFailure {
                Log.w(TAG, "не удалось следить за сетью", it)
            }
        }

        if (tetherReceiver == null) {
            val receiver = object : BroadcastReceiver() {
                override fun onReceive(context: Context?, intent: Intent?) {
                    scheduleRouteAndNetworkReconcile()
                }
            }
            val filter = IntentFilter().apply {
                addAction("android.net.conn.TETHER_STATE_CHANGED")
                addAction("android.net.wifi.WIFI_AP_STATE_CHANGED")
            }
            runCatching {
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                    registerReceiver(receiver, filter, Context.RECEIVER_EXPORTED)
                } else {
                    registerReceiver(receiver, filter)
                }
                tetherReceiver = receiver
            }
        }
    }

    private fun scheduleRouteAndNetworkReconcile() {
        mainHandler.removeCallbacks(reconcileRunnable)
        mainHandler.postDelayed(reconcileRunnable, 400L)
    }

    private fun reconcileNetworkAndRoutes() {
        val netState = WifiSsidHelper.collectNetworkState(this)
        val bypassSnap = NetworkRouteUtils.collectLocalBypassCidrs()
        val netSig = "${activeNetworkHandle ?: -1}|${netState["network_type"]}|" +
            "${netState["network_is_expensive"]}|${netState["network_is_constrained"]}|" +
            "${netState["wifi_ssid"]}|${netState["wifi_bssid"]}|${bypassSnap.dynamicSignature}"
        if (netSig != lastNetworkDispatchSig) {
            lastNetworkDispatchSig = netSig
            TunnelStateHolder.dispatchCommand("network_changed")
            runCatching { TachyonCore.updateNetworkState(JSONObject(netState).toString()) }
        }
        runCatching { evaluateHomeWifiState() }

        if (!running || starting || stopRequested.get() || pausedByWifi) return
        if (bypassSnap.dynamicSignature == lastBypassDynamicSig) return
        lastBypassDynamicSig = bypassSnap.dynamicSignature

        if (lastActiveRootMode.isNotEmpty()) {
            val spec = buildRootDataplaneSpec(
                mode = lastActiveRootMode,
                allowedPackages = currentAllowedPackages,
                disallowedPackages = currentDisallowedPackages,
                bypassLan = currentBypassLan,
                hasIpv6 = currentConfig?.let {
                    it.contains("dns-in6") || it.contains("fc00::/18")
                } ?: false,
                rootDnsHijack = currentRootDnsHijack,
                rootUdpProxy = currentRootUdpProxy,
            )
            rootDataplane.reload(this, spec)
            return
        }

        if (!currentProxyOnly && (currentBypassLan || isAllowLanInConfig(currentConfig))) {
            val now = SystemClock.elapsedRealtime()
            if (now - lastTunReconcileAtMs >= 3000L) {
                lastTunReconcileAtMs = now
                val cfg = currentConfig ?: return
                val gen = startGeneration.incrementAndGet()
                stopRequested.set(true)
                stopCoreAndTunOnly()
                stopRequested.set(false)
                if (startGeneration.get() == gen) {
                    startTunnel(
                        cfg,
                        currentAllowedPackages,
                        currentDisallowedPackages,
                        currentServerName,
                        currentMtu,
                        currentProxyOnly,
                        currentTunnelMode,
                        currentBypassLan,
                        currentRootDnsHijack,
                        currentRootUdpProxy,
                        currentRootFallback,
                        gen,
                    )
                }
            }
        }
    }

    private fun isAllowLanInConfig(config: String?): Boolean {
        if (config.isNullOrBlank()) return false
        return runCatching {
            val inbounds = JSONObject(config).optJSONArray("inbounds") ?: return false
            for (i in 0 until inbounds.length()) {
                val inb = inbounds.optJSONObject(i) ?: continue
                val t = inb.optString("type")
                if (t == "mixed" || t == "http" || t == "socks") {
                    val listen = inb.optString("listen").trim()
                    if (listen == "0.0.0.0" || listen == "::") return true
                }
            }
            false
        }.getOrDefault(false)
    }

    @androidx.annotation.Keep
    fun protectFd(fd: Int): Boolean {
        return try {
            protect(fd)
        } catch (error: Throwable) {
            Log.e(TAG, "protect($fd) не удался", error)
            false
        }
    }

    private fun stopNetworkWatcher() {
        mainHandler.removeCallbacks(reconcileRunnable)
        tetherReceiver?.let { r ->
            tetherReceiver = null
            runCatching { unregisterReceiver(r) }
        }
        val cb = networkCallback ?: return
        networkCallback = null
        underlyingNetwork = null
        activeNetworkHandle = null
        runCatching {
            getSystemService(ConnectivityManager::class.java)?.unregisterNetworkCallback(cb)
        }.onFailure { Log.w(TAG, "не удалось отписать networkCallback", it) }
    }

    /** Останавливает только root-помощник, ядро и закрывает TUN, не завершая сам сервис. */
    private fun stopCoreAndTunOnly() {
        running = false
        statsThread?.interrupt()
        statsThread = null

        if (lastActiveRootMode.isNotEmpty() || RootDataplaneController.hasStaleMarker(filesDir)) {
            lastActiveRootMode = ""
            runCatching { rootDataplane.stop(this) }
        }

        runCatching { TachyonCore.stop() }
            .onFailure { Log.e(TAG, "остановка ядра не удалась", it) }
        runCatching { TachyonCore.protectClose() }

        protectThread?.interrupt()
        runCatching { protectThread?.join(300) }
        protectThread = null

        closeTun()
        protectPath?.takeIf { it.isNotEmpty() }?.let { path ->
            runCatching { File(path).delete() }
        }
        protectPath = null
        runCatching { setUnderlyingNetworks(null) }
    }

    /** Полностью останавливает туннель, фоновый наблюдатель и освобождает ресурсы. */
    fun stopTunnel() {
        pausedByWifi = false
        stopWifiWatcher()
        stopNetworkWatcher()
        runCatching { TachyonCore.setOwnerLookupServiceSafe(null) }
        stopCoreAndTunOnly()
        if (pendingStartCount.get() == 0 && !starting) {
            currentConfig = null
            TunnelStateHolder.update(TunnelStateHolder.State.Stopped, null, pausedWifi = "")
            runCatching { TachyonAppWidget.updateAll(this) }
            stopVpnForeground()
        }
    }

    override fun onDestroy() {
        startGeneration.incrementAndGet()
        pendingStartCount.set(0)
        starting = false
        stopRequested.set(true)
        running = false
        pausedByWifi = false
        forceOverrideWifiSsid = ""
        forceOverridePendingSsid = false
        forceOverridePendingDeadlineMs = 0L
        foregroundStarted = false
        notificationDismissed = false
        stopWifiWatcher()
        stopNetworkWatcher()
        runCatching { TachyonCore.setOwnerLookupServiceSafe(null) }
        submitLifecycle { stopCoreAndTunOnly() }
        super.onDestroy()
    }

    override fun onRevoke() {
        val revokeGen = startGeneration.incrementAndGet()
        pendingStartCount.set(0)
        starting = false
        stopRequested.set(true)
        running = false
        pausedByWifi = false
        forceOverrideWifiSsid = ""
        forceOverridePendingSsid = false
        forceOverridePendingDeadlineMs = 0L
        stopWifiWatcher()
        stopNetworkWatcher()
        lifecycleExecutor.execute {
            if (startGeneration.get() == revokeGen) {
                stopTunnel()
                if (startGeneration.get() == revokeGen &&
                    pendingStartCount.get() == 0 &&
                    !starting &&
                    !running
                ) {
                    stopSelf()
                }
            } else {
                stopCoreAndTunOnly()
            }
        }
        super.onRevoke()
    }

    private fun closeTun() {
        synchronized(tunLock) {
            runCatching { coreTunDescriptor?.close() }
            coreTunDescriptor = null
            runCatching { tunDescriptor?.close() }
            tunDescriptor = null
        }
    }

    private fun createNotificationChannel() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return
        val manager = getSystemService(NotificationManager::class.java) ?: return
        val channel = NotificationChannel(
            CHANNEL_ID,
            getString(R.string.notification_channel_name),
            NotificationManager.IMPORTANCE_LOW,
        ).apply {
            description = getString(R.string.notification_channel_description)
            setShowBadge(false)
        }
        manager.createNotificationChannel(channel)
    }

    private fun buildHomeWifiStandbyNotification(ssid: String): Notification {
        val openAppIntent = Intent(this, MainActivity::class.java).apply {
            flags = Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP
        }
        val openPending = PendingIntent.getActivity(
            this,
            0,
            openAppIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )

        val stopIntent = Intent(this, TachyonVpnService::class.java).setAction(ACTION_STOP)
        val stopPending = PendingIntent.getService(
            this,
            1,
            stopIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )

        val forceIntent = Intent(this, TachyonVpnService::class.java).setAction(ACTION_FORCE_RESUME)
        val forcePending = PendingIntent.getService(
            this,
            3,
            forceIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )

        val builder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            Notification.Builder(this, CHANNEL_ID)
        } else {
            @Suppress("DEPRECATION")
            Notification.Builder(this)
        }

        val forceAction = Notification.Action.Builder(
            android.R.drawable.ic_media_play,
            "Включить сейчас",
            forcePending,
        ).build()

        val stopAction = Notification.Action.Builder(
            android.R.drawable.ic_menu_close_clear_cancel,
            "Отключить",
            stopPending,
        ).build()

        val dismissIntent = Intent(this, TachyonVpnService::class.java).setAction(ACTION_NOTIFICATION_DISMISSED)
        val dismissPending = PendingIntent.getService(
            this,
            4,
            dismissIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )

        return builder
            .setContentTitle("Домашний интернет · $ssid")
            .setContentText("Маршрутизация на паузе в домашней сети · Включится вне Wi-Fi")
            .setSmallIcon(R.drawable.ic_tachyon_bolt)
            .setOngoing(false)
            .setOnlyAlertOnce(true)
            .setDeleteIntent(dismissPending)
            .setContentIntent(openPending)
            .addAction(forceAction)
            .addAction(stopAction)
            .build()
    }

    private fun buildNotification(statsLine: String? = null): Notification {
        val openAppIntent = Intent(this, MainActivity::class.java).apply {
            flags = Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP
        }
        val openPending = PendingIntent.getActivity(
            this,
            0,
            openAppIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )

        val stopIntent = Intent(this, TachyonVpnService::class.java).setAction(ACTION_STOP)
        val stopPending = PendingIntent.getService(
            this,
            1,
            stopIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )

        val nextIntent = Intent(this, TachyonVpnService::class.java).setAction(ACTION_NEXT_SERVER)
        val nextPending = PendingIntent.getService(
            this,
            2,
            nextIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )

        val dismissIntent = Intent(this, TachyonVpnService::class.java).setAction(ACTION_NOTIFICATION_DISMISSED)
        val dismissPending = PendingIntent.getService(
            this,
            4,
            dismissIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )

        val builder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            Notification.Builder(this, CHANNEL_ID)
        } else {
            @Suppress("DEPRECATION")
            Notification.Builder(this)
        }

        val modeBadge = when (TunnelStateHolder.activeDataplane) {
            MODE_EBPF -> " [eBPF]"
            MODE_TPROXY -> " [TPROXY]"
            "proxy_only" -> " [Proxy]"
            else -> ""
        }
        val title = if (currentServerName.isNotEmpty()) {
            "Tachyon$modeBadge · $currentServerName"
        } else {
            "${getString(R.string.notification_title)}$modeBadge"
        }

        val stopAction = Notification.Action.Builder(
            android.R.drawable.ic_menu_close_clear_cancel,
            "Отключить",
            stopPending,
        ).build()

        val nextAction = Notification.Action.Builder(
            android.R.drawable.ic_media_next,
            "След. сервер",
            nextPending,
        ).build()

        return builder
            .setContentTitle(title)
            .setContentText(statsLine ?: getString(R.string.notification_text))
            .setSmallIcon(R.drawable.ic_tachyon_bolt)
            .setOngoing(false)
            .setOnlyAlertOnce(true)
            .setDeleteIntent(dismissPending)
            .setContentIntent(openPending)
            .addAction(stopAction)
            .addAction(nextAction)
            .build()
    }

    @Suppress("DEPRECATION")
    private fun resolvePackageUids(packages: List<String>): List<Int> {
        if (packages.isEmpty()) return emptyList()
        val pm = packageManager
        val out = ArrayList<Int>(packages.size)
        for (pkg in packages) {
            val uid = runCatching {
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
                    pm.getPackageUid(pkg, 0)
                } else {
                    pm.getApplicationInfo(pkg, 0).uid
                }
            }.getOrDefault(-1)
            if (uid >= 0 && !out.contains(uid)) {
                out.add(uid)
            }
        }
        return out
    }

    private fun buildRootDataplaneSpec(
        mode: String,
        allowedPackages: List<String>,
        disallowedPackages: List<String>,
        bypassLan: Boolean,
        hasIpv6: Boolean,
        rootDnsHijack: Boolean,
        rootUdpProxy: Boolean,
    ): RootDataplaneSpec {
        val (uidMode, uids) = when {
            allowedPackages.isNotEmpty() -> "allow" to resolvePackageUids(allowedPackages)
            disallowedPackages.isNotEmpty() -> "deny" to resolvePackageUids(disallowedPackages)
            else -> "all" to emptyList()
        }
        val bypass = if (bypassLan) {
            NetworkRouteUtils.collectLocalBypassCidrs()
        } else {
            NetworkRouteUtils.LocalBypassSnapshot(
                v4 = emptyList(),
                v6 = emptyList(),
                tetherIfaces = emptyList(),
                dynamicSignature = "",
            )
        }
        return RootDataplaneSpec(
            mode = mode,
            socksPort = LOCAL_MIXED_PORT,
            dnsPort = LOCAL_DNS_PORT,
            bridgeTcpPort = ROOT_BRIDGE_TCP_PORT,
            bridgeUdpPort = ROOT_BRIDGE_UDP_PORT,
            appUid = applicationInfo.uid,
            uidMode = uidMode,
            uids = uids,
            hijackDns = rootDnsHijack,
            udpProxy = rootUdpProxy,
            ipv6 = hasIpv6,
            bypassV4 = bypass.v4,
            bypassV6 = bypass.v6,
        )
    }

    private fun ensureTunInboundInConfig(config: String, mtu: Int, hasIpv6: Boolean): String {
        return runCatching {
            val root = JSONObject(config)
            val inbounds = root.optJSONArray("inbounds") ?: JSONArray().also { root.put("inbounds", it) }
            var hasTun = false
            val filtered = JSONArray()
            for (i in 0 until inbounds.length()) {
                val item = inbounds.optJSONObject(i) ?: continue
                val t = item.optString("type")
                val tag = item.optString("tag")
                if (t == "tun") hasTun = true
                if (tag == "dns-in" || tag == "dns-in6") continue
                filtered.put(item)
            }
            if (!hasTun) {
                val addrs = JSONArray().apply {
                    put("172.19.0.1/30")
                    if (hasIpv6) put("fdfe:dcba:9876::1/126")
                }
                val tun = JSONObject().apply {
                    put("type", "tun")
                    put("tag", "tun-in")
                    put("address", addrs)
                    if (hasIpv6) put("route_address", JSONArray(listOf("0.0.0.0/0", "::/0")))
                    put("mtu", mtu.coerceIn(1280, 1500))
                    put("auto_route", false)
                    put("strict_route", false)
                    put("stack", "system")
                }
                val newInbounds = JSONArray().apply {
                    put(tun)
                    for (i in 0 until filtered.length()) put(filtered.get(i))
                }
                root.put("inbounds", newInbounds)
            } else {
                root.put("inbounds", filtered)
            }
            val route = root.optJSONObject("route")
            val rules = route?.optJSONArray("rules")
            if (rules != null) {
                val cleanedRules = JSONArray()
                for (i in 0 until rules.length()) {
                    val rule = rules.optJSONObject(i) ?: continue
                    val action = rule.optString("action")
                    if (action == "reject") {
                        val inbStr = rule.optString("inbound", "")
                        if (inbStr == "dns-in" || inbStr == "dns-in6") continue
                        val inbArr = rule.optJSONArray("inbound")
                        if (inbArr != null) {
                            val keptTags = JSONArray()
                            var hadDnsTag = false
                            for (j in 0 until inbArr.length()) {
                                val t = inbArr.optString(j)
                                if (t == "dns-in" || t == "dns-in6") {
                                    hadDnsTag = true
                                } else if (t.isNotEmpty()) {
                                    keptTags.put(t)
                                }
                            }
                            if (hadDnsTag) {
                                if (keptTags.length() == 0) continue
                                rule.put("inbound", keptTags)
                            }
                        }
                    }
                    cleanedRules.put(rule)
                }
                route.put("rules", cleanedRules)
            }
            root.toString()
        }.getOrDefault(config)
    }

    private fun activateRootDataplaneWithFallback(
        config: String,
        allowedPackages: List<String>,
        disallowedPackages: List<String>,
        serverName: String,
        mtu: Int,
        tunnelMode: String,
        bypassLan: Boolean,
        hasIpv6: Boolean,
        rootDnsHijack: Boolean,
        rootUdpProxy: Boolean,
        rootFallback: Boolean,
        coreGen: Long,
    ): Boolean {
        val onExit: (Int) -> Unit = { exitCode ->
            if (startGeneration.get() == coreGen && !stopRequested.get()) {
                lifecycleExecutor.execute {
                    if (startGeneration.get() == coreGen && !stopRequested.get()) {
                        stopTunnel()
                        TunnelStateHolder.update(
                            TunnelStateHolder.State.Failed,
                            "root-помощник завершился (код $exitCode)",
                            pausedWifi = "",
                        )
                        runCatching { TachyonAppWidget.updateAll(this) }
                        stopSelf()
                    }
                }
            }
        }

        val spec1 = buildRootDataplaneSpec(
            mode = tunnelMode,
            allowedPackages = allowedPackages,
            disallowedPackages = disallowedPackages,
            bypassLan = bypassLan,
            hasIpv6 = hasIpv6,
            rootDnsHijack = rootDnsHijack,
            rootUdpProxy = rootUdpProxy,
        )
        var res = rootDataplane.start(this, spec1, onExit)
        var notice = ""

        if (!res.ok && tunnelMode == MODE_EBPF && rootFallback) {
            val ebpfReason = res.error
            Log.w(TAG, "eBPF не запустился ($ebpfReason), пробуем TPROXY")
            val spec2 = spec1.copy(mode = MODE_TPROXY)
            res = rootDataplane.start(this, spec2, onExit)
            if (res.ok) {
                notice = "eBPF недоступен ($ebpfReason), включён TPROXY"
            }
        }

        if (res.ok) {
            if (stopRequested.get() || startGeneration.get() != coreGen) {
                runCatching { rootDataplane.stop(this) }
                return false
            }
            running = true
            pausedByWifi = false
            lastActiveRootMode = res.mode
            TunnelStateHolder.activeDataplane = res.mode
            TunnelStateHolder.activeUdpMode = res.udpMode
            TunnelStateHolder.fallbackNotice = notice
            TunnelStateHolder.update(TunnelStateHolder.State.Running, null, pausedWifi = "")
            return true
        }

        val failReason = res.error.ifBlank { "root-режим не запустился" }
        running = false
        lastActiveRootMode = ""
        runCatching { TachyonCore.stop() }
        stopWifiWatcher()
        stopNetworkWatcher()

        if (rootFallback && !stopRequested.get() && startGeneration.get() == coreGen) {
            if (VpnService.prepare(this) == null) {
                TunnelStateHolder.fallbackNotice = "Root-режим недоступен ($failReason), переключено на VPN"
                val vpnConfig = ensureTunInboundInConfig(config, mtu, hasIpv6)
                return startTunnel(
                    config = vpnConfig,
                    allowedPackages = allowedPackages,
                    disallowedPackages = disallowedPackages,
                    serverName = serverName,
                    mtu = mtu,
                    proxyOnly = false,
                    tunnelMode = MODE_VPN,
                    bypassLan = bypassLan,
                    rootDnsHijack = rootDnsHijack,
                    rootUdpProxy = rootUdpProxy,
                    rootFallback = false,
                    gen = coreGen,
                )
            } else if (TunnelStateHolder.hasCommandListeners()) {
                TunnelStateHolder.fallbackNotice = "Root-режим недоступен ($failReason), требуется разрешение VPN"
                TunnelStateHolder.update(TunnelStateHolder.State.Stopped, null, pausedWifi = "")
                TunnelStateHolder.dispatchCommand("fallback_to_vpn")
                runCatching { TachyonAppWidget.updateAll(this) }
                stopVpnForeground()
                stopSelf()
                return false
            }
        }

        TunnelStateHolder.update(TunnelStateHolder.State.Failed, failReason, pausedWifi = "")
        runCatching { TachyonAppWidget.updateAll(this) }
        stopVpnForeground()
        stopSelf()
        return false
    }

    /**
     * Вызывается из нативного ядра (JNI) для определения UID приложения,
     * владеющего TCP/UDP-соединением, через штатный API Android 10+ (API 29+).
     */
    @Suppress("unused")
    fun findConnectionOwnerUid(
        protocol: Int,
        srcIp: String,
        srcPort: Int,
        dstIp: String,
        dstPort: Int,
    ): Int {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.Q) return -1
        val cm = getSystemService(ConnectivityManager::class.java) ?: return -1
        val localAddr = runCatching { InetAddress.getByName(srcIp) }.getOrNull() ?: return -1
        val remoteAddr = runCatching { InetAddress.getByName(dstIp) }.getOrNull() ?: return -1
        val local = InetSocketAddress(localAddr, srcPort.coerceIn(0, 65535))
        val remote = InetSocketAddress(remoteAddr, dstPort.coerceIn(0, 65535))
        val uid = runCatching { cm.getConnectionOwnerUid(protocol, local, remote) }.getOrDefault(-1)
        if (uid >= 0) return uid
        if (protocol == OsConstants.IPPROTO_UDP && dstPort != 0) {
            val wildcard = if (localAddr is Inet6Address) "::" else "0.0.0.0"
            val anyRemote = runCatching {
                InetSocketAddress(InetAddress.getByName(wildcard), 0)
            }.getOrNull()
            if (anyRemote != null) {
                val fallback = runCatching {
                    cm.getConnectionOwnerUid(protocol, local, anyRemote)
                }.getOrDefault(-1)
                if (fallback >= 0) return fallback
            }
        }
        return -1
    }

    @Suppress("DEPRECATION")
    private fun syncUidPackagesToCore() {
        val manager = packageManager
        val packages = runCatching { manager.getInstalledPackages(0) }.getOrNull() ?: return
        val map = JSONObject()
        for (info in packages) {
            val uid = info.applicationInfo?.uid ?: continue
            val pkg = info.packageName
            if (uid >= 0 && !pkg.isNullOrEmpty() && !map.has(uid.toString())) {
                map.put(uid.toString(), pkg)
            }
        }
        TachyonCore.updateUidPackages(map.toString())
    }

    companion object {
        private const val TAG = "TachyonVpnService"
        const val CHANNEL_ID = "tachyon_vpn"
        private const val NOTIFICATION_ID = 4711
        private const val MTU = 1400
        private const val TUN_ADDRESS = "172.19.0.1"
        private const val TUN_PREFIX = 30
        private const val DNS_SERVER = "1.1.1.1"
        private const val PROTECT_SOCKET_NAME = "tachyon-protect.sock"
        private const val LOG_FILE_NAME = "tachyon.log"
        const val LAST_SESSION_FILE = "last-session.json"

        private const val LOCAL_MIXED_PORT = 2080
        private const val LOCAL_DNS_PORT = 1053
        private const val ROOT_BRIDGE_TCP_PORT = 2081
        private const val ROOT_BRIDGE_UDP_PORT = 2082

        const val MODE_VPN = "vpn"
        const val MODE_EBPF = "ebpf"
        const val MODE_TPROXY = "tproxy"

        const val ACTION_START = "app.tachyon.proxy.START"
        const val ACTION_STOP = "app.tachyon.proxy.STOP"
        const val ACTION_NEXT_SERVER = "app.tachyon.proxy.NEXT_SERVER"
        const val ACTION_RECHECK_WIFI = "app.tachyon.proxy.RECHECK_WIFI"
        const val ACTION_FORCE_RESUME = "app.tachyon.proxy.FORCE_RESUME"
        const val ACTION_NOTIFICATION_DISMISSED = "app.tachyon.proxy.NOTIFICATION_DISMISSED"

        const val EXTRA_CONFIG = "config"
        const val EXTRA_SERVER_NAME = "server_name"
        const val EXTRA_MTU = "mtu"
        const val EXTRA_PROXY_ONLY = "proxy_only"
        const val EXTRA_TUNNEL_MODE = "tunnel_mode"
        const val EXTRA_BYPASS_LAN = "bypass_lan"
        const val EXTRA_ROOT_DNS_HIJACK = "root_dns_hijack"
        const val EXTRA_ROOT_UDP_PROXY = "root_udp_proxy"
        const val EXTRA_ROOT_FALLBACK = "root_fallback"
        const val EXTRA_FORCE_START = "force_start"
        const val EXTRA_CLEAR_FORCE_OVERRIDE = "clear_force_override"
        const val EXTRA_FOREGROUND_REQUIRED = "fg_required"
        const val EXTRA_ALLOWED_PACKAGES = "allowed_packages"
        const val EXTRA_DISALLOWED_PACKAGES = "disallowed_packages"

        fun normalizeTunnelMode(raw: String?): String = when (raw?.trim()?.lowercase()) {
            MODE_EBPF -> MODE_EBPF
            MODE_TPROXY -> MODE_TPROXY
            else -> MODE_VPN
        }

        /** Создаёт Intent для запуска сервиса с готовой конфигурацией. */
        fun startIntent(context: android.content.Context, config: String): Intent =
            Intent(context, TachyonVpnService::class.java).apply {
                action = ACTION_START
                putExtra(EXTRA_CONFIG, config)
            }
    }
}
