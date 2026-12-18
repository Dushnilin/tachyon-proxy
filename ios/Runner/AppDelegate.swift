import AVFoundation
import CoreImage
import CryptoKit
import Flutter
import Network
import NetworkExtension
import PhotosUI
import Security
import UIKit
#if canImport(UniformTypeIdentifiers)
import UniformTypeIdentifiers
#endif

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate, FlutterStreamHandler {
    private static let customAppGroupId =
        Bundle.main.object(forInfoDictionaryKey: "TachyonAppGroupIdentifier") as? String
    static let appGroupId = customAppGroupId ?? "group.app.tachyon.proxy"
    static weak var shared: AppDelegate?

    private var methodChannel: FlutterMethodChannel?
    private var eventChannel: FlutterEventChannel?
    private var eventSink: FlutterEventSink?

    private static let lastErrorDefaultsKey = "tachyon_last_tunnel_error"
    private static let lastErrorFileName = "last_tunnel_error.txt"

    private var vpnManager: NETunnelProviderManager?
    private var currentServerName: String = ""
    private var currentProxyOnly: Bool = false
    private var lastTunnelError: String = ""
    private var isRestartingTunnel: Bool = false
    private var userInitiatedStop: Bool = false
    private var pendingLaunchLink: String?
    private var homeWifiModeEnabled: Bool = false
    private var trustedWifiSsidsList: [String] = []

    private let pathMonitor = NWPathMonitor()
    private let monitorQueue = DispatchQueue(label: "app.tachyon.proxy.netmonitor")
    private var currentNetworkType: String = "wifi"
    private var currentIsExpensive: Bool = false
    private var currentIsConstrained: Bool = false
    private var currentWifiSsid: String = ""
    private var currentWifiBssid: String = ""

    private var workingDirectory: URL {
        if let groupURL = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: Self.appGroupId) {
            try? FileManager.default.createDirectory(at: groupURL, withIntermediateDirectories: true)
            return groupURL
        }
        return appSupportDirectory
    }

    private var appSupportDirectory: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            .appendingPathComponent("tachyon", isDirectory: true)
        try? FileManager.default.createDirectory(at: appSupport, withIntermediateDirectories: true)
        return appSupport
    }

    override func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
    ) -> Bool {
        setenv("TACHYON_WORKERS", "2", 0)
        setenv("TOKIO_WORKER_THREADS", "2", 0)
        Self.shared = self
        startNetworkMonitor()

        if let url = launchOptions?[.url] as? URL {
            handleIncomingURL(url)
        }

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(vpnStatusDidChange(_:)),
            name: .NEVPNStatusDidChange,
            object: nil
        )

        loadExistingVpnManager { _ in }
        return super.application(application, didFinishLaunchingWithOptions: launchOptions)
    }

    func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
        GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
        guard let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "TachyonVpnBridge") else {
            return
        }
        setupChannels(messenger: registrar.messenger())
    }

    func setupChannelsIfNeeded(binaryMessenger: FlutterBinaryMessenger) {
        if methodChannel == nil {
            setupChannels(messenger: binaryMessenger)
        }
    }

    private func setupChannels(messenger: FlutterBinaryMessenger) {
        let method = FlutterMethodChannel(name: "app.tachyon.proxy/vpn", binaryMessenger: messenger)
        method.setMethodCallHandler { [weak self] call, result in
            self?.handleMethodCall(call, result: result)
        }
        self.methodChannel = method

        let events = FlutterEventChannel(name: "app.tachyon.proxy/events", binaryMessenger: messenger)
        events.setStreamHandler(self)
        self.eventChannel = events
    }

    override func application(
        _ app: UIApplication,
        open url: URL,
        options: [UIApplication.OpenURLOptionsKey: Any] = [:]
    ) -> Bool {
        handleIncomingURL(url)
        return true
    }

    func handleIncomingURL(_ url: URL) {
        if url.isFileURL {
            let accessed = url.startAccessingSecurityScopedResource()
            defer {
                if accessed { url.stopAccessingSecurityScopedResource() }
            }
            if let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
               let fileSize = attrs[.size] as? NSNumber,
               fileSize.intValue <= 4 * 1024 * 1024,
               let data = try? Data(contentsOf: url),
               let text = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
               !text.isEmpty {
                if let sink = eventSink {
                    sink(["type": "deeplink", "url": text])
                } else {
                    pendingLaunchLink = text
                }
                return
            }
        }
        let raw = url.absoluteString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return }
        if let sink = eventSink {
            sink(["type": "deeplink", "url": raw])
        } else {
            pendingLaunchLink = raw
        }
    }

    // MARK: - FlutterStreamHandler

    func onListen(withArguments arguments: Any?, eventSink events: @escaping FlutterEventSink) -> FlutterError? {
        self.eventSink = events
        emitCurrentVpnState()
        if let link = pendingLaunchLink, !link.isEmpty {
            pendingLaunchLink = nil
            events(["type": "deeplink", "url": link])
        }
        return nil
    }

    func onCancel(withArguments arguments: Any?) -> FlutterError? {
        self.eventSink = nil
        return nil
    }

    // MARK: - MethodChannel Dispatch

    private func handleMethodCall(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
        let args = call.arguments as? [String: Any]

        switch call.method {
        case "version":
            if let ptr = tachyon_core_version() {
                result(String(cString: ptr))
            } else {
                result("0.3.9")
            }

        case "check":
            let config = (args?["config"] as? String) ?? ""
            DispatchQueue.global(qos: .userInitiated).async {
                let resolvedConfig = self.resolveCachedRuleSetPaths(in: config)
                let rc = resolvedConfig.withCString { cstr in
                    tachyon_core_check(cstr)
                }
                if rc == 0 {
                    DispatchQueue.main.async {
                        result("{\"ok\":true,\"warnings\":[]}")
                    }
                } else {
                    let err = Self.consumeCoreLastError() ?? "ошибка проверки конфигурации"
                    let payload: [String: Any] = ["ok": false, "error": err]
                    let json = Self.encodeJsonString(payload) ?? "{\"ok\":false,\"error\":\"invalid config\"}"
                    DispatchQueue.main.async {
                        result(json)
                    }
                }
            }

        case "fetchSubscription":
            let urlStr = (args?["url"] as? String) ?? ""
            let customUa = (args?["customUa"] as? String) ?? ""
            let sendHwid = (args?["sendHwid"] as? Bool) ?? true
            let customHwid = (args?["customHwid"] as? String) ?? ""
            let insecure = (args?["insecure"] as? Bool) ?? false
            DispatchQueue.global(qos: .userInitiated).async {
                let rawPtr: UnsafeMutablePointer<CChar>? = urlStr.withCString { cUrl in
                    customUa.withCString { cUa in
                        customHwid.withCString { cHwid in
                            tachyon_core_fetch_subscription(
                                cUrl,
                                cUa,
                                sendHwid ? 1 : 0,
                                cHwid,
                                insecure ? 1 : 0
                            )
                        }
                    }
                }
                if let ptr = rawPtr {
                    defer { tachyon_core_string_free(ptr) }
                    let json = String(cString: ptr)
                    DispatchQueue.main.async {
                        result(json)
                    }
                    return
                }
                let lowerUrl = urlStr.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if lowerUrl.hasPrefix("http://") || lowerUrl.hasPrefix("https://") {
                    performIosSubscriptionFetch(
                        urlStr: urlStr,
                        customUa: customUa,
                        sendHwid: sendHwid,
                        customHwid: customHwid,
                        result: result
                    )
                } else {
                    DispatchQueue.main.async {
                        result("{\"ok\":false,\"error\":\"не удалось загрузить подписку через ядро\"}")
                    }
                }
            }

        case "parseSubscription":
            let payloadStr = (args?["payload"] as? String) ?? ""
            DispatchQueue.global(qos: .userInitiated).async {
                let rawPtr = payloadStr.withCString { cPayload in
                    tachyon_core_parse_subscription(cPayload)
                }
                guard let ptr = rawPtr else {
                    DispatchQueue.main.async {
                        result(nil)
                    }
                    return
                }
                defer { tachyon_core_string_free(ptr) }
                let json = String(cString: ptr)
                DispatchQueue.main.async {
                    result(json)
                }
            }

        case "applyDelta":
            guard let baseTyped = args?["base"] as? FlutterStandardTypedData,
                  let patchTyped = args?["patch"] as? FlutterStandardTypedData else {
                result(nil)
                return
            }
            let baseData = baseTyped.data
            let patchData = patchTyped.data
            if baseData.isEmpty || patchData.isEmpty {
                result(nil)
                return
            }
            DispatchQueue.global(qos: .userInitiated).async {
                var outPtr: UnsafeMutablePointer<UInt8>?
                var outLen: Int = 0
                let rc: Int32 = baseData.withUnsafeBytes { baseBuf in
                    patchData.withUnsafeBytes { patchBuf in
                        guard let bPtr = baseBuf.bindMemory(to: UInt8.self).baseAddress,
                              let pPtr = patchBuf.bindMemory(to: UInt8.self).baseAddress else {
                            return -1
                        }
                        return tachyon_core_apply_delta(
                            bPtr,
                            baseData.count,
                            pPtr,
                            patchData.count,
                            &outPtr,
                            &outLen
                        )
                    }
                }
                guard rc == 0, let ptr = outPtr, outLen > 0 else {
                    if let ptr = outPtr {
                        tachyon_core_bytes_free(ptr, outLen)
                    }
                    DispatchQueue.main.async {
                        result(nil)
                    }
                    return
                }
                let outData = Data(bytes: ptr, count: outLen)
                tachyon_core_bytes_free(ptr, outLen)
                DispatchQueue.main.async {
                    result(FlutterStandardTypedData(bytes: outData))
                }
            }

        case "setNetworkState":
            let explicitJson = (args?["json"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let payloadJson = (explicitJson?.isEmpty == false) ? explicitJson! : buildNetworkStateJson()
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                let rc = payloadJson.withCString { cstr in
                    tachyon_core_set_network_state(cstr)
                }
                DispatchQueue.main.async {
                    self?.forwardNetworkStateToExtension(payloadJson)
                    result(rc == 0)
                }
            }

        case "setUidPackages":
            let payloadJson = (args?["json"] as? String) ?? "{}"
            DispatchQueue.global(qos: .userInitiated).async {
                let rc = payloadJson.withCString { cstr in
                    tachyon_core_set_uid_packages(cstr)
                }
                DispatchQueue.main.async {
                    result(Int(rc))
                }
            }

        case "start":
            let config = (args?["config"] as? String) ?? ""
            let serverName = (args?["serverName"] as? String) ?? ""
            let mtu = (args?["mtu"] as? Int) ?? 9000
            let proxyOnly = (args?["proxyOnly"] as? Bool) ?? false
            startVpnTunnel(config: config, serverName: serverName, mtu: mtu, proxyOnly: proxyOnly, result: result)

        case "stop":
            stopVpnTunnel(result: result)

        case "status":
            queryCurrentStatus(result: result)

        case "stats":
            queryTrafficStats(result: result)

        case "logs":
            let limit = (args?["limit"] as? Int) ?? 400
            queryLogs(limit: limit, result: result)

        case "clearLogs":
            clearTunnelLogs(result: result)

        case "filesDir":
            // Retain the settings and rule cache when a sideload gains a custom shared container.
            let directory = Self.customAppGroupId == nil ? workingDirectory : appSupportDirectory
            result(directory.path)

        case "deviceAbi":
            result("ios-arm64")

        case "appVersion":
            result(tachyonInstalledAppVersion())

        case "networkInfo":
            result(currentNetworkType)

        case "wifiInfo":
            if #available(iOS 14.0, *) {
                NEHotspotNetwork.fetchCurrent { [weak self] network in
                    let ssid = network?.ssid ?? ""
                    let rawBssid = (network?.bssid ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                    let bssid = (rawBssid == "00:00:00:00:00:00" || rawBssid == "02:00:00:00:00:00") ? "" : rawBssid
                    self?.currentWifiSsid = ssid
                    self?.currentWifiBssid = bssid
                    let netType = self?.currentNetworkType ?? "other"
                    let isWifi = (netType == "wifi")
                    result([
                        "ssid": ssid,
                        "bssid": bssid,
                        "networkType": netType,
                        "isExpensive": self?.currentIsExpensive ?? false,
                        "isConstrained": self?.currentIsConstrained ?? false,
                        "isWifi": isWifi,
                        "hasPermission": true,
                        "locationEnabled": true,
                        "nearbySsids": ssid.isEmpty ? [String]() : [ssid],
                        "pausedWifiSsid": "",
                    ])
                }
            } else {
                result([
                    "ssid": currentWifiSsid,
                    "bssid": currentWifiBssid,
                    "networkType": currentNetworkType,
                    "isExpensive": currentIsExpensive,
                    "isConstrained": currentIsConstrained,
                    "isWifi": currentNetworkType == "wifi",
                    "hasPermission": true,
                    "locationEnabled": true,
                    "nearbySsids": [String](),
                    "pausedWifiSsid": "",
                ])
            }

        case "requestWifiPermission", "openLocationSettings", "forceResumeFromWifi":
            result(true)

        case "recheckHomeWifi":
            if let mode = args?["homeWifiMode"] as? Bool {
                homeWifiModeEnabled = mode
            }
            if let ssids = args?["trustedWifiSsids"] as? [String] {
                trustedWifiSsidsList = ssids
            }
            syncOnDemandRulesWithManager {
                result(true)
            }

        case "pickConfigFile":
            presentConfigFilePicker(result: result)

        case "consumeLaunchLink":
            let link = pendingLaunchLink
            pendingLaunchLink = nil
            result(link)

        case "apps":
            result([Any]())

        case "appIcon":
            result(nil)

        case "shareText":
            let text = (args?["text"] as? String) ?? ""
            let subject = (args?["subject"] as? String) ?? ""
            presentShareSheet(items: [text], subject: subject)
            result(true)

        case "openUrl":
            guard let rawUrl = args?["url"] as? String,
                  let url = URL(string: rawUrl.trimmingCharacters(in: .whitespacesAndNewlines)) else {
                result(false)
                return
            }
            UIApplication.shared.open(url, options: [:]) { ok in
                result(ok)
            }

        case "scanQr":
            let fromGallery = (args?["fromGallery"] as? Bool) ?? false
            if fromGallery {
                presentGalleryQrPicker(result: result)
            } else {
                presentCameraQrScanner(result: result)
            }

        case "installEngineSo":
            result("requires_apk")

        case "installApk":
            let fileName = (args?["fileName"] as? String) ?? "tachyon-proxy-ios.ipa"
            let fileURL = workingDirectory.appendingPathComponent("update").appendingPathComponent(fileName)
            if FileManager.default.fileExists(atPath: fileURL.path) {
                presentShareSheet(items: [fileURL], subject: "Tachyon Proxy IPA")
                result("ok")
            } else {
                result("error: файл \(fileName) не найден")
            }

        case "secureStoreWrite":
            let key = (args?["key"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let value = args?["value"] as? String
            if key.isEmpty || value == nil {
                result(false)
                return
            }
            result(writeKeychainSecret(key: key, value: value!))

        case "secureStoreRead":
            let key = (args?["key"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if key.isEmpty {
                result(nil)
                return
            }
            result(readKeychainSecret(key: key))

        case "secureStoreDelete":
            let key = (args?["key"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if key.isEmpty {
                result(false)
                return
            }
            result(deleteKeychainSecret(key: key))

        default:
            result(FlutterMethodNotImplemented)
        }
    }

    // MARK: - VPN Lifecycle (NETunnelProviderManager)

    private func loadExistingVpnManager(completion: @escaping (NETunnelProviderManager?) -> Void) {
        NETunnelProviderManager.loadAllFromPreferences { [weak self] managers, _ in
            guard let self = self else {
                completion(nil)
                return
            }
            if let first = managers?.first {
                self.vpnManager = first
                if let proto = first.protocolConfiguration as? NETunnelProviderProtocol,
                   let savedProxyOnly = proto.providerConfiguration?["proxyOnly"] as? Bool {
                    self.currentProxyOnly = savedProxyOnly
                }
                completion(first)
            } else {
                completion(nil)
            }
        }
    }

    private func getOrCreateVpnManager(completion: @escaping (NETunnelProviderManager?, Error?) -> Void) {
        NETunnelProviderManager.loadAllFromPreferences { [weak self] managers, error in
            if let error = error {
                completion(nil, error)
                return
            }
            let manager = managers?.first ?? NETunnelProviderManager()
            self?.vpnManager = manager
            completion(manager, nil)
        }
    }

    private func startVpnTunnel(
        config: String,
        serverName: String,
        mtu: Int,
        proxyOnly: Bool,
        result: @escaping FlutterResult
    ) {
        guard !config.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            result("Пустая конфигурация туннеля")
            return
        }

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }

            // Проверяем конфигурацию ядром до запуска NetworkExtension
            let resolvedConfig = self.resolveCachedRuleSetPaths(in: config)
            let checkRc = resolvedConfig.withCString { cstr in
                tachyon_core_check(cstr)
            }
            if checkRc != 0 {
                let err = Self.consumeCoreLastError() ?? "Конфигурация отклонена ядром tachyon-core"
                DispatchQueue.main.async {
                    result(err)
                }
                return
            }

            let hasAppGroup = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: Self.appGroupId) != nil
            let workDir = self.workingDirectory
            let tunnelConfig: String
            let trsFiles: [String: Data]
            if hasAppGroup {
                do {
                    tunnelConfig = try self.copyRuleSetsToSharedDirectory(in: resolvedConfig, workDir: workDir)
                } catch {
                    DispatchQueue.main.async {
                        result("Не удалось подготовить списки правил iOS: \(error.localizedDescription)")
                    }
                    return
                }
                trsFiles = [:]
            } else {
                tunnelConfig = resolvedConfig
                trsFiles = self.collectReferencedTrsFiles(from: resolvedConfig)
            }
            let activeConfigURL = workDir.appendingPathComponent("active_config.json")
            try? tunnelConfig.write(to: activeConfigURL, atomically: true, encoding: .utf8)

            DispatchQueue.main.async {
                self.applyAndStartVpnManager(
                    config: tunnelConfig,
                    serverName: serverName,
                    mtu: mtu,
                    proxyOnly: proxyOnly,
                    trsFiles: trsFiles,
                    result: result
                )
            }
        }
    }

    private func applyAndStartVpnManager(
        config: String,
        serverName: String,
        mtu: Int,
        proxyOnly: Bool,
        trsFiles: [String: Data],
        result: @escaping FlutterResult
    ) {
        currentServerName = serverName
        lastTunnelError = ""
        userInitiatedStop = false
        clearPersistedTunnelError()

        getOrCreateVpnManager { [weak self] manager, error in
            guard let self = self else { return }
            if let error = error {
                result("Ошибка доступа к VPN-профилю iOS: \(error.localizedDescription)")
                return
            }
            guard let manager = manager else {
                result("Не удалось создать NETunnelProviderManager")
                return
            }

            let previousProxyOnly: Bool
            if let existingProto = manager.protocolConfiguration as? NETunnelProviderProtocol,
               let savedProxyOnly = existingProto.providerConfiguration?["proxyOnly"] as? Bool {
                previousProxyOnly = savedProxyOnly
            } else {
                previousProxyOnly = self.currentProxyOnly
            }

            let baseBundleId = Bundle.main.bundleIdentifier ?? "app.tachyon.tachyonProxy"
            let proto = (manager.protocolConfiguration as? NETunnelProviderProtocol) ?? NETunnelProviderProtocol()
            proto.providerBundleIdentifier = "\(baseBundleId).PacketTunnel"
            proto.serverAddress = serverName.isEmpty ? "Tachyon" : serverName
            let initialNetworkJson = self.buildNetworkStateJson()
            let trsTotalBytes = trsFiles.values.reduce(0) { $0 + $1.count }
            let configBytes = config.utf8.count
            // iOS ограничивает NETunnelProviderProtocol.providerConfiguration размером 524 288 байт (512 КиБ).
            // Встраиваем .trs в providerConfiguration только если итоговый профиль гарантированно маленький;
            // иначе передаём .trs чанками по sendProviderMessage с кэшированием на стороне расширения.
            let inlineTrsInPrefs = !trsFiles.isEmpty && (configBytes + trsTotalBytes <= 256 * 1024)
            let needsChunkedTrsSync = !trsFiles.isEmpty && !inlineTrsInPrefs

            if configBytes > 480 * 1024 {
                let kib = (configBytes + 1023) / 1024
                result(
                    "Конфигурация VPN-профиля iOS слишком велика (\(kib) КиБ при лимите 512 КиБ). "
                    + "Выберите один сервер вместо «Автовыбор (все серверы)», уменьшите число пользовательских правил "
                    + "или используйте сборку с App Groups (ключ TachyonAppGroupIdentifier)."
                )
                return
            }

            var providerConfig: [String: Any] = [
                "config": config,
                "serverName": serverName,
                "mtu": mtu,
                "proxyOnly": proxyOnly,
                "networkStateJson": initialNetworkJson,
            ]
            if inlineTrsInPrefs {
                providerConfig["trsFiles"] = trsFiles
            }
            proto.providerConfiguration = providerConfig

            manager.protocolConfiguration = proto
            manager.localizedDescription = serverName.isEmpty ? "Tachyon Proxy" : "Tachyon · \(serverName)"
            manager.isEnabled = true
            applyOnDemandRules(to: manager)

            manager.saveToPreferences { saveError in
                if let saveError = saveError {
                    let desc = saveError.localizedDescription
                    if desc.localizedCaseInsensitiveContains("too large") || desc.contains("524288") {
                        let kib = (configBytes + 1023) / 1024
                        result(
                            "VPN-профиль iOS превышает системный лимит 512 КиБ (размер конфигурации: \(kib) КиБ). "
                            + "Уменьшите число серверов в автовыборе, отключите лишние локальные списки правил "
                            + "или подпишите приложение и PacketTunnelExtension с общей App Group."
                        )
                    } else {
                        result("Не удалось сохранить VPN-профиль iOS: \(desc)")
                    }
                    return
                }
                manager.loadFromPreferences { loadError in
                    if let loadError = loadError {
                        result("Не удалось перезагрузить VPN-профиль iOS: \(loadError.localizedDescription)")
                        return
                    }
                    var startOpts: [String: NSObject] = [
                        "config": config as NSString,
                        "mtu": NSNumber(value: mtu),
                        "proxyOnly": NSNumber(value: proxyOnly),
                        "networkStateJson": initialNetworkJson as NSString,
                    ]
                    if needsChunkedTrsSync {
                        startOpts["awaitTrsSync"] = NSNumber(value: true)
                    }

                    let startAndMaybeSync: () -> Void = {
                        do {
                            try manager.connection.startVPNTunnel(options: startOpts)
                            self.currentProxyOnly = proxyOnly
                            if needsChunkedTrsSync,
                               let session = manager.connection as? NETunnelProviderSession {
                                self.syncTrsFilesToExtension(
                                    trsFiles: trsFiles,
                                    session: session,
                                    commitStart: true
                                ) { syncErr in
                                    result(syncErr)
                                }
                            } else {
                                result(nil)
                            }
                        } catch {
                            result("Не удалось запустить туннель iOS: \(error.localizedDescription)")
                        }
                    }

                    let stopAndStart = {
                        self.isRestartingTunnel = true
                        manager.connection.stopVPNTunnel()
                        self.waitForTunnelDisconnect(connection: manager.connection, timeout: 8.0) { disconnected in
                            self.isRestartingTunnel = false
                            if disconnected {
                                startAndMaybeSync()
                            } else {
                                let err = "Предыдущая сессия VPN не успела завершиться за 8 с"
                                self.lastTunnelError = err
                                result(err)
                            }
                        }
                    }

                    if manager.connection.status == .connected,
                       previousProxyOnly == proxyOnly,
                       let session = manager.connection as? NETunnelProviderSession {
                        let sendReload = {
                            self.sendExtensionCommand(["cmd": "reload", "config": config], session: session) { reply in
                                if (reply?["ok"] as? Bool) == true {
                                    self.currentProxyOnly = proxyOnly
                                    result(nil)
                                } else {
                                    stopAndStart()
                                }
                            }
                        }
                        if needsChunkedTrsSync {
                            self.syncTrsFilesToExtension(
                                trsFiles: trsFiles,
                                session: session,
                                commitStart: false
                            ) { syncErr in
                                if syncErr == nil {
                                    sendReload()
                                } else {
                                    stopAndStart()
                                }
                            }
                        } else {
                            sendReload()
                        }
                    } else if manager.connection.status == .connected
                        || manager.connection.status == .connecting
                        || manager.connection.status == .reasserting {
                        stopAndStart()
                    } else if manager.connection.status == .disconnecting {
                        self.isRestartingTunnel = true
                        self.waitForTunnelDisconnect(connection: manager.connection, timeout: 8.0) { disconnected in
                            self.isRestartingTunnel = false
                            if disconnected {
                                startAndMaybeSync()
                            } else {
                                let err = "Предыдущая сессия VPN не успела завершиться за 8 с"
                                self.lastTunnelError = err
                                result(err)
                            }
                        }
                    } else {
                        startAndMaybeSync()
                    }
                }
            }
        }
    }

    private func stopVpnTunnel(result: @escaping FlutterResult) {
        userInitiatedStop = true
        lastTunnelError = ""
        clearPersistedTunnelError()
        if let manager = vpnManager {
            manager.connection.stopVPNTunnel()
            result(nil)
        } else {
            loadExistingVpnManager { manager in
                manager?.connection.stopVPNTunnel()
                result(nil)
            }
        }
    }

    private func queryCurrentStatus(result: @escaping FlutterResult) {
        let respond = { [weak self] (manager: NETunnelProviderManager?) in
            guard let self = self else { return }
            let connection = manager?.connection
            let statusStr = Self.mapVpnStatus(connection?.status ?? .disconnected)
            if statusStr == "disconnected" {
                let finishDisconnected = {
                    if self.userInitiatedStop || self.isRestartingTunnel {
                        result([
                            "status": "disconnected",
                            "error": "",
                            "server": self.currentServerName,
                        ])
                        return
                    }
                    self.resolveDisconnectError(connection: connection) { resolvedErr in
                        if !resolvedErr.isEmpty {
                            self.lastTunnelError = resolvedErr
                        }
                        result([
                            "status": resolvedErr.isEmpty ? "disconnected" : "failed",
                            "error": resolvedErr,
                            "server": self.currentServerName,
                        ])
                    }
                }
                if let session = connection as? NETunnelProviderSession {
                    self.sendExtensionCommand(["cmd": "status"], session: session) { reply in
                        let extErr = ((reply?["error"] as? String) ?? "")
                            .trimmingCharacters(in: .whitespacesAndNewlines)
                        if !extErr.isEmpty {
                            self.lastTunnelError = extErr
                            result([
                                "status": "failed",
                                "error": extErr,
                                "server": self.currentServerName,
                            ])
                        } else {
                            finishDisconnected()
                        }
                    }
                } else {
                    finishDisconnected()
                }
            } else {
                result([
                    "status": statusStr,
                    "error": self.lastTunnelError,
                    "server": self.currentServerName,
                ])
            }
        }

        if let manager = vpnManager {
            respond(manager)
        } else {
            loadExistingVpnManager(completion: respond)
        }
    }

    private func queryTrafficStats(result: @escaping FlutterResult) {
        guard let session = vpnManager?.connection as? NETunnelProviderSession,
              session.status == .connected else {
            result("{\"running\":false,\"up\":0,\"down\":0,\"connections\":0}")
            return
        }
        sendExtensionCommand(["cmd": "stats"], session: session) { reply in
            guard let reply = reply,
                  let json = Self.encodeJsonString(reply) else {
                result("{\"running\":true,\"up\":0,\"down\":0,\"connections\":0}")
                return
            }
            result(json)
        }
    }

    private func queryLogs(limit: Int, result: @escaping FlutterResult) {
        if let session = vpnManager?.connection as? NETunnelProviderSession,
           session.status == .connected || session.status == .connecting {
            sendExtensionCommand(["cmd": "logs", "limit": limit], session: session) { [weak self] reply in
                if let lines = reply?["lines"] as? [String], !lines.isEmpty {
                    result(lines)
                } else {
                    result(self?.readLocalLogFile(limit: limit) ?? [])
                }
            }
        } else {
            result(readLocalLogFile(limit: limit))
        }
    }

    private func clearTunnelLogs(result: @escaping FlutterResult) {
        let logURL = workingDirectory.appendingPathComponent("core.log")
        try? "".write(to: logURL, atomically: true, encoding: .utf8)
        if let session = vpnManager?.connection as? NETunnelProviderSession,
           session.status == .connected {
            sendExtensionCommand(["cmd": "clearLogs"], session: session) { _ in
                result(true)
            }
        } else {
            result(true)
        }
    }

    @objc private func vpnStatusDidChange(_ notification: Notification) {
        emitCurrentVpnState(notification.object as? NEVPNConnection)
    }

    private func emitCurrentVpnState(_ connectionOverride: NEVPNConnection? = nil) {
        guard let sink = eventSink else { return }
        let connection = connectionOverride ?? vpnManager?.connection
        let status = connection?.status ?? .disconnected
        if status == .connected {
            userInitiatedStop = false
            isRestartingTunnel = false
            lastTunnelError = ""
            clearPersistedTunnelError()
            sink([
                "type": "state",
                "status": "connected",
                "error": "",
            ])
            return
        }
        if status == .connecting || status == .reasserting {
            userInitiatedStop = false
            lastTunnelError = ""
            clearPersistedTunnelError()
            sink([
                "type": "state",
                "status": "connecting",
                "error": "",
            ])
            return
        }
        if status == .disconnecting {
            sink([
                "type": "state",
                "status": "disconnecting",
                "error": "",
            ])
            return
        }

        if userInitiatedStop || isRestartingTunnel {
            userInitiatedStop = false
            sink([
                "type": "state",
                "status": "disconnected",
                "error": "",
            ])
            return
        }

        resolveDisconnectError(connection: connection) { [weak self] resolvedErr in
            guard let self = self, let currentSink = self.eventSink else { return }
            let latestStatus = (connectionOverride ?? self.vpnManager?.connection)?.status ?? .disconnected
            guard latestStatus == .disconnected || latestStatus == .invalid else { return }
            if !resolvedErr.isEmpty {
                self.lastTunnelError = resolvedErr
                currentSink([
                    "type": "state",
                    "status": "failed",
                    "error": resolvedErr,
                ])
            } else {
                currentSink([
                    "type": "state",
                    "status": "disconnected",
                    "error": "",
                ])
            }
        }
    }

    private func waitForTunnelDisconnect(
        connection: NEVPNConnection,
        timeout: TimeInterval = 8.0,
        completion: @escaping (Bool) -> Void
    ) {
        let initial = connection.status
        if initial == .disconnected || initial == .invalid {
            completion(true)
            return
        }
        let deadline = Date().addingTimeInterval(timeout)
        var finished = false
        var observer: NSObjectProtocol?
        let timer = DispatchSource.makeTimerSource(queue: .main)

        let finish: (Bool) -> Void = { ok in
            guard !finished else { return }
            finished = true
            timer.cancel()
            if let obs = observer {
                NotificationCenter.default.removeObserver(obs)
                observer = nil
            }
            completion(ok)
        }

        observer = NotificationCenter.default.addObserver(
            forName: .NEVPNStatusDidChange,
            object: connection,
            queue: .main
        ) { _ in
            let cur = connection.status
            if cur == .disconnected || cur == .invalid {
                finish(true)
            }
        }

        timer.schedule(deadline: .now() + 0.1, repeating: 0.1)
        timer.setEventHandler {
            let cur = connection.status
            if cur == .disconnected || cur == .invalid {
                finish(true)
            } else if Date() >= deadline {
                finish(false)
            }
        }
        timer.resume()
    }

    private func resolveDisconnectError(
        connection: NEVPNConnection?,
        completion: @escaping (String) -> Void
    ) {
        let persisted = readPersistedTunnelError()
        if !persisted.isEmpty {
            completion(persisted)
            return
        }
        if !lastTunnelError.isEmpty {
            completion(lastTunnelError)
            return
        }
        if #available(iOS 16.0, *), let conn = connection {
            conn.fetchLastDisconnectError { [weak self] error in
                DispatchQueue.main.async {
                    let recheckedPersisted = self?.readPersistedTunnelError() ?? ""
                    if !recheckedPersisted.isEmpty {
                        completion(recheckedPersisted)
                        return
                    }
                    if let err = error {
                        let desc = err.localizedDescription.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !desc.isEmpty {
                            completion(desc)
                            return
                        }
                    }
                    completion(self?.lastTunnelError ?? "")
                }
            }
            return
        }
        completion("")
    }

    private func readPersistedTunnelError() -> String {
        if let defaults = UserDefaults(suiteName: Self.appGroupId),
           let saved = defaults.string(forKey: Self.lastErrorDefaultsKey)?
               .trimmingCharacters(in: .whitespacesAndNewlines),
           !saved.isEmpty {
            return saved
        }
        let errFile = workingDirectory.appendingPathComponent(Self.lastErrorFileName)
        if let raw = try? String(contentsOf: errFile, encoding: .utf8) {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                return trimmed
            }
        }
        return ""
    }

    private func clearPersistedTunnelError() {
        if let defaults = UserDefaults(suiteName: Self.appGroupId) {
            defaults.removeObject(forKey: Self.lastErrorDefaultsKey)
        }
        let errFile = workingDirectory.appendingPathComponent(Self.lastErrorFileName)
        try? FileManager.default.removeItem(at: errFile)
    }

    private static func mapVpnStatus(_ status: NEVPNStatus) -> String {
        switch status {
        case .connected:
            return "connected"
        case .connecting, .reasserting:
            return "connecting"
        case .disconnecting:
            return "disconnecting"
        case .disconnected, .invalid:
            return "disconnected"
        @unknown default:
            return "disconnected"
        }
    }

    private static func sha256Hex(_ data: Data) -> String {
        let digest = SHA256.hash(data: data)
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private func syncTrsFilesToExtension(
        trsFiles: [String: Data],
        session: NETunnelProviderSession,
        commitStart: Bool,
        completion: @escaping (String?) -> Void
    ) {
        let sortedEntries = trsFiles.sorted { $0.key < $1.key }
        var attempts = 0
        let maxAttempts = 100

        func pollExtensionReady() {
            attempts += 1
            self.sendExtensionCommand(["cmd": "trsHas"], session: session) { reply in
                if let reply = reply, let remoteFiles = reply["files"] as? [String: [String: Any]] {
                    var queue: [(String, Data)] = []
                    for (name, data) in sortedEntries {
                        let localHash = Self.sha256Hex(data)
                        if let meta = remoteFiles[name],
                           let remoteSize = (meta["size"] as? NSNumber)?.int64Value,
                           let remoteHash = meta["hash"] as? String,
                           remoteSize == Int64(data.count),
                           remoteHash == localHash {
                            continue
                        }
                        queue.append((name, data))
                    }
                    sendFile(at: 0, offset: 0, queue: queue)
                    return
                }
                if attempts < maxAttempts {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                        pollExtensionReady()
                    }
                } else {
                    let err = "Расширение PacketTunnel iOS не ответило на синхронизацию списков .trs"
                    self.lastTunnelError = err
                    if commitStart {
                        session.stopVPNTunnel()
                    }
                    completion(err)
                }
            }
        }

        let chunkSize = 96 * 1024
        func sendFile(at index: Int, offset: Int, queue: [(String, Data)]) {
            if index >= queue.count {
                if commitStart {
                    self.sendExtensionCommand(["cmd": "trsCommit"], session: session) { reply in
                        if (reply?["ok"] as? Bool) == false {
                            let err = (reply?["error"] as? String) ?? "Не удалось запустить ядро после передачи списков .trs"
                            self.lastTunnelError = err
                            session.stopVPNTunnel()
                            completion(err)
                        } else {
                            completion(nil)
                        }
                    }
                } else {
                    completion(nil)
                }
                return
            }

            let (name, data) = queue[index]
            let end = min(offset + chunkSize, data.count)
            let slice = data.subdata(in: offset..<end)
            let isLast = end >= data.count
            let payload: [String: Any] = [
                "cmd": "trsPutChunk",
                "name": name,
                "offset": offset,
                "data": slice.base64EncodedString(),
                "eof": isLast,
            ]
            self.sendExtensionCommand(payload, session: session) { reply in
                guard (reply?["ok"] as? Bool) == true else {
                    let err = (reply?["error"] as? String) ?? "Ошибка передачи списка \(name) в PacketTunnel"
                    self.lastTunnelError = err
                    if commitStart {
                        session.stopVPNTunnel()
                    }
                    completion(err)
                    return
                }
                if isLast {
                    sendFile(at: index + 1, offset: 0, queue: queue)
                } else {
                    sendFile(at: index, offset: end, queue: queue)
                }
            }
        }

        pollExtensionReady()
    }

    private func sendExtensionCommand(
        _ payload: [String: Any],
        session: NETunnelProviderSession,
        completion: @escaping ([String: Any]?) -> Void
    ) {
        guard let data = try? JSONSerialization.data(withJSONObject: payload) else {
            completion(nil)
            return
        }
        do {
            try session.sendProviderMessage(data) { responseData in
                DispatchQueue.main.async {
                    guard let responseData = responseData,
                          let obj = try? JSONSerialization.jsonObject(with: responseData) as? [String: Any] else {
                        completion(nil)
                        return
                    }
                    completion(obj)
                }
            }
        } catch {
            DispatchQueue.main.async {
                completion(nil)
            }
        }
    }

    private func resolveCachedRuleSetPaths(in configJson: String) -> String {
        let listsDir = appSupportDirectory.appendingPathComponent("lists", isDirectory: true)
        return rewriteLocalRuleSetPaths(in: configJson) { source in
            // Saved paths may refer to a previous iOS application container.
            guard source.deletingLastPathComponent().path.hasSuffix("/Library/Application Support/tachyon/lists") else {
                return source
            }
            let current = listsDir.appendingPathComponent(source.lastPathComponent)
            return FileManager.default.isReadableFile(atPath: current.path) ? current : source
        }
    }

    private func copyRuleSetsToSharedDirectory(in configJson: String, workDir: URL) throws -> String {
        let listsDir = workDir.appendingPathComponent("lists", isDirectory: true)
        let fm = FileManager.default
        try fm.createDirectory(at: listsDir, withIntermediateDirectories: true)
        return try rewriteLocalRuleSetPaths(in: configJson) { source in
            let destination = listsDir.appendingPathComponent(source.lastPathComponent)
            if source.standardizedFileURL != destination.standardizedFileURL,
               !fm.contentsEqual(atPath: source.path, andPath: destination.path) {
                try Data(contentsOf: source).write(to: destination, options: .atomic)
            }
            return destination
        }
    }

    private func rewriteLocalRuleSetPaths(
        in configJson: String,
        transform: (URL) throws -> URL
    ) rethrows -> String {
        guard let data = configJson.data(using: .utf8),
              var root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              var route = root["route"] as? [String: Any],
              var ruleSets = route["rule_set"] as? [[String: Any]] else {
            return configJson
        }
        for index in ruleSets.indices where (ruleSets[index]["type"] as? String) == "local" {
            guard let path = ruleSets[index]["path"] as? String, !path.isEmpty else { continue }
            let source = URL(fileURLWithPath: path)
            let destination = try transform(source)
            if source != destination {
                ruleSets[index]["path"] = destination.path
            }
        }
        route["rule_set"] = ruleSets
        root["route"] = route
        return Self.encodeJsonString(root) ?? configJson
    }

    private func collectReferencedTrsFiles(from configJson: String) -> [String: Data] {
        var out: [String: Data] = [:]
        guard let data = configJson.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let route = root["route"] as? [String: Any],
              let ruleSets = route["rule_set"] as? [[String: Any]] else {
            return out
        }
        for rs in ruleSets where (rs["type"] as? String) == "local" {
            if let path = rs["path"] as? String,
               FileManager.default.fileExists(atPath: path),
               let fileData = try? Data(contentsOf: URL(fileURLWithPath: path)) {
                let name = URL(fileURLWithPath: path).lastPathComponent
                out[name] = fileData
            }
        }
        return out
    }

    private func readLocalLogFile(limit: Int) -> [String] {
        let logURL = workingDirectory.appendingPathComponent("core.log")
        guard let content = try? String(contentsOf: logURL, encoding: .utf8) else {
            return []
        }
        let lines = content.components(separatedBy: .newlines).filter { !$0.isEmpty }
        return lines.count <= limit ? lines : Array(lines.suffix(limit))
    }

    // MARK: - Network Monitor

    private func startNetworkMonitor() {
        pathMonitor.pathUpdateHandler = { [weak self] path in
            guard let self = self else { return }
            if path.status != .satisfied {
                self.currentNetworkType = "none"
            } else if path.usesInterfaceType(.wifi) {
                self.currentNetworkType = "wifi"
            } else if path.usesInterfaceType(.cellular) {
                self.currentNetworkType = "cellular"
            } else if path.usesInterfaceType(.wiredEthernet) {
                self.currentNetworkType = "ethernet"
            } else {
                self.currentNetworkType = "other"
            }
            self.currentIsExpensive = path.isExpensive
            self.currentIsConstrained = path.isConstrained
            if self.currentNetworkType != "wifi" {
                self.currentWifiSsid = ""
                self.currentWifiBssid = ""
                self.pushNetworkStateToCoreAndExtension()
            } else if #available(iOS 14.0, *) {
                NEHotspotNetwork.fetchCurrent { [weak self] network in
                    guard let self = self else { return }
                    self.currentWifiSsid = network?.ssid ?? ""
                    let rawBssid = (network?.bssid ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                    self.currentWifiBssid = (rawBssid == "00:00:00:00:00:00" || rawBssid == "02:00:00:00:00:00") ? "" : rawBssid
                    self.pushNetworkStateToCoreAndExtension()
                }
            } else {
                self.pushNetworkStateToCoreAndExtension()
            }
        }
        pathMonitor.start(queue: monitorQueue)
    }

    private func buildNetworkStateJson() -> String {
        let coreType: String
        switch currentNetworkType {
        case "wifi", "cellular", "ethernet", "other":
            coreType = currentNetworkType
        default:
            coreType = "other"
        }
        let payload: [String: Any] = [
            "network_type": coreType,
            "wifi_ssid": coreType == "wifi" ? currentWifiSsid : "",
            "wifi_bssid": coreType == "wifi" ? currentWifiBssid : "",
            "network_is_expensive": currentIsExpensive,
            "network_is_constrained": currentIsConstrained,
        ]
        return Self.encodeJsonString(payload) ?? "{}"
    }

    private func pushNetworkStateToCoreAndExtension() {
        let json = buildNetworkStateJson()
        _ = json.withCString { cstr in
            tachyon_core_set_network_state(cstr)
        }
        DispatchQueue.main.async { [weak self] in
            self?.forwardNetworkStateToExtension(json)
        }
    }

    private func forwardNetworkStateToExtension(_ json: String) {
        guard let session = vpnManager?.connection as? NETunnelProviderSession else { return }
        let st = session.status
        guard st == .connected || st == .connecting || st == .reasserting else { return }
        sendExtensionCommand(["cmd": "networkState", "json": json], session: session) { _ in }
    }

    // MARK: - Share Sheet & QR Scanner

    private var activeRootViewController: UIViewController? {
        for scene in UIApplication.shared.connectedScenes {
            if let windowScene = scene as? UIWindowScene {
                for window in windowScene.windows where window.isKeyWindow {
                    return window.rootViewController
                }
                if let first = windowScene.windows.first?.rootViewController {
                    return first
                }
            }
        }
        return window?.rootViewController
    }

    private func presentShareSheet(items: [Any], subject: String) {
        guard let rootVC = activeRootViewController else { return }
        let activityVC = UIActivityViewController(activityItems: items, applicationActivities: nil)
        if !subject.isEmpty {
            activityVC.setValue(subject, forKey: "subject")
        }
        if let pop = activityVC.popoverPresentationController {
            pop.sourceView = rootVC.view
            pop.sourceRect = CGRect(x: rootVC.view.bounds.midX, y: rootVC.view.bounds.midY, width: 1, height: 1)
            pop.permittedArrowDirections = []
        }
        rootVC.present(activityVC, animated: true)
    }

    private func presentCameraQrScanner(result: @escaping FlutterResult) {
        guard let rootVC = activeRootViewController else {
            result(nil)
            return
        }
        let scannerVC = TachyonQrScannerViewController { scannedValue in
            result(scannedValue)
        }
        scannerVC.modalPresentationStyle = .fullScreen
        rootVC.present(scannerVC, animated: true)
    }

    private func presentGalleryQrPicker(result: @escaping FlutterResult) {
        guard let rootVC = activeRootViewController else {
            result(nil)
            return
        }
        var config = PHPickerConfiguration()
        config.selectionLimit = 1
        config.filter = .images
        let picker = PHPickerViewController(configuration: config)
        let delegate = TachyonGalleryQrPickerDelegate { scanned in
            result(scanned)
        }
        objc_setAssociatedObject(picker, &TachyonGalleryQrPickerDelegate.assocKey, delegate, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        picker.delegate = delegate
        rootVC.present(picker, animated: true)
    }

    // MARK: - Static Utilities

    private static func consumeCoreLastError() -> String? {
        guard let ptr = tachyon_core_last_error() else { return nil }
        defer { tachyon_core_string_free(ptr) }
        let msg = String(cString: ptr).trimmingCharacters(in: .whitespacesAndNewlines)
        return msg.isEmpty ? nil : msg
    }

    private static func encodeJsonString(_ dict: [String: Any]) -> String? {
        guard let data = try? JSONSerialization.data(withJSONObject: dict) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private static let keychainService = "app.tachyon.proxy.device_auth"

    private func writeKeychainSecret(key: String, value: String) -> Bool {
        guard let data = value.data(using: .utf8) else { return false }
        let baseQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.keychainService,
            kSecAttrAccount as String: key,
        ]
        SecItemDelete(baseQuery as CFDictionary)
        var addQuery = baseQuery
        addQuery[kSecValueData as String] = data
        addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let status = SecItemAdd(addQuery as CFDictionary, nil)
        return status == errSecSuccess
    }

    private func readKeychainSecret(key: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.keychainService,
            kSecAttrAccount as String: key,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess, let data = item as? Data else {
            return nil
        }
        return String(data: data, encoding: .utf8)
    }

    private func deleteKeychainSecret(key: String) -> Bool {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.keychainService,
            kSecAttrAccount as String: key,
        ]
        let status = SecItemDelete(query as CFDictionary)
        return status == errSecSuccess || status == errSecItemNotFound
    }
}

// MARK: - Gallery QR Picker Delegate

private final class TachyonGalleryQrPickerDelegate: NSObject, PHPickerViewControllerDelegate {
    static var assocKey: UInt8 = 0
    private let onComplete: (String?) -> Void
    private var completed = false

    init(onComplete: @escaping (String?) -> Void) {
        self.onComplete = onComplete
    }

    func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
        picker.dismiss(animated: true)
        guard !completed else { return }
        completed = true

        guard let provider = results.first?.itemProvider,
              provider.canLoadObject(ofClass: UIImage.self) else {
            onComplete(nil)
            return
        }

        provider.loadObject(ofClass: UIImage.self) { object, _ in
            guard let image = object as? UIImage,
                  let ciImage = CIImage(image: image),
                  let detector = CIDetector(
                      ofType: CIDetectorTypeQRCode,
                      context: nil,
                      options: [CIDetectorAccuracy: CIDetectorAccuracyHigh]
                  ) else {
                DispatchQueue.main.async { self.onComplete(nil) }
                return
            }
            let features = detector.features(in: ciImage)
            let qrFeature = features.compactMap { $0 as? CIQRCodeFeature }.first
            let payload = qrFeature?.messageString
            DispatchQueue.main.async {
                self.onComplete(payload)
            }
        }
    }
}

// MARK: - Camera QR Scanner ViewController

private final class TachyonQrScannerViewController: UIViewController, AVCaptureMetadataOutputObjectsDelegate {
    private let onComplete: (String?) -> Void
    private let captureSession = AVCaptureSession()
    private var previewLayer: AVCaptureVideoPreviewLayer?
    private var finished = false

    init(onComplete: @escaping (String?) -> Void) {
        self.onComplete = onComplete
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = UIColor(red: 0.04, green: 0.043, blue: 0.05, alpha: 1.0)

        guard let videoCaptureDevice = AVCaptureDevice.default(for: .video),
              let videoInput = try? AVCaptureDeviceInput(device: videoCaptureDevice),
              captureSession.canAddInput(videoInput) else {
            closeWithResult(nil)
            return
        }
        captureSession.addInput(videoInput)

        let metadataOutput = AVCaptureMetadataOutput()
        guard captureSession.canAddOutput(metadataOutput) else {
            closeWithResult(nil)
            return
        }
        captureSession.addOutput(metadataOutput)
        metadataOutput.setMetadataObjectsDelegate(self, queue: DispatchQueue.main)
        metadataOutput.metadataObjectTypes = [.qr]

        let preview = AVCaptureVideoPreviewLayer(session: captureSession)
        preview.frame = view.layer.bounds
        preview.videoGravity = .resizeAspectFill
        view.layer.addSublayer(preview)
        self.previewLayer = preview

        let closeButton = UIButton(type: .system)
        closeButton.setTitle("Отмена", for: .normal)
        closeButton.setTitleColor(.white, for: .normal)
        closeButton.titleLabel?.font = .systemFont(ofSize: 16, weight: .semibold)
        closeButton.backgroundColor = UIColor.black.withAlphaComponent(0.65)
        closeButton.layer.cornerRadius = 10
        closeButton.translatesAutoresizingMaskIntoConstraints = false
        closeButton.contentEdgeInsets = UIEdgeInsets(top: 10, left: 20, bottom: 10, right: 20)
        closeButton.addTarget(self, action: #selector(cancelTapped), for: .touchUpInside)
        view.addSubview(closeButton)

        NSLayoutConstraint.activate([
            closeButton.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -28),
            closeButton.centerXAnchor.constraint(equalTo: view.centerXAnchor),
        ])

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            self?.captureSession.startRunning()
        }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        previewLayer?.frame = view.layer.bounds
    }

    @objc private func cancelTapped() {
        closeWithResult(nil)
    }

    func metadataOutput(
        _ output: AVCaptureMetadataOutput,
        didOutput metadataObjects: [AVMetadataObject],
        from connection: AVCaptureConnection
    ) {
        guard !finished,
              let readableObject = metadataObjects.first as? AVMetadataMachineReadableCodeObject,
              let stringValue = readableObject.stringValue,
              !stringValue.isEmpty else {
            return
        }
        AudioServicesPlaySystemSound(SystemSoundID(kSystemSoundID_Vibrate))
        closeWithResult(stringValue)
    }

    private func closeWithResult(_ value: String?) {
        guard !finished else { return }
        finished = true
        if captureSession.isRunning {
            DispatchQueue.global(qos: .userInitiated).async { [ captureSession ] in
                captureSession.stopRunning()
            }
        }
        dismiss(animated: true) { [onComplete] in
            onComplete(value)
        }
    }
}

// MARK: - On-Demand Wi-Fi & Document Picker Support

extension AppDelegate {
    fileprivate func applyOnDemandRules(to manager: NETunnelProviderManager) {
        let cleaned = trustedWifiSsidsList
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        if homeWifiModeEnabled && !cleaned.isEmpty {
            let disconnectRule = NEOnDemandRuleDisconnect()
            disconnectRule.interfaceTypeMatch = .wiFi
            disconnectRule.ssidMatch = cleaned
            let connectRule = NEOnDemandRuleConnect()
            connectRule.interfaceTypeMatch = .any
            manager.onDemandRules = [disconnectRule, connectRule]
            manager.isOnDemandEnabled = true
        } else {
            manager.onDemandRules = []
            manager.isOnDemandEnabled = false
        }
    }

    fileprivate func syncOnDemandRulesWithManager(completion: @escaping () -> Void) {
        getOrCreateVpnManager { [weak self] manager, _ in
            guard let self = self, let manager = manager else {
                completion()
                return
            }
            self.applyOnDemandRules(to: manager)
            manager.saveToPreferences { _ in
                completion()
            }
        }
    }

    fileprivate func presentConfigFilePicker(result: @escaping FlutterResult) {
        guard let rootVC = activeRootViewController else {
            result(nil)
            return
        }
        let picker: UIDocumentPickerViewController
        if #available(iOS 14.0, *) {
            #if canImport(UniformTypeIdentifiers)
            var types: [UTType] = [.plainText, .json, .data, .item]
            if let confType = UTType(filenameExtension: "conf") {
                types.insert(confType, at: 0)
            }
            if let fptnType = UTType(filenameExtension: "fptn") {
                types.insert(fptnType, at: 0)
            }
            for ext in ["tachyon-bundle", "tachyon-req", "tachyon-ack"] {
                if let customType = UTType(filenameExtension: ext) {
                    types.insert(customType, at: 0)
                }
            }
            picker = UIDocumentPickerViewController(forOpeningContentTypes: types, asCopy: true)
            #else
            picker = UIDocumentPickerViewController(documentTypes: ["public.text", "public.json", "public.data", "public.item"], in: .import)
            #endif
        } else {
            picker = UIDocumentPickerViewController(documentTypes: ["public.text", "public.json", "public.data", "public.item"], in: .import)
        }
        picker.allowsMultipleSelection = false
        let delegate = TachyonConfigDocumentPickerDelegate { payload in
            result(payload)
        }
        objc_setAssociatedObject(picker, &TachyonConfigDocumentPickerDelegate.assocKey, delegate, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        picker.delegate = delegate
        rootVC.present(picker, animated: true)
    }
}

private final class TachyonConfigDocumentPickerDelegate: NSObject, UIDocumentPickerDelegate {
    static var assocKey: UInt8 = 0
    private let onComplete: ([String: String]?) -> Void
    private var completed = false

    init(onComplete: @escaping ([String: String]?) -> Void) {
        self.onComplete = onComplete
    }

    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        guard !completed else { return }
        completed = true
        guard let url = urls.first else {
            onComplete(nil)
            return
        }
        let accessed = url.startAccessingSecurityScopedResource()
        defer {
            if accessed { url.stopAccessingSecurityScopedResource() }
        }
        guard let data = try? Data(contentsOf: url),
              let content = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .ascii) else {
            onComplete(nil)
            return
        }
        onComplete([
            "name": url.lastPathComponent,
            "content": content,
        ])
    }

    func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
        guard !completed else { return }
        completed = true
        onComplete(nil)
    }
}

private final class SubscriptionRedirectSanitizer: NSObject, URLSessionTaskDelegate {
    private let initialHost: String?

    init(initialHost: String?) {
        self.initialHost = initialHost?.lowercased()
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        var next = request
        if let initHost = initialHost,
           let nextHost = next.url?.host?.lowercased(),
           nextHost != initHost {
            next.setValue(nil, forHTTPHeaderField: "X-HWID")
            next.setValue(nil, forHTTPHeaderField: "HWID")
            next.setValue(nil, forHTTPHeaderField: "Authorization")
        }
        completionHandler(next)
    }
}

private func tachyonInstalledAppVersion() -> String {
    let raw = (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "")
        .trimmingCharacters(in: .whitespacesAndNewlines)
    let withoutBuild = raw.split(separator: "+", maxSplits: 1, omittingEmptySubsequences: false)
        .first
        .map(String.init) ?? raw
    if withoutBuild.hasPrefix("v") || withoutBuild.hasPrefix("V") {
        return String(withoutBuild.dropFirst()).trimmingCharacters(in: .whitespacesAndNewlines)
    }
    return withoutBuild.trimmingCharacters(in: .whitespacesAndNewlines)
}

private func performIosSubscriptionFetch(
    urlStr: String,
    customUa: String,
    sendHwid: Bool,
    customHwid: String,
    result: @escaping FlutterResult
) {
    let trimmed = urlStr.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let url = URL(string: trimmed) else {
        result("{\"ok\":false,\"error\":\"Некорректный URL подписки\"}")
        return
    }
    let appVer = tachyonInstalledAppVersion()
    let uaVer = appVer.isEmpty ? "0.2.6" : appVer
    let userAgents: [String] = {
        var list: [String] = []
        let c = customUa.trimmingCharacters(in: .whitespacesAndNewlines)
        if !c.isEmpty { list.append(c) }
        list.append(contentsOf: [
            "Tachyon/\(uaVer) (iOS; compatible; sing-box 1.14.3; HiddifyNext)",
            "Happ/4.6.2",
            "v2rayNG/1.9.34",
            "ClashMetaForAndroid/2.11.2.Meta",
        ])
        return list
    }()

    DispatchQueue.global(qos: .userInitiated).async {
        let delegate = SubscriptionRedirectSanitizer(initialHost: url.host)
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 15
        cfg.timeoutIntervalForResource = 25
        let session = URLSession(configuration: cfg, delegate: delegate, delegateQueue: nil)
        defer { session.invalidateAndCancel() }

        var lastError = "Сбой загрузки подписки"
        for ua in userAgents {
            var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
            req.httpMethod = "GET"
            req.setValue(ua, forHTTPHeaderField: "User-Agent")
            req.setValue("application/json, text/plain, */*", forHTTPHeaderField: "Accept")
            req.setValue("gzip, deflate", forHTTPHeaderField: "Accept-Encoding")
            if sendHwid && !customHwid.isEmpty {
                req.setValue(customHwid, forHTTPHeaderField: "X-HWID")
                req.setValue(customHwid, forHTTPHeaderField: "HWID")
            }

            let sem = DispatchSemaphore(value: 0)
            var outData: Data?
            var outResp: HTTPURLResponse?
            var outErr: Error?
            session.dataTask(with: req) { d, r, e in
                outData = d
                outResp = r as? HTTPURLResponse
                outErr = e
                sem.signal()
            }.resume()
            _ = sem.wait(timeout: .now() + 20)

            if let err = outErr {
                lastError = err.localizedDescription
                continue
            }
            guard let httpResp = outResp else {
                lastError = "Пустой HTTP-ответ"
                continue
            }
            guard (200...299).contains(httpResp.statusCode),
                  let data = outData,
                  let body = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1),
                  !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                lastError = "HTTP \(httpResp.statusCode)"
                continue
            }
            var payload: [String: Any] = ["ok": true, "body": body]
            if let hdrUserInfo = httpResp.value(forHTTPHeaderField: "Subscription-Userinfo") {
                var ui: [String: Any] = [:]
                for part in hdrUserInfo.split(separator: ";") {
                    let kv = part.split(separator: "=", maxSplits: 1)
                    if kv.count == 2 {
                        let k = kv[0].trimmingCharacters(in: .whitespaces).lowercased()
                        if let v = Int64(kv[1].trimmingCharacters(in: .whitespaces)) {
                            ui[k] = v
                        }
                    }
                }
                if !ui.isEmpty { payload["user_info"] = ui }
            }
            if let encoded = try? JSONSerialization.data(withJSONObject: payload),
               let jsonStr = String(data: encoded, encoding: .utf8) {
                DispatchQueue.main.async { result(jsonStr) }
                return
            }
        }

        let errPayload: [String: Any] = ["ok": false, "error": lastError]
        let errJson = (try? JSONSerialization.data(withJSONObject: errPayload))
            .flatMap { String(data: $0, encoding: .utf8) } ?? "{\"ok\":false,\"error\":\"fetch failed\"}"
        DispatchQueue.main.async { result(errJson) }
    }
}
