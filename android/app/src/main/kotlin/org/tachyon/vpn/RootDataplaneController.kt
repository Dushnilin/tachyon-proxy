package org.tachyon.vpn

import android.content.Context
import android.util.Log
import org.json.JSONArray
import org.json.JSONObject
import java.io.BufferedReader
import java.io.BufferedWriter
import java.io.File
import java.io.InputStreamReader
import java.io.OutputStreamWriter
import java.util.concurrent.TimeUnit

data class RootProbeResult(
    val rootAvailable: Boolean = false,
    val uid: Int = -1,
    val kernel: String = "",
    val cgroup2Path: String = "",
    val bpfSyscall: Boolean = false,
    val bpfLink: Boolean = false,
    val ebpfSupported: Boolean = false,
    val tproxySupported: Boolean = false,
    val iptables: Boolean = false,
    val ip6tables: Boolean = false,
    val reason: String = "",
) {
    fun toMap(): Map<String, Any?> = mapOf(
        "rootAvailable" to rootAvailable,
        "uid" to uid,
        "kernel" to kernel,
        "cgroup2Path" to cgroup2Path,
        "bpfSyscall" to bpfSyscall,
        "bpfLink" to bpfLink,
        "ebpfSupported" to ebpfSupported,
        "tproxySupported" to tproxySupported,
        "iptables" to iptables,
        "ip6tables" to ip6tables,
        "reason" to reason,
    )
}

data class RootDataplaneSpec(
    val mode: String,
    val socksPort: Int,
    val dnsPort: Int,
    val bridgeTcpPort: Int,
    val bridgeUdpPort: Int,
    val appUid: Int,
    val uidMode: String,
    val uids: List<Int>,
    val hijackDns: Boolean,
    val udpProxy: Boolean,
    val ipv6: Boolean,
    val bypassV4: List<Pair<String, Int>>,
    val bypassV6: List<Pair<String, Int>>,
)

data class RootStartResult(
    val ok: Boolean,
    val mode: String = "",
    val udpMode: String = "",
    val dnsActive: Boolean = false,
    val dnsBackend: String = "none",
    val bpfLink: Boolean = false,
    val pid: Int = 0,
    val error: String = "",
)

/**
 * Управляет нативным root-помощником `libtachyon_rootd.so` (eBPF cgroup / TPROXY + SOCKS5-мост).
 */
class RootDataplaneController {

    private var process: Process? = null
    private var stdinWriter: BufferedWriter? = null
    private var stderrThread: Thread? = null
    private var waitThread: Thread? = null

    @Volatile
    private var stopping = false

    @Synchronized
    fun start(
        context: Context,
        spec: RootDataplaneSpec,
        onUnexpectedExit: (Int) -> Unit,
    ): RootStartResult {
        stopInternal(context, runCleanup = false)

        val bin = binaryFile(context)
        if (!bin.exists()) {
            return RootStartResult(ok = false, error = "бинарник root-помощника не найден: ${bin.absolutePath}")
        }

        val cfgFile = writeConfigAtomically(context.filesDir, spec)
            ?: return RootStartResult(ok = false, error = "не удалось записать конфигурацию root-помощника")

        runCatching { markerFile(context.filesDir).writeText(spec.mode) }

        stopping = false
        val cmd = "exec ${shellQuote(bin.absolutePath)} run --config ${shellQuote(cfgFile.absolutePath)}"
        val proc = try {
            ProcessBuilder("su", "-c", cmd).start()
        } catch (e: Throwable) {
            runCatching { markerFile(context.filesDir).delete() }
            return RootStartResult(ok = false, error = "не удалось запустить su: ${e.message ?: "отказ"}")
        }

        process = proc
        stdinWriter = BufferedWriter(OutputStreamWriter(proc.outputStream, Charsets.UTF_8))

        stderrThread = Thread({
            runCatching {
                BufferedReader(InputStreamReader(proc.errorStream, Charsets.UTF_8)).use { reader ->
                    while (true) {
                        val line = reader.readLine() ?: break
                        if (line.isNotBlank()) Log.w(TAG, "rootd: $line")
                    }
                }
            }
        }, "tachyon-rootd-err").apply {
            isDaemon = true
            start()
        }

        val stdoutReader = BufferedReader(InputStreamReader(proc.inputStream, Charsets.UTF_8))
        var firstLine: String? = null
        val lineHolder = arrayOfNulls<String>(1)
        val readThread = Thread({
            lineHolder[0] = runCatching { stdoutReader.readLine() }.getOrNull()
        }, "tachyon-rootd-ready").apply {
            isDaemon = true
            start()
        }
        runCatching { readThread.join(READY_TIMEOUT_MS) }
        firstLine = lineHolder[0]

        if (firstLine.isNullOrBlank()) {
            val exited = runCatching { proc.waitFor(100, TimeUnit.MILLISECONDS) }.getOrDefault(false)
            val errMsg = if (exited) {
                "root-помощник завершился до готовности (код ${runCatching { proc.exitValue() }.getOrDefault(-1)})"
            } else {
                "таймаут запуска root-помощника (su не ответил)"
            }
            stopInternal(context, runCleanup = true)
            return RootStartResult(ok = false, error = errMsg)
        }

        val obj = runCatching { JSONObject(firstLine) }.getOrNull()
        val status = obj?.optString("status").orEmpty()
        if (status != "ready") {
            val reason = obj?.optString("error").orEmpty().ifEmpty { firstLine }
            stopInternal(context, runCleanup = true)
            return RootStartResult(ok = false, error = reason)
        }

        val result = RootStartResult(
            ok = true,
            mode = obj?.optString("mode").orEmpty().ifEmpty { spec.mode },
            udpMode = obj?.optString("udp").orEmpty().ifEmpty { "direct" },
            dnsActive = obj?.optBoolean("dns", false) ?: false,
            dnsBackend = obj?.optString("dns_backend").orEmpty().ifEmpty { "none" },
            bpfLink = obj?.optBoolean("bpf_link", false) ?: false,
            pid = obj?.optInt("pid", 0) ?: 0,
        )

        waitThread = Thread({
            runCatching {
                while (stdoutReader.readLine() != null) {
                    // Дренируем stdout, пока процесс жив.
                }
            }
            val exitCode = runCatching { proc.waitFor() }.getOrDefault(-1)
            if (!stopping) {
                Log.e(TAG, "root-помощник неожиданно завершился (код $exitCode)")
                runCatching { markerFile(context.filesDir).delete() }
                onUnexpectedExit(exitCode)
            }
        }, "tachyon-rootd-wait").apply {
            isDaemon = true
            start()
        }

        return result
    }

    @Synchronized
    fun reload(context: Context, spec: RootDataplaneSpec): Boolean {
        val writer = stdinWriter ?: return false
        val proc = process ?: return false
        if (!isAlive(proc)) return false
        if (writeConfigAtomically(context.filesDir, spec) == null) return false
        return runCatching {
            writer.write("RELOAD\n")
            writer.flush()
            true
        }.getOrDefault(false)
    }

    @Synchronized
    fun stop(context: Context) {
        stopInternal(context, runCleanup = true)
    }

    private fun stopInternal(context: Context, runCleanup: Boolean) {
        stopping = true
        val proc = process
        val writer = stdinWriter
        process = null
        stdinWriter = null

        if (writer != null) {
            runCatching {
                writer.write("STOP\n")
                writer.flush()
            }
            runCatching { writer.close() }
        }
        var cleanExit = false
        if (proc != null) {
            cleanExit = runCatching { proc.waitFor(1500, TimeUnit.MILLISECONDS) }.getOrDefault(false)
            if (!cleanExit) {
                runCatching { proc.destroyForcibly() }
                runCatching { proc.waitFor(500, TimeUnit.MILLISECONDS) }
            }
        }
        stderrThread?.interrupt()
        stderrThread = null
        waitThread?.interrupt()
        waitThread = null

        if (runCleanup || !cleanExit) {
            cleanupStale(context)
        } else {
            runCatching { markerFile(context.filesDir).delete() }
        }
    }

    private fun writeConfigAtomically(filesDir: File, spec: RootDataplaneSpec): File? {
        return runCatching {
            val obj = JSONObject().apply {
                put("mode", spec.mode)
                put("socks_port", spec.socksPort)
                put("dns_port", spec.dnsPort)
                put("bridge_tcp_port", spec.bridgeTcpPort)
                put("bridge_udp_port", spec.bridgeUdpPort)
                put("app_uid", spec.appUid)
                put("uid_mode", spec.uidMode)
                put("uids", JSONArray(spec.uids))
                put("hijack_dns", spec.hijackDns)
                put("udp_proxy", spec.udpProxy)
                put("ipv6", spec.ipv6)
                put("bypass_v4", JSONArray(spec.bypassV4.map { "${it.first}/${it.second}" }))
                put("bypass_v6", JSONArray(spec.bypassV6.map { "${it.first}/${it.second}" }))
                put("state_dir", filesDir.absolutePath)
            }
            val cfgFile = File(filesDir, CONFIG_FILE)
            val tmpFile = File(filesDir, "$CONFIG_FILE.tmp")
            tmpFile.writeText(obj.toString())
            tmpFile.setReadable(true, true)
            tmpFile.setWritable(true, true)
            if (!tmpFile.renameTo(cfgFile)) {
                cfgFile.writeText(obj.toString())
                tmpFile.delete()
            }
            cfgFile.setReadable(true, true)
            cfgFile.setWritable(true, true)
            cfgFile
        }.getOrNull()
    }

    companion object {
        private const val TAG = "RootDataplane"
        private const val BINARY_NAME = "libtachyon_rootd.so"
        private const val CONFIG_FILE = "root-dataplane.json"
        private const val MARKER_FILE = "root-dataplane.active"
        private const val READY_TIMEOUT_MS = 6000L

        fun binaryFile(context: Context): File =
            File(context.applicationInfo.nativeLibraryDir, BINARY_NAME)

        fun markerFile(filesDir: File): File = File(filesDir, MARKER_FILE)

        fun hasStaleMarker(filesDir: File): Boolean = markerFile(filesDir).exists()

        private fun isAlive(proc: Process): Boolean {
            return try {
                proc.exitValue()
                false
            } catch (_: IllegalThreadStateException) {
                true
            }
        }

        private fun shellQuote(value: String): String {
            require(!value.contains('\u0000') && !value.contains('\n') && !value.contains('\r')) {
                "недопустимый символ в аргументе"
            }
            return "'" + value.replace("'", "'\"'\"'") + "'"
        }

        fun probe(context: Context): RootProbeResult {
            val bin = binaryFile(context)
            if (!bin.exists()) {
                return RootProbeResult(reason = "бинарник помощника не найден")
            }
            val cmd = "exec ${shellQuote(bin.absolutePath)} probe"
            val proc = try {
                ProcessBuilder("su", "-c", cmd).start()
            } catch (e: Throwable) {
                return RootProbeResult(reason = "root недоступен (${e.message ?: "su не найден"})")
            }

            var outLine = ""
            val readerThread = Thread({
                outLine = runCatching {
                    BufferedReader(InputStreamReader(proc.inputStream, Charsets.UTF_8)).readLine().orEmpty()
                }.getOrDefault("")
            }, "tachyon-root-probe").apply {
                isDaemon = true
                start()
            }

            val finished = runCatching { proc.waitFor(5000, TimeUnit.MILLISECONDS) }.getOrDefault(false)
            if (!finished) {
                runCatching { proc.destroyForcibly() }
                return RootProbeResult(reason = "таймаут запроса root-прав (проверьте Magisk/KernelSU)")
            }
            runCatching { readerThread.join(300) }
            if (outLine.isBlank()) {
                val errLine = runCatching {
                    BufferedReader(InputStreamReader(proc.errorStream, Charsets.UTF_8)).readLine().orEmpty()
                }.getOrDefault("")
                return RootProbeResult(
                    reason = errLine.ifBlank { "нет ответа от su (доступ не предоставлен)" },
                )
            }
            val obj = runCatching { JSONObject(outLine) }.getOrNull()
                ?: return RootProbeResult(reason = "некорректный ответ probe")
            return RootProbeResult(
                rootAvailable = obj.optBoolean("root_available", false),
                uid = obj.optInt("uid", -1),
                kernel = obj.optString("kernel"),
                cgroup2Path = obj.optString("cgroup2_path"),
                bpfSyscall = obj.optBoolean("bpf_syscall", false),
                bpfLink = obj.optBoolean("bpf_link", false),
                ebpfSupported = obj.optBoolean("ebpf_supported", false),
                tproxySupported = obj.optBoolean("tproxy_supported", false),
                iptables = obj.optBoolean("iptables", false),
                ip6tables = obj.optBoolean("ip6tables", false),
                reason = obj.optString("reason"),
            )
        }

        fun cleanupStale(context: Context): Boolean {
            val bin = binaryFile(context)
            var ok = false
            if (bin.exists()) {
                val cmd = "exec ${shellQuote(bin.absolutePath)} cleanup --state-dir ${shellQuote(context.filesDir.absolutePath)}"
                runCatching {
                    val proc = ProcessBuilder("su", "-c", cmd).start()
                    if (!proc.waitFor(5000, TimeUnit.MILLISECONDS)) {
                        proc.destroyForcibly()
                    } else {
                        ok = proc.exitValue() == 0
                    }
                }
            }
            runCatching { markerFile(context.filesDir).delete() }
            runCatching { File(context.filesDir, CONFIG_FILE).delete() }
            return ok
        }
    }
}
