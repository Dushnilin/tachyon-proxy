import CryptoKit
import Darwin
import Foundation
import Network
import NetworkExtension

final class PacketTunnelProvider: NEPacketTunnelProvider {
    static let appGroupId =
        (Bundle.main.object(forInfoDictionaryKey: "TachyonAppGroupIdentifier") as? String)
        ?? "group.app.tachyon.proxy"
    static let lastErrorDefaultsKey = "tachyon_last_tunnel_error"
    static let lastErrorFileName = "last_tunnel_error.txt"

    private static let clashSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        config.httpMaximumConnectionsPerHost = 2
        config.timeoutIntervalForRequest = 1.0
        config.timeoutIntervalForResource = 1.5
        return URLSession(configuration: config)
    }()

    private let engineQueue = DispatchQueue(label: "app.tachyon.proxy.tunnel.engine", qos: .userInitiated)
    private let netMonitorQueue = DispatchQueue(label: "app.tachyon.proxy.tunnel.netmonitor")
    private var pathMonitor: NWPathMonitor?
    private var lastWifiSsid: String = ""
    private var lastWifiBssid: String = ""
    private var utunInterfaceName: String = ""
    private var baselineUpBytes: UInt64 = 0
    private var baselineDownBytes: UInt64 = 0
    private var lastErrorMessage: String = ""
    private var memoryPressureSource: DispatchSourceMemoryPressure?
    private var pendingStartWork: (() -> Void)?
    private var pendingStartTimeout: DispatchWorkItem?

    private var workingDirectory: URL {
        if let groupURL = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: Self.appGroupId) {
            try? FileManager.default.createDirectory(at: groupURL, withIntermediateDirectories: true)
            return groupURL
        }
        let fallback = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first!
            .appendingPathComponent("tachyon", isDirectory: true)
        try? FileManager.default.createDirectory(at: fallback, withIntermediateDirectories: true)
        return fallback
    }

    private var logFileURL: URL {
        workingDirectory.appendingPathComponent("core.log")
    }

    override func startTunnel(
        options: [String: NSObject]?,
        completionHandler: @escaping (Error?) -> Void
    ) {
        setenv("TACHYON_WORKERS", "2", 0)
        setenv("TOKIO_WORKER_THREADS", "2", 0)
        persistLastError("")
        let protoConfig = (protocolConfiguration as? NETunnelProviderProtocol)?.providerConfiguration
        let rawConfig = (options?["config"] as? String)
            ?? (protoConfig?["config"] as? String)
            ?? (try? String(contentsOf: workingDirectory.appendingPathComponent("active_config.json"), encoding: .utf8))
            ?? ""

        guard !rawConfig.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            let err = makeError("Пустая конфигурация туннеля")
            persistLastError(err.localizedDescription)
            completionHandler(err)
            return
        }

        let mtu = (options?["mtu"] as? NSNumber)?.intValue
            ?? (protoConfig?["mtu"] as? NSNumber)?.intValue
            ?? 9000
        let proxyOnly = (options?["proxyOnly"] as? NSNumber)?.boolValue
            ?? (protoConfig?["proxyOnly"] as? NSNumber)?.boolValue
            ?? false

        let awaitTrsSync = (options?["awaitTrsSync"] as? NSNumber)?.boolValue ?? false

        // Сохраняем переданные бинарные списки .trs (если они уместились в providerConfiguration)
        if let trsFiles = protoConfig?["trsFiles"] as? [String: Data], !trsFiles.isEmpty {
            let listsDir = workingDirectory.appendingPathComponent("lists", isDirectory: true)
            try? FileManager.default.createDirectory(at: listsDir, withIntermediateDirectories: true)
            for (name, data) in trsFiles {
                let safeName = URL(fileURLWithPath: name).lastPathComponent
                if !safeName.isEmpty {
                    let dst = listsDir.appendingPathComponent(safeName)
                    try? data.write(to: dst, options: .atomic)
                }
            }
        }

        let settings = buildNetworkSettings(from: rawConfig, defaultMtu: mtu)
        setTunnelNetworkSettings(settings) { [weak self] error in
            guard let self = self else { return }
            if let error = error {
                self.persistLastError("Не удалось применить сетевые настройки iOS: \(error.localizedDescription)")
                completionHandler(error)
                return
            }

            let launchCore: () -> Void = { [weak self] in
                guard let self = self else { return }
                let workDir = self.workingDirectory
                FileManager.default.changeCurrentDirectoryPath(workDir.path)

                if let initialNetJson = (options?["networkStateJson"] as? String)
                    ?? (protoConfig?["networkStateJson"] as? String),
                   !initialNetJson.isEmpty {
                    self.applyNetworkStateJson(initialNetJson)
                }

                let preparedConfig = self.prepareConfigJson(rawConfig, logPath: self.logFileURL.path, workDir: workDir)
                let tunFd: Int32
                if proxyOnly {
                    tunFd = -1
                    self.utunInterfaceName = ""
                } else {
                    let resolved = self.resolveTunnelFileDescriptor()
                    tunFd = resolved.fd
                    self.utunInterfaceName = resolved.ifname
                }

                if !proxyOnly && tunFd < 0 {
                    let err = self.makeError("Не найден файловый дескриптор utun интерфейса NEPacketTunnelProvider")
                    self.persistLastError(err.localizedDescription)
                    completionHandler(err)
                    return
                }

                if !self.utunInterfaceName.isEmpty {
                    let initialCounters = Self.readInterfaceBytes(name: self.utunInterfaceName)
                    self.baselineUpBytes = initialCounters.up
                    self.baselineDownBytes = initialCounters.down
                } else {
                    self.baselineUpBytes = 0
                    self.baselineDownBytes = 0
                }

                let rc = preparedConfig.withCString { cstr in
                    tachyon_core_start(cstr, tunFd)
                }

                if rc != 0 {
                    let detail = Self.consumeCoreLastError() ?? "код ошибки \(rc)"
                    self.persistLastError(detail)
                    self.appendLogLine("[ERROR] tachyon_core_start failed: \(detail)")
                    completionHandler(self.makeError(detail))
                    return
                }

                self.persistLastError("")
                self.startPathMonitor()
                self.installMemoryPressureMonitor()
                completionHandler(nil)
            }

            self.engineQueue.async {
                self.pendingStartTimeout?.cancel()
                self.pendingStartTimeout = nil
                self.pendingStartWork = nil

                if awaitTrsSync {
                    self.pendingStartWork = launchCore
                    let timeout = DispatchWorkItem { [weak self] in
                        guard let self = self, let work = self.pendingStartWork else { return }
                        self.pendingStartWork = nil
                        self.pendingStartTimeout = nil
                        self.appendLogLine("[WARN] trsCommit timeout; starting with cached lists")
                        work()
                    }
                    self.pendingStartTimeout = timeout
                    self.engineQueue.asyncAfter(deadline: .now() + 25.0, execute: timeout)
                } else {
                    launchCore()
                }
            }
        }
    }

    override func stopTunnel(
        with reason: NEProviderStopReason,
        completionHandler: @escaping () -> Void
    ) {
        engineQueue.async {
            self.pendingStartTimeout?.cancel()
            self.pendingStartTimeout = nil
            self.pendingStartWork = nil
            self.pathMonitor?.cancel()
            self.pathMonitor = nil
            self.memoryPressureSource?.cancel()
            self.memoryPressureSource = nil
            _ = tachyon_core_stop()
            if let coreErr = Self.consumeCoreLastError(), !coreErr.isEmpty {
                self.persistLastError(coreErr)
            } else if self.lastErrorMessage.isEmpty,
                      let reasonMsg = Self.describeStopReason(reason) {
                self.persistLastError(reasonMsg)
            }
            completionHandler()
        }
    }

    override func handleAppMessage(_ messageData: Data, completionHandler: ((Data?) -> Void)?) {
        guard let completionHandler = completionHandler else { return }
        guard
            let obj = try? JSONSerialization.jsonObject(with: messageData) as? [String: Any],
            let cmd = obj["cmd"] as? String
        else {
            completionHandler(nil)
            return
        }

        switch cmd {
        case "stats":
            let running = tachyon_core_is_running() == 1
            var up: UInt64 = 0
            var down: UInt64 = 0
            if running, !utunInterfaceName.isEmpty {
                let current = Self.readInterfaceBytes(name: utunInterfaceName)
                up = current.up >= baselineUpBytes ? (current.up - baselineUpBytes) : current.up
                down = current.down >= baselineDownBytes ? (current.down - baselineDownBytes) : current.down
            }
            var activeConnections = 0
            if running, let connJson = Self.queryClashJson(path: "/connections", timeout: 0.25) {
                if let list = connJson["connections"] as? [Any] {
                    activeConnections = list.count
                }
                if up == 0, let uploadTotal = (connJson["uploadTotal"] as? NSNumber)?.uint64Value {
                    up = uploadTotal
                }
                if down == 0, let downloadTotal = (connJson["downloadTotal"] as? NSNumber)?.uint64Value {
                    down = downloadTotal
                }
            }
            var balancers: [String: Any] = [:]
            if running, let proxiesJson = Self.queryClashJson(path: "/proxies", timeout: 0.25),
               let proxiesMap = proxiesJson["proxies"] as? [String: [String: Any]] {
                for (tag, info) in proxiesMap {
                    let pType = (info["type"] as? String ?? "").lowercased()
                    if pType == "urltest" || pType == "selector" || pType == "fallback" || pType == "loadbalance" {
                        var entry: [String: Any] = [
                            "type": pType,
                            "now": info["now"] as? String ?? "",
                        ]
                        if let all = info["all"] as? [String] {
                            entry["all"] = all
                        }
                        if let history = info["history"] as? [[String: Any]], let last = history.last {
                            entry["delay"] = (last["delay"] as? NSNumber)?.intValue ?? 0
                        }
                        balancers[tag] = entry
                    }
                }
            }
            let reply: [String: Any] = [
                "running": running,
                "up": up,
                "down": down,
                "connections": activeConnections,
                "balancers": balancers,
            ]
            let data = try? JSONSerialization.data(withJSONObject: reply)
            completionHandler(data)

        case "status":
            let running = tachyon_core_is_running() == 1
            let reply: [String: Any] = [
                "running": running,
                "error": lastErrorMessage,
            ]
            let data = try? JSONSerialization.data(withJSONObject: reply)
            completionHandler(data)

        case "logs":
            let limit = (obj["limit"] as? Int) ?? 400
            let lines = readTailLines(from: logFileURL, limit: limit)
            let reply: [String: Any] = ["lines": lines]
            let data = try? JSONSerialization.data(withJSONObject: reply)
            completionHandler(data)

        case "clearLogs":
            try? "".write(to: logFileURL, atomically: true, encoding: .utf8)
            let reply: [String: Any] = ["ok": true]
            let data = try? JSONSerialization.data(withJSONObject: reply)
            completionHandler(data)

        case "reload":
            guard let newConfig = obj["config"] as? String, !newConfig.isEmpty else {
                completionHandler(nil)
                return
            }
            engineQueue.async {
                let workDir = self.workingDirectory
                let prepared = self.prepareConfigJson(newConfig, logPath: self.logFileURL.path, workDir: workDir)
                let rc = prepared.withCString { cstr in
                    tachyon_core_reload(cstr)
                }
                let err = rc == 0 ? "" : (Self.consumeCoreLastError() ?? "reload failed")
                self.lastErrorMessage = err
                if rc == 0 {
                    try? newConfig.write(
                        to: workDir.appendingPathComponent("active_config.json"),
                        atomically: true,
                        encoding: .utf8
                    )
                }
                let reply: [String: Any] = ["ok": rc == 0, "error": err]
                let data = try? JSONSerialization.data(withJSONObject: reply)
                completionHandler(data)
            }

        case "trsHas":
            engineQueue.async {
                let listsDir = self.workingDirectory.appendingPathComponent("lists", isDirectory: true)
                let fm = FileManager.default
                var filesMeta: [String: [String: Any]] = [:]
                if let items = try? fm.contentsOfDirectory(at: listsDir, includingPropertiesForKeys: nil) {
                    for url in items where url.pathExtension.lowercased() == "trs" {
                        if let meta = Self.sha256Hex(fileURL: url) {
                            filesMeta[url.lastPathComponent] = [
                                "size": meta.size,
                                "hash": meta.hash,
                            ]
                        }
                    }
                }
                let reply: [String: Any] = ["ok": true, "files": filesMeta]
                completionHandler(try? JSONSerialization.data(withJSONObject: reply))
            }

        case "trsPutChunk":
            let rawName = (obj["name"] as? String) ?? ""
            let safeName = URL(fileURLWithPath: rawName).lastPathComponent
            let offset = (obj["offset"] as? NSNumber)?.intValue ?? 0
            let b64 = (obj["data"] as? String) ?? ""
            let eof = (obj["eof"] as? Bool) ?? false
            engineQueue.async {
                guard !safeName.isEmpty,
                      safeName == rawName,
                      !safeName.contains(".."),
                      let chunk = Data(base64Encoded: b64) else {
                    let reply: [String: Any] = ["ok": false, "error": "Некорректный чанк списка .trs"]
                    completionHandler(try? JSONSerialization.data(withJSONObject: reply))
                    return
                }
                let listsDir = self.workingDirectory.appendingPathComponent("lists", isDirectory: true)
                let fm = FileManager.default
                do {
                    try fm.createDirectory(at: listsDir, withIntermediateDirectories: true)
                    let partURL = listsDir.appendingPathComponent("\(safeName).part")
                    if offset == 0 {
                        try chunk.write(to: partURL, options: .atomic)
                    } else {
                        if !fm.fileExists(atPath: partURL.path) {
                            fm.createFile(atPath: partURL.path, contents: nil)
                        }
                        let handle = try FileHandle(forWritingTo: partURL)
                        defer { try? handle.close() }
                        try handle.seek(toOffset: UInt64(max(0, offset)))
                        try handle.write(contentsOf: chunk)
                    }
                    if eof {
                        let dstURL = listsDir.appendingPathComponent(safeName)
                        if fm.fileExists(atPath: dstURL.path) {
                            try? fm.removeItem(at: dstURL)
                        }
                        try fm.moveItem(at: partURL, to: dstURL)
                    }
                    let reply: [String: Any] = ["ok": true]
                    completionHandler(try? JSONSerialization.data(withJSONObject: reply))
                } catch {
                    let reply: [String: Any] = ["ok": false, "error": error.localizedDescription]
                    completionHandler(try? JSONSerialization.data(withJSONObject: reply))
                }
            }

        case "trsCommit":
            engineQueue.async {
                self.pendingStartTimeout?.cancel()
                self.pendingStartTimeout = nil
                if let work = self.pendingStartWork {
                    self.pendingStartWork = nil
                    work()
                }
                let reply: [String: Any] = [
                    "ok": self.lastErrorMessage.isEmpty,
                    "error": self.lastErrorMessage,
                ]
                completionHandler(try? JSONSerialization.data(withJSONObject: reply))
            }

        case "networkState":
            let json = (obj["json"] as? String) ?? ""
            engineQueue.async {
                if !json.isEmpty {
                    self.applyNetworkStateJson(json)
                }
                let reply: [String: Any] = ["ok": !json.isEmpty]
                let data = try? JSONSerialization.data(withJSONObject: reply)
                completionHandler(data)
            }

        default:
            completionHandler(nil)
        }
    }

    // MARK: - Helpers

    private func buildNetworkSettings(from configJson: String, defaultMtu: Int) -> NEPacketTunnelNetworkSettings {
        var tunnelAddress = "172.19.0.1"
        var subnetMask = "255.255.255.252"
        var ipv6Address: String?
        var ipv6Prefix: Int?
        var mtu = defaultMtu
        var allowLan = false

        if let data = configJson.data(using: .utf8),
           let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let inbounds = root["inbounds"] as? [[String: Any]] {
            for inbound in inbounds {
                let ty = (inbound["type"] as? String) ?? ""
                if ty == "mixed" || ty == "http" || ty == "socks" {
                    let listen = (inbound["listen"] as? String) ?? ""
                    if listen == "0.0.0.0" || listen == "::" {
                        allowLan = true
                    }
                    continue
                }
                if ty == "tun" {
                    if let m = inbound["mtu"] as? Int, m >= 1280 {
                        mtu = m
                    }
                    if let addrs = inbound["address"] as? [String] {
                        for cidr in addrs {
                            let parts = cidr.split(separator: "/")
                            if cidr.contains(":") {
                                if parts.count == 2, let prefix = Int(parts[1]), ipv6Address == nil {
                                    ipv6Address = String(parts[0])
                                    ipv6Prefix = prefix
                                }
                            } else if parts.count >= 1, tunnelAddress == "172.19.0.1" {
                                tunnelAddress = String(parts[0])
                                if parts.count == 2, let prefix = Int(parts[1]) {
                                    subnetMask = Self.ipv4PrefixToMask(prefix)
                                }
                            }
                        }
                    } else if let addrStr = inbound["inet4_address"] as? String {
                        let parts = addrStr.split(separator: "/")
                        if let ip = parts.first {
                            tunnelAddress = String(ip)
                        }
                        if parts.count == 2, let prefix = Int(parts[1]) {
                            subnetMask = Self.ipv4PrefixToMask(prefix)
                        }
                    }
                }
            }
        }

        let settings = NEPacketTunnelNetworkSettings(tunnelRemoteAddress: "172.19.0.2")
        // На iOS utun стабильнее всего работает при MTU <= 4064 (ограничение пула mbuf NEPacketTunnelProvider)
        settings.mtu = NSNumber(value: min(max(mtu, 1280), 4064))

        let ipv4 = NEIPv4Settings(addresses: [tunnelAddress], subnetMasks: [subnetMask])
        ipv4.includedRoutes = [NEIPv4Route.default()]
        if allowLan {
            ipv4.excludedRoutes = [
                NEIPv4Route(destinationAddress: "10.0.0.0", subnetMask: "255.0.0.0"),
                NEIPv4Route(destinationAddress: "169.254.0.0", subnetMask: "255.255.0.0"),
                NEIPv4Route(destinationAddress: "172.16.0.0", subnetMask: "255.254.0.0"),
                NEIPv4Route(destinationAddress: "172.18.0.0", subnetMask: "255.255.0.0"),
                NEIPv4Route(destinationAddress: "172.20.0.0", subnetMask: "255.252.0.0"),
                NEIPv4Route(destinationAddress: "172.24.0.0", subnetMask: "255.248.0.0"),
                NEIPv4Route(destinationAddress: "192.168.0.0", subnetMask: "255.255.0.0"),
            ]
        }
        settings.ipv4Settings = ipv4

        if let ip6 = ipv6Address, let prefix6 = ipv6Prefix {
            let ipv6 = NEIPv6Settings(addresses: [ip6], networkPrefixLengths: [NSNumber(value: prefix6)])
            ipv6.includedRoutes = [NEIPv6Route.default()]
            if allowLan {
                ipv6.excludedRoutes = [
                    NEIPv6Route(destinationAddress: "fc00::", networkPrefixLength: 7),
                    NEIPv6Route(destinationAddress: "fe80::", networkPrefixLength: 10),
                ]
            }
            settings.ipv6Settings = ipv6
        }

        let dns = NEDNSSettings(servers: ["172.19.0.2", "1.1.1.1"])
        dns.matchDomains = [""]
        settings.dnsSettings = dns

        return settings
    }

    private func prepareConfigJson(_ rawJson: String, logPath: String, workDir: URL) -> String {
        guard
            let data = rawJson.data(using: .utf8),
            var root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        else {
            return rawJson
        }

        // Записываем путь к файлу лога
        var logSection = (root["log"] as? [String: Any]) ?? ["level": "info", "timestamp": true]
        logSection["output"] = logPath
        root["log"] = logSection

        // Перенаправляем experimental.cache_file в рабочую директорию App Group / Caches расширения
        var experimental = (root["experimental"] as? [String: Any]) ?? [:]
        var cacheFile = (experimental["cache_file"] as? [String: Any]) ?? ["enabled": true]
        cacheFile["enabled"] = true
        cacheFile["path"] = workDir.appendingPathComponent("cache.db").path
        experimental["cache_file"] = cacheFile
        root["experimental"] = experimental

        // Ограничиваем MTU на tun-инбаунде до 4064 для соответствия NEPacketTunnelNetworkSettings
        if var inbounds = root["inbounds"] as? [[String: Any]] {
            for i in inbounds.indices {
                if (inbounds[i]["type"] as? String) == "tun" {
                    let curMtu = (inbounds[i]["mtu"] as? Int) ?? 9000
                    inbounds[i]["mtu"] = min(max(curMtu, 1280), 4064)
                }
            }
            root["inbounds"] = inbounds
        }

        // Проверяем пути к локальным бинарным спискам .trs
        if var route = root["route"] as? [String: Any],
           var ruleSets = route["rule_set"] as? [[String: Any]] {
            let localListsDir = workDir.appendingPathComponent("lists", isDirectory: true)
            for i in ruleSets.indices {
                if (ruleSets[i]["type"] as? String) == "local",
                   let origPath = ruleSets[i]["path"] as? String,
                   !FileManager.default.fileExists(atPath: origPath) {
                    let fileName = URL(fileURLWithPath: origPath).lastPathComponent
                    let fallbackPath = localListsDir.appendingPathComponent(fileName).path
                    if FileManager.default.fileExists(atPath: fallbackPath) {
                        ruleSets[i]["path"] = fallbackPath
                    }
                }
            }
            route["rule_set"] = ruleSets
            root["route"] = route
        }

        guard let outData = try? JSONSerialization.data(withJSONObject: root),
              let outStr = String(data: outData, encoding: .utf8) else {
            return rawJson
        }
        return outStr
    }

    private func resolveTunnelFileDescriptor() -> (fd: Int32, ifname: String) {
        // 1. Попытка получить дескриптор через KVC (iOS 12–15)
        if let kvcFd = packetFlow.value(forKeyPath: "socket.fileDescriptor") as? Int32, kvcFd >= 0 {
            let name = Self.queryUtunInterfaceName(fd: kvcFd) ?? "utun"
            return (kvcFd, name)
        }

        // 2. Поиск открытого сокета utun (SYSPROTO_CONTROL = 2, UTUN_OPT_IFNAME = 2) для iOS 16 / 17 / 18+
        for fd: Int32 in 0...1024 {
            if let name = Self.queryUtunInterfaceName(fd: fd), name.hasPrefix("utun") {
                return (fd, name)
            }
        }
        return (-1, "")
    }

    private static func queryUtunInterfaceName(fd: Int32) -> String? {
        var ifname = [CChar](repeating: 0, count: 64)
        var len = socklen_t(ifname.count)
        // SYSPROTO_CONTROL = 2, UTUN_OPT_IFNAME = 2
        let ret = getsockopt(fd, 2, 2, &ifname, &len)
        guard ret == 0, len > 0 else {
            return nil
        }
        let name = String(cString: ifname)
        return name.hasPrefix("utun") ? name : nil
    }

    private static func readInterfaceBytes(name: String) -> (up: UInt64, down: UInt64) {
        var ifaddrPtr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddrPtr) == 0, let firstAddr = ifaddrPtr else {
            return (0, 0)
        }
        defer { freeifaddrs(ifaddrPtr) }

        var cursor: UnsafeMutablePointer<ifaddrs>? = firstAddr
        while let addr = cursor {
            let ifa = addr.pointee
            if let cName = ifa.ifa_name,
               String(cString: cName) == name,
               let ifaAddr = ifa.ifa_addr,
               ifaAddr.pointee.sa_family == UInt8(AF_LINK),
               let dataPtr = ifa.ifa_data {
                let netData = dataPtr.assumingMemoryBound(to: if_data.self).pointee
                return (up: UInt64(netData.ifi_obytes), down: UInt64(netData.ifi_ibytes))
            }
            cursor = ifa.ifa_next
        }
        return (0, 0)
    }

    private static func consumeCoreLastError() -> String? {
        guard let ptr = tachyon_core_last_error() else { return nil }
        defer { tachyon_core_string_free(ptr) }
        let msg = String(cString: ptr).trimmingCharacters(in: .whitespacesAndNewlines)
        return msg.isEmpty ? nil : msg
    }

    private func readTailLines(from fileURL: URL, limit: Int) -> [String] {
        guard let content = try? String(contentsOf: fileURL, encoding: .utf8) else {
            return []
        }
        let allLines = content.components(separatedBy: .newlines).filter { !$0.isEmpty }
        if allLines.count <= limit {
            return allLines
        }
        return Array(allLines.suffix(limit))
    }

    private func appendLogLine(_ line: String) {
        let formatted = "\(ISO8601DateFormatter().string(from: Date())) \(line)\n"
        if let data = formatted.data(using: .utf8) {
            if FileManager.default.fileExists(atPath: logFileURL.path),
               let handle = try? FileHandle(forWritingTo: logFileURL) {
                defer { try? handle.close() }
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: data)
            } else {
                try? data.write(to: logFileURL, options: .atomic)
            }
        }
    }

    private static func ipv4PrefixToMask(_ prefix: Int) -> String {
        let clamped = max(0, min(32, prefix))
        let mask: UInt32 = clamped == 0 ? 0 : ~((1 << (32 - clamped)) - 1)
        let a = (mask >> 24) & 0xFF
        let b = (mask >> 16) & 0xFF
        let c = (mask >> 8) & 0xFF
        let d = mask & 0xFF
        return "\(a).\(b).\(c).\(d)"
    }

    private func startPathMonitor() {
        pathMonitor?.cancel()
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            guard let self = self else { return }
            let netType: String
            if path.status != .satisfied {
                netType = "other"
            } else if path.usesInterfaceType(.wifi) {
                netType = "wifi"
            } else if path.usesInterfaceType(.cellular) {
                netType = "cellular"
            } else if path.usesInterfaceType(.wiredEthernet) {
                netType = "ethernet"
            } else {
                netType = "other"
            }
            if netType != "wifi" {
                self.lastWifiSsid = ""
                self.lastWifiBssid = ""
            }
            let payload: [String: Any] = [
                "network_type": netType,
                "wifi_ssid": netType == "wifi" ? self.lastWifiSsid : "",
                "wifi_bssid": netType == "wifi" ? self.lastWifiBssid : "",
                "network_is_expensive": path.isExpensive,
                "network_is_constrained": path.isConstrained,
            ]
            if let data = try? JSONSerialization.data(withJSONObject: payload),
               let json = String(data: data, encoding: .utf8) {
                self.engineQueue.async {
                    _ = json.withCString { cstr in
                        tachyon_core_set_network_state(cstr)
                    }
                }
            }
        }
        monitor.start(queue: netMonitorQueue)
        pathMonitor = monitor
    }

    private func applyNetworkStateJson(_ json: String) {
        if let data = json.data(using: .utf8),
           let parsed = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            if let ssid = parsed["wifi_ssid"] as? String {
                lastWifiSsid = ssid
            }
            if let bssid = parsed["wifi_bssid"] as? String {
                lastWifiBssid = bssid
            }
        }
        _ = json.withCString { cstr in
            tachyon_core_set_network_state(cstr)
        }
    }

    private func installMemoryPressureMonitor() {
        memoryPressureSource?.cancel()
        let source = DispatchSource.makeMemoryPressureSource(
            eventMask: [.warning, .critical],
            queue: engineQueue
        )
        source.setEventHandler {
            Self.postClashTrim(timeout: 0.5)
        }
        source.resume()
        memoryPressureSource = source
    }

    private static func queryClashJson(path: String, timeout: TimeInterval) -> [String: Any]? {
        guard let url = URL(string: "http://127.0.0.1:19090\(path)") else { return nil }
        var request = URLRequest(
            url: url,
            cachePolicy: .reloadIgnoringLocalCacheData,
            timeoutInterval: timeout
        )
        request.httpMethod = "GET"
        let sem = DispatchSemaphore(value: 0)
        var result: [String: Any]?
        let task = clashSession.dataTask(with: request) { data, _, _ in
            if let data = data,
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                result = obj
            }
            sem.signal()
        }
        task.resume()
        if sem.wait(timeout: .now() + timeout) == .timedOut {
            task.cancel()
        }
        return result
    }

    private static func postClashTrim(timeout: TimeInterval) {
        guard let url = URL(string: "http://127.0.0.1:19090/tachyon/memory/trim") else { return }
        var req = URLRequest(
            url: url,
            cachePolicy: .reloadIgnoringLocalCacheData,
            timeoutInterval: timeout
        )
        req.httpMethod = "POST"
        clashSession.dataTask(with: req) { _, _, _ in }.resume()
    }

    private static func sha256Hex(fileURL: URL) -> (size: Int64, hash: String)? {
        guard let handle = try? FileHandle(forReadingFrom: fileURL) else {
            return nil
        }
        defer { try? handle.close() }
        var hasher = SHA256()
        var totalSize: Int64 = 0
        while true {
            let chunk: Data? = autoreleasepool {
                if #available(iOS 13.4, *) {
                    do {
                        return try handle.read(upToCount: 65_536)
                    } catch {
                        return nil
                    }
                } else {
                    let data = handle.readData(ofLength: 65_536)
                    return data.isEmpty ? nil : data
                }
            }
            guard let chunk = chunk, !chunk.isEmpty else {
                break
            }
            totalSize += Int64(chunk.count)
            hasher.update(data: chunk)
        }
        let digest = hasher.finalize()
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return (totalSize, hex)
    }

    private func persistLastError(_ message: String) {
        lastErrorMessage = message
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        if let defaults = UserDefaults(suiteName: Self.appGroupId) {
            if trimmed.isEmpty {
                defaults.removeObject(forKey: Self.lastErrorDefaultsKey)
            } else {
                defaults.set(trimmed, forKey: Self.lastErrorDefaultsKey)
            }
        }
        let errFile = workingDirectory.appendingPathComponent(Self.lastErrorFileName)
        if trimmed.isEmpty {
            try? FileManager.default.removeItem(at: errFile)
        } else {
            try? trimmed.write(to: errFile, atomically: true, encoding: .utf8)
        }
    }

    private static func describeStopReason(_ reason: NEProviderStopReason) -> String? {
        switch reason {
        case .providerFailed:
            return "Расширение PacketTunnel завершилось с ошибкой"
        case .configurationFailed:
            return "Ошибка конфигурации VPN iOS"
        case .connectionFailed:
            return "Не удалось установить VPN-соединение"
        case .noNetworkAvailable:
            return "Отсутствует доступная сеть"
        case .unrecoverableNetworkChange:
            return "Сеть изменилась, соединение сброшено"
        case .providerDisabled, .configurationDisabled, .configurationRemoved:
            return "Профиль VPN отключён или удалён в настройках iOS"
        case .idleTimeout:
            return "Туннель остановлен системой по таймауту простоя"
        case .authenticationCanceled:
            return "Авторизация VPN отменена"
        case .none, .userInitiated, .superceded:
            return nil
        @unknown default:
            return nil
        }
    }

    private func makeError(_ message: String) -> NSError {
        NSError(
            domain: "app.tachyon.proxy.tunnel",
            code: -1,
            userInfo: [NSLocalizedDescriptionKey: message]
        )
    }
}
