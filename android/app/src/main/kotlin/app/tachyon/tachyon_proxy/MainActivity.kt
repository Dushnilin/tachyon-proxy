package app.tachyon.tachyon_proxy

import android.content.Context
import android.content.Intent
import android.content.pm.ApplicationInfo
import android.content.pm.PackageManager
import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.drawable.BitmapDrawable
import android.net.ConnectivityManager
import android.net.NetworkCapabilities
import android.net.VpnService
import android.os.Build
import android.os.Bundle
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import android.util.Base64
import android.util.LruCache
import androidx.activity.result.contract.ActivityResultContracts
import io.flutter.embedding.android.FlutterFragmentActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import org.tachyon.vpn.CrashReporter
import org.tachyon.vpn.QrScannerActivity
import org.tachyon.vpn.RootDataplaneController
import org.tachyon.vpn.TachyonCore
import org.tachyon.vpn.TachyonVpnService
import org.tachyon.vpn.TunnelStateHolder
import org.tachyon.vpn.WifiSsidHelper
import org.json.JSONObject
import java.io.ByteArrayOutputStream
import java.io.File
import java.security.KeyStore
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors
import java.util.concurrent.RejectedExecutionException
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec

/**
 * Мост между Flutter и нативным слоем.
 *
 * Два канала:
 *  - `app.tachyon.proxy/vpn` — команды: проверить конфигурацию, поднять и
 *    остановить туннель, узнать состояние, прочитать журнал;
 *  - `app.tachyon.proxy/events` — события: смена состояния туннеля.
 *
 * Нативные вызовы блокирующие, поэтому `check` и `version` уходят в
 * отдельный поток: главный поток Flutter ждать не должен.
 */
class MainActivity : FlutterFragmentActivity() {

    private var eventSink: EventChannel.EventSink? = null
    private var pendingCmd: String? = null
    private var pendingDeepLink: String? = null

    /** Запрос, ждущий разрешения на VPN. */
    private var pendingStart: PendingStart? = null
    private var pendingQrResult: MethodChannel.Result? = null
    private var pendingFileResult: MethodChannel.Result? = null
    private var pendingWifiPermResult: MethodChannel.Result? = null
    private var pendingInstallApkFileName: String? = null
    private val secureVaultLock = Any()

    private val ioExecutor: ExecutorService = Executors.newFixedThreadPool(4) { r ->
        Thread(r, "tachyon-io").apply { isDaemon = true }
    }
    private val iconExecutor: ExecutorService = Executors.newFixedThreadPool(3) { r ->
        Thread(r, "tachyon-icon").apply { isDaemon = true }
    }

    private fun submitTask(executor: ExecutorService, task: Runnable) {
        if (executor.isShutdown || isFinishing || isDestroyed) return
        try {
            executor.execute(task)
        } catch (_: RejectedExecutionException) {
            // Исполнитель уже остановлен в onDestroy().
        }
    }

    /** Выбор конфигурационного файла (.conf / .fptn / .json / .txt) через системный пикер. */
    private val filePickerLauncher =
        registerForActivityResult(ActivityResultContracts.StartActivityForResult()) { answer ->
            val res = pendingFileResult
            pendingFileResult = null
            if (res == null) return@registerForActivityResult
            if (answer.resultCode != RESULT_OK) {
                res.success(null)
                return@registerForActivityResult
            }
            val uri = answer.data?.data
            if (uri == null) {
                res.success(null)
                return@registerForActivityResult
            }
            submitTask(ioExecutor, Runnable {
                val parsed = readContentUriMap(uri)
                runOnUiThread {
                    if (!isFinishing && !isDestroyed) res.success(parsed)
                }
            })
        }

    /** Запрос разрешения геолокации для чтения SSID Wi-Fi в режиме «Домашний интернет». */
    private val wifiPermissionLauncher =
        registerForActivityResult(ActivityResultContracts.RequestMultiplePermissions()) { _ ->
            val res = pendingWifiPermResult
            pendingWifiPermResult = null
            res?.success(WifiSsidHelper.hasLocationPermission(this))
        }

    /**
     * Уведомление о туннеле нужно пользователю, но отказ на него не мешает
     * работе: сервис остаётся foreground-состоянием.
     */
    private val notificationPermission =
        registerForActivityResult(ActivityResultContracts.RequestPermission()) { granted ->
            if (!granted) {
                android.util.Log.i("Tachyon", "уведомления запрещены")
            }
        }

    /** Результат сканирования QR-кода (камера или галерея). */
    private val qrScannerLauncher =
        registerForActivityResult(ActivityResultContracts.StartActivityForResult()) { answer ->
            val res = pendingQrResult
            pendingQrResult = null
            if (res == null) return@registerForActivityResult
            if (answer.resultCode == RESULT_OK) {
                val text = answer.data?.getStringExtra(QrScannerActivity.EXTRA_QR_RESULT)
                res.success(text)
            } else {
                res.success(null)
            }
        }

    /** Запрос разрешения на VPN: `onActivityResult` в новых SDK удалён. */
    private val vpnPermission =
        registerForActivityResult(ActivityResultContracts.StartActivityForResult()) { answer ->
            val pending = pendingStart
            pendingStart = null
            if (pending == null) return@registerForActivityResult

            if (answer.resultCode == RESULT_OK) {
                startTunnel(
                    pending.config,
                    pending.allowedApps,
                    pending.disallowedApps,
                    pending.serverName,
                    pending.mtu,
                    pending.proxyOnly,
                    pending.tunnelMode,
                    pending.bypassLan,
                    pending.rootDnsHijack,
                    pending.rootUdpProxy,
                    pending.rootFallback,
                    pending.forceStart,
                )
                pending.result.success(null)
            } else {
                TunnelStateHolder.update(TunnelStateHolder.State.Stopped, null)
                pending.result.success("разрешение VPN не выдано")
            }
        }

    private val stateListener = TunnelStateHolder.Listener { state, error ->
        val pausedWifi = TunnelStateHolder.pausedByWifiSsid
        val statusName = if (state == TunnelStateHolder.State.Stopped && pausedWifi.isNotEmpty()) {
            "paused_wifi"
        } else {
            when (state) {
                TunnelStateHolder.State.Stopped -> "disconnected"
                TunnelStateHolder.State.Starting -> "connecting"
                TunnelStateHolder.State.Running -> "connected"
                TunnelStateHolder.State.Failed -> "failed"
            }
        }
        runOnUiThread {
            eventSink?.success(
                mapOf(
                    "type" to "state",
                    "status" to statusName,
                    "error" to (error ?: ""),
                    "pausedWifiSsid" to pausedWifi,
                    "activeDataplane" to TunnelStateHolder.activeDataplane,
                    "activeUdpMode" to TunnelStateHolder.activeUdpMode,
                    "fallbackNotice" to TunnelStateHolder.fallbackNotice,
                ),
            )
        }
    }

    private val commandListener = TunnelStateHolder.CommandListener { cmd ->
        runOnUiThread {
            eventSink?.success(mapOf("type" to "cmd", "cmd" to cmd))
        }
    }

    private val iconCache = LruCache<String, ByteArray>(256)

    override fun onCreate(savedInstanceState: Bundle?) {
        CrashReporter.install(applicationContext)
        TachyonCore.ensureInitialized(applicationContext)
        super.onCreate(savedInstanceState)
        WifiSsidHelper.ensureRegistered(applicationContext)
        intent?.getStringExtra("cmd")?.let { cmd ->
            if (cmd == "dump_log") {
                dumpDiagnostics()
            } else {
                pendingCmd = cmd
            }
        }
        extractIncomingLink(intent) { link ->
            deliverIncomingLink(link)
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU &&
            checkSelfPermission(android.Manifest.permission.POST_NOTIFICATIONS) !=
            PackageManager.PERMISSION_GRANTED
        ) {
            notificationPermission.launch(android.Manifest.permission.POST_NOTIFICATIONS)
        }
    }

    override fun onResume() {
        super.onResume()
        val pendingApk = pendingInstallApkFileName
        if (!pendingApk.isNullOrEmpty() &&
            (Build.VERSION.SDK_INT < Build.VERSION_CODES.O || packageManager.canRequestPackageInstalls())
        ) {
            pendingInstallApkFileName = null
            launchApkInstallerIntent(pendingApk)
        }
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        intent.getStringExtra("cmd")?.let { cmd ->
            if (cmd == "dump_log") {
                dumpDiagnostics()
                return
            }
            val sink = eventSink
            if (sink != null) {
                runOnUiThread { sink.success(mapOf("type" to "cmd", "cmd" to cmd)) }
            } else {
                pendingCmd = cmd
            }
        }
        extractIncomingLink(intent) { link ->
            deliverIncomingLink(link)
        }
    }

    private fun deliverIncomingLink(link: String) {
        val sink = eventSink
        if (sink != null) {
            sink.success(mapOf("type" to "deeplink", "url" to link))
        } else {
            pendingDeepLink = link
        }
    }

    private fun extractIncomingLink(intent: Intent?, onResult: (String) -> Unit) {
        if (intent == null) return
        when (intent.action) {
            Intent.ACTION_VIEW -> {
                val uri = intent.data
                val fallbackData = intent.dataString?.trim()
                if (uri != null && (uri.scheme == "content" || uri.scheme == "file")) {
                    submitTask(ioExecutor, Runnable {
                        val content = readContentUriMap(uri)?.get("content")?.trim()
                        val resolved = if (!content.isNullOrEmpty()) content else fallbackData
                        if (!resolved.isNullOrEmpty()) {
                            runOnUiThread {
                                if (!isFinishing && !isDestroyed) onResult(resolved)
                            }
                        }
                    })
                } else if (!fallbackData.isNullOrEmpty()) {
                    onResult(fallbackData)
                }
            }
            Intent.ACTION_SEND -> {
                val text = intent.getStringExtra(Intent.EXTRA_TEXT)?.trim()
                if (!text.isNullOrEmpty()) {
                    onResult(text)
                    return
                }
                @Suppress("DEPRECATION")
                val streamUri = intent.getParcelableExtra<android.net.Uri>(Intent.EXTRA_STREAM)
                if (streamUri != null) {
                    submitTask(ioExecutor, Runnable {
                        val content = readContentUriMap(streamUri)?.get("content")?.trim()
                        if (!content.isNullOrEmpty()) {
                            runOnUiThread {
                                if (!isFinishing && !isDestroyed) onResult(content)
                            }
                        }
                    })
                }
            }
        }
    }

    private fun readContentUriMap(uri: android.net.Uri): Map<String, String>? {
        return runCatching {
            val maxBytes = 4 * 1024 * 1024
            var displayName = uri.lastPathSegment.orEmpty()
            contentResolver.query(uri, null, null, null, null)?.use { cursor ->
                val nameIdx = cursor.getColumnIndex(android.provider.OpenableColumns.DISPLAY_NAME)
                val sizeIdx = cursor.getColumnIndex(android.provider.OpenableColumns.SIZE)
                if (cursor.moveToFirst()) {
                    if (nameIdx >= 0) {
                        displayName = cursor.getString(nameIdx).orEmpty()
                    }
                    if (sizeIdx >= 0 && !cursor.isNull(sizeIdx) && cursor.getLong(sizeIdx) > maxBytes) {
                        return@runCatching null
                    }
                }
            }
            val content = contentResolver.openInputStream(uri)?.use { stream ->
                val out = java.io.ByteArrayOutputStream(16 * 1024)
                val buf = ByteArray(16 * 1024)
                var total = 0
                while (true) {
                    val read = stream.read(buf)
                    if (read <= 0) break
                    total += read
                    if (total > maxBytes) return@runCatching null
                    out.write(buf, 0, read)
                }
                out.toString(Charsets.UTF_8.name())
            }.orEmpty()
            if (content.isBlank()) null else mapOf("name" to displayName, "content" to content)
        }.getOrNull()
    }

    private fun dumpDiagnostics() {
        submitTask(ioExecutor, Runnable {
            try {
                val ver = runCatching { TachyonCore.version() }.getOrNull()
                android.util.Log.i("TachyonDump", "ENGINE VERSION: $ver (customSo=${TachyonCore.isCustomSoLoaded})")
                val stats = runCatching { TachyonCore.stats() }.getOrNull()
                android.util.Log.i("TachyonDump", "STATS: $stats")
                val logFile = File(filesDir, LOG_FILE_NAME)
                if (logFile.exists()) {
                    val tail = readLogTail(logFile, 150)
                    android.util.Log.i("TachyonDump", "=== TACHYON.LOG (tail ${tail.size} lines) ===")
                    for (line in tail) {
                        android.util.Log.i("TachyonDump", "LOG: $line")
                    }
                } else {
                    android.util.Log.i("TachyonDump", "TACHYON.LOG does not exist")
                }
            } catch (e: Throwable) {
                android.util.Log.e("TachyonDump", "dump failed", e)
            }
        })
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, CHANNEL_VPN)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "check" -> handleCheck(call, result)
                    "fetchSubscription" -> handleFetchSubscription(call, result)
                    "parseSubscription" -> handleParseSubscription(call, result)
                    "applyDelta" -> handleApplyDelta(call, result)
                    "setNetworkState" -> handleSetNetworkState(call, result)
                    "setUidPackages" -> handleSetUidPackages(call, result)
                    "start" -> handleStart(call, result)
                    "stop" -> handleStop(result)
                    "status" -> result.success(currentStatus())
                    "version" -> handleVersion(result)
                    "stats" -> handleStats(result)
                    "logs" -> handleLogs(call, result)
                    "clearLogs" -> handleClearLogs(result)
                    "apps" -> handleApps(result)
                    "appIcon" -> handleAppIcon(call, result)
                    "shareText" -> handleShareText(call, result)
                    "openUrl" -> handleOpenUrl(call, result)
                    "scanQr" -> handleScanQr(call, result)
                    "pickConfigFile" -> handlePickConfigFile(result)
                    "networkInfo" -> result.success(currentNetworkType())
                    "wifiInfo" -> result.success(currentWifiInfo())
                    "requestWifiPermission" -> handleRequestWifiPermission(result)
                    "openLocationSettings" -> handleOpenLocationSettings(result)
                    "openNotificationSettings" -> handleOpenNotificationSettings(result)
                    "recheckHomeWifi" -> handleRecheckHomeWifi(call, result)
                    "forceResumeFromWifi" -> handleForceResumeFromWifi(result)
                    "filesDir" -> result.success(filesDir.absolutePath)
                    "deviceAbi" -> result.success(Build.SUPPORTED_ABIS.firstOrNull() ?: "arm64-v8a")
                    "appVersion" -> result.success(installedAppVersionName())
                    "installEngineSo" -> handleInstallEngineSo(call, result)
                    "installApk" -> handleInstallApk(call, result)
                    "consumeLaunchLink" -> {
                        val link = pendingDeepLink
                        pendingDeepLink = null
                        result.success(link)
                    }
                    "consumeLaunchCommand" -> {
                        val cmd = pendingCmd
                        pendingCmd = null
                        result.success(cmd)
                    }
                    "secureStoreWrite" -> handleSecureStoreWrite(call, result)
                    "secureStoreRead" -> handleSecureStoreRead(call, result)
                    "secureStoreDelete" -> handleSecureStoreDelete(call, result)
                    "probeRoot" -> handleProbeRoot(result)
                    "rootCleanup" -> handleRootCleanup(result)
                    "crashReport" -> handleCrashReport(result)
                    else -> result.notImplemented()
                }
            }

        EventChannel(flutterEngine.dartExecutor.binaryMessenger, CHANNEL_EVENTS)
            .setStreamHandler(
                object : EventChannel.StreamHandler {
                    override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
                        eventSink = events
                        TunnelStateHolder.addListener(stateListener)
                        TunnelStateHolder.addCommandListener(commandListener)
                        pendingCmd?.let { cmd ->
                            pendingCmd = null
                            runOnUiThread { events?.success(mapOf("type" to "cmd", "cmd" to cmd)) }
                        }
                        pendingDeepLink?.let { link ->
                            pendingDeepLink = null
                            runOnUiThread { events?.success(mapOf("type" to "deeplink", "url" to link)) }
                        }
                    }

                    override fun onCancel(arguments: Any?) {
                        TunnelStateHolder.removeListener(stateListener)
                        TunnelStateHolder.removeCommandListener(commandListener)
                        eventSink = null
                    }
                },
            )
    }

    override fun onDestroy() {
        TunnelStateHolder.removeListener(stateListener)
        TunnelStateHolder.removeCommandListener(commandListener)
        ioExecutor.shutdownNow()
        iconExecutor.shutdownNow()
        super.onDestroy()
    }

    /** Проверяет конфигурацию движком: ответ приходит из отдельного потока. */
    private fun handleCheck(call: MethodCall, result: MethodChannel.Result) {
        val config = call.argument<String>("config")
        if (config.isNullOrBlank()) {
            result.success("""{"ok":false,"error":"пустая конфигурация"}""")
            return
        }
        submitTask(ioExecutor, Runnable {
            val response = runCatching { TachyonCore.check(config) }
                .getOrElse { error -> """{"ok":false,"error":"${escape(error.message)}"}""" }
            runOnUiThread {
                if (!isFinishing && !isDestroyed) result.success(response)
            }
        })
    }

    /** Адаптивная загрузка подписки напрямую через движок tachyon-core. */
    private fun handleFetchSubscription(call: MethodCall, result: MethodChannel.Result) {
        val url = call.argument<String>("url").orEmpty()
        val customUa = call.argument<String>("customUa").orEmpty()
        val sendHwid = call.argument<Boolean>("sendHwid") ?: true
        val customHwid = call.argument<String>("customHwid").orEmpty()
        val insecure = call.argument<Boolean>("insecure") ?: false
        if (url.isBlank()) {
            result.success("""{"ok":false,"error":"пустой URL"}""")
            return
        }
        submitTask(ioExecutor, Runnable {
            val response = runCatching {
                TachyonCore.fetchSubscription(url, customUa, sendHwid, customHwid, insecure)
            }.getOrElse { error -> """{"ok":false,"error":"${escape(error.message)}"}""" }
            runOnUiThread {
                if (!isFinishing && !isDestroyed) result.success(response)
            }
        })
    }

    /** Разбор любого текста/JSON/YAML подписки напрямую через движок tachyon-core. */
    private fun handleParseSubscription(call: MethodCall, result: MethodChannel.Result) {
        val payload = call.argument<String>("payload").orEmpty()
        if (payload.isBlank()) {
            result.success("""{"ok":false,"error":"пустой ответ"}""")
            return
        }
        submitTask(ioExecutor, Runnable {
            val response = runCatching {
                TachyonCore.parseSubscription(payload)
            }.getOrElse { error -> """{"ok":false,"error":"${escape(error.message)}"}""" }
            runOnUiThread {
                if (!isFinishing && !isDestroyed) result.success(response)
            }
        })
    }

    /** Применяет бинарную TDLT-дельту к локальному `.trs` файлу. */
    private fun handleApplyDelta(call: MethodCall, result: MethodChannel.Result) {
        val base = call.argument<ByteArray>("base")
        val patch = call.argument<ByteArray>("patch")
        if (base == null || patch == null || base.isEmpty() || patch.isEmpty()) {
            result.success(null)
            return
        }
        submitTask(ioExecutor, Runnable {
            val out = runCatching {
                if (TachyonCore.isAvailable || TachyonCore.ensureInitialized(applicationContext)) {
                    TachyonCore.applyDeltaSafe(base, patch)
                } else {
                    null
                }
            }.getOrNull()
            runOnUiThread {
                if (!isFinishing && !isDestroyed) result.success(out)
            }
        })
    }

    /** Передаёт текущее состояние сети в нативное ядро. */
    private fun handleSetNetworkState(call: MethodCall, result: MethodChannel.Result) {
        val explicitJson = call.argument<String>("json")
        submitTask(ioExecutor, Runnable {
            val ok = runCatching {
                if (!TachyonCore.isAvailable && !TachyonCore.ensureInitialized(applicationContext)) {
                    false
                } else {
                    val json = if (!explicitJson.isNullOrBlank()) {
                        explicitJson
                    } else {
                        WifiSsidHelper.collectNetworkStateJson(applicationContext)
                    }
                    TachyonCore.updateNetworkState(json)
                }
            }.getOrDefault(false)
            runOnUiThread {
                if (!isFinishing && !isDestroyed) result.success(ok)
            }
        })
    }

    /** Передаёт карту UID -> package_name в нативное ядро. */
    @Suppress("DEPRECATION")
    private fun handleSetUidPackages(call: MethodCall, result: MethodChannel.Result) {
        val explicitJson = call.argument<String>("json")
        submitTask(ioExecutor, Runnable {
            val count = runCatching {
                if (!TachyonCore.isAvailable && !TachyonCore.ensureInitialized(applicationContext)) {
                    -1
                } else {
                    val payload = if (!explicitJson.isNullOrBlank()) {
                        explicitJson
                    } else {
                        val packages = packageManager.getInstalledPackages(0)
                        val obj = JSONObject()
                        for (info in packages) {
                            val uid = info.applicationInfo?.uid ?: continue
                            val pkg = info.packageName
                            if (uid >= 0 && !pkg.isNullOrEmpty() && !obj.has(uid.toString())) {
                                obj.put(uid.toString(), pkg)
                            }
                        }
                        obj.toString()
                    }
                    TachyonCore.updateUidPackages(payload)
                }
            }.getOrDefault(-1)
            runOnUiThread {
                if (!isFinishing && !isDestroyed) result.success(count)
            }
        })
    }

    /**
     * Поднимает туннель.
     *
     * Перед стартом проверяется разрешение VPN: без него система покажет свой
     * диалог, и ответ придёт в [onActivityResult].
     */
    private fun handleStart(call: MethodCall, result: MethodChannel.Result) {
        val config = call.argument<String>("config")
        if (config.isNullOrBlank()) {
            result.success("пустая конфигурация")
            return
        }
        val allowedApps = call.argument<List<String>>("allowedApps").orEmpty()
        val disallowedApps = call.argument<List<String>>("disallowedApps").orEmpty()
        val serverName = call.argument<String>("serverName").orEmpty()
        val mtu = call.argument<Int>("mtu") ?: 9000
        val proxyOnly = call.argument<Boolean>("proxyOnly") ?: false
        val tunnelMode = TachyonVpnService.normalizeTunnelMode(call.argument<String>("tunnelMode"))
        val bypassLan = call.argument<Boolean>("bypassLan") ?: true
        val rootDnsHijack = call.argument<Boolean>("rootDnsHijack") ?: true
        val rootUdpProxy = call.argument<Boolean>("rootUdpProxy") ?: true
        val rootFallback = call.argument<Boolean>("rootFallback") ?: true
        val forceStart = call.argument<Boolean>("forceStart") ?: true

        submitTask(ioExecutor, Runnable {
            // Проверяем конфигурацию до запроса разрешения: если она невалидна,
            // пользователю незачем показывать диалог VPN.
            if (!TachyonCore.isAvailable && !TachyonCore.ensureInitialized(applicationContext)) {
                val errorMsg = "движок недоступен: ${TachyonCore.loadError ?: "библиотека не загружена"}"
                runOnUiThread {
                    if (!isFinishing && !isDestroyed) result.success(errorMsg)
                }
                return@Runnable
            }
            val check = runCatching { TachyonCore.check(config) }.getOrNull()
            if (check == null) {
                val detail = runCatching { TachyonCore.lastError() }.getOrNull() ?: TachyonCore.loadError
                val errorMsg = "движок недоступен: $detail"
                runOnUiThread {
                    if (!isFinishing && !isDestroyed) result.success(errorMsg)
                }
                return@Runnable
            }
            val verdict = runCatching { JSONObject(check) }.getOrNull()
            val accepted = verdict?.optBoolean("ok", false) ?: false
            if (!accepted) {
                val reason = verdict?.optString("error").orEmpty().ifEmpty { check }
                val errorMsg = "конфигурация отклонена движком: $reason"
                runOnUiThread {
                    if (!isFinishing && !isDestroyed) result.success(errorMsg)
                }
                return@Runnable
            }

            runOnUiThread {
                if (isFinishing || isDestroyed) return@runOnUiThread
                val needsVpnPermission = !proxyOnly && tunnelMode == TachyonVpnService.MODE_VPN
                if (needsVpnPermission) {
                    val prepare = VpnService.prepare(this)
                    if (prepare != null) {
                        pendingStart = PendingStart(
                            config,
                            allowedApps,
                            disallowedApps,
                            serverName,
                            mtu,
                            proxyOnly,
                            tunnelMode,
                            bypassLan,
                            rootDnsHijack,
                            rootUdpProxy,
                            rootFallback,
                            forceStart,
                            result,
                        )
                        vpnPermission.launch(prepare)
                        return@runOnUiThread
                    }
                }
                startTunnel(
                    config,
                    allowedApps,
                    disallowedApps,
                    serverName,
                    mtu,
                    proxyOnly,
                    tunnelMode,
                    bypassLan,
                    rootDnsHijack,
                    rootUdpProxy,
                    rootFallback,
                    forceStart,
                )
                result.success(null)
            }
        })
    }

    /** Останавливает туннель. */
    private fun handleStop(result: MethodChannel.Result) {
        val intent = Intent(this, TachyonVpnService::class.java).setAction(
            TachyonVpnService.ACTION_STOP,
        )
        runCatching { startService(intent) }
        result.success(null)
    }

    /** Текущее состояние туннеля. */
    private fun currentStatus(): Map<String, Any?> {
        val pausedWifi = TunnelStateHolder.pausedByWifiSsid
        val statusName = if (TunnelStateHolder.state == TunnelStateHolder.State.Stopped && pausedWifi.isNotEmpty()) {
            "paused_wifi"
        } else {
            TunnelStateHolder.stateName()
        }
        return mapOf(
            "status" to statusName,
            "error" to (TunnelStateHolder.error ?: ""),
            "server" to TunnelStateHolder.serverName,
            "pausedWifiSsid" to pausedWifi,
            "activeDataplane" to TunnelStateHolder.activeDataplane,
            "activeUdpMode" to TunnelStateHolder.activeUdpMode,
            "fallbackNotice" to TunnelStateHolder.fallbackNotice,
        )
    }

    private fun handleProbeRoot(result: MethodChannel.Result) {
        submitTask(ioExecutor, Runnable {
            val probe = runCatching { RootDataplaneController.probe(applicationContext) }
                .getOrElse { err ->
                    org.tachyon.vpn.RootProbeResult(reason = err.message ?: "ошибка проверки")
                }
            runOnUiThread {
                if (!isFinishing && !isDestroyed) result.success(probe.toMap())
            }
        })
    }

    private fun handleRootCleanup(result: MethodChannel.Result) {
        submitTask(ioExecutor, Runnable {
            val ok = runCatching { RootDataplaneController.cleanupStale(applicationContext) }
                .getOrDefault(false)
            runOnUiThread {
                if (!isFinishing && !isDestroyed) result.success(ok)
            }
        })
    }

    /** Версия нативного ядра. */
    private fun handleVersion(result: MethodChannel.Result) {
        submitTask(ioExecutor, Runnable {
            val version = runCatching { TachyonCore.version() }.getOrNull()
            runOnUiThread {
                if (!isFinishing && !isDestroyed) result.success(version ?: "неизвестно")
            }
        })
    }

    /** Статистика трафика: байты и число соединений (с использованием общего кэша сервиса). */
    private fun handleStats(result: MethodChannel.Result) {
        val cached = TunnelStateHolder.latestStatsJson
        val ageMs = System.currentTimeMillis() - TunnelStateHolder.latestStatsAtMs
        if (cached.isNotEmpty() && ageMs in 0..1800L) {
            result.success(cached)
            return
        }
        submitTask(ioExecutor, Runnable {
            val stats = runCatching { TachyonCore.stats() }.getOrElse { cached.ifEmpty { "{}" } }
            TunnelStateHolder.updateStats(stats)
            runOnUiThread {
                if (!isFinishing && !isDestroyed) result.success(stats)
            }
        })
    }

    /** Снимок сведений о предыдущем завершении процесса и панике ядра. */
    private fun handleCrashReport(result: MethodChannel.Result) {
        submitTask(ioExecutor, Runnable {
            val report = runCatching { CrashReporter.buildReportJson(applicationContext) }.getOrNull()
            runOnUiThread {
                if (!isFinishing && !isDestroyed) result.success(report)
            }
        })
    }

    /** Хвост журнала ядра (чтение с конца файла через RandomAccessFile и авто-ротация при > 2 МБ). */
    private fun handleLogs(call: MethodCall, result: MethodChannel.Result) {
        val limit = call.argument<Int>("limit") ?: 400
        submitTask(ioExecutor, Runnable {
            val file = File(filesDir, LOG_FILE_NAME)
            val tail = if (file.exists()) {
                runCatching { readLogTail(file, limit) }.getOrDefault(emptyList())
            } else {
                emptyList()
            }
            runOnUiThread {
                if (!isFinishing && !isDestroyed) result.success(tail)
            }
        })
    }

    private fun readLogTail(file: File, maxLines: Int): List<String> {
        val length = file.length()
        if (length <= 0L) return emptyList()

        // Авто-ротация лога, если файл разросся свыше 2 МБ: оставляем последние 512 КБ.
        if (length > 2L * 1024L * 1024L) {
            runCatching {
                val keepBytes = 512 * 1024
                val kept = ByteArray(keepBytes)
                java.io.RandomAccessFile(file, "r").use { raf ->
                    raf.seek(length - keepBytes)
                    raf.readFully(kept)
                }
                file.writeBytes(kept)
            }
        }

        val currentLen = file.length()
        if (currentLen <= 0L) return emptyList()
        val windowBytes = minOf(currentLen, 128L * 1024L).toInt()
        val buf = ByteArray(windowBytes)
        java.io.RandomAccessFile(file, "r").use { raf ->
            raf.seek(currentLen - windowBytes)
            raf.readFully(buf)
        }
        val text = String(buf, Charsets.UTF_8)
        var lines = text.lines()
        if (currentLen > windowBytes && lines.size > 1) {
            // Отбрасываем потенциально обрезанную первую строку окна.
            lines = lines.subList(1, lines.size)
        }
        if (lines.isNotEmpty() && lines.last().isEmpty()) {
            lines = lines.subList(0, lines.size - 1)
        }
        return if (lines.size > maxLines) {
            lines.subList(lines.size - maxLines, lines.size)
        } else {
            lines
        }
    }

    /** Очищает журнал ядра. */
    private fun handleClearLogs(result: MethodChannel.Result) {
        submitTask(ioExecutor, Runnable {
            val file = File(filesDir, LOG_FILE_NAME)
            runCatching { if (file.exists()) file.writeText("") }
            runOnUiThread {
                if (!isFinishing && !isDestroyed) result.success(true)
            }
        })
    }

    /** Возвращает PNG-иконку приложения (64x64) с кэшированием в память. */
    private fun handleAppIcon(call: MethodCall, result: MethodChannel.Result) {
        val pkg = call.argument<String>("package")
        if (pkg.isNullOrBlank()) {
            result.success(null)
            return
        }
        iconCache.get(pkg)?.let { cached ->
            result.success(cached)
            return
        }
        submitTask(iconExecutor, Runnable {
            val bytes = runCatching {
                val drawable = packageManager.getApplicationIcon(pkg)
                val size = 64
                val bitmap = Bitmap.createBitmap(size, size, Bitmap.Config.ARGB_8888)
                val canvas = Canvas(bitmap)
                drawable.setBounds(0, 0, size, size)
                drawable.draw(canvas)
                val stream = ByteArrayOutputStream()
                bitmap.compress(Bitmap.CompressFormat.PNG, 90, stream)
                bitmap.recycle()
                stream.toByteArray()
            }.getOrNull()
            if (bytes != null) {
                iconCache.put(pkg, bytes)
            }
            runOnUiThread {
                if (!isFinishing && !isDestroyed) result.success(bytes)
            }
        })
    }

    /** Открывает системное меню «Поделиться» для текста/ссылки/резервной копии. */
    private fun handleShareText(call: MethodCall, result: MethodChannel.Result) {
        val text = call.argument<String>("text").orEmpty()
        val subject = call.argument<String>("subject").orEmpty()
        if (text.isEmpty()) {
            result.success(false)
            return
        }
        runCatching {
            val sendIntent = Intent(Intent.ACTION_SEND).apply {
                type = "text/plain"
                putExtra(Intent.EXTRA_TEXT, text)
                if (subject.isNotEmpty()) putExtra(Intent.EXTRA_SUBJECT, subject)
            }
            startActivity(Intent.createChooser(sendIntent, subject.ifEmpty { "Поделиться" }))
        }
        result.success(true)
    }

    /** Открывает внешнюю ссылку в браузере (или приложении по умолчанию). */
    private fun handleOpenUrl(call: MethodCall, result: MethodChannel.Result) {
        val url = call.argument<String>("url").orEmpty().trim()
        if (url.isEmpty()) {
            result.success(false)
            return
        }
        val opened = runCatching {
            val intent = Intent(Intent.ACTION_VIEW, android.net.Uri.parse(url)).apply {
                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            }
            startActivity(intent)
            true
        }.getOrDefault(false)
        result.success(opened)
    }

    /** Запускает нативный сканер QR-кода (камера или выбор из галереи). */
    private fun handleScanQr(call: MethodCall, result: MethodChannel.Result) {
        val fromGallery = call.argument<Boolean>("fromGallery") ?: false
        pendingQrResult?.success(null)
        pendingQrResult = result
        val intent = Intent(this, QrScannerActivity::class.java).apply {
            putExtra(QrScannerActivity.EXTRA_GALLERY_ONLY, fromGallery)
        }
        qrScannerLauncher.launch(intent)
    }

    /** Открывает системный выбор документа (.conf, .fptn, .json, .txt). */
    private fun handlePickConfigFile(result: MethodChannel.Result) {
        pendingFileResult?.success(null)
        pendingFileResult = result
        val intent = Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
            addCategory(Intent.CATEGORY_OPENABLE)
            type = "*/*"
        }
        runCatching {
            filePickerLauncher.launch(intent)
        }.onFailure {
            pendingFileResult = null
            result.success(null)
        }
    }

    /** Определяет активный тип сети: wifi / cellular / ethernet / none (игнорируя VPN поверх сети). */
    @Suppress("DEPRECATION")
    private fun currentNetworkType(): String {
        val cm = getSystemService(ConnectivityManager::class.java) ?: return "none"
        val active = cm.activeNetwork
        if (active != null) {
            val activeCaps = cm.getNetworkCapabilities(active)
            if (activeCaps != null && !activeCaps.hasTransport(NetworkCapabilities.TRANSPORT_VPN)) {
                return when {
                    activeCaps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) -> "wifi"
                    activeCaps.hasTransport(NetworkCapabilities.TRANSPORT_ETHERNET) -> "ethernet"
                    activeCaps.hasTransport(NetworkCapabilities.TRANSPORT_CELLULAR) -> "cellular"
                    else -> "other"
                }
            }
        }
        var cellularFallback = false
        var ethernetFallback = false
        for (net in cm.allNetworks) {
            val caps = cm.getNetworkCapabilities(net) ?: continue
            if (caps.hasTransport(NetworkCapabilities.TRANSPORT_VPN)) continue
            if (!caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET)) continue
            if (caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI)) return "wifi"
            if (caps.hasTransport(NetworkCapabilities.TRANSPORT_ETHERNET)) ethernetFallback = true
            if (caps.hasTransport(NetworkCapabilities.TRANSPORT_CELLULAR)) cellularFallback = true
        }
        if (ethernetFallback) return "ethernet"
        if (cellularFallback) return "cellular"
        if (WifiSsidHelper.isWifiConnected(this)) return "wifi"
        return "none"
    }

    /** Возвращает информацию о текущем Wi-Fi подключении и состоянии физической сети. */
    private fun currentWifiInfo(): Map<String, Any?> {
        val state = WifiSsidHelper.collectNetworkState(this)
        return mapOf(
            "ssid" to WifiSsidHelper.getCurrentWifiSsid(this),
            "bssid" to WifiSsidHelper.getCurrentWifiBssid(this),
            "networkType" to (state["network_type"] ?: currentNetworkType()),
            "isExpensive" to (state["network_is_expensive"] == true),
            "isConstrained" to (state["network_is_constrained"] == true),
            "isWifi" to WifiSsidHelper.isWifiConnected(this),
            "hasPermission" to WifiSsidHelper.hasLocationPermission(this),
            "locationEnabled" to WifiSsidHelper.isLocationEnabled(this),
            "nearbySsids" to WifiSsidHelper.getNearbySsids(this),
            "pausedWifiSsid" to TunnelStateHolder.pausedByWifiSsid,
        )
    }

    private fun handleRequestWifiPermission(result: MethodChannel.Result) {
        if (WifiSsidHelper.hasLocationPermission(this)) {
            result.success(true)
            return
        }
        pendingWifiPermResult?.success(false)
        pendingWifiPermResult = result
        wifiPermissionLauncher.launch(
            arrayOf(
                android.Manifest.permission.ACCESS_FINE_LOCATION,
                android.Manifest.permission.ACCESS_COARSE_LOCATION,
            ),
        )
    }

    private fun handleOpenLocationSettings(result: MethodChannel.Result) {
        runCatching {
            startActivity(
                Intent(android.provider.Settings.ACTION_LOCATION_SOURCE_SETTINGS).apply {
                    addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                },
            )
        }
        result.success(true)
    }

    private fun handleOpenNotificationSettings(result: MethodChannel.Result) {
        runCatching {
            val intent = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                Intent(android.provider.Settings.ACTION_CHANNEL_NOTIFICATION_SETTINGS).apply {
                    putExtra(android.provider.Settings.EXTRA_APP_PACKAGE, packageName)
                    putExtra(android.provider.Settings.EXTRA_CHANNEL_ID, TachyonVpnService.CHANNEL_ID)
                }
            } else {
                Intent("android.settings.APP_NOTIFICATION_SETTINGS").apply {
                    putExtra("app_package", packageName)
                    putExtra("app_uid", applicationInfo.uid)
                }
            }
            intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            startActivity(intent)
        }
        result.success(true)
    }

    private fun handleRecheckHomeWifi(call: MethodCall, result: MethodChannel.Result) {
        val clearForceOverride = call.argument<Boolean>("clearForceOverride") ?: false
        if (TunnelStateHolder.state == TunnelStateHolder.State.Running ||
            TunnelStateHolder.state == TunnelStateHolder.State.Starting ||
            TunnelStateHolder.pausedByWifiSsid.isNotEmpty()
        ) {
            runCatching {
                val intent = Intent(this, TachyonVpnService::class.java).apply {
                    action = TachyonVpnService.ACTION_RECHECK_WIFI
                    putExtra(TachyonVpnService.EXTRA_CLEAR_FORCE_OVERRIDE, clearForceOverride)
                }
                startService(intent)
            }
        }
        result.success(true)
    }

    private fun handleForceResumeFromWifi(result: MethodChannel.Result) {
        runCatching {
            val intent = Intent(this, TachyonVpnService::class.java).setAction(
                TachyonVpnService.ACTION_FORCE_RESUME,
            )
            startService(intent)
        }
        result.success(true)
    }

    /**
     * Пробует установить обновлённый бинарник движка `libtachyon.so` в `code_cache/engine`.
     * Если SELinux текущей версии Android блокирует `dlopen` из директории данных приложения,
     * возвращает `"requires_apk"`, чтобы приложение автоматически запустило обновление через APK.
     */
    private fun handleInstallEngineSo(call: MethodCall, result: MethodChannel.Result) {
        val srcPath = call.argument<String>("path")
        if (srcPath.isNullOrBlank()) {
            result.success("error: пустой путь к файлу")
            return
        }
        submitTask(ioExecutor, Runnable {
            try {
                val srcFile = File(srcPath)
                if (!srcFile.exists() || srcFile.length() < 1_000_000L) {
                    runOnUiThread {
                        if (!isFinishing && !isDestroyed) {
                            result.success("error: файл ядра повреждён или не найден")
                        }
                    }
                    return@Runnable
                }
                val engineDir = TachyonCore.engineDir(this)
                engineDir.mkdirs()
                val targetSo = TachyonCore.customSoFile(this)
                if (targetSo.exists()) {
                    targetSo.setWritable(true, true)
                    targetSo.delete()
                }
                srcFile.copyTo(targetSo, overwrite = true)
                srcFile.delete()
                targetSo.setWritable(false, false)
                targetSo.setReadable(true, false)
                targetSo.setExecutable(true, false)

                // Проверяем, разрешает ли SELinux прошивки dlopen из code_cache
                val probeSo = TachyonCore.probeSoFile(this)
                if (probeSo.exists()) {
                    probeSo.setWritable(true, true)
                    probeSo.delete()
                }
                targetSo.copyTo(probeSo, overwrite = true)
                probeSo.setWritable(false, false)
                probeSo.setReadable(true, false)
                probeSo.setExecutable(true, false)

                var dlopenAllowed = false
                try {
                    System.load(probeSo.absolutePath)
                    dlopenAllowed = true
                } catch (e: Throwable) {
                    val msg = e.message.orEmpty()
                    if (msg.contains("already opened") || msg.contains("already loaded")) {
                        dlopenAllowed = true
                    }
                } finally {
                    runCatching {
                        probeSo.setWritable(true, true)
                        probeSo.delete()
                    }
                }

                if (!dlopenAllowed) {
                    TachyonCore.clearCustomEngine(this)
                    runOnUiThread {
                        if (!isFinishing && !isDestroyed) result.success("requires_apk")
                    }
                    return@Runnable
                }

                TachyonCore.writeCustomStamp(this)

                runOnUiThread {
                    if (isFinishing || isDestroyed) return@runOnUiThread
                    result.success("ok")
                    // Перезапускаем процесс через RestartActivity (:restart), чтобы TachyonCore загрузил новый .so с нуля
                    window.decorView.postDelayed({
                        runCatching { stopService(Intent(this, TachyonVpnService::class.java)) }
                        org.tachyon.vpn.RestartActivity.triggerRebirth(this)
                    }, 300)
                }
            } catch (e: Throwable) {
                runOnUiThread {
                    if (!isFinishing && !isDestroyed) result.success("requires_apk")
                }
            }
        })
    }

    /** Запускает системный установщик пакетов Android для обновления APK. */
    private fun handleInstallApk(call: MethodCall, result: MethodChannel.Result) {
        val fileName = call.argument<String>("fileName") ?: "tachyon-update.apk"
        try {
            val apkFile = File(File(filesDir, "update"), fileName)
            if (!apkFile.exists() || apkFile.length() < 5_000_000L) {
                result.success("error: APK не найден или скачан не полностью (${apkFile.length()} байт)")
                return
            }
            @Suppress("DEPRECATION")
            val archiveInfo = runCatching {
                packageManager.getPackageArchiveInfo(apkFile.absolutePath, 0)
            }.getOrNull()
            if (archiveInfo == null) {
                runCatching { apkFile.delete() }
                result.success("error: скачанный APK повреждён или обрезан при загрузке — нажмите «APK» ещё раз")
                return
            }
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O && !packageManager.canRequestPackageInstalls()) {
                pendingInstallApkFileName = fileName
                val permIntent = Intent(
                    android.provider.Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES,
                    android.net.Uri.parse("package:$packageName"),
                ).apply {
                    addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                }
                startActivity(permIntent)
                result.success("ok")
                return
            }
            pendingInstallApkFileName = null
            launchApkInstallerIntent(fileName)
            result.success("ok")
        } catch (e: Throwable) {
            result.success("error: ${e.message}")
        }
    }

    private fun launchApkInstallerIntent(fileName: String) {
        val uri = android.net.Uri.parse("content://${org.tachyon.vpn.ApkFileProvider.AUTHORITY}/$fileName")
        val installIntent = Intent(Intent.ACTION_VIEW).apply {
            setDataAndType(uri, "application/vnd.android.package-archive")
            putExtra(Intent.EXTRA_NOT_UNKNOWN_SOURCE, true)
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
        }
        startActivity(installIntent)
    }

    /** Список установленных приложений — для правил по пакетам. */
    private fun handleApps(result: MethodChannel.Result) {
        val manager = packageManager
        @Suppress("DEPRECATION")
        val packages = manager.getInstalledPackages(0)
        val ownPackage = packageName
        val apps = packages
            .filter { it.packageName != ownPackage }
            .mapNotNull { info ->
                // У части пакетов информации о приложении нет.
                val application = info.applicationInfo ?: return@mapNotNull null
                mapOf(
                    "package" to info.packageName,
                    "label" to runCatching {
                        manager.getApplicationLabel(application).toString()
                    }.getOrDefault(info.packageName),
                    "system" to ((application.flags and ApplicationInfo.FLAG_SYSTEM) != 0),
                )
            }
            .sortedBy { (it["label"] as String).lowercase() }
        result.success(apps)
    }

    /** Запускает сервис с готовой конфигурацией. */
    private fun startTunnel(
        config: String,
        allowedApps: List<String>,
        disallowedApps: List<String>,
        serverName: String,
        mtu: Int,
        proxyOnly: Boolean = false,
        tunnelMode: String = TachyonVpnService.MODE_VPN,
        bypassLan: Boolean = true,
        rootDnsHijack: Boolean = true,
        rootUdpProxy: Boolean = true,
        rootFallback: Boolean = true,
        forceStart: Boolean = true,
    ) {
        val intent = Intent(this, TachyonVpnService::class.java).apply {
            action = TachyonVpnService.ACTION_START
            putExtra(TachyonVpnService.EXTRA_CONFIG, config)
            putExtra(TachyonVpnService.EXTRA_SERVER_NAME, serverName)
            putExtra(TachyonVpnService.EXTRA_MTU, mtu)
            putExtra(TachyonVpnService.EXTRA_PROXY_ONLY, proxyOnly)
            putExtra(TachyonVpnService.EXTRA_TUNNEL_MODE, tunnelMode)
            putExtra(TachyonVpnService.EXTRA_BYPASS_LAN, bypassLan)
            putExtra(TachyonVpnService.EXTRA_ROOT_DNS_HIJACK, rootDnsHijack)
            putExtra(TachyonVpnService.EXTRA_ROOT_UDP_PROXY, rootUdpProxy)
            putExtra(TachyonVpnService.EXTRA_ROOT_FALLBACK, rootFallback)
            putExtra(TachyonVpnService.EXTRA_FORCE_START, forceStart)
            putStringArrayListExtra(
                TachyonVpnService.EXTRA_ALLOWED_PACKAGES,
                ArrayList(allowedApps),
            )
            putStringArrayListExtra(
                TachyonVpnService.EXTRA_DISALLOWED_PACKAGES,
                ArrayList(disallowedApps),
            )
        }
        val alreadyActive = TunnelStateHolder.state == TunnelStateHolder.State.Running ||
            TunnelStateHolder.state == TunnelStateHolder.State.Starting
        TunnelStateHolder.serverName = serverName
        TunnelStateHolder.update(TunnelStateHolder.State.Starting, null)
        runCatching {
            if (!alreadyActive && Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                intent.putExtra(TachyonVpnService.EXTRA_FOREGROUND_REQUIRED, true)
                startForegroundService(intent)
            } else {
                startService(intent)
            }
        }.onFailure { err ->
            CrashReporter.recordNonFatal(this, "startTunnel", err)
            TunnelStateHolder.update(
                TunnelStateHolder.State.Failed,
                err.message ?: "Не удалось запустить службу",
                pausedWifi = "",
            )
        }
    }

    /** Отложенный запуск: ждём разрешения VPN от системы. */
    private class PendingStart(
        val config: String,
        val allowedApps: List<String>,
        val disallowedApps: List<String>,
        val serverName: String,
        val mtu: Int,
        val proxyOnly: Boolean,
        val tunnelMode: String,
        val bypassLan: Boolean,
        val rootDnsHijack: Boolean,
        val rootUdpProxy: Boolean,
        val rootFallback: Boolean,
        val forceStart: Boolean,
        val result: MethodChannel.Result,
    )

    /** Экранирует текст ошибки для вставки в JSON. */
    private fun escape(value: String?): String =
        (value ?: "ошибка").replace("\\", "\\\\").replace("\"", "\\\"").replace("\n", " ")

    /** Возвращает versionName установленного пакета без префикса `v` и build-суффикса `+N`. */
    private fun installedAppVersionName(): String = runCatching {
        val info = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            packageManager.getPackageInfo(packageName, PackageManager.PackageInfoFlags.of(0))
        } else {
            @Suppress("DEPRECATION")
            packageManager.getPackageInfo(packageName, 0)
        }
        val raw = info.versionName?.trim().orEmpty()
        raw.substringBefore('+').removePrefix("v").trim()
    }.getOrDefault("")

    private fun getOrCreateVaultMasterKey(): SecretKey {
        val ks = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
        val existing = ks.getEntry(KEYSTORE_ALIAS_DEVICE_AUTH, null) as? KeyStore.SecretKeyEntry
        if (existing != null) {
            return existing.secretKey
        }
        val keyGen = KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, "AndroidKeyStore")
        val spec = KeyGenParameterSpec.Builder(
            KEYSTORE_ALIAS_DEVICE_AUTH,
            KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT,
        )
            .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
            .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
            .setKeySize(256)
            .build()
        keyGen.init(spec)
        return keyGen.generateKey()
    }

    private fun handleSecureStoreWrite(call: MethodCall, result: MethodChannel.Result) {
        val key = call.argument<String>("key")?.trim().orEmpty()
        val value = call.argument<String>("value")
        if (key.isEmpty() || value == null) {
            result.success(false)
            return
        }
        submitTask(ioExecutor, Runnable {
            val ok = runCatching {
                synchronized(secureVaultLock) {
                    val masterKey = getOrCreateVaultMasterKey()
                    val cipher = Cipher.getInstance("AES/GCM/NoPadding")
                    cipher.init(Cipher.ENCRYPT_MODE, masterKey)
                    val iv = cipher.iv
                    val encrypted = cipher.doFinal(value.toByteArray(Charsets.UTF_8))
                    val combined = ByteArray(iv.size + encrypted.size)
                    System.arraycopy(iv, 0, combined, 0, iv.size)
                    System.arraycopy(encrypted, 0, combined, iv.size, encrypted.size)
                    val encoded = Base64.encodeToString(combined, Base64.NO_WRAP)
                    val prefs = getSharedPreferences(PREFS_SECURE_VAULT, Context.MODE_PRIVATE)
                    prefs.edit().putString(key, encoded).commit()
                }
            }.getOrDefault(false)
            runOnUiThread {
                if (!isFinishing && !isDestroyed) result.success(ok)
            }
        })
    }

    private fun handleSecureStoreRead(call: MethodCall, result: MethodChannel.Result) {
        val key = call.argument<String>("key")?.trim().orEmpty()
        if (key.isEmpty()) {
            result.success(null)
            return
        }
        submitTask(ioExecutor, Runnable {
            val plain = runCatching {
                synchronized(secureVaultLock) {
                    val prefs = getSharedPreferences(PREFS_SECURE_VAULT, Context.MODE_PRIVATE)
                    val encoded = prefs.getString(key, null) ?: return@synchronized null
                    val combined = Base64.decode(encoded, Base64.NO_WRAP)
                    if (combined.size <= 12) return@synchronized null
                    val iv = combined.copyOfRange(0, 12)
                    val ciphertext = combined.copyOfRange(12, combined.size)
                    val masterKey = getOrCreateVaultMasterKey()
                    val cipher = Cipher.getInstance("AES/GCM/NoPadding")
                    cipher.init(Cipher.DECRYPT_MODE, masterKey, GCMParameterSpec(128, iv))
                    String(cipher.doFinal(ciphertext), Charsets.UTF_8)
                }
            }.getOrNull()
            runOnUiThread {
                if (!isFinishing && !isDestroyed) result.success(plain)
            }
        })
    }

    private fun handleSecureStoreDelete(call: MethodCall, result: MethodChannel.Result) {
        val key = call.argument<String>("key")?.trim().orEmpty()
        if (key.isEmpty()) {
            result.success(false)
            return
        }
        submitTask(ioExecutor, Runnable {
            val ok = runCatching {
                synchronized(secureVaultLock) {
                    val prefs = getSharedPreferences(PREFS_SECURE_VAULT, Context.MODE_PRIVATE)
                    prefs.edit().remove(key).commit()
                }
            }.getOrDefault(false)
            runOnUiThread {
                if (!isFinishing && !isDestroyed) result.success(ok)
            }
        })
    }

    companion object {
        private const val CHANNEL_VPN = "app.tachyon.proxy/vpn"
        private const val CHANNEL_EVENTS = "app.tachyon.proxy/events"
        private const val REQUEST_VPN_PERMISSION = 4711
        private const val LOG_FILE_NAME = "tachyon.log"
        private const val KEYSTORE_ALIAS_DEVICE_AUTH = "tachyon_device_auth_k1"
        private const val PREFS_SECURE_VAULT = "tachyon_secure_vault"
    }
}
