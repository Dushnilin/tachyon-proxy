package org.tachyon.vpn

import android.app.ActivityManager
import android.app.ApplicationExitInfo
import android.content.Context
import android.os.Build
import android.util.Log
import org.json.JSONArray
import org.json.JSONObject
import java.io.File
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale
import java.util.TimeZone
import java.util.concurrent.atomic.AtomicBoolean

/**
 * Сборщик сведений о сбоях Android и нативного ядра + защита от цикла автоперезапуска `START_STICKY`.
 */
object CrashReporter {
    private const val TAG = "TachyonCrash"
    const val JAVA_CRASH_FILE = "last-crash.log"
    const val CORE_PANIC_FILE = "last-core-panic.log"
    private const val PREFS_NAME = "tachyon_crash_guard"
    private const val KEY_STICKY_TIMESTAMPS = "sticky_restart_ts"
    private const val STICKY_WINDOW_MS = 60_000L
    private const val STICKY_MAX_RESTARTS = 3
    private const val MAX_FILE_BYTES = 16_384
    private const val MAX_TRACE_BYTES = 8_192

    private val installed = AtomicBoolean(false)

    fun install(context: Context) {
        if (!installed.compareAndSet(false, true)) return
        val appCtx = context.applicationContext ?: context
        val previous = Thread.getDefaultUncaughtExceptionHandler()
        Thread.setDefaultUncaughtExceptionHandler { thread, throwable ->
            runCatching { writeThrowable(appCtx, "uncaught", thread.name, throwable) }
            previous?.uncaughtException(thread, throwable)
        }
    }

    fun recordNonFatal(context: Context, source: String, throwable: Throwable) {
        Log.e(TAG, "Необработанная ошибка в $source", throwable)
        val appCtx = context.applicationContext ?: context
        runCatching {
            writeThrowable(appCtx, source, Thread.currentThread().name, throwable)
        }
    }

    fun shouldAllowStickyRestart(context: Context): Boolean {
        val appCtx = context.applicationContext ?: context
        val now = System.currentTimeMillis()
        synchronized(this) {
            val prefs = appCtx.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
            val raw = prefs.getString(KEY_STICKY_TIMESTAMPS, "").orEmpty()
            val recent = raw.split(',')
                .mapNotNull { it.trim().toLongOrNull() }
                .filter { ts -> now - ts in 0..STICKY_WINDOW_MS }
                .toMutableList()

            if (recent.size >= STICKY_MAX_RESTARTS) {
                prefs.edit().putString(KEY_STICKY_TIMESTAMPS, recent.joinToString(",")).commit()
                val msg = "[${utcIso(now)}] [WARN] sticky restart suppressed (${recent.size} restarts within 60s)\n"
                Log.w(TAG, msg.trim())
                runCatching {
                    val file = File(appCtx.filesDir, JAVA_CRASH_FILE)
                    if (file.exists() && file.length() > MAX_FILE_BYTES) {
                        val kept = readTailUtf8(file, MAX_FILE_BYTES / 2)
                        file.writeText(kept + "\n" + msg)
                    } else {
                        file.appendText(msg)
                    }
                }
                return false
            }

            recent.add(now)
            prefs.edit().putString(KEY_STICKY_TIMESTAMPS, recent.joinToString(",")).commit()
            return true
        }
    }

    fun resetStickyRestarts(context: Context) {
        val appCtx = context.applicationContext ?: context
        synchronized(this) {
            appCtx.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
                .edit()
                .remove(KEY_STICKY_TIMESTAMPS)
                .apply()
        }
    }

    fun buildReportJson(context: Context): String? {
        val appCtx = context.applicationContext ?: context
        val root = JSONObject()
        var hasData = false

        val javaCrashFile = File(appCtx.filesDir, JAVA_CRASH_FILE)
        if (javaCrashFile.exists() && javaCrashFile.length() > 0) {
            val text = runCatching { readTailUtf8(javaCrashFile, MAX_FILE_BYTES) }.getOrNull()
            if (!text.isNullOrBlank()) {
                root.put("java_crash", text)
                root.put("java_crash_mtime_ms", javaCrashFile.lastModified())
                hasData = true
            }
        }

        val corePanicFile = File(appCtx.filesDir, CORE_PANIC_FILE)
        if (corePanicFile.exists() && corePanicFile.length() > 0) {
            val text = runCatching { readTailUtf8(corePanicFile, MAX_FILE_BYTES) }.getOrNull()
            if (!text.isNullOrBlank()) {
                root.put("core_panic", text)
                root.put("core_panic_mtime_ms", corePanicFile.lastModified())
                hasData = true
            }
        }

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            val exits = runCatching {
                val am = appCtx.getSystemService(ActivityManager::class.java)
                val list = am?.getHistoricalProcessExitReasons(appCtx.packageName, 0, 5).orEmpty()
                val arr = JSONArray()
                for (info in list) {
                    val item = JSONObject().apply {
                        put("timestamp_ms", info.timestamp)
                        put("timestamp_utc", utcIso(info.timestamp))
                        put("pid", info.pid)
                        put("process", info.processName)
                        put("reason", info.reason)
                        put("reason_name", reasonName(info.reason))
                        put("status", info.status)
                        if (info.reason == ApplicationExitInfo.REASON_CRASH_NATIVE ||
                            info.reason == ApplicationExitInfo.REASON_SIGNALED
                        ) {
                            put("status_name", signalName(info.status))
                        }
                        put("description", info.description ?: "")
                        put("importance", info.importance)
                        put("pss_kb", info.pss)
                        put("rss_kb", info.rss)
                        val trace = runCatching {
                            info.traceInputStream?.use { stream ->
                                val buf = ByteArray(MAX_TRACE_BYTES)
                                val read = stream.read(buf)
                                if (read > 0) String(buf, 0, read, Charsets.UTF_8) else ""
                            }
                        }.getOrNull()
                        if (!trace.isNullOrBlank()) {
                            put("trace", trace)
                        }
                    }
                    arr.put(item)
                }
                arr
            }.getOrNull()
            if (exits != null && exits.length() > 0) {
                root.put("exit_reasons", exits)
                hasData = true
            }
        }

        if (!hasData) return null
        root.put("sdk_int", Build.VERSION.SDK_INT)
        root.put("manufacturer", Build.MANUFACTURER ?: "")
        root.put("model", Build.MODEL ?: "")
        return root.toString()
    }

    private fun writeThrowable(
        context: Context,
        kind: String,
        threadName: String,
        throwable: Throwable,
    ) {
        val now = System.currentTimeMillis()
        val stack = Log.getStackTraceString(throwable)
        val raw = "[${utcIso(now)}] [$kind] thread=$threadName\n$stack"
        val truncated = if (raw.length > MAX_FILE_BYTES) {
            raw.substring(0, MAX_FILE_BYTES)
        } else {
            raw
        }
        File(context.filesDir, JAVA_CRASH_FILE).writeText(truncated)
    }

    private fun readTailUtf8(file: File, maxBytes: Int): String {
        val bytes = file.readBytes()
        if (bytes.size <= maxBytes) {
            return String(bytes, Charsets.UTF_8).trim()
        }
        val tail = bytes.copyOfRange(bytes.size - maxBytes, bytes.size)
        return String(tail, Charsets.UTF_8).trim()
    }

    private fun utcIso(ms: Long): String {
        val fmt = SimpleDateFormat("yyyy-MM-dd'T'HH:mm:ss'Z'", Locale.US)
        fmt.timeZone = TimeZone.getTimeZone("UTC")
        return fmt.format(Date(ms))
    }

    private fun reasonName(reason: Int): String {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.R) return "UNKNOWN($reason)"
        return when (reason) {
            ApplicationExitInfo.REASON_UNKNOWN -> "UNKNOWN"
            ApplicationExitInfo.REASON_EXIT_SELF -> "EXIT_SELF"
            ApplicationExitInfo.REASON_SIGNALED -> "SIGNALED"
            ApplicationExitInfo.REASON_LOW_MEMORY -> "LOW_MEMORY"
            ApplicationExitInfo.REASON_CRASH -> "CRASH"
            ApplicationExitInfo.REASON_CRASH_NATIVE -> "CRASH_NATIVE"
            ApplicationExitInfo.REASON_ANR -> "ANR"
            ApplicationExitInfo.REASON_INITIALIZATION_FAILURE -> "INITIALIZATION_FAILURE"
            ApplicationExitInfo.REASON_PERMISSION_CHANGE -> "PERMISSION_CHANGE"
            ApplicationExitInfo.REASON_EXCESSIVE_RESOURCE_USAGE -> "EXCESSIVE_RESOURCE_USAGE"
            ApplicationExitInfo.REASON_USER_REQUESTED -> "USER_REQUESTED"
            ApplicationExitInfo.REASON_USER_STOPPED -> "USER_STOPPED"
            ApplicationExitInfo.REASON_DEPENDENCY_DIED -> "DEPENDENCY_DIED"
            ApplicationExitInfo.REASON_OTHER -> "OTHER"
            else -> "REASON_$reason"
        }
    }

    private fun signalName(status: Int): String = when (status) {
        6 -> "SIGABRT"
        7 -> "SIGBUS"
        8 -> "SIGFPE"
        9 -> "SIGKILL"
        11 -> "SIGSEGV"
        15 -> "SIGTERM"
        31 -> "SIGSYS"
        else -> "SIG_$status"
    }
}
