package org.tachyon.vpn

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import app.tachyon.tachyon_proxy.MainActivity

/**
 * Приёмник внешних Broadcast-команд для систем автоматизации (Tasker, MacroDroid, ADB).
 * Активен только при явно включённой настройке `broadcastControl`.
 */
class BroadcastControlReceiver : BroadcastReceiver() {

    override fun onReceive(context: Context, intent: Intent?) {
        CrashReporter.install(context.applicationContext ?: context)
        val action = intent?.action ?: return
        if (!TunnelLaunchHelper.isBroadcastControlEnabled(context)) {
            if (isOrderedBroadcast) {
                resultData = "disabled"
            }
            return
        }

        when (action) {
            ACTION_PROXY_START -> {
                val res = TunnelLaunchHelper.startTunnelIfReady(context, forceStart = true)
                if (isOrderedBroadcast) resultData = res
            }
            ACTION_PROXY_STOP -> {
                TunnelLaunchHelper.stopTunnel(context)
                if (isOrderedBroadcast) resultData = "stopped"
            }
            ACTION_PROXY_TOGGLE -> {
                val active = TunnelStateHolder.state == TunnelStateHolder.State.Running ||
                    TunnelStateHolder.state == TunnelStateHolder.State.Starting
                if (active) {
                    TunnelLaunchHelper.stopTunnel(context)
                    if (isOrderedBroadcast) resultData = "stopped"
                } else {
                    val res = TunnelLaunchHelper.startTunnelIfReady(context, forceStart = true)
                    if (isOrderedBroadcast) resultData = res
                }
            }
            ACTION_SUBSCRIPTION_UPDATE -> {
                val res = dispatchOrLaunchUi(context, intent, "subscriptions_update")
                if (isOrderedBroadcast) resultData = res
            }
            ACTION_SUBSCRIPTION_UPDATE_CANCEL -> {
                TunnelStateHolder.dispatchCommand("subscriptions_update_cancel")
                if (isOrderedBroadcast) resultData = "ok"
            }
            ACTION_RESOURCE_UPDATE -> {
                val res = dispatchOrLaunchUi(context, intent, "resources_update")
                if (isOrderedBroadcast) resultData = res
            }
            ACTION_RESOURCE_UPDATE_CANCEL -> {
                TunnelStateHolder.dispatchCommand("resources_update_cancel")
                if (isOrderedBroadcast) resultData = "ok"
            }
        }
    }

    private fun dispatchOrLaunchUi(context: Context, intent: Intent, cmd: String): String {
        if (TunnelStateHolder.hasCommandListeners()) {
            TunnelStateHolder.dispatchCommand(cmd)
            return "dispatched"
        }
        if (intent.getBooleanExtra("launch_ui", false)) {
            val open = Intent(context, MainActivity::class.java).apply {
                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP)
                putExtra("cmd", cmd)
            }
            context.startActivity(open)
            return "launched_ui"
        }
        return "app_not_running"
    }

    companion object {
        const val ACTION_PROXY_START = "app.tachyon.proxy.action.PROXY_START"
        const val ACTION_PROXY_STOP = "app.tachyon.proxy.action.PROXY_STOP"
        const val ACTION_PROXY_TOGGLE = "app.tachyon.proxy.action.PROXY_TOGGLE"
        const val ACTION_SUBSCRIPTION_UPDATE = "app.tachyon.proxy.action.SUBSCRIPTION_UPDATE"
        const val ACTION_SUBSCRIPTION_UPDATE_CANCEL = "app.tachyon.proxy.action.SUBSCRIPTION_UPDATE_CANCEL"
        const val ACTION_RESOURCE_UPDATE = "app.tachyon.proxy.action.RESOURCE_UPDATE"
        const val ACTION_RESOURCE_UPDATE_CANCEL = "app.tachyon.proxy.action.RESOURCE_UPDATE_CANCEL"
    }
}
