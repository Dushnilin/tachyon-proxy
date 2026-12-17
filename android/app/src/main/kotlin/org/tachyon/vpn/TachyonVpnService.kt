package org.tachyon.vpn

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Intent
import android.content.pm.ServiceInfo
import android.net.ConnectivityManager
import android.net.IpPrefix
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
import android.util.Log
import app.tachyon.tachyon_proxy.MainActivity
import app.tachyon.tachyon_proxy.R
import org.json.JSONArray
import org.json.JSONObject
import java.io.File
import java.net.Inet4Address
import java.net.InetAddress
import java.net.NetworkInterface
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

    private var coreThread: Thread? = null
    private var protectThread: Thread? = null
    private var statsThread: Thread? = null
    @Volatile
    private var wifiWatchThread: Thread? = null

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

    override fun onCreate() {
        super.onCreate()
        TachyonCore.ensureInitialized(applicationContext)
        createNotificationChannel()
        WifiSsidHelper.ensureRegistered(applicationContext)
        WifiSsidHelper.setOnWifiEventListener {
            if (starting || watcherActive || running || pausedByWifi) {
                lifecycleExecutor.execute {
                    if (watcherActive || running || pausedByWifi) {
                        runCatching { evaluateHomeWifiState() }
                    }
                }
            }
        }
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        when (intent?.action) {
            ACTION_STOP -> {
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
                if (starting || watcherActive || running || pausedByWifi) {
                    lifecycleExecutor.execute {
                        if (watcherActive || running || pausedByWifi) {
                            runCatching { evaluateHomeWifiState() }
                        }
                    }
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
                var config = intent?.getStringExtra(EXTRA_CONFIG)
                var allowedPackages =
                    intent?.getStringArrayListExtra(EXTRA_ALLOWED_PACKAGES).orEmpty()
                var disallowedPackages =
                    intent?.getStringArrayListExtra(EXTRA_DISALLOWED_PACKAGES).orEmpty()
                var serverName = intent?.getStringExtra(EXTRA_SERVER_NAME).orEmpty()
                var mtu = intent?.getIntExtra(EXTRA_MTU, MTU) ?: MTU
                var proxyOnly = intent?.getBooleanExtra(EXTRA_PROXY_ONLY, false) ?: false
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
                            allowedPackages = jsonArrayToList(obj.optJSONArray("allowed"))
                            disallowedPackages = jsonArrayToList(obj.optJSONArray("disallowed"))
                        }
                    }
                }

                if (config.isNullOrBlank()) {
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

                val wasActiveOrStarting = running || starting || coreThread?.isAlive == true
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
                            coreThread?.isAlive == true ||
                            tunDescriptor != null ||
                            protectThread != null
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

                        saveSessionToDisk(
                            resolvedConfig,
                            resolvedAllowed,
                            resolvedDisallowed,
                            resolvedServerName,
                            resolvedMtu,
                            resolvedProxyOnly,
                        )

                        val currentSsid = WifiSsidHelper.getCurrentWifiSsid(this)
                        if (forceStart) {
                            if (currentSsid.isNotEmpty()) {
                                forceOverrideWifiSsid = currentSsid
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

                        val (homeWifiMode, trustedSsids) = WifiSsidHelper.readHomeWifiConfig(filesDir)
                        val shouldPauseNow = !forceStart &&
                            homeWifiMode &&
                            currentSsid.isNotEmpty() &&
                            WifiSsidHelper.matchesTrustedWifi(currentSsid, trustedSsids) &&
                            !currentSsid.equals(forceOverrideWifiSsid, ignoreCase = true)

                        if (shouldPauseNow) {
                            enterHomeWifiPause(currentSsid)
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
                                myGen,
                            )
                            if (started) {
                                startWifiWatcher()
                            }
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
    ) {
        runCatching {
            val sessionJson = JSONObject().apply {
                put("config", config)
                put("serverName", serverName)
                put("mtu", mtu)
                put("proxyOnly", proxyOnly)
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
                }
                return
            }
        }
        startForeground(NOTIFICATION_ID, notification)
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
        stopCoreAndTunOnly()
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
        val (homeWifiMode, _) = WifiSsidHelper.readHomeWifiConfig(filesDir)
        if (!homeWifiMode) {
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
                runCatching { evaluateHomeWifiState() }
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
        val (homeWifiMode, trustedSsids) = WifiSsidHelper.readHomeWifiConfig(filesDir)
        val currentSsid = WifiSsidHelper.getCurrentWifiSsid(this)

        if (forceOverridePendingSsid) {
            val now = SystemClock.elapsedRealtime()
            if (currentSsid.isNotEmpty()) {
                forceOverrideWifiSsid = currentSsid
                forceOverridePendingSsid = false
                forceOverridePendingDeadlineMs = 0L
            } else if (!WifiSsidHelper.isWifiConnected(this) || now > forceOverridePendingDeadlineMs) {
                forceOverridePendingSsid = false
                forceOverridePendingDeadlineMs = 0L
            }
        }

        if (forceOverrideWifiSsid.isNotEmpty() &&
            !currentSsid.equals(forceOverrideWifiSsid, ignoreCase = true)
        ) {
            forceOverrideWifiSsid = ""
        }

        val shouldPause = homeWifiMode &&
            currentSsid.isNotEmpty() &&
            WifiSsidHelper.matchesTrustedWifi(currentSsid, trustedSsids) &&
            !currentSsid.equals(forceOverrideWifiSsid, ignoreCase = true)

        if (shouldPause) {
            if (running || !pausedByWifi) {
                Log.i(TAG, "Домашний Wi-Fi '$currentSsid' обнаружен: ставим маршрутизацию на авто-паузу")
                enterHomeWifiPause(currentSsid)
            } else if (pausedByWifi && TunnelStateHolder.pausedByWifiSsid != currentSsid) {
                TunnelStateHolder.update(TunnelStateHolder.State.Stopped, null, pausedWifi = currentSsid)
                if (!notificationDismissed) {
                    val manager = getSystemService(NotificationManager::class.java)
                    manager?.notify(NOTIFICATION_ID, buildHomeWifiStandbyNotification(currentSsid))
                }
            }
        } else if (pausedByWifi) {
            Log.i(TAG, "Выход из домашнего Wi-Fi: автоматически включаем маршрутизацию")
            resumeFromHomeWifi()
        }

        if (watcherActive) {
            if (homeWifiMode) {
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
        gen: Long = startGeneration.get(),
    ): Boolean {
        starting = true
        try {
            if (running || stopRequested.get() || startGeneration.get() != gen) return false

            currentServerName = serverName
            TunnelStateHolder.serverName = serverName
            TunnelStateHolder.update(TunnelStateHolder.State.Starting, null, pausedWifi = "")
            runCatching { TachyonAppWidget.updateAll(this) }

            saveSessionToDisk(config, allowedPackages, disallowedPackages, serverName, mtu, proxyOnly)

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

            val coreTunFd: Int
            val activeProtectPath: String

            if (proxyOnly) {
                coreTunFd = -1
                activeProtectPath = ""
            } else {
                val builder = Builder()
                    .setMtu(mtu.coerceIn(1280, 9000))
                    .addAddress(TUN_ADDRESS, TUN_PREFIX)
                    .addDnsServer(DNS_SERVER)

                var allowLan = false
                var hasIpv6 = false
                runCatching {
                    val root = JSONObject(config)
                    val inbounds = root.optJSONArray("inbounds")
                    if (inbounds != null) {
                        for (i in 0 until inbounds.length()) {
                            val inb = inbounds.optJSONObject(i) ?: continue
                            val inbType = inb.optString("type")
                            if (inbType == "mixed" || inbType == "http" || inbType == "socks") {
                                val listen = inb.optString("listen").trim()
                                if (listen == "0.0.0.0" || listen == "::") {
                                    allowLan = true
                                }
                                continue
                            }
                            if (inbType == "tun") {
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

                if (allowLan) {
                    runCatching { builder.allowBypass() }
                    val excludedLanCidrs = collectLanExcludedCidrs()
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                        builder.addRoute("0.0.0.0", 0)
                        for ((exIp, exPrefix) in excludedLanCidrs) {
                            runCatching {
                                builder.excludeRoute(IpPrefix(InetAddress.getByName(exIp), exPrefix))
                            }.onFailure {
                                Log.w(TAG, "excludeRoute($exIp/$exPrefix) не применился", it)
                            }
                        }
                    } else {
                        for ((routeIp, routePrefix) in subtractIpv4Cidrs(excludedLanCidrs)) {
                            builder.addRoute(routeIp, routePrefix)
                        }
                    }
                    if (hasIpv6) {
                        builder.addRoute("::", 0)
                        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                            runCatching { builder.excludeRoute(IpPrefix(InetAddress.getByName("fc00::"), 7)) }
                            runCatching { builder.excludeRoute(IpPrefix(InetAddress.getByName("fe80::"), 10)) }
                        }
                    }
                } else {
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
            }

            running = true
            pausedByWifi = false
            val coreGen = gen
            coreThread = Thread({
                val code = TachyonCore.start(
                    config,
                    coreTunFd,
                    activeProtectPath,
                    logFile.absolutePath,
                )
                if (startGeneration.get() != coreGen) {
                    return@Thread
                }
                if (code != 0) {
                    running = false
                    runCatching { TachyonCore.protectClose() }
                    protectThread?.interrupt()
                    runCatching { protectThread?.join(300) }
                    protectThread = null
                    closeTun()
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
                } else if (stopRequested.get()) {
                    running = false
                    runCatching { TachyonCore.stop() }
                    runCatching { TachyonCore.protectClose() }
                    protectThread?.interrupt()
                    runCatching { protectThread?.join(300) }
                    protectThread = null
                    closeTun()
                    stopWifiWatcher()
                    stopNetworkWatcher()
                    TunnelStateHolder.update(TunnelStateHolder.State.Stopped, null, pausedWifi = "")
                    runCatching { TachyonAppWidget.updateAll(this) }
                    stopVpnForeground()
                    stopSelf()
                } else {
                    running = true
                    pausedByWifi = false
                    TunnelStateHolder.update(TunnelStateHolder.State.Running, null, pausedWifi = "")
                    runCatching { TachyonAppWidget.updateAll(this) }
                    startStatsLoop()
                }
            }, "tachyon-core").apply {
                isDaemon = true
                start()
            }
            return true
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
                if (running) {
                    runCatching { setUnderlyingNetworks(arrayOf(network)) }
                }
                TunnelStateHolder.dispatchCommand("network_changed")
                lifecycleExecutor.execute {
                    runCatching {
                        TachyonCore.updateNetworkState(WifiSsidHelper.collectNetworkStateJson(this@TachyonVpnService))
                    }
                    runCatching { evaluateHomeWifiState() }
                }
            }

            override fun onLost(network: Network) {
                if (activeNetworkHandle == network.networkHandle) {
                    val nextPhys = resolvePhysicalNetwork(manager, exclude = network)
                    underlyingNetwork = nextPhys
                    activeNetworkHandle = nextPhys?.networkHandle
                    if (running) {
                        runCatching {
                            setUnderlyingNetworks(if (nextPhys != null) arrayOf(nextPhys) else null)
                        }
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
        val cb = networkCallback ?: return
        networkCallback = null
        underlyingNetwork = null
        activeNetworkHandle = null
        runCatching {
            getSystemService(ConnectivityManager::class.java)?.unregisterNetworkCallback(cb)
        }.onFailure { Log.w(TAG, "не удалось отписать networkCallback", it) }
    }

    /** Останавливает только ядро и закрывает TUN, не завершая сам сервис. */
    private fun stopCoreAndTunOnly() {
        running = false
        statsThread?.interrupt()
        statsThread = null

        runCatching { TachyonCore.stop() }
            .onFailure { Log.e(TAG, "остановка ядра не удалась", it) }
        runCatching { TachyonCore.protectClose() }

        runCatching { coreThread?.join(2000) }
        coreThread = null

        protectThread?.interrupt()
        runCatching { protectThread?.join(300) }
        protectThread = null

        closeTun()
        runCatching { setUnderlyingNetworks(null) }
    }

    /** Полностью останавливает туннель, фоновый наблюдатель и освобождает ресурсы. */
    fun stopTunnel() {
        pausedByWifi = false
        stopWifiWatcher()
        stopNetworkWatcher()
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
        stopCoreAndTunOnly()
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

        val title = if (currentServerName.isNotEmpty()) {
            "Tachyon · $currentServerName"
        } else {
            getString(R.string.notification_title)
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

    private fun parseIpv4Cidr(ipStr: String, prefix: Int): Pair<Long, Long>? {
        if (prefix !in 0..32) return null
        val addr = runCatching { InetAddress.getByName(ipStr) }.getOrNull() as? Inet4Address ?: return null
        val b = addr.address
        val raw = ((b[0].toLong() and 0xFFL) shl 24) or
            ((b[1].toLong() and 0xFFL) shl 16) or
            ((b[2].toLong() and 0xFFL) shl 8) or
            (b[3].toLong() and 0xFFL)
        val mask = if (prefix == 0) 0L else (0xFFFFFFFFL shl (32 - prefix)) and 0xFFFFFFFFL
        val start = raw and mask
        val end = start or (mask.inv() and 0xFFFFFFFFL)
        return start to end
    }

    private fun longToIpv4(ip: Long): String =
        "${(ip shr 24) and 0xFF}.${(ip shr 16) and 0xFF}.${(ip shr 8) and 0xFF}.${ip and 0xFF}"

    private fun collectLanExcludedCidrs(): List<Pair<String, Int>> {
        val cidrs = linkedSetOf(
            "10.0.0.0" to 8,
            "169.254.0.0" to 16,
            "172.16.0.0" to 15,
            "172.18.0.0" to 16,
            "172.20.0.0" to 14,
            "172.24.0.0" to 13,
            "192.168.0.0" to 16,
        )
        // Не затрагиваем адрес TUN (172.19.0.1/30) и FakeIP (198.18.0.0/15).
        val reservedTun = parseIpv4Cidr("172.19.0.0", 16)!!
        val reservedFakeIp = parseIpv4Cidr("198.18.0.0", 15)!!
        runCatching {
            val ifaces = NetworkInterface.getNetworkInterfaces() ?: return@runCatching
            while (ifaces.hasMoreElements()) {
                val iface = ifaces.nextElement()
                val name = iface.name.lowercase()
                if (name == "lo" ||
                    name.startsWith("tun") ||
                    name.startsWith("ppp") ||
                    name.startsWith("wg") ||
                    !iface.isUp ||
                    iface.isLoopback
                ) {
                    continue
                }
                for (ia in iface.interfaceAddresses) {
                    val addr = ia.address as? Inet4Address ?: continue
                    if (addr.isLoopbackAddress) continue
                    val prefix = ia.networkPrefixLength.toInt().coerceIn(8, 30)
                    val interval = parseIpv4Cidr(addr.hostAddress ?: continue, prefix) ?: continue
                    val overlapsTun = interval.first <= reservedTun.second && interval.second >= reservedTun.first
                    val overlapsFake = interval.first <= reservedFakeIp.second && interval.second >= reservedFakeIp.first
                    if (!overlapsTun && !overlapsFake) {
                        cidrs.add(longToIpv4(interval.first) to prefix)
                    }
                }
            }
        }
        return cidrs.toList()
    }

    private fun subtractIpv4Cidrs(excludedCidrs: List<Pair<String, Int>>): List<Pair<String, Int>> {
        val intervals = excludedCidrs.mapNotNull { (ip, prefix) -> parseIpv4Cidr(ip, prefix) }
        if (intervals.isEmpty()) return listOf("0.0.0.0" to 0)
        val out = ArrayList<Pair<String, Int>>(64)
        fun walk(start: Long, prefix: Int) {
            val size = 1L shl (32 - prefix)
            val end = start + size - 1L
            var anyOverlap = false
            for ((exStart, exEnd) in intervals) {
                if (exStart <= start && exEnd >= end) {
                    return
                }
                if (exStart <= end && exEnd >= start) {
                    anyOverlap = true
                }
            }
            if (!anyOverlap) {
                out.add(longToIpv4(start) to prefix)
                return
            }
            if (prefix >= 32) return
            val half = size ushr 1
            walk(start, prefix + 1)
            walk(start + half, prefix + 1)
        }
        walk(0L, 0)
        return out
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
        const val EXTRA_FORCE_START = "force_start"
        const val EXTRA_ALLOWED_PACKAGES = "allowed_packages"
        const val EXTRA_DISALLOWED_PACKAGES = "disallowed_packages"

        /** Создаёт Intent для запуска сервиса с готовой конфигурацией. */
        fun startIntent(context: android.content.Context, config: String): Intent =
            Intent(context, TachyonVpnService::class.java).apply {
                action = ACTION_START
                putExtra(EXTRA_CONFIG, config)
            }
    }
}
