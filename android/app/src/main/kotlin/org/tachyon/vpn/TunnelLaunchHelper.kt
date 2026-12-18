package org.tachyon.vpn

import android.content.Context
import android.content.Intent
import android.net.VpnService
import android.os.Build
import org.json.JSONObject
import java.io.File

/**
 * Общие вспомогательные операции запуска и остановки туннеля для
 * виджета, плитки быстрых настроек, автозапуска и внешнего Broadcast API.
 */
object TunnelLaunchHelper {

    fun isBroadcastControlEnabled(context: Context): Boolean {
        val autoFile = File(context.filesDir, "tachyon-automation.json")
        if (autoFile.exists()) {
            val flag = runCatching {
                JSONObject(autoFile.readText()).optBoolean("broadcastControl", false)
            }.getOrNull()
            if (flag != null) return flag
        }
        val settingsFile = File(context.filesDir, "tachyon-settings.json")
        if (!settingsFile.exists()) return false
        return runCatching {
            JSONObject(settingsFile.readText()).optBoolean("broadcastControl", false)
        }.getOrDefault(false)
    }

    /**
     * Возвращает `true`, если последняя сохранённая сессия использует `VpnService`
     * и требует системного разрешения `VpnService.prepare`.
     */
    fun readLastSessionRequiresVpn(context: Context): Boolean {
        val sessionFile = File(context.filesDir, TachyonVpnService.LAST_SESSION_FILE)
        if (!sessionFile.exists()) return true
        return runCatching {
            val obj = JSONObject(sessionFile.readText())
            val proxyOnly = obj.optBoolean("proxyOnly", false)
            val tunnelMode = obj.optString("tunnelMode", "vpn").lowercase()
            !proxyOnly && tunnelMode != "ebpf" && tunnelMode != "tproxy"
        }.getOrDefault(true)
    }

    fun startServiceIntent(context: Context, intent: Intent) {
        val alreadyActive = TunnelStateHolder.state == TunnelStateHolder.State.Running ||
            TunnelStateHolder.state == TunnelStateHolder.State.Starting
        runCatching {
            if (!alreadyActive && Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                intent.putExtra(TachyonVpnService.EXTRA_FOREGROUND_REQUIRED, true)
                context.startForegroundService(intent)
            } else {
                context.startService(intent)
            }
        }.onFailure {
            android.util.Log.w("TachyonLaunch", "Запуск сервиса не удался", it)
        }
    }

    fun stopTunnel(context: Context) {
        val stop = Intent(context, TachyonVpnService::class.java).setAction(
            TachyonVpnService.ACTION_STOP,
        )
        runCatching { context.startService(stop) }.onFailure {
            android.util.Log.w("TachyonLaunch", "Остановка сервиса не удалась", it)
        }
    }

    fun startTunnelIfReady(context: Context, forceStart: Boolean = true): String {
        if (TunnelStateHolder.pausedByWifiSsid.isNotEmpty()) {
            val resume = Intent(context, TachyonVpnService::class.java).setAction(
                TachyonVpnService.ACTION_FORCE_RESUME,
            )
            runCatching { context.startService(resume) }.onFailure {
                android.util.Log.w("TachyonLaunch", "Возобновление сервиса не удалось", it)
            }
            return "resumed"
        }

        val sessionFile = File(context.filesDir, TachyonVpnService.LAST_SESSION_FILE)
        val requiresVpn = readLastSessionRequiresVpn(context)
        val vpnReady = !requiresVpn || VpnService.prepare(context) == null

        if (vpnReady && TunnelStateHolder.hasCommandListeners()) {
            TunnelStateHolder.dispatchCommand("connect")
            return "dispatched"
        }

        if (!sessionFile.exists()) {
            return "no_session"
        }
        if (!vpnReady) {
            return "need_vpn_permission"
        }

        TachyonCore.ensureInitialized(context.applicationContext ?: context)
        val start = Intent(context, TachyonVpnService::class.java).apply {
            action = TachyonVpnService.ACTION_START
            putExtra(TachyonVpnService.EXTRA_FORCE_START, forceStart)
        }
        startServiceIntent(context, start)
        return "started"
    }
}
