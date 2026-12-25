import 'dart:convert';
import 'dart:io';
import 'dart:async';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';

import 'l10n/app_locale.dart';
import 'models/app_rules.dart';
import 'models/runtime_config.dart';
import 'models/strategy_inspector_models.dart';
import 'models/tunnel_state.dart';
import 'services/cancellation_token.dart';
import 'services/core_bridge.dart';
import 'services/device_enroll_crypto.dart';
import 'services/device_enrollment_service.dart';
import 'services/dns_benchmark.dart';
import 'services/link_parser.dart';
import 'services/lists_repository.dart';
import 'services/privacy_mask.dart';
import 'services/settings_store.dart';
import 'services/strategy_inspector_service.dart';
import 'services/support_bundle.dart';
import 'services/transfer_ticket.dart';
import 'services/warp_provisioner.dart';

/// Состояние приложения.
///
/// Один контроллер на всё приложение: экраны читают его через
/// [AppScope], а меняют состояние только через методы здесь.
class AppController extends ChangeNotifier {
  AppController({
    required this.store,
    required this.bridge,
    required this.lists,
    this.clashApiBase = 'http://127.0.0.1:19090',
    this.listRestartGracePeriod = const Duration(seconds: 15),
    this.failoverGracePeriod = const Duration(seconds: 35),
    DateTime Function()? nowProvider,
    this.urlPingProbeOverride,
    DeviceHttpExecutor? deviceHttpExecutor,
    DeviceEnrollmentService? deviceEnrollmentService,
  })  : _now = nowProvider ?? DateTime.now,
        _deviceEnrollment = deviceEnrollmentService ??
            DeviceEnrollmentService(
              bridge: bridge,
              httpExecutor: deviceHttpExecutor,
            );

  final SettingsStore store;
  final CoreBridge bridge;
  final ListsRepository lists;
  final String clashApiBase;
  final Duration listRestartGracePeriod;
  final Duration failoverGracePeriod;
  final DateTime Function() _now;
  final DeviceEnrollmentService _deviceEnrollment;
  @visibleForTesting
  final Future<int> Function()? urlPingProbeOverride;

  AppSettings _settings = const AppSettings();
  TunnelState _tunnel = const TunnelState();
  bool _loading = true;

  /// Результаты проверки DNS: по мере готовности добавляются в список.
  final List<DnsResult> _dnsResults = [];

  /// Идёт ли проверка DNS прямо сейчас.
  bool _dnsBenchmarkRunning = false;

  /// Статистика трафика от ядра.
  TrafficStats? _traffic;

  /// Таймер фоновых проверок (редкий, 10 с); живая скорость идёт через WebSocket `/traffic`.
  Timer? _trafficTimer;
  WebSocket? _trafficWs;
  StreamSubscription<dynamic>? _trafficWsSub;
  Timer? _trafficWsReconnectTimer;
  bool _trafficWsConnecting = false;

  /// Активный режим Clash API (`rule`, `global`, `direct` или пользовательский slug).
  String _clashMode = 'rule';
  List<String> _clashModeList = const ['rule', 'global', 'direct'];

  /// Текст последней ошибки действия (импорт, скачивание, запуск).
  String _lastError = '';

  /// Уведомление об автоматическом импорте по внешней ссылке / «Поделиться».
  String _lastImportNotice = '';

  /// Журнал ядра.
  List<String> _logs = const [];

  /// Кэш результатов пинга серверов: profileId -> мс (-1 = недоступен).
  final Map<String, int> _pings = {};
  final Map<String, BalancerNodeTelemetry> _nodeTelemetry = {};
  Profile? _activeBalancerWinner;
  final Set<String> _pingingIds = {};
  bool _pingingAll = false;
  bool _sortByPing = false;
  Timer? _pingCoalesceTimer;

  /// Гранулярные нотификаторы для точечной перерисовки без глобального rebuild:
  /// - [themeModeNotifier] — перестраивает `MaterialApp` только при смене темы;
  /// - [trafficRevision] — обновляет только виджеты скорости/трафика/узла выхода;
  /// - [pingRevision] и [_serverRevisions] — обновляют отдельные строки серверов.
  final ValueNotifier<String> themeModeNotifier = ValueNotifier<String>('dark');
  final ValueNotifier<int> trafficRevision = ValueNotifier<int>(0);
  final ValueNotifier<int> pingRevision = ValueNotifier<int>(0);
  final Map<String, ValueNotifier<int>> _serverRevisions = {};

  ValueListenable<int> serverRevisionOf(String id) =>
      _serverRevisions.putIfAbsent(id, () => ValueNotifier<int>(0));

  void _bumpServerRevision(String id) {
    final notifier = _serverRevisions[id];
    if (notifier != null) {
      notifier.value++;
    }
    pingRevision.value++;
  }

  void _schedulePingCoalescedNotify() {
    if (_pingCoalesceTimer?.isActive ?? false) return;
    _pingCoalesceTimer = Timer(const Duration(milliseconds: 160), () {
      notifyListeners();
    });
  }

  /// Живая скорость трафика (байт/сек) и история для графика (спарклайна).
  int _upSpeed = 0;
  int _downSpeed = 0;
  int _prevUp = 0;
  int _prevDown = 0;
  DateTime? _prevTrafficAt;
  final List<int> _downHistory = List<int>.filled(24, 0, growable: true);
  final List<int> _upHistory = List<int>.filled(24, 0, growable: true);

  /// Реальный HTTP 204 пинг через поднятый туннель (URL-Test).
  int? _urlTestPing;
  bool _testingUrlPing = false;
  final List<int> _latencyHistory = List<int>.filled(24, 0, growable: true);

  /// Данные выходного узла (Exit Node GeoIP), по аналогии с MSN-GUARD OrbitCards/ExitGeo.
  String _exitIp = '';
  String _exitCountry = '';
  String _exitCity = '';
  String _exitFlag = '';
  String _exitIsp = '';
  bool _refreshingExitGeo = false;

  /// Автоподбор оптимального MTU (MtuAutoScan).
  bool _scanningMtu = false;
  String _mtuScanStatus = '';

  /// Автоподбор рецепта десинхронизации (Desync).
  bool _testingDesync = false;
  String _desyncTestStatus = '';
  List<DesyncScanEntry> _desyncScanResults = const [];

  /// Объединённый инспектор пути и подборщик стратегий.
  bool _runningStrategyInspector = false;
  StrategyInspectorProgress _strategyInspectorProgress =
      const StrategyInspectorProgress.idle();
  StrategyInspectorReport? _strategyInspectorReport;
  List<StrategyInspectorReport> _inspectorHistory = const [];
  bool _inspectorHistoryLoaded = false;
  String _strategyInspectorError = '';
  CancellationToken? _strategyInspectorToken;

  /// Состояние мульти-сервисного URL-тест балансировщика (`youtube`, `telegram`, `discord`, `instagram`, `openai`, `https`).
  final Map<String, ServiceBalancerStatus> _serviceBalancerStatus = {};
  final Map<String, Map<String, int>> _serviceServerPings = {};
  bool _probingMultiServices = false;

  /// Счётчики фонового failover и автосмены профиля по типу сети.
  int _pollTickCount = 0;
  int _consecutiveWatchdogFails = 0;
  String _lastNetType = '';
  String _lastTunnelNetType = '';
  bool _pollingTrafficInFlight = false;
  int _trafficPollGeneration = 0;
  DateTime? _lastConnectedAt;
  int _tunnelStartEpoch = 0;
  Set<String> _activeConfigTrsIds = const {};
  final Set<String> _pendingListRestartIds = <String>{};
  int? _pendingListRestartEpoch;
  Timer? _deferredListRestartTimer;
  Future<void>? _activeRestartFuture;
  bool _restartQueued = false;
  Future<void>? _inFlightEnsureListsFuture;
  bool _ensureListsNeedsRescan = false;
  bool _ensureListsPendingRestart = false;
  bool _disposed = false;

  @visibleForTesting
  DateTime? get lastConnectedAtForTest => _lastConnectedAt;

  @visibleForTesting
  int get tunnelStartEpochForTest => _tunnelStartEpoch;

  @visibleForTesting
  Future<void> runFailoverCheckForTest({bool immediate = false}) =>
      _runFailoverCheck(immediate: immediate);

  @visibleForTesting
  Future<void> pollTrafficOnceForTest() => _pollTrafficOnce();

  /// Состояние подключённого Wi-Fi, метаданных физической сети и режима «Домашний интернет».
  String _currentWifiSsid = '';
  String _currentWifiBssid = '';
  bool _isNetworkExpensive = false;
  bool _isNetworkConstrained = false;
  String _lastPushedNetSignature = '';
  bool _isWifiConnected = false;
  bool _hasWifiPermission = false;
  bool _wifiLocationEnabled = true;
  List<String> _nearbyWifiSsids = const [];

  /// Версия приложения и состояние встроенного загрузчика обновлений (отдельно ядро, APK, списки).
  static const String appVersion = '0.3.3';

  /// Возвращает `true`, если строка является поддерживаемой зашифрованной ссылкой подписки.
  static bool isEncryptedSubscriptionLink(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty || trimmed.contains('\n') || trimmed.contains('\r')) {
      return false;
    }
    final lower = trimmed.toLowerCase();
    const prefixes = [
      'happ://crypt5/',
      'happ://crypt4/',
      'happ://crypt3/',
      'happ://crypt2/',
      'happ://crypt/',
      'crypt5/',
      'crypt4/',
      'crypt3/',
      'crypt2/',
      'crypt/',
      'v2raytun://crypt/',
      'incy://crypt1/',
    ];
    return prefixes.any(lower.startsWith);
  }
  static const String minRequiredCoreVersion = '0.3.9';
  static const int maxCompatibleCoreMajor = 0;
  String _installedAppVersion = '';
  bool _checkingUpdates = false;
  bool _updatingEngine = false;
  bool _updatingApp = false;
  bool _updatingLists = false;
  double _updateProgress = 0.0;
  String _updateStatusText = '';
  String _installedCoreVersion = '';
  String _latestCoreVersion = '';
  String _latestAppVersion = '';
  String _latestCoreSoUrl = '';
  String _latestAppDownloadTag = '';
  String _latestCoreSha256 = '';
  String _latestApkSha256 = '';
  String _latestIpaSha256 = '';
  String _latestCoreMinAppVersion = '';
  bool _upstreamFakeIpDetected = false;

  AppSettings get settings => _settings;
  TunnelState get tunnel => _tunnel;
  bool get loading => _loading;
  bool get privacyMode => _settings.privacyMode;
  String get updateChannel => _settings.updateChannel;
  String get language => _settings.language;
  bool get adBlockEnabled => _settings.adBlockEnabled;
  bool get autoSuppressUpstreamFakeIp => _settings.autoSuppressUpstreamFakeIp;
  bool get upstreamFakeIpDetected => _upstreamFakeIpDetected;
  String? _lastDuplicateSubscriptionId;
  String? get lastDuplicateSubscriptionId => _lastDuplicateSubscriptionId;
  bool _loadingSubscription = false;
  bool get loadingSubscription => _loadingSubscription;
  List<DnsResult> get dnsResults => _dnsResults;
  bool get dnsBenchmarkRunning => _dnsBenchmarkRunning;
  bool _deviceEnrollBusy = false;
  String _deviceEnrollNotice = '';
  String _deviceEnrollError = '';
  String _lastOfflineReqUri = '';
  String _lastOfflineReqJson = '';
  String _lastOfflineAckUri = '';
  String _lastOfflineAckJson = '';

  RootProbeInfo? _rootProbe;
  bool _probingRoot = false;
  bool _forceVpnFallbackThisSession = false;

  bool _updatingSubscriptions = false;
  int _subscriptionsUpdateDone = 0;
  int _subscriptionsUpdateTotal = 0;
  String _subscriptionsUpdateLabel = '';
  CancellationToken? _subsCancelToken;

  bool _updatingResources = false;
  int _resourcesUpdateDone = 0;
  int _resourcesUpdateTotal = 0;
  String _resourcesUpdateLabel = '';
  CancellationToken? _resourcesCancelToken;

  RootProbeInfo? get rootProbe => _rootProbe;
  bool get probingRoot => _probingRoot;

  String get effectiveTunnelMode {
    if (!Platform.isAndroid || _settings.proxyOnly || _forceVpnFallbackThisSession) {
      return 'vpn';
    }
    return _settings.tunnelMode;
  }

  bool get _useRootDataplane =>
      effectiveTunnelMode == 'ebpf' || effectiveTunnelMode == 'tproxy';

  bool get updatingSubscriptions => _updatingSubscriptions || _loadingSubscription;
  int get subscriptionsUpdateDone => _subscriptionsUpdateDone;
  int get subscriptionsUpdateTotal => _subscriptionsUpdateTotal;
  String get subscriptionsUpdateLabel => _subscriptionsUpdateLabel;
  bool get subscriptionsUpdateCancelRequested => _subsCancelToken?.isCancelled ?? false;

  bool get updatingResources => _updatingResources;
  int get resourcesUpdateDone => _resourcesUpdateDone;
  int get resourcesUpdateTotal => _resourcesUpdateTotal;
  String get resourcesUpdateLabel => _resourcesUpdateLabel;
  bool get resourcesUpdateCancelRequested => _resourcesCancelToken?.isCancelled ?? false;

  DeviceEnrollmentService get deviceEnrollment => _deviceEnrollment;
  EnrolledDeviceSession? get enrolledSession => _deviceEnrollment.session;
  PendingEnrollmentState? get pendingEnrollment => _deviceEnrollment.pending;
  bool get deviceEnrollBusy => _deviceEnrollBusy;
  String get deviceEnrollNotice => _deviceEnrollNotice;
  String get deviceEnrollError => _deviceEnrollError;
  String get lastOfflineReqUri => _lastOfflineReqUri;
  String get lastOfflineReqJson => _lastOfflineReqJson;
  String get lastOfflineAckUri => _lastOfflineAckUri;
  String get lastOfflineAckJson => _lastOfflineAckJson;

  static String deviceSubEntryId(String deviceId) => 'dev_$deviceId';

  String get _devicePlatformName => Platform.isIOS ? 'ios' : 'android';

  String get _deviceHostLabel {
    try {
      final host = Platform.localHostname.trim();
      if (host.isNotEmpty) return host;
    } catch (_) {}
    return Platform.isIOS ? 'iPhone' : 'Android Device';
  }

  String _effectiveDeviceAppVersion() {
    final installed = _installedAppVersion.trim();
    return installed.isNotEmpty ? installed : appVersion;
  }

  String get lastError => _lastError;
  String? consumeImportNotice() {
    if (_lastImportNotice.isEmpty) return null;
    final msg = _lastImportNotice;
    _lastImportNotice = '';
    return msg;
  }
  List<String> get logs => _logs;
  Map<String, int> get pings => _pings;
  Set<String> get pingingIds => _pingingIds;
  bool get pingingAll => _pingingAll;
  bool get sortByPing => _sortByPing;
  int get upSpeed => _upSpeed;
  int get downSpeed => _downSpeed;
  List<int> get downHistory => _downHistory;
  List<int> get upHistory => _upHistory;
  int? get urlTestPing => _urlTestPing;
  bool get testingUrlPing => _testingUrlPing;
  List<int> get latencyHistory => _latencyHistory;
  String get exitIp => _exitIp;
  String get exitCountry => _exitCountry;
  String get exitCity => _exitCity;
  String get exitFlag => _exitFlag;
  String get exitIsp => _exitIsp;
  bool get refreshingExitGeo => _refreshingExitGeo;
  bool get scanningMtu => _scanningMtu;
  String get mtuScanStatus => _mtuScanStatus;
  bool get testingDesync => _testingDesync;
  String get desyncTestStatus => _desyncTestStatus;
  List<DesyncScanEntry> get desyncScanResults => _desyncScanResults;
  bool get runningStrategyInspector => _runningStrategyInspector;
  StrategyInspectorProgress get strategyInspectorProgress =>
      _strategyInspectorProgress;
  StrategyInspectorReport? get strategyInspectorReport =>
      _strategyInspectorReport;
  List<StrategyInspectorReport> get inspectorHistory => _inspectorHistory;
  String get strategyInspectorError => _strategyInspectorError;
  Map<String, ServiceBalancerStatus> get serviceBalancerStatus => _serviceBalancerStatus;
  bool get probingMultiServices => _probingMultiServices;
  int? serviceServerPing(String serviceId, String profileId) =>
      _serviceServerPings[serviceId]?[profileId] ?? _pings[profileId];
  String get activeNetworkType => _lastNetType;
  String get currentWifiSsid => _currentWifiSsid;
  String get currentWifiBssid => _currentWifiBssid;
  bool get isNetworkExpensive => _isNetworkExpensive;
  bool get isNetworkConstrained => _isNetworkConstrained;
  String get clashMode => _clashMode;
  List<String> get clashModeList => _clashModeList;
  bool get isWifiConnected => _isWifiConnected;
  bool get hasWifiPermission => _hasWifiPermission;
  bool get wifiLocationEnabled => _wifiLocationEnabled;
  List<String> get nearbyWifiSsids => _nearbyWifiSsids;
  bool get isCurrentWifiTrusted {
    final ssidMatch = _currentWifiSsid.isNotEmpty &&
        _settings.trustedWifiSsids.any(
          (s) => s.trim().toLowerCase() == _currentWifiSsid.trim().toLowerCase(),
        );
    final bssidMatch = _currentWifiBssid.isNotEmpty &&
        _settings.trustedWifiBssids.any(
          (b) => b.trim().toLowerCase() == _currentWifiBssid.trim().toLowerCase(),
        );
    return ssidMatch || bssidMatch;
  }
  bool get checkingUpdates => _checkingUpdates;
  bool get updatingEngine => _updatingEngine;
  bool get updatingApp => _updatingApp;
  bool get updatingLists => _updatingLists;
  bool get isAnyUpdateRunning => _updatingEngine || _updatingApp || _updatingLists;
  double get updateProgress => _updateProgress;
  String get updateStatusText => _updateStatusText;
  String get installedAppVersion =>
      _installedAppVersion.isNotEmpty ? _installedAppVersion : appVersion;
  String get installedCoreVersion => _installedCoreVersion;
  String get latestCoreVersion => _latestCoreVersion;
  String get latestAppVersion => _latestAppVersion;
  bool get hasCoreUpdate =>
      _latestCoreVersion.isNotEmpty &&
      _installedCoreVersion.isNotEmpty &&
      _compareSemver(_latestCoreVersion, minRequiredCoreVersion) >= 0 &&
      _compareSemver(_latestCoreVersion, _installedCoreVersion) > 0;
  bool get hasAppUpdate =>
      _latestAppVersion.isNotEmpty &&
      _compareSemver(_latestAppVersion, installedAppVersion) > 0;

  static String _normalizeAppVersion(String raw) {
    final trimmed = raw.trim().replaceFirst(RegExp(r'^[vV]'), '');
    final plusIdx = trimmed.indexOf('+');
    return (plusIdx >= 0 ? trimmed.substring(0, plusIdx) : trimmed).trim();
  }

  int? pingOf(String id) => _pings[id];
  BalancerNodeTelemetry? balancerTelemetryOf(String id) => _nodeTelemetry[id];
  Profile? get activeBalancerWinner => _activeBalancerWinner;
  BalancerRuntimeStatus? get activeBalancerStatus => _traffic?.balancer;
  bool isPinging(String id) => _pingingIds.contains(id);

  bool isSubCollapsed(String subId) => _settings.collapsedSubs.contains(subId);

  Future<void> toggleSubCollapsed(String subId) async {
    final next = [..._settings.collapsedSubs];
    if (next.contains(subId)) {
      next.remove(subId);
    } else {
      next.add(subId);
    }
    _settings = _settings.copyWith(collapsedSubs: next);
    notifyListeners();
    store.saveDebounced(_settings);
  }

  void toggleSortByPing() {
    _sortByPing = !_sortByPing;
    notifyListeners();
  }

  /// Возвращает список профилей с учётом сортировки по пингу (если включена).
  List<Profile> sortProfiles(List<Profile> items) {
    if (!_sortByPing || items.length < 2) return items;
    final copy = [...items];
    copy.sort((a, b) {
      final pa = _pings[a.id];
      final pb = _pings[b.id];
      final rankA = pa == null ? 1 : (pa >= 0 ? 0 : 2);
      final rankB = pb == null ? 1 : (pb >= 0 ? 0 : 2);
      if (rankA != rankB) return rankA.compareTo(rankB);
      if (rankA == 0) return pa!.compareTo(pb!);
      return 0;
    });
    return copy;
  }

  Profile? get selectedProfile {
    final sel = _settings.selectedProfile;
    if (sel != null) return sel;
    final pool = _settings.visibleProfiles;
    if (pool.isNotEmpty) return pool.first;
    return null;
  }

  /// Готова ли конфигурация к запуску.
  bool get canConnect {
    if (_tunnel.status.isBusy) return false;
    if (_settings.routingMode == RoutingMode.desync ||
        _settings.desync.enabled ||
        _settings.serviceRoutes.values.contains('desync') ||
        _settings.appRoutes.values.contains('desync')) {
      return true;
    }
    final hasSub = _settings.visibleSubscriptions.isNotEmpty;
    final profile = selectedProfile;
    if (profile == null && !hasSub) return false;
    if (profile != null && profile.server.isEmpty && !hasSub) return false;
    return true;
  }

  /// Загружает настройки и подписывается на события ядра.
  Future<void> bootstrap() async {
    _settings = await store.load();
    AppLocale.setLocale(_settings.language);
    themeModeNotifier.value = _settings.themeMode;

    final native = await bridge.status();
    _tunnel = _withServer(native);
    if (native.status == VpnStatus.connected) {
      _lastConnectedAt = _now();
      _tunnelStartEpoch++;
    }
    try {
      filesDirPath = await bridge.filesDir();
    } catch (_) {}
    try {
      await _deviceEnrollment.load();
    } catch (_) {}
    if (native.status == VpnStatus.connected) {
      final cfg = buildConfig();
      if (cfg != null) {
        _activeConfigTrsIds = _extractLocalTrsTags(
          cfg.encode(
            suppressFakeIp: _upstreamFakeIpDetected,
            adBlockEnabled: _settings.adBlockEnabled,
          ),
        );
      }
    }
    try {
      final nativeAppVer = _normalizeAppVersion(await bridge.appVersion());
      if (nativeAppVer.isNotEmpty) {
        _installedAppVersion = nativeAppVer;
      }
    } catch (_) {}
    _loading = false;

    if (_settings.selectedProfileId.isEmpty && _settings.profiles.isNotEmpty) {
      _settings = _settings.copyWith(selectedProfileId: _settings.profiles.first.id);
    }

    // Миграция и дедупликация профилей (устранение дублей и коллизий id)
    if (_settings.profiles.isNotEmpty) {
      final deduped = dedupProfiles(
        _settings.profiles,
        subscriptions: _settings.subscriptions,
      );
      final selectedExists = _settings.selectedProfileId.startsWith('auto:') ||
          _settings.selectedProfileId.startsWith('bal:') ||
          deduped.any((p) => p.id == _settings.selectedProfileId);
      final nonWarpFirst = deduped
          .where((p) => p.subscriptionId != 'free-warp')
          .firstOrNull;
      final effectiveSelectedId = (_settings.selectedProfileId.startsWith('free-warp') &&
              nonWarpFirst != null)
          ? nonWarpFirst.id
          : (selectedExists
              ? _settings.selectedProfileId
              : (deduped.isNotEmpty ? deduped.first.id : ''));
      _settings = _settings.copyWith(
        profiles: deduped,
        selectedProfileId: effectiveSelectedId,
      );
      unawaited(store.save(_settings));
    }

    // Очистка устаревших кэш-файлов и синхронизация кэша подписок для ядра
    if (filesDirPath.isNotEmpty) {
      for (final freeId in const ['free-warp', 'free-shard']) {
        final f = File('$filesDirPath/subs/$freeId.txt');
        if (f.existsSync()) {
          try {
            f.deleteSync();
          } catch (_) {}
        }
      }
      for (final sub in _settings.subscriptions) {
        final subProfiles = _settings.profiles.where((p) => p.subscriptionId == sub.id).toList();
        if (subProfiles.isNotEmpty) {
          try {
            final cacheFile = File('$filesDirPath/subs/${sub.id}.txt');
            await cacheFile.parent.create(recursive: true);
            await cacheFile.writeAsString(jsonEncode(buildSubOutboundsForCache(subProfiles)));
          } catch (_) {}
        }
      }
    }
    notifyListeners();

    bridge.onState = _applyNativeState;
    bridge.onCommand = _handleExternalCommand;
    bridge.onDeepLink = (url) => unawaited(_handleIncomingDeepLink(url));
    bridge.listen();

    unawaited(() async {
      try {
        final launchCmd = await bridge.consumeLaunchCommand();
        if (launchCmd != null && launchCmd.trim().isNotEmpty) {
          await _handleExternalCommand(launchCmd);
        }
        final launchLink = await bridge.consumeLaunchLink();
        if (launchLink != null && launchLink.trim().isNotEmpty) {
          await _handleIncomingDeepLink(launchLink);
        }
      } catch (_) {}
    }());

    // Фоновое обновление: подписки без серверов, список устарел или резолверы ещё не проверены.
    unawaited(_refreshStale());
    if (_deviceEnrollment.session != null && _deviceEnrollment.session!.canUseHttps) {
      unawaited(syncEnrolledDeviceProfile(silent: true));
    }
    unawaited(refreshWifiInfo());
    unawaited(syncUidPackagesToCore());
    unawaited(_checkNetworkDesyncProfile(forceCheck: true));
  }

  Future<void> _handleIncomingDeepLink(String raw) async {
    final clean = raw.trim();
    if (clean.isEmpty) return;
    if (DeviceEnrollmentService.isDeviceEnrollmentUri(clean)) {
      await startTelegramDeviceEnrollment(inviteUriOrUrl: clean);
      if (_deviceEnrollNotice.isNotEmpty) {
        _lastImportNotice = _deviceEnrollNotice;
      } else if (_deviceEnrollError.isNotEmpty) {
        _lastImportNotice = _deviceEnrollError;
      }
      notifyListeners();
      return;
    }
    if (DeviceEnrollmentService.isEncryptedBundlePayload(clean)) {
      final ok = await importEncryptedDeviceBundle(clean);
      _lastImportNotice = ok ? _deviceEnrollNotice : _deviceEnrollError;
      notifyListeners();
      return;
    }
    final added = await importProfiles(clean);
    if (added == -1) {
      _lastImportNotice = 'Подписка https:// успешно добавлена и загружена';
    } else if (added > 0) {
      _lastImportNotice = 'Импортировано профилей по ссылке: $added';
    } else if (_lastError.isNotEmpty) {
      _lastImportNotice = _lastError;
    }
    notifyListeners();
  }

  /// Проверяет, разрешён ли профиль текущими фильтрами исключения стран, протоколов и регулярных выражений.
  bool isProfileAllowedByFilters(Profile p, {SubscriptionEntry? contextSub}) {
    final useOnlyGroupFilters = contextSub != null &&
        contextSub.isCombinedGroup &&
        contextSub.independentFilters;
    final sub = p.subscriptionId.isEmpty
        ? null
        : _settings.subscriptions.where((s) => s.id == p.subscriptionId).firstOrNull;
    final exCountries = useOnlyGroupFilters
        ? contextSub.excludedCountries
        : <String>[
            ..._settings.balancer.excludedCountries,
            if (sub != null) ...sub.excludedCountries,
            if (contextSub != null && contextSub.id != sub?.id)
              ...contextSub.excludedCountries,
          ];
    final exProtocols = useOnlyGroupFilters
        ? contextSub.excludedProtocols
        : <String>[
            ..._settings.balancer.excludedProtocols,
            if (sub != null) ...sub.excludedProtocols,
            if (contextSub != null && contextSub.id != sub?.id)
              ...contextSub.excludedProtocols,
          ];
    final incRegexes = useOnlyGroupFilters
        ? <String>[
            if (contextSub.includeRegex.trim().isNotEmpty)
              contextSub.includeRegex.trim(),
          ]
        : <String>[
            if (_settings.balancer.includeRegex.trim().isNotEmpty)
              _settings.balancer.includeRegex.trim(),
            if (sub != null && sub.includeRegex.trim().isNotEmpty)
              sub.includeRegex.trim(),
            if (contextSub != null &&
                contextSub.id != sub?.id &&
                contextSub.includeRegex.trim().isNotEmpty)
              contextSub.includeRegex.trim(),
          ];
    final excRegexes = useOnlyGroupFilters
        ? <String>[
            if (contextSub.excludeRegex.trim().isNotEmpty)
              contextSub.excludeRegex.trim(),
          ]
        : <String>[
            if (_settings.balancer.excludeRegex.trim().isNotEmpty)
              _settings.balancer.excludeRegex.trim(),
            if (sub != null && sub.excludeRegex.trim().isNotEmpty)
              sub.excludeRegex.trim(),
            if (contextSub != null &&
                contextSub.id != sub?.id &&
                contextSub.excludeRegex.trim().isNotEmpty)
              contextSub.excludeRegex.trim(),
          ];
    if (exCountries.isEmpty &&
        exProtocols.isEmpty &&
        incRegexes.isEmpty &&
        excRegexes.isEmpty) {
      return true;
    }
    return BalancerSettings.matchesFilter(
      p,
      excludedProtocols: exProtocols,
      excludedCountries: exCountries,
      includeRegexes: incRegexes,
      excludeRegexes: excRegexes,
    );
  }

  /// Возвращает серверы подписки или группы после применения её фильтров.
  List<Profile> effectiveProfilesForSubscription(
    SubscriptionEntry sub, {
    bool fallbackToAll = true,
  }) {
    final raw = _settings.profilesForSubscription(sub.id);
    if (raw.isEmpty) return const [];
    final filtered = raw
        .where((p) => isProfileAllowedByFilters(p, contextSub: sub))
        .toList(growable: false);
    if (filtered.isNotEmpty) return filtered;
    return fallbackToAll ? raw : const [];
  }

  /// Возвращает интервал автообновления подписки в миллисекундах.
  int _subAutoUpdateIntervalMs(SubscriptionEntry sub) {
    final minutes = sub.autoUpdateHours > 0
        ? sub.autoUpdateHours * 60
        : _settings.autoUpdateIntervalMinutes;
    return minutes.clamp(15, 10080) * 60 * 1000;
  }

  /// Фоновая проверка расписания автообновления подписок при работающем приложении/туннеле.
  Future<void> _checkScheduledSubAutoUpdate() async {
    if (_loadingSubscription) return;
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    for (final sub in _settings.visibleSubscriptions) {
      if (!sub.enabled ||
          AppSettings.isFreeSubId(sub.id) ||
          sub.isFptnToken ||
          sub.isCombinedGroup) {
        continue;
      }
      final autoEnabled = _settings.autoUpdateSubs || sub.autoUpdateHours > 0;
      if (!autoEnabled) continue;
      final intervalMs = _subAutoUpdateIntervalMs(sub);
      if (sub.updatedAt > 0 && (nowMs - sub.updatedAt) >= intervalMs) {
        await fetchSubscription(sub.id);
      }
    }
  }

  /// Обновляет устаревшие списки и, если нужно, резолверы.
  Future<void> _refreshStale() async {
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    for (final sub in _settings.visibleSubscriptions) {
      if (sub.enabled &&
          !AppSettings.isFreeSubId(sub.id) &&
          !sub.id.startsWith('dev_') &&
          !sub.isCombinedGroup) {
        final hasServers = _settings.profiles.any((p) => p.subscriptionId == sub.id);
        final autoEnabled = _settings.autoUpdateSubs || sub.autoUpdateHours > 0;
        final intervalMs = _subAutoUpdateIntervalMs(sub);
        final isOld = autoEnabled &&
            !sub.isFptnToken &&
            (sub.updatedAt == 0 || (nowMs - sub.updatedAt) >= intervalMs);
        if (!hasServers || isOld) {
          try {
            await fetchSubscription(sub.id);
          } catch (_) {}
        }
      }
    }

    final stale = _settings.ruleSets
        .where((set) => set.isStale(DateTime.now()))
        .map((set) => set.id)
        .toList(growable: false);

    if (stale.isNotEmpty) {
      try {
        await refreshLists();
        for (final id in stale) {
          await downloadList(id);
        }
      } catch (_) {}
    }

    try {
      await ensureRequiredListsDownloaded();
    } catch (_) {}

    if (needsDnsCheck) {
      try {
        await runDnsBenchmark();
      } catch (_) {}
    }
  }

  /// Докачивает отсутствующие на диске `.trs` файлы из `tachyon-lists`
  /// для всех активных `serviceRoutes` и включённых пользователем списков `ruleSets`.
  Future<void> ensureRequiredListsDownloaded({bool restartOnNew = true}) async {
    if (filesDirPath.isEmpty) return;
    if (restartOnNew) {
      _ensureListsPendingRestart = true;
    }
    if (_inFlightEnsureListsFuture != null) {
      _ensureListsNeedsRescan = true;
      await _inFlightEnsureListsFuture;
      if (!_ensureListsNeedsRescan) return;
    }
    final future = _runEnsureRequiredListsDownloaded();
    _inFlightEnsureListsFuture = future;
    try {
      await future;
    } finally {
      if (identical(_inFlightEnsureListsFuture, future)) {
        _inFlightEnsureListsFuture = null;
      }
    }
  }

  Set<String> _collectRequiredListIds() {
    final requiredIds = <String>{};
    final multiSet = _settings.balancer.multiServiceEnabled
        ? _settings.balancer.multiServices.toSet()
        : const <String>{};
    for (final service in BuiltInService.catalog) {
      final route = _settings.serviceRoutes[service.id];
      final neededByRoute = route != null && route.isNotEmpty && route != 'off';
      final neededByMulti = multiSet.contains(service.id);
      if (neededByRoute || neededByMulti) {
        if (service.trsId.isNotEmpty) {
          requiredIds.add(service.trsId);
        }
        if (service.id == 'ru') {
          requiredIds.add('ru_only_inside');
        }
      }
    }
    for (final set in _settings.ruleSets) {
      if (set.enabled) {
        requiredIds.add(set.id);
      }
    }
    if (_settings.adBlockEnabled) {
      requiredIds.add('ads_hagezi_pro');
      if (Platform.isAndroid) {
        requiredIds.add('android_ads_block');
      }
    }
    return requiredIds;
  }

  Future<void> _runEnsureRequiredListsDownloaded() async {
    final downloadedTotal = <String>{};
    do {
      _ensureListsNeedsRescan = false;
      final requiredIds = _collectRequiredListIds();
      for (final id in requiredIds) {
        try {
          final file = File(lists.pathFor(id));
          if (!file.existsSync() || file.lengthSync() < 8) {
            final res = await lists.download(id);
            if (res.startsWith('/') || res.contains(RegExp(r'^[A-Z]:'))) {
              downloadedTotal.add(id);
              final size = await lists.sizeOf(id);
              final sets = _settings.ruleSets.map((set) {
                if (set.id != id) return set;
                return set.copyWith(
                  path: res,
                  sizeBytes: size,
                  updatedAt: _now().millisecondsSinceEpoch,
                );
              }).toList();
              await _update(_settings.copyWith(ruleSets: sets));
            }
          }
        } catch (_) {}
      }
    } while (_ensureListsNeedsRescan);

    final shouldScheduleRestart = _ensureListsPendingRestart;
    _ensureListsPendingRestart = false;
    if (shouldScheduleRestart && downloadedTotal.isNotEmpty) {
      _scheduleOrRunListRestart(downloadedTotal);
    }
  }

  Set<String> _extractLocalTrsTags(String encodedConfigJson) {
    try {
      final decoded = jsonDecode(encodedConfigJson);
      if (decoded is! Map) return const {};
      final route = decoded['route'];
      if (route is! Map) return const {};
      final ruleSets = route['rule_set'];
      if (ruleSets is! List) return const {};
      final tags = <String>{};
      for (final item in ruleSets) {
        if (item is Map &&
            item['type'] == 'local' &&
            item['format'] == 'trs') {
          final tag = (item['tag'] as String?)?.trim() ?? '';
          if (tag.isNotEmpty) tags.add(tag);
        }
      }
      return tags;
    } catch (_) {
      return const {};
    }
  }

  void _scheduleOrRunListRestart(Set<String> downloadedIds) {
    if (!_tunnel.status.isActive && _tunnel.status != VpnStatus.connecting) {
      return;
    }
    final nextConfig = buildConfig();
    if (nextConfig == null) return;
    final nextTrsIds = _extractLocalTrsTags(
      nextConfig.encode(
        suppressFakeIp: _upstreamFakeIpDetected,
        adBlockEnabled: _settings.adBlockEnabled,
      ),
    );
    final newlyActiveIds = downloadedIds
        .where((id) => nextTrsIds.contains(id) && !_activeConfigTrsIds.contains(id))
        .toSet();
    if (newlyActiveIds.isEmpty) {
      return;
    }
    if (_pendingListRestartEpoch != _tunnelStartEpoch) {
      _pendingListRestartIds.clear();
      _pendingListRestartEpoch = _tunnelStartEpoch;
    }
    _pendingListRestartIds.addAll(newlyActiveIds);
    _maybeTriggerDeferredListRestart();
  }

  void _maybeTriggerDeferredListRestart() {
    if (_disposed || _pendingListRestartIds.isEmpty) return;
    if (_pendingListRestartEpoch != _tunnelStartEpoch) {
      _clearPendingListRestart();
      return;
    }
    if (_tunnel.status == VpnStatus.connecting) {
      return;
    }
    if (!_tunnel.status.isActive) {
      _clearPendingListRestart();
      return;
    }
    final stillMissing = _pendingListRestartIds
        .any((id) => !_activeConfigTrsIds.contains(id));
    if (!stillMissing) {
      _clearPendingListRestart();
      return;
    }

    final connectedAt = _lastConnectedAt;
    final now = _now();
    final elapsed = connectedAt == null
        ? Duration.zero
        : now.difference(connectedAt);
    if (connectedAt == null || elapsed < listRestartGracePeriod) {
      final remaining = connectedAt == null
          ? listRestartGracePeriod
          : (listRestartGracePeriod - elapsed);
      if (_deferredListRestartTimer?.isActive ?? false) {
        return;
      }
      final expectedEpoch = _tunnelStartEpoch;
      _deferredListRestartTimer = Timer(remaining, () {
        _deferredListRestartTimer = null;
        if (expectedEpoch != _tunnelStartEpoch || !_tunnel.status.isActive) {
          return;
        }
        _maybeTriggerDeferredListRestart();
      });
      return;
    }

    _clearPendingListRestart();
    unawaited(_restartActiveTunnel());
  }

  void _clearPendingListRestart() {
    _pendingListRestartIds.clear();
    _pendingListRestartEpoch = null;
    _deferredListRestartTimer?.cancel();
    _deferredListRestartTimer = null;
  }

  /// Удаляет полные дубликаты серверов, гарантирует уникальность `id` каждого сервера
  /// и восстанавливает привязку серверов FPTN к подписке FPTN, если ранее они попали в чужую группу.
  static List<Profile> dedupProfiles(
    List<Profile> items, {
    String defaultSubId = '',
    List<SubscriptionEntry> subscriptions = const [],
  }) {
    final fptnSubIds = {
      for (final s in subscriptions)
        if (s.isFptnToken && s.id.isNotEmpty) s.id,
    };
    final primaryFptnSubId = fptnSubIds.firstOrNull ?? '';

    String resolveSubId(Profile p) {
      if (p.type == 'fptn' && primaryFptnSubId.isNotEmpty) {
        if (p.subscriptionId.isEmpty || !fptnSubIds.contains(p.subscriptionId)) {
          return primaryFptnSubId;
        }
      }
      if (p.subscriptionId.isEmpty && defaultSubId.isNotEmpty) {
        return defaultSubId;
      }
      return p.subscriptionId;
    }

    // Сначала обрабатываем профили с уже корректной привязкой к группе,
    // чтобы при дедупликации приоритет оставался за актуальными записями подписки.
    final ordered = [
      ...items.where((p) => resolveSubId(p) == p.subscriptionId),
      ...items.where((p) => resolveSubId(p) != p.subscriptionId),
    ];

    final seenKeys = <String>{};
    final usedIds = <String>{};
    final result = <Profile>[];
    for (final p in ordered) {
      final subId = resolveSubId(p);
      final hasPorts = (p.extra['server_ports'] is List &&
              (p.extra['server_ports'] as List).isNotEmpty) ||
          (p.extra['server_ports'] is String &&
              (p.extra['server_ports'] as String).trim().isNotEmpty);
      if (subId.isNotEmpty &&
          !p.isSubscriptionBalancer &&
          p.type != 'urltest' &&
          p.type != 'tailscale' &&
          p.extra['token'] == null &&
          isDummyOrStubServer(p.server, p.port, hasServerPorts: hasPorts)) {
        continue;
      }
      final baseKey = '$subId|${p.name}|${p.server}|${p.port}|${p.type}';
      final dedupKey = p.type == 'wireguard'
          ? '$baseKey|${p.password}|${p.publicKey}|'
              '${normalizeWgReserved(p.extra['reserved'])?.join(',') ?? p.extra['reserved'] ?? ''}'
          : (p.isSubscriptionBalancer
              ? '$baseKey|${p.subscriptionBalancerMembers.map((m) => m.id).join(',')}'
              : baseKey);
      if (!seenKeys.add(dedupKey)) continue;

      var id = p.id;
      if (id.isEmpty || usedIds.contains(id)) {
        final hash = (dedupKey.hashCode & 0x7fffffff).toRadixString(36);
        id = '${p.type}-$hash';
      }
      usedIds.add(id);

      if (id != p.id || subId != p.subscriptionId) {
        result.add(Profile.fromJson({
          ...p.toJson(),
          'id': id,
          'subscriptionId': subId,
        }));
      } else {
        result.add(p);
      }
    }
    return result;
  }

  /// Сохраняет настройки на диск, мгновенно уведомляя UI до завершения записи.
  Future<void> _persist() async {
    if (themeModeNotifier.value != _settings.themeMode) {
      themeModeNotifier.value = _settings.themeMode;
    }
    notifyListeners();
    await store.save(_settings);
  }

  /// Генерирует новый случайный 32-символьный hex HWID.
  static String generateRandomHwid() {
    final rng = Random.secure();
    return List.generate(
      16,
      (_) => rng.nextInt(256).toRadixString(16).padLeft(2, '0'),
    ).join();
  }

  /// Возвращает глобальный HWID устройства (генерируя и сохраняя его при первом обращении).
  String get effectiveHwid {
    var hwid = _settings.hwid.trim();
    if (hwid.isEmpty) {
      hwid = generateRandomHwid();
      _settings = _settings.copyWith(hwid: hwid);
      unawaited(_persist());
    }
    return hwid;
  }

  /// Задаёт общий HWID устройства.
  Future<void> setGlobalHwid(String hwid) async {
    final clean = hwid.trim();
    await _update(_settings.copyWith(hwid: clean.isEmpty ? generateRandomHwid() : clean));
  }

  /// Задаёт сетевую область действия для конкретного сервера (`'all'`, `'wifi'`, `'cellular'`).
  Future<void> setProfileNetworkScope(String profileId, String scope) async {
    final cleanScope = (scope == 'wifi' || scope == 'cellular') ? scope : 'all';
    final nextProfiles = [
      for (final p in _settings.profiles)
        if (p.id == profileId)
          Profile(
            id: p.id,
            name: p.name,
            type: p.type,
            server: p.server,
            port: p.port,
            uuid: p.uuid,
            password: p.password,
            method: p.method,
            transport: p.transport,
            sni: p.sni,
            alpn: p.alpn,
            allowInsecure: p.allowInsecure,
            flow: p.flow,
            publicKey: p.publicKey,
            shortId: p.shortId,
            subscriptionId: p.subscriptionId,
            extra: {
              ...p.extra,
              if (cleanScope == 'all')
                ...(<String, dynamic>{})
              else
                'network_scope': cleanScope,
            }..removeWhere((k, _) => cleanScope == 'all' && k == 'network_scope'),
          )
        else
          p,
    ];
    await _update(_settings.copyWith(profiles: nextProfiles));
    await _checkNetworkDesyncProfile(forceCheck: true);
    if (_tunnel.status.isActive &&
        _settings.routingMode != RoutingMode.desync &&
        _settings.selectedProfileId.startsWith('auto:')) {
      await _restartActiveTunnel();
    }
  }

  /// Настраивает автоматический выбор профиля / списка серверов отдельно для Wi-Fi и мобильной сети.
  Future<void> setNetworkProfiles({
    String? wifiProfileId,
    String? cellularProfileId,
  }) async {
    await _update(
      _settings.copyWith(
        wifiProfileId: wifiProfileId ?? _settings.wifiProfileId,
        cellularProfileId: cellularProfileId ?? _settings.cellularProfileId,
      ),
    );
    await _checkNetworkDesyncProfile(forceCheck: true);
  }

  bool get _hasNetworkScopedNodes =>
      _settings.subscriptions.any((s) => s.networkScope != 'all') ||
      _settings.profiles.any((p) => p.networkScope != 'all');
  Future<void> _update(AppSettings next) async {
    _settings = next;
    await _persist();
  }

  /// Выбирает профиль и при активном туннеле сразу переключает соединение.
  Future<void> selectProfile(String id) async {
    final changed = _settings.selectedProfileId != id;
    await _update(_settings.copyWith(selectedProfileId: id));
    if (changed && _tunnel.status.isActive && _settings.routingMode != RoutingMode.desync) {
      await _restartActiveTunnel();
    }
  }

  /// Ожидает готовности локального mixed-прокси ядра (127.0.0.1:2080).
  Future<bool> _waitForLocalProxyReady({
    Duration timeout = const Duration(seconds: 4),
  }) async {
    final deadline = DateTime.now().add(timeout);
    while (!_disposed && DateTime.now().isBefore(deadline)) {
      try {
        final s = await Socket.connect(
          '127.0.0.1',
          2080,
          timeout: const Duration(milliseconds: 250),
        );
        s.destroy();
        return true;
      } catch (_) {
        if (_disposed) return false;
        await Future<void>.delayed(const Duration(milliseconds: 120));
      }
    }
    return false;
  }

  /// Перезапускает активный туннель с новой конфигурацией, объединяя пересекающиеся запросы.
  Future<void> _restartActiveTunnel() {
    if (_activeRestartFuture != null) {
      _restartQueued = true;
      return _activeRestartFuture!;
    }
    final future = _performRestartActiveTunnel();
    _activeRestartFuture = future;
    return future.whenComplete(() {
      if (identical(_activeRestartFuture, future)) {
        _activeRestartFuture = null;
      }
    });
  }

  Future<void> _performRestartActiveTunnel() async {
    do {
      _restartQueued = false;
      for (var i = 0; i < 20 && _tunnel.status.isBusy; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
      if (!_tunnel.status.isActive) return;

      final config = buildConfig();
      if (config == null) return;

      _activeBalancerWinner = null;
      _nodeTelemetry.clear();
      _lastTunnelNetType = _lastNetType;

      final currentServer = _settings.routingMode == RoutingMode.desync
          ? 'Режим Десинхронизации (Desync)'
          : (selectedProfile?.name ?? (config.profile.name.isNotEmpty ? config.profile.name : ''));

      final encodedConfig = config.encode(
        suppressFakeIp: _upstreamFakeIpDetected,
        adBlockEnabled: _settings.adBlockEnabled,
      );
      final nextTrsIds = _extractLocalTrsTags(encodedConfig);

      final error = await bridge.start(
        encodedConfig,
        allowedApps: _allowedApps,
        disallowedApps: _disallowedApps,
        serverName: currentServer,
        mtu: config.effectiveTunMtu,
        proxyOnly: _settings.proxyOnly,
        tunnelMode: effectiveTunnelMode,
        bypassLan: _settings.bypassLan,
        rootDnsHijack: _settings.rootDnsHijack,
        rootUdpProxy: _settings.rootUdpProxy,
        rootFallback: _settings.rootFallbackToVpn,
        forceStart: false,
      );
      if (_disposed || error != null) {
        if (!_disposed && error != null) {
          _lastError = error;
          notifyListeners();
        }
        return;
      }

      _activeConfigTrsIds = nextTrsIds;
      _lastConnectedAt = _now();
      _consecutiveWatchdogFails = 0;
      _clearPendingListRestart();

      _tunnel = _tunnel.copyWith(
        serverName: currentServer.isNotEmpty ? currentServer : config.profile.name,
      );
      notifyListeners();
      await _waitForLocalProxyReady();
    } while (!_disposed && _restartQueued && _tunnel.status.isActive);
  }

  /// Добавляет или обновляет профиль в списке (сохраняя позицию при редактировании).
  Future<void> addProfile(Profile profile) async {
    final idx = _settings.profiles.indexWhere((p) => p.id == profile.id);
    final List<Profile> profiles;
    if (idx >= 0) {
      profiles = [..._settings.profiles];
      profiles[idx] = profile;
    } else {
      profiles = [..._settings.profiles, profile];
    }
    await _update(
      _settings.copyWith(
        profiles: profiles,
        selectedProfileId:
            _settings.selectedProfileId.isEmpty ? profile.id : _settings.selectedProfileId,
      ),
    );
  }

  /// Удаляет профиль.
  Future<void> removeProfile(String id) async {
    final profiles = _settings.profiles.where((p) => p.id != id).toList();
    final selected = _settings.selectedProfileId == id
        ? (profiles.isEmpty ? '' : profiles.first.id)
        : _settings.selectedProfileId;
    await _update(_settings.copyWith(profiles: profiles, selectedProfileId: selected));
  }

  /// Импортирует подписку или серверы: принимает ссылку, deep-link, QR-пейлоад или готовое содержимое.
  Future<int> importProfiles(String content, {String? fileName}) async {
    var payload = content.trim();
    if (payload.isEmpty) return 0;

    final cleanFileName = fileName
        ?.trim()
        .replaceAll(RegExp(r'\.(conf|fptn|json|txt|yaml|yml)$', caseSensitive: false), '')
        .trim();

    final parser = LinkParser();

    // 1. Токен или конфигурация FPTN (fptn:, fptnb:, JSON с service_name + servers) ->
    //    группируем в отдельную подписку FPTN с собственным балансировщиком и заменой старых серверов.
    if (parser.isFptnPayload(payload)) {
      return importFptnToken(
        payload,
        customName: (cleanFileName != null && cleanFileName.isNotEmpty) ? cleanFileName : null,
      );
    }

    // 2. Конфигурационный файл WireGuard / AmneziaWG (.conf 1.5 / 2.0 / 3.0 / 3.1)
    if (parser.looksLikeWireGuardConf(payload)) {
      final wgProfiles = parser.parseWireGuardConfAll(
        payload,
        nameOverride: (cleanFileName != null && cleanFileName.isNotEmpty) ? cleanFileName : null,
      );
      if (wgProfiles.isNotEmpty) {
        _lastError = '';
        final byId = {for (final p in _settings.profiles) p.id: p};
        for (final p in wgProfiles) {
          byId[p.id] = p;
        }
        final merged = byId.values.toList();
        await _update(
          _settings.copyWith(
            profiles: merged,
            selectedProfileId: wgProfiles.length == 1
                ? wgProfiles.first.id
                : (_settings.selectedProfileId.isEmpty
                    ? wgProfiles.first.id
                    : _settings.selectedProfileId),
          ),
        );
        return wgProfiles.length;
      }
    }

    if (payload.toLowerCase().startsWith('tachyon://ticket/') ||
        payload.toLowerCase().startsWith('tachyon://ticket?')) {
      final count = await importTransferTicket(payload);
      return count;
    }

    if (DeviceEnrollmentService.isDeviceEnrollmentUri(payload)) {
      await startTelegramDeviceEnrollment(inviteUriOrUrl: payload);
      if (_deviceEnrollError.isNotEmpty) {
        _lastError = _deviceEnrollError;
      } else if (_deviceEnrollNotice.isNotEmpty) {
        _lastImportNotice = _deviceEnrollNotice;
      }
      notifyListeners();
      return 0;
    }

    if (DeviceEnrollmentService.isEncryptedBundlePayload(payload)) {
      final ok = await importEncryptedDeviceBundle(payload);
      if (!ok) {
        _lastError = _deviceEnrollError;
        notifyListeners();
        return 0;
      }
      final subId = _deviceEnrollment.session != null
          ? deviceSubEntryId(_deviceEnrollment.session!.deviceId)
          : '';
      if (subId.isNotEmpty) {
        return _settings.profiles.where((p) => p.subscriptionId == subId).length;
      }
      return 1;
    }

    // Распаковка клиентских deep-link обёрток (v2raytun://, happ://, v2rayng://, clash://, sing-box://, hiddify://, sub://, tachyon://)
    final unwrappedUrl = _unwrapSubscriptionDeepLink(payload);
    if (unwrappedUrl != null && unwrappedUrl.isNotEmpty) {
      payload = unwrappedUrl;
    }

    // Если пользователь скопировал сообщение из Telegram-бота целиком («Ваша подписка: https://...»),
    // извлекаем https:// ссылку, если в тексте нет прямых URI серверов (vless://, hy2:// и т.д.).
    if (!payload.startsWith('http://') && !payload.startsWith('https://')) {
      final hasDirectProxyScheme = RegExp(
        r'\b(?:(?:vless|vmess|trojan(?:-go)?|ss|shadowsocks|hy2|hysteria2?|tuic5?|wg|wireguard|amneziawg|awg|anytls|naive(?:\+https|\+http2|\+h2|\+quic|\+h3)?|snell|shadowtls|stls|fptns?|tewfai|mierus?|masque|trusttunnel|openconnect|anyconnect|sudoku|socks5h?|socks4|socks|ssh|mtproto|tg)://|(?:wdtt|qwdtt|csqtt):+/{1,2})',
        caseSensitive: false,
      ).hasMatch(payload);
      if (!hasDirectProxyScheme) {
        final deepMatch = RegExp(
          r'(v2raytun|happ|incy|hiddify|sing-box|clashmeta|clash-verge|clash|mihomo|flclash|v2rayng|v2rayn|shadowrocket|streisand|nekobox|amnezia|karing|ssconf|sub|tachyon)://[^\s"<>]+',
          caseSensitive: false,
        ).firstMatch(payload);
        if (deepMatch != null) {
          final matched = deepMatch.group(0)!;
          if (isEncryptedSubscriptionLink(matched)) {
            payload = matched;
          } else {
            final inner = _unwrapSubscriptionDeepLink(matched);
            if (inner != null && inner.isNotEmpty) {
              payload = inner;
            }
          }
        } else {
          final httpMatch = RegExp(
            r'https?://[^\s"<>]+',
            caseSensitive: false,
          ).firstMatch(payload);
          if (httpMatch != null) {
            payload = httpMatch.group(0)!.replaceAll(RegExp(r'[.,;)\]]+$'), '');
          }
        }
      }
    }

    // http(s) или зашифрованная ссылка на подписку (не одиночный http://user:pass@host:port прокси)
    if ((payload.startsWith('http://') ||
            payload.startsWith('https://') ||
            isEncryptedSubscriptionLink(payload)) &&
        !payload.contains('\n')) {
      final uri = Uri.tryParse(payload);
      final isDirectHttpProxy = (payload.startsWith('http://') || payload.startsWith('https://')) &&
          uri != null &&
          uri.userInfo.isNotEmpty &&
          (uri.path.isEmpty || uri.path == '/') &&
          uri.query.isEmpty;
      final isTgMtproto = uri != null &&
          (uri.host.toLowerCase() == 't.me' || uri.host.toLowerCase() == 'telegram.me') &&
          uri.path == '/proxy';
      if (!isDirectHttpProxy && !isTgMtproto) {
        await addSubscription(payload);
        return _lastError.isEmpty ? -1 : 0;
      }
    }

    List<Profile> profiles = const [];
    final nativeParsed = await bridge.parseSubscription(payload);
    if (nativeParsed != null &&
        nativeParsed['ok'] == true &&
        nativeParsed['nodes'] is List) {
      profiles = parser.parseEngineNodes(
        nativeParsed['nodes'] as List,
        (nativeParsed['primary_tags'] as List?) ?? const [],
      );
      profiles = await _mergeFallbackWdttProfiles(profiles, payload, '', parser);
    }
    if (profiles.isEmpty) {
      profiles = parser.parseSubscription(payload);
    }
    if (profiles.isEmpty) {
      _lastError = 'Не удалось распознать ссылку или формат подписки';
      notifyListeners();
      return 0;
    }
    if (cleanFileName != null && cleanFileName.isNotEmpty && profiles.length == 1) {
      final single = profiles.first;
      if (single.name.isEmpty || single.name == single.server || single.name == 'WireGuard') {
        profiles = [
          Profile.fromJson({
            ...single.toJson(),
            'name': cleanFileName,
          }),
        ];
      }
    }
    _lastError = '';
    final byId = {for (final p in _settings.profiles) p.id: p};
    for (final p in profiles) {
      byId[p.id] = p;
    }
    final merged = byId.values.toList();
    await _update(
      _settings.copyWith(
        profiles: merged,
        selectedProfileId: profiles.length == 1
            ? profiles.first.id
            : (_settings.selectedProfileId.isEmpty ? profiles.first.id : _settings.selectedProfileId),
      ),
    );
    return profiles.length;
  }

  /// Ключ идентификации сервера внутри FPTN-токена (`host:port`).
  static String fptnServerKey(Profile p) => '${p.server}:${p.port}';

  /// Разбирает токен FPTN (`fptn:`, `fptnb:`, JSON) и возвращает полный список серверов из него.
  Future<List<Profile>> parseFptnCandidates(
    String rawToken, {
    String subscriptionId = '',
  }) async {
    final trimmed = rawToken.trim();
    if (trimmed.isEmpty) return const [];
    final parser = LinkParser();
    List<Profile> candidates = const [];
    final nativeParsed = await bridge.parseSubscription(trimmed);
    if (nativeParsed != null &&
        nativeParsed['ok'] == true &&
        nativeParsed['nodes'] is List) {
      candidates = parser.parseEngineNodes(
        nativeParsed['nodes'] as List,
        (nativeParsed['primary_tags'] as List?) ?? const [],
        subscriptionId: subscriptionId,
      );
    }
    if (candidates.isEmpty) {
      candidates = parser.parseSubscription(trimmed, subscriptionId: subscriptionId);
    }
    return candidates.where((p) => p.type == 'fptn').toList(growable: false);
  }

  /// Импортирует или обновляет токен FPTN как группу подписки с собственным балансировщиком
  /// (`auto:<subId>`), возможностью выбора конкретных серверов и автоматической очисткой старых серверов.
  Future<int> importFptnToken(
    String rawToken, {
    String? customName,
    Set<String>? selectedServerKeys,
    String? targetSubId,
    String? networkScope,
    String? fptnObfuscation,
    String? fptnSni,
    int? fptnMtu,
    String? fptnNetwork,
    List<String>? excludedCountries,
    String? includeRegex,
    String? excludeRegex,
    bool selectBalancer = true,
  }) async {
    final cleanToken = rawToken.trim();
    if (cleanToken.isEmpty) return 0;

    final parser = LinkParser();
    final extractedName = parser.extractFptnServiceName(cleanToken);
    final desiredName = (customName != null && customName.trim().isNotEmpty)
        ? customName.trim()
        : extractedName;

    // Ищем существующую группу FPTN для обновления (чтобы старые серверы заменялись автоматически)
    SubscriptionEntry? existing;
    if (targetSubId != null && targetSubId.isNotEmpty) {
      existing = _settings.subscriptions.where((s) => s.id == targetSubId).firstOrNull;
    }
    existing ??= _settings.subscriptions
        .where((s) => s.isFptnToken && s.url.trim() == cleanToken)
        .firstOrNull;
    if (desiredName.toLowerCase() != 'fptn') {
      existing ??= _settings.subscriptions
          .where(
            (s) =>
                s.isFptnToken &&
                s.name.trim().toLowerCase() == desiredName.toLowerCase(),
          )
          .firstOrNull;
    } else {
      existing ??= _settings.subscriptions
          .where((s) => s.isFptnToken && s.name.trim().toLowerCase() == 'fptn')
          .firstOrNull;
    }

    final subId =
        existing?.id ?? 's${DateTime.now().millisecondsSinceEpoch.toRadixString(36)}';

    final allCandidates = await parseFptnCandidates(cleanToken, subscriptionId: subId);
    if (allCandidates.isEmpty) {
      _lastError = 'Не удалось разобрать токен FPTN или в нём нет серверов';
      notifyListeners();
      return 0;
    }

    final effectiveFilter = selectedServerKeys ??
        (existing != null && existing.selectedServerKeys.isNotEmpty
            ? existing.selectedServerKeys.toSet()
            : null);

    var filtered = effectiveFilter == null || effectiveFilter.isEmpty
        ? allCandidates
        : allCandidates
            .where(
              (p) =>
                  effectiveFilter.contains(fptnServerKey(p)) ||
                  effectiveFilter.contains(p.name),
            )
            .toList(growable: false);

    // Если после обновления токена ни один из прежних выбранных серверов не совпал, берём все серверы
    if (filtered.isEmpty) {
      filtered = allCandidates;
    }

    final otherFptnSubIds = {
      for (final s in _settings.subscriptions)
        if (s.isFptnToken && s.id != subId) s.id,
    };

    bool belongsToThisFptnGroup(Profile p) =>
        p.subscriptionId == subId ||
        (p.type == 'fptn' && !otherFptnSubIds.contains(p.subscriptionId));

    // Сохраняем пользовательские привязки к сети и индивидуальные FPTN-переопределения со старых серверов
    final prevExtraOverrides = <String, Map<String, dynamic>>{};
    final prevSniOverrides = <String, String>{};
    for (final p in _settings.profiles) {
      if (!belongsToThisFptnGroup(p)) continue;
      final key = fptnServerKey(p);
      final ov = <String, dynamic>{};
      if (p.networkScope != 'all') ov['network_scope'] = p.networkScope;
      for (final k in const ['obfuscation', 'bypass_method', 'sni', 'mtu', 'network_list']) {
        final v = p.extra[k];
        if (v != null && v.toString().trim().isNotEmpty) {
          ov[k] = v;
        }
      }
      if (ov.isNotEmpty) prevExtraOverrides[key] = ov;
      if (p.sni.trim().isNotEmpty) prevSniOverrides[key] = p.sni.trim();
    }

    final scopedFresh = [
      for (final p in filtered)
        () {
          final key = fptnServerKey(p);
          final ov = prevExtraOverrides[key];
          final prevSni = prevSniOverrides[key];
          return Profile.fromJson({
            ...p.toJson(),
            if (p.sni.isEmpty && prevSni != null) 'sni': prevSni,
            'subscriptionId': subId,
            if (ov != null)
              'extra': {
                ...p.extra,
                ...ov,
              },
          });
        }(),
    ];

    final savedKeys = (selectedServerKeys != null &&
            selectedServerKeys.isNotEmpty &&
            selectedServerKeys.length < allCandidates.length)
        ? selectedServerKeys.toList(growable: false)
        : (selectedServerKeys != null
            ? const <String>[]
            : (existing?.selectedServerKeys ?? const <String>[]));

    final nextExCountries = excludedCountries ?? existing?.excludedCountries ?? const <String>[];
    final nextIncRegex = includeRegex != null ? includeRegex.trim() : (existing?.includeRegex ?? '');
    final nextExcRegex = excludeRegex != null ? excludeRegex.trim() : (existing?.excludeRegex ?? '');
    final nextNetScope = networkScope ?? existing?.networkScope ?? 'all';

    final updatedEntry = (existing ?? SubscriptionEntry(id: subId, url: cleanToken)).copyWith(
      url: cleanToken,
      name: (customName != null && customName.trim().isNotEmpty)
          ? customName.trim()
          : (existing != null && existing.name.isNotEmpty ? existing.name : desiredName),
      updatedAt: DateTime.now().millisecondsSinceEpoch,
      networkScope: nextNetScope,
      selectedServerKeys: savedKeys,
      excludedCountries: nextExCountries,
      includeRegex: nextIncRegex,
      excludeRegex: nextExcRegex,
      fptnObfuscation: fptnObfuscation != null
          ? fptnObfuscation.trim()
          : (existing?.fptnObfuscation ?? ''),
      fptnSni: fptnSni != null ? fptnSni.trim() : (existing?.fptnSni ?? ''),
      fptnMtu: fptnMtu ?? existing?.fptnMtu ?? 0,
      fptnNetwork: fptnNetwork != null
          ? fptnNetwork.trim().toLowerCase()
          : (existing?.fptnNetwork ?? ''),
    );

    try {
      if (filesDirPath.isNotEmpty) {
        final cacheFile = File('$filesDirPath/subs/$subId.txt');
        await cacheFile.parent.create(recursive: true);
        final outboundsList = scopedFresh
            .map((p) => p.toOutbound(tag: p.name, subscription: updatedEntry))
            .toList();
        await cacheFile.writeAsString(jsonEncode(outboundsList));
      }
    } catch (_) {}

    final prevSubOutboundsJson = jsonEncode(
      _settings.profiles
          .where(belongsToThisFptnGroup)
          .map((p) => p.toOutbound(tag: p.name, subscription: existing))
          .toList(),
    );
    final nextSubOutboundsJson = jsonEncode(
      scopedFresh
          .map((p) => p.toOutbound(tag: p.name, subscription: updatedEntry))
          .toList(),
    );
    final filtersChanged = existing != null &&
        (nextNetScope != existing.networkScope ||
            nextIncRegex != existing.includeRegex ||
            nextExcRegex != existing.excludeRegex ||
            jsonEncode(nextExCountries) != jsonEncode(existing.excludedCountries));
    final nodesChanged = prevSubOutboundsJson != nextSubOutboundsJson || filtersChanged;

    // Удаляем старые серверы этой FPTN-группы И старые разрозненные серверы FPTN
    final otherProfiles = _settings.profiles
        .where((p) => !belongsToThisFptnGroup(p))
        .toList(growable: false);
    final updatedProfiles = [...otherProfiles, ...scopedFresh];

    final List<SubscriptionEntry> updatedSubs;
    if (existing != null) {
      updatedSubs = [
        for (final s in _settings.subscriptions)
          if (s.id == subId) updatedEntry else s,
      ];
    } else {
      updatedSubs = [..._settings.subscriptions, updatedEntry];
    }

    var nextSelected = _settings.selectedProfileId;
    final prevSelectedRemoved = nextSelected.isNotEmpty &&
        !nextSelected.startsWith('auto:') &&
        !updatedProfiles.any((p) => p.id == nextSelected);
    if (selectBalancer && scopedFresh.length >= 2) {
      if (nextSelected.isEmpty ||
          prevSelectedRemoved ||
          nextSelected == 'auto:$subId') {
        nextSelected = 'auto:$subId';
      }
    } else if (scopedFresh.length == 1 && (nextSelected.isEmpty || prevSelectedRemoved)) {
      nextSelected = scopedFresh.first.id;
    } else if (prevSelectedRemoved) {
      nextSelected = scopedFresh.length >= 2 ? 'auto:$subId' : scopedFresh.first.id;
    }

    _lastError = '';
    await _update(
      _settings.copyWith(
        profiles: updatedProfiles,
        subscriptions: updatedSubs,
        selectedProfileId: nextSelected,
      ),
    );

    final affectedGroupIds = {
      subId,
      for (final s in updatedSubs)
        if (s.isCombinedGroup && s.mergedSubscriptionIds.contains(subId)) s.id,
    };
    final fptnProfileIds = {for (final p in scopedFresh) p.id};
    final usedInRouting = nextSelected == 'auto:all' ||
        affectedGroupIds.any((gid) => nextSelected == 'auto:$gid') ||
        fptnProfileIds.contains(nextSelected) ||
        affectedGroupIds.any(
          (gid) =>
              _settings.serviceRoutes.values.contains('sub:$gid') ||
              _settings.appRoutes.values.contains('sub:$gid') ||
              _settings.ruleSets.any((r) => r.enabled && r.action == 'sub:$gid') ||
              _settings.customRules.any((r) => r.enabled && r.action == 'sub:$gid'),
        ) ||
        _settings.serviceRoutes.values.any(
          (v) => v.startsWith('profile:') && fptnProfileIds.contains(v.substring(8)),
        ) ||
        _settings.appRoutes.values.any(
          (v) => v.startsWith('profile:') && fptnProfileIds.contains(v.substring(8)),
        );

    if (_tunnel.status.isActive &&
        _settings.routingMode != RoutingMode.desync &&
        nodesChanged &&
        usedInRouting) {
      await _restartActiveTunnel();
    }
    return scopedFresh.length;
  }

  String? _unwrapSubscriptionDeepLink(String raw) {
    final trimmed = raw.trim();
    final lower = trimmed.toLowerCase();
    if (lower.startsWith('tachyon://ticket') ||
        lower.startsWith('tachyon://invite') ||
        lower.startsWith('tachyon://enroll') ||
        lower.startsWith('tachyon://ack')) {
      return null;
    }
    if (lower.startsWith('sub://')) {
      final body = trimmed.substring(6).split('#').first.trim();
      if (body.startsWith('http://') || body.startsWith('https://')) {
        return body;
      }
      try {
        var b64 = body.replaceAll('-', '+').replaceAll('_', '/');
        if (b64.length % 4 != 0) {
          b64 = b64.padRight(b64.length + (4 - b64.length % 4), '=');
        }
        final decoded = utf8.decode(base64.decode(b64)).trim();
        if (decoded.startsWith('http://') || decoded.startsWith('https://')) {
          return decoded;
        }
      } catch (_) {}
    }
    if (lower.startsWith('happ://crypt')) {
      final slashIdx = trimmed.indexOf('/', 'happ://crypt'.length);
      if (slashIdx > 0 && slashIdx + 1 < trimmed.length) {
        final body = trimmed.substring(slashIdx + 1).split('#').first.trim();
        try {
          var b64 = body.replaceAll('-', '+').replaceAll('_', '/');
          if (b64.length % 4 != 0) {
            b64 = b64.padRight(b64.length + (4 - b64.length % 4), '=');
          }
          final decoded = utf8.decode(base64.decode(b64)).trim();
          if (decoded.startsWith('http://') || decoded.startsWith('https://')) {
            return decoded;
          }
        } catch (_) {}
      }
    }
    if (lower.startsWith('ssconf://')) {
      final rest = trimmed.substring('ssconf://'.length).split('#').first.trim();
      if (rest.startsWith('http://') || rest.startsWith('https://')) {
        return rest;
      }
      if (rest.isNotEmpty) {
        return 'https://$rest';
      }
    }
    if (!isEncryptedSubscriptionLink(trimmed) &&
        (lower.startsWith('v2raytun://') ||
            lower.startsWith('happ://') ||
            lower.startsWith('incy://') ||
            lower.startsWith('v2rayng://') ||
            lower.startsWith('v2rayn://') ||
            lower.startsWith('clash://') ||
            lower.startsWith('clashmeta://') ||
            lower.startsWith('clash-verge://') ||
            lower.startsWith('mihomo://') ||
            lower.startsWith('flclash://') ||
            lower.startsWith('sing-box://') ||
            lower.startsWith('hiddify://') ||
            lower.startsWith('shadowrocket://') ||
            lower.startsWith('streisand://') ||
            lower.startsWith('nekobox://') ||
            lower.startsWith('amnezia://') ||
            lower.startsWith('karing://') ||
            lower.startsWith('tachyon://'))) {
      final uri = Uri.tryParse(trimmed);
      final urlParam = uri?.queryParameters['url'] ??
          uri?.queryParameters['config'] ??
          uri?.queryParameters['sub'];
      if (urlParam != null && urlParam.isNotEmpty) {
        return Uri.decodeComponent(urlParam).trim();
      }
      final schemeSep = trimmed.indexOf('://');
      final after = schemeSep > 0 ? trimmed.substring(schemeSep + 3) : trimmed;
      var decodedAfter = after;
      if (after.contains('%3A%2F%2F') || after.contains('%2F')) {
        try {
          decodedAfter = Uri.decodeComponent(after);
        } catch (_) {}
      }
      final idx = decodedAfter.indexOf('https://');
      if (idx >= 0) {
        return decodedAfter.substring(idx).split('#').first.trim();
      }
      final idxHttp = decodedAfter.indexOf('http://');
      if (idxHttp >= 0) {
        return decodedAfter.substring(idxHttp).split('#').first.trim();
      }
    }
    return null;
  }

  /// Извлекает ссылку на подписку или прямые URI серверов из HTML-лендинга личного кабинета
  /// (Marzban, Remnawave, 3x-ui, PasarGuard, Hiddify).
  (String? subUrl, List<Profile> profiles) _extractFromHtmlLanding(
    String html,
    String subId,
    LinkParser parser,
  ) {
    // 1. Проверяем, нет ли в HTML зашитых deep-link кнопок (v2raytun://import/https://..., happ://add/https://..., sing-box://...)
    final deepLinks = RegExp(
      r"""(v2raytun|happ|hiddify|sing-box|clash|v2rayng|streisand|karing)://[^\s"'<>]+""",
      caseSensitive: false,
    ).allMatches(html);
    for (final m in deepLinks) {
      final unwrapped = _unwrapSubscriptionDeepLink(m.group(0)!);
      if (unwrapped != null &&
          (unwrapped.startsWith('https://') || unwrapped.startsWith('http://'))) {
        return (unwrapped, const []);
      }
    }

    // 2. Проверяем прямые URI протоколов (vless://, hy2://, trojan://, qwdtt://, qwdtt:/ и др.) внутри HTML
    final directMatches = RegExp(
      r"""(?:(?:vless|vmess|trojan|ss|hy2|hysteria2|tuic|amneziawg|awg|wg|anytls|tewfai|mierus?|masque|trusttunnel|openconnect|sudoku)://|(?:wdtt|qwdtt|csqtt):+/{1,2})[^\s"'<>\\]+""",
      caseSensitive: false,
    ).allMatches(html);
    if (directMatches.isNotEmpty) {
      final joined = directMatches.map((m) => m.group(0)!).join('\n');
      final parsed = parser.parseSubscription(joined, subscriptionId: subId);
      if (parsed.isNotEmpty) {
        return (null, parsed);
      }
    }

    return (null, const []);
  }

  /// Добавляет подписку: ядро качает её само, с железными заголовками.
  Future<void> addSubscription(String url) async {
    _lastDuplicateSubscriptionId = null;
    var clean = url.trim();
    final unwrapped = _unwrapSubscriptionDeepLink(clean);
    if (unwrapped != null && unwrapped.isNotEmpty) {
      clean = unwrapped;
    }
    if (!clean.startsWith('http://') &&
        !clean.startsWith('https://') &&
        !isEncryptedSubscriptionLink(clean)) {
      _lastError = 'подписка должна быть http(s) или зашифрованной ссылкой';
      notifyListeners();
      return;
    }
    final existing = _settings.subscriptions
        .where((sub) => sub.url == clean)
        .toList(growable: false);
    if (existing.isNotEmpty) {
      // Подписка уже существует: принудительно обновляем её серверы
      _lastError = '';
      _lastDuplicateSubscriptionId = existing.first.id;
      await fetchSubscription(existing.first.id);
      return;
    }
    final id = 's${DateTime.now().millisecondsSinceEpoch.toRadixString(36)}';
    await _update(_settings.copyWith(
      subscriptions: [
        ..._settings.subscriptions,
        SubscriptionEntry(id: id, url: clean),
      ],
    ));
    _lastError = '';
    // Мгновенно загружаем серверы, чтобы они сразу появились на дашборде!
    await fetchSubscription(id);
  }


  /// Выносит разбор массивных списков узлов в отдельный изолят без захвата `this` (`AppController`).
  static Future<List<Profile>> _parseEngineNodesIsolated(
    List<dynamic> nodes,
    List<dynamic> primaryTags,
    String subId,
  ) {
    if (nodes.length >= 25) {
      return Isolate.run(
        () => const LinkParser().parseEngineNodes(
          nodes,
          primaryTags,
          subscriptionId: subId,
        ),
      );
    }
    return Future<List<Profile>>.value(
      const LinkParser().parseEngineNodes(
        nodes,
        primaryTags,
        subscriptionId: subId,
      ),
    );
  }

  /// Выносит разбор текста крупных подписок в отдельный изолят без захвата `this` (`AppController`).
  static Future<List<Profile>> _parseSubTextIsolated(
    String bodyText,
    String subId,
  ) {
    if (bodyText.length > 24 * 1024) {
      return Isolate.run(
        () => const LinkParser().parseSubscription(
          bodyText,
          subscriptionId: subId,
        ),
      );
    }
    return Future<List<Profile>>.value(
      const LinkParser().parseSubscription(
        bodyText,
        subscriptionId: subId,
      ),
    );
  }

  /// Добирает профили `wdtt` из сырого тела подписки, если нативный парсер пропустил ссылки
  /// формата `qwdtt:/` или `qwdtt://` в смешанной подписке.
  static Future<List<Profile>> _mergeFallbackWdttProfiles(
    List<Profile> existing,
    String? rawBody,
    String subId,
    LinkParser parser,
  ) async {
    final raw = rawBody?.trim() ?? '';
    if (raw.isEmpty || !LinkParser.bodyHasWdttScheme(raw)) {
      return existing;
    }
    final fallbackAll = raw.length > 24 * 1024
        ? await _parseSubTextIsolated(raw, subId)
        : parser.parseSubscription(raw, subscriptionId: subId);
    final wdttFallback = fallbackAll.where((p) => p.type == 'wdtt').toList(growable: false);
    if (wdttFallback.isEmpty) return existing;

    final out = List<Profile>.from(existing);
    final seen = <String>{};
    String wdttKey(Profile p) {
      final mode = (p.extra['mode'] ?? 'wg').toString().trim().toLowerCase();
      return '${p.server.trim().toLowerCase()}|${p.port}|${p.password}|$mode';
    }

    void trackProfile(Profile p) {
      if (p.type == 'wdtt') {
        seen.add(wdttKey(p));
      } else if (p.isSubscriptionBalancer) {
        for (final m in p.subscriptionBalancerMembers) {
          trackProfile(m);
        }
      }
    }

    for (final p in out) {
      trackProfile(p);
    }
    for (final p in wdttFallback) {
      if (seen.add(wdttKey(p))) {
        out.add(p);
      }
    }
    return out;
  }

  static int _parseIntOr(Object? raw, int fallback) {
    if (raw is int) return raw;
    if (raw is num) return raw.toInt();
    if (raw is String) return int.tryParse(raw.trim()) ?? fallback;
    return fallback;
  }

  /// Сериализует профили подписки в плоский список аутбаундов для кэша ядра `subs/<id>.txt`,
  /// разворачивая `isSubscriptionBalancer` в участников + `urltest`-группу.
  static List<Map<String, dynamic>> buildSubOutboundsForCache(List<Profile> list) {
    final out = <Map<String, dynamic>>[];
    final usedTags = <String>{};
    String uniqueTag(String raw) {
      final base = raw.trim().isEmpty ? 'proxy-node' : raw.trim();
      var cand = base;
      var n = 2;
      while (!usedTags.add(cand)) {
        cand = '$base #$n';
        n++;
      }
      return cand;
    }

    void appendSingle(Profile p, String tag) {
      final node = p.toOutbound(tag: tag);
      final rawChain = p.extra['chain_outbounds'];
      if (rawChain is List && rawChain.isNotEmpty) {
        final chainTags = <String>{};
        for (final hop in rawChain.whereType<Map>()) {
          final h = normalizeOutboundNode(Map<String, dynamic>.from(hop));
          final ht = (h['tag'] ?? '').toString().trim();
          if (ht.isNotEmpty && usedTags.add(ht)) {
            chainTags.add(ht);
            out.add(h);
          }
        }
        if (chainTags.isEmpty && !usedTags.contains(node['detour'])) {
          node.remove('detour');
        }
      } else {
        node.remove('detour');
      }
      out.add(node);
    }

    for (final p in list) {
      if (p.isSubscriptionBalancer) {
        final memberTags = <String>[];
        for (final member in p.subscriptionBalancerMembers) {
          final mTag = uniqueTag(member.name);
          appendSingle(member, mTag);
          memberTags.add(mTag);
        }
        if (memberTags.isNotEmpty) {
          final url = (p.extra['urltest_url'] ?? '').toString().trim();
          final interval = (p.extra['urltest_interval'] ?? '').toString().trim();
          out.add({
            'type': 'urltest',
            'tag': uniqueTag(p.name),
            'outbounds': memberTags,
            if (url.isNotEmpty) 'url': url,
            if (interval.isNotEmpty) 'interval': interval,
          });
        }
        continue;
      }
      appendSingle(p, uniqueTag(p.name));
    }
    return out;
  }

  /// Загружает содержимое подписки по сети, парсит серверы и кладёт в профили.
  Future<int> fetchSubscription(
    String subId, {
    CancellationToken? cancelToken,
  }) async {
    final enrolled = _deviceEnrollment.session;
    if (enrolled != null && subId == deviceSubEntryId(enrolled.deviceId)) {
      final ok = await syncEnrolledDeviceProfile();
      if (!ok) return 0;
      return _settings.profiles.where((p) => p.subscriptionId == subId).length;
    }
    final sub = _settings.subscriptions.where((s) => s.id == subId).firstOrNull;
    if (sub == null || sub.url.isEmpty) return 0;
    final token = cancelToken ?? (_subsCancelToken ??= CancellationToken());
    final ownsToken = cancelToken == null && identical(_subsCancelToken, token);
    if (token.isCancelled) return 0;

    if (sub.isCombinedGroup) {
      try {
        var total = 0;
        for (final memberId in sub.mergedSubscriptionIds) {
          if (token.isCancelled) return 0;
          if (memberId == '__standalone__' || memberId == subId) continue;
          total += await fetchSubscription(memberId, cancelToken: token);
        }
        if (token.isCancelled) return 0;
        final allGroupProfiles = _settings.profilesForSubscription(subId);
        final nowMs = DateTime.now().millisecondsSinceEpoch;
        await _update(
          _settings.copyWith(
            subscriptions: [
              for (final s in _settings.subscriptions)
                if (s.id == subId) s.copyWith(updatedAt: nowMs) else s,
            ],
          ),
        );
        return total > 0 ? total : allGroupProfiles.length;
      } catch (e) {
        if (token.isCancelled) return 0;
        _lastError = 'Сбой обновления группы: $e';
        notifyListeners();
        return 0;
      } finally {
        if (ownsToken && identical(_subsCancelToken, token)) {
          _subsCancelToken = null;
        }
      }
    }
    if (sub.isFptnToken) {
      _loadingSubscription = true;
      _lastError = '';
      notifyListeners();
      try {
        if (token.isCancelled) return 0;
        return await importFptnToken(
          sub.url,
          customName: sub.name,
          selectedServerKeys: sub.selectedServerKeys.isEmpty
              ? null
              : sub.selectedServerKeys.toSet(),
          targetSubId: sub.id,
          selectBalancer: false,
        );
      } catch (e) {
        if (token.isCancelled) return 0;
        _lastError = 'Сбой разбора токена FPTN: $e';
        return 0;
      } finally {
        _loadingSubscription = false;
        if (ownsToken && identical(_subsCancelToken, token)) {
          _subsCancelToken = null;
        }
        notifyListeners();
      }
    }
    _loadingSubscription = true;
    _lastError = '';
    notifyListeners();

    try {
      final globalHwid = effectiveHwid;
      final hwid = sub.customHwid.trim().isNotEmpty
          ? sub.customHwid.trim()
          : globalHwid;

      final targetLower = sub.url.trim().toLowerCase();
      final baseUserAgents = [
        'Tachyon/$installedAppVersion (Android; compatible; sing-box 1.14.3; HiddifyNext)',
        'Happ/4.6.2',
        'HiddifyNext/2.5.7 (android) like ClashMeta v2ray',
        'v2rayNG/1.9.34 (Linux; Android)',
        'Happ',
        'ClashMetaForAndroid/2.11.2.Meta',
        'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/134.0.0.0 Safari/537.36',
      ];
      final userAgents = {
        if (targetLower.startsWith('happ://')) ...[
          'Happ/4.6.2',
          'Happ',
        ] else if (targetLower.startsWith('clash://') ||
            targetLower.startsWith('clashmeta://') ||
            targetLower.startsWith('flclash://')) ...[
          'ClashMetaForAndroid/2.11.2.Meta',
        ],
        ...baseUserAgents,
      }.toList(growable: false);

      final parser = LinkParser();
      List<Profile> fresh = const [];
      HttpClientResponse? response;
      String? fetchedBody;
      var lastStatusCode = 0;
      var gotHtml = false;
      var targetSubUrl = sub.url.trim();
      Map<String, dynamic>? nativeUserInfo;
      String? nativeProfileTitle;
      String? nativeSupportUrl;
      Map<String, dynamic>? nativeRes;
      String? nativeParseErr;
      String? lastHttpErr;

      Future<void> tryNativeFetch() async {
        if (fresh.isNotEmpty) return;
        nativeRes = await bridge.fetchSubscription(
          targetSubUrl,
          sendHwid: true,
          customHwid: hwid,
          insecure: true,
        );
        if (nativeRes != null &&
            nativeRes!['ok'] == true &&
            nativeRes!['nodes'] is List) {
          try {
            fresh = await _parseEngineNodesIsolated(
              nativeRes!['nodes'] as List,
              (nativeRes!['primary_tags'] as List?) ?? const [],
              subId,
            );
            fresh = await _mergeFallbackWdttProfiles(
              fresh,
              nativeRes!['body']?.toString(),
              subId,
              parser,
            );
          } catch (_) {}
          if (nativeRes!['user_info'] is Map) {
            nativeUserInfo = Map<String, dynamic>.from(nativeRes!['user_info'] as Map);
          }
          final titleRaw = nativeRes!['profile_title']?.toString().trim() ?? '';
          if (titleRaw.isNotEmpty) nativeProfileTitle = titleRaw;
          final supportRaw = (nativeRes!['support_url'] ?? nativeRes!['web_page_url'])?.toString().trim() ?? '';
          if (supportRaw.isNotEmpty) nativeSupportUrl = supportRaw;
        } else if (nativeRes != null &&
            nativeRes!['ok'] == true &&
            nativeRes!['body'] is String &&
            (nativeRes!['body'] as String).trim().isNotEmpty) {
          final bodyStr = nativeRes!['body'] as String;
          fetchedBody = bodyStr;
          try {
            fresh = await _parseSubTextIsolated(bodyStr, subId);
          } catch (_) {}
          if (nativeRes!['user_info'] is Map) {
            nativeUserInfo = Map<String, dynamic>.from(nativeRes!['user_info'] as Map);
          }
          final titleRaw = nativeRes!['profile_title']?.toString().trim() ?? '';
          if (titleRaw.isNotEmpty) nativeProfileTitle = titleRaw;
          final supportRaw = (nativeRes!['support_url'] ?? nativeRes!['web_page_url'])?.toString().trim() ?? '';
          if (supportRaw.isNotEmpty) nativeSupportUrl = supportRaw;
        } else if (nativeRes?['error'] != null) {
          debugPrint('[tachyon-sub] native fetch error ($subId): ${nativeRes!['error']}');
        }
      }

      Future<void> tryHttpCascade({required bool viaProxy}) async {
        if (fresh.isNotEmpty || token.isCancelled) return;
        final client = HttpClient()
          ..connectionTimeout = Duration(seconds: viaProxy ? 10 : 15)
          ..badCertificateCallback = ((cert, host, port) => true);
        if (viaProxy) {
          client.findProxy = (_) => 'PROXY 127.0.0.1:2080';
        }
        void abortSubClient() {
          try {
            client.close(force: true);
          } catch (_) {}
        }

        token.onCancel(abortSubClient);
        try {
          (List<Profile>, HttpClientResponse, String)? degradedBest;
          var networkErrors = 0;
          var hwidSupported = true;
          for (final ua in userAgents) {
            if (fresh.isNotEmpty || token.isCancelled) break;
            try {
              var currentUrl = targetSubUrl;
              final initialUri = Uri.tryParse(currentUrl);
              HttpClientResponse? attemptResp;
              for (var redirect = 0; redirect < 6; redirect++) {
                if (token.isCancelled) break;
                final uri = Uri.tryParse(currentUrl);
                if (uri == null || (!uri.isScheme('http') && !uri.isScheme('https'))) {
                  break;
                }
                final sameOrigin =
                    initialUri != null && initialUri.origin == uri.origin;
                final request = await client.getUrl(uri);
                request.headers.set('User-Agent', ua);
                request.headers.set('Accept', 'application/json, text/plain, */*');
                request.headers.set('Accept-Encoding', 'gzip, deflate');
                if (hwidSupported && sameOrigin && hwid.isNotEmpty) {
                  request.headers.set('X-HWID', hwid);
                  request.headers.set('HWID', hwid);
                  request.headers.set(
                    'X-Device-OS',
                    Platform.isIOS ? 'iOS' : 'Android',
                  );
                  request.headers.set('X-Ver-OS', Platform.isIOS ? '17' : '14');
                  request.headers.set(
                    'X-Device-Model',
                    Platform.isIOS ? 'iPhone' : 'Android',
                  );
                }
                request.followRedirects = false;
                attemptResp = await request.close().timeout(
                      Duration(seconds: viaProxy ? 12 : 15),
                    );

                if (attemptResp.statusCode >= 300 && attemptResp.statusCode < 400) {
                  final loc = attemptResp.headers.value(HttpHeaders.locationHeader);
                  await attemptResp.drain();
                  if (loc != null && loc.isNotEmpty) {
                    currentUrl = uri.resolve(loc).toString();
                    continue;
                  }
                }
                break;
              }

              if (attemptResp == null) continue;
              lastStatusCode = attemptResp.statusCode;
              final noHwid = attemptResp.headers.value('x-hwid-not-supported')?.trim().toLowerCase();
              if (noHwid == '1' || noHwid == 'true') {
                hwidSupported = false;
              }
              if (attemptResp.statusCode < 200 || attemptResp.statusCode >= 300) {
                await attemptResp.drain();
                continue;
              }

              var bytes = await attemptResp
                  .fold<List<int>>(<int>[], (acc, chunk) => acc..addAll(chunk))
                  .timeout(Duration(seconds: viaProxy ? 15 : 20));
              final encoding = (attemptResp.headers.value(HttpHeaders.contentEncodingHeader) ?? '')
                  .toLowerCase();
              if ((bytes.length >= 2 && bytes[0] == 0x1f && bytes[1] == 0x8b) ||
                  encoding.contains('gzip')) {
                try {
                  bytes = gzip.decode(bytes);
                } catch (_) {}
              } else if (encoding.contains('deflate')) {
                try {
                  bytes = zlib.decode(bytes);
                } catch (_) {
                  try {
                    bytes = ZLibCodec(raw: true).decode(bytes);
                  } catch (_) {}
                }
              }

              String body;
              try {
                body = utf8.decode(bytes);
              } catch (_) {
                body = latin1.decode(bytes);
              }

              final trimmed = body.trim();
              final encryptTag = attemptResp.headers.value('encrypt-tag')?.trim() ?? '';
              if (encryptTag.isNotEmpty ||
                  trimmed.toLowerCase().startsWith('happ://crypt')) {
                await tryNativeFetch();
                if (fresh.isNotEmpty) break;
              }

              if (trimmed.toLowerCase().startsWith('<!doctype html') ||
                  trimmed.toLowerCase().startsWith('<html')) {
                gotHtml = true;
                final (extractedSubUrl, extractedProfiles) = _extractFromHtmlLanding(
                  trimmed,
                  subId,
                  parser,
                );
                if (extractedProfiles.isNotEmpty) {
                  fresh = extractedProfiles;
                  response = attemptResp;
                  break;
                }
                if (extractedSubUrl != null &&
                    extractedSubUrl.isNotEmpty &&
                    extractedSubUrl != targetSubUrl) {
                  targetSubUrl = extractedSubUrl;
                }
                continue;
              }

              // Синтез секции [Peer] из HTTP-заголовков для AmneziaWG / WireGuard подписок
              if (RegExp(r'^\s*\[Interface\]\s*$', multiLine: true, caseSensitive: false)
                      .hasMatch(body) &&
                  !RegExp(r'^\s*\[Peer\]\s*$', multiLine: true, caseSensitive: false)
                      .hasMatch(body)) {
                String? hdr(List<String> names) {
                  for (final n in names) {
                    final v = attemptResp!.headers.value(n)?.trim();
                    if (v != null && v.isNotEmpty) return v;
                  }
                  return null;
                }

                final pk = hdr([
                  'x-peer-public-key',
                  'x-wg-public-key',
                  'x-awg-public-key',
                  'x-server-public-key',
                  'peer-public-key',
                ]);
                var ep = hdr([
                  'x-peer-endpoint',
                  'x-wg-endpoint',
                  'x-awg-endpoint',
                  'x-endpoint',
                  'peer-endpoint',
                ]);
                if (ep == null) {
                  final host = hdr(['x-peer-host', 'x-server-host', 'x-wg-host', 'x-awg-host']);
                  if (host != null) {
                    final port =
                        hdr(['x-peer-port', 'x-server-port', 'x-wg-port', 'x-awg-port']) ?? '51820';
                    ep = (host.contains(':') && !host.startsWith('['))
                        ? '[$host]:$port'
                        : '$host:$port';
                  }
                }
                final psk = hdr([
                  'x-preshared-key',
                  'x-peer-preshared-key',
                  'x-wg-preshared-key',
                  'x-awg-preshared-key',
                ]);
                if (pk != null && ep != null) {
                  final buf = StringBuffer(body);
                  if (!body.endsWith('\n')) buf.writeln();
                  buf.writeln('\n[Peer]');
                  buf.writeln('PublicKey = $pk');
                  if (psk != null) buf.writeln('PresharedKey = $psk');
                  buf.writeln('Endpoint = $ep');
                  buf.writeln('AllowedIPs = 0.0.0.0/0, ::/0');
                  body = buf.toString();
                }
              }

              var parsed = <Profile>[];
              var droppedStubs = 0;
              final nativeBodyParsed = await bridge.parseSubscription(body);
              if (nativeBodyParsed != null &&
                  nativeBodyParsed['ok'] == true &&
                  nativeBodyParsed['nodes'] is List) {
                droppedStubs =
                    (nativeBodyParsed['dropped_stubs'] as num?)?.toInt() ?? 0;
                try {
                  parsed = await _parseEngineNodesIsolated(
                    nativeBodyParsed['nodes'] as List,
                    (nativeBodyParsed['primary_tags'] as List?) ?? const [],
                    subId,
                  );
                  parsed = await _mergeFallbackWdttProfiles(parsed, body, subId, parser);
                } catch (_) {}
              } else if (nativeBodyParsed != null &&
                  nativeBodyParsed['error'] != null) {
                nativeParseErr = nativeBodyParsed['error'].toString();
              }
              if (parsed.isEmpty) {
                parsed = await _parseSubTextIsolated(body, subId);
              }
              if (parsed.isNotEmpty) {
                final isHappUa = ua.toLowerCase().startsWith('happ');
                final hasStubs =
                    droppedStubs > 0 || LinkParser.bodyHasInvalidStubHost(body);
                if (!isHappUa && hasStubs) {
                  if (degradedBest == null || parsed.length > degradedBest.$1.length) {
                    degradedBest = (parsed, attemptResp, body);
                  }
                  continue;
                }
                fresh = parsed;
                response = attemptResp;
                fetchedBody = body;
                break;
              }
            } on SocketException catch (e) {
              lastHttpErr = e.message.isNotEmpty ? e.message : '$e';
              debugPrint('[tachyon-sub] http socket error (viaProxy=$viaProxy): $e');
              if (++networkErrors >= 3) break;
              continue;
            } on HandshakeException catch (e) {
              lastHttpErr = e.message.isNotEmpty ? e.message : '$e';
              debugPrint('[tachyon-sub] http tls error (viaProxy=$viaProxy): $e');
              break;
            } on TimeoutException catch (e) {
              lastHttpErr = 'Таймаут соединения';
              debugPrint('[tachyon-sub] http timeout (viaProxy=$viaProxy): $e');
              if (++networkErrors >= 3) break;
              continue;
            } catch (e) {
              lastHttpErr = '$e';
              debugPrint('[tachyon-sub] http error (viaProxy=$viaProxy, ua=$ua): $e');
              continue;
            }
          }
          if (fresh.isEmpty && degradedBest != null) {
            fresh = degradedBest.$1;
            response = degradedBest.$2;
            fetchedBody = degradedBest.$3;
          }
        } finally {
          token.removeListener(abortSubClient);
          client.close(force: false);
        }
      }

      final isEncryptedSub = isEncryptedSubscriptionLink(targetSubUrl);
      if (isEncryptedSub) {
        await tryNativeFetch();
      } else {
        // При активном VPN-туннеле приложение исключено из TUN (addDisallowedApplication),
        // поэтому сначала загружаем подписку ЧЕРЕЗ локальный прокси ядра (127.0.0.1:2080),
        // чтобы обновление работало даже при сетевых ограничениях оператора (белых списках),
        // не разрывая текущее соединение.
        final waitMs = (_tunnel.status.isActive || _tunnel.status == VpnStatus.connecting)
            ? 1200
            : 220;
        final proxyReady = _tunnel.status.isActive ||
            await _waitForLocalProxyReady(timeout: Duration(milliseconds: waitMs));
        if (proxyReady) {
          await tryHttpCascade(viaProxy: true);
          if (token.isCancelled) return 0;

      if (fresh.isEmpty) {
            await tryNativeFetch();
          }
          if (token.isCancelled) return 0;

      if (fresh.isEmpty) {
            await tryHttpCascade(viaProxy: false);
          }
        } else {
          await tryNativeFetch();
          if (token.isCancelled) return 0;

      if (fresh.isEmpty) {
            await tryHttpCascade(viaProxy: false);
          }
        }
      }

      if (token.isCancelled) return 0;

      if (fresh.isEmpty) {
        if (lastStatusCode != 200 && lastStatusCode != 0) {
          _lastError = 'Сервер вернул HTTP $lastStatusCode при загрузке подписки';
        } else if (gotHtml) {
          _lastError = 'Сервер вернул HTML-страницу вместо серверов (Cloudflare/капча/ошибка хостинга)';
        } else {
          final nativeErr = nativeRes?['error']?.toString() ?? nativeParseErr ?? '';
          final detail = nativeErr.isNotEmpty ? nativeErr : (lastHttpErr ?? '');
          _lastError = detail.isNotEmpty
              ? 'Не удалось загрузить подписку ($detail)'
              : 'В ответе подписки не найдено распознаваемых серверов';
        }
        debugPrint('[tachyon-sub] failed ($subId): $_lastError');
        notifyListeners();
        return 0;
      }

      // Парсим метаданные подписки (HTTP-заголовки + строковые комментарии #profile-title, #subscription-userinfo, #support-url)
      String decodeMetaValue(String raw) {
        final v = raw.trim();
        if (v.isEmpty) return '';
        if (v.toLowerCase().startsWith('base64:')) {
          try {
            var b64 = v.substring(7).trim().replaceAll('-', '+').replaceAll('_', '/');
            final mod = b64.length % 4;
            if (mod > 1) b64 = b64.padRight(b64.length + (4 - mod), '=');
            return utf8.decode(base64.decode(b64), allowMalformed: true).replaceAll(RegExp(r'\s+'), ' ').trim();
          } catch (_) {}
        }
        if (v.toLowerCase().startsWith('=?utf-8?b?')) {
          final end = v.lastIndexOf('?=');
          if (end > 10) {
            try {
              var b64 = v.substring(10, end).trim().replaceAll('-', '+').replaceAll('_', '/');
              final mod = b64.length % 4;
              if (mod > 1) b64 = b64.padRight(b64.length + (4 - mod), '=');
              return utf8.decode(base64.decode(b64), allowMalformed: true).replaceAll(RegExp(r'\s+'), ' ').trim();
            } catch (_) {}
          }
        }
        if (v.contains('%') && !v.toLowerCase().startsWith('http://') && !v.toLowerCase().startsWith('https://')) {
          try {
            return Uri.decodeComponent(v).replaceAll(RegExp(r'\s+'), ' ').trim();
          } catch (_) {}
        }
        return v.replaceAll(RegExp(r'\s+'), ' ').trim();
      }

      String? bodyUserInfo;
      String? bodyProfileTitle;
      String? bodySupportUrl;
      String? bodyWebUrl;
      void scanMetaComments(String text) {
        for (final rawLine in text.split(RegExp(r'[\r\n]+'))) {
          final line = rawLine.trim();
          if (!line.startsWith('#') && !line.startsWith('//')) continue;
          final clean = line.startsWith('//') ? line.substring(2).trim() : line.substring(1).trim();
          final colon = clean.indexOf(':');
          if (colon <= 0) continue;
          final k = clean.substring(0, colon).trim().toLowerCase();
          final v = clean.substring(colon + 1).trim();
          if (v.isEmpty) continue;
          if (k == 'subscription-userinfo' && bodyUserInfo == null) bodyUserInfo = v;
          if (k == 'profile-title' && bodyProfileTitle == null) bodyProfileTitle = v;
          if (k == 'support-url' && bodySupportUrl == null) bodySupportUrl = v;
          if (k == 'profile-web-page-url' && bodyWebUrl == null) bodyWebUrl = v;
        }
      }
      if (fetchedBody != null && fetchedBody!.isNotEmpty) {
        scanMetaComments(fetchedBody!);
        if (bodyUserInfo == null && bodyProfileTitle == null && !fetchedBody!.trimLeft().startsWith('{')) {
          try {
            var b64 = fetchedBody!.trim().replaceAll('-', '+').replaceAll('_', '/');
            final mod = b64.length % 4;
            if (mod > 1) {
              b64 = b64.padRight(b64.length + (4 - mod), '=');
              scanMetaComments(utf8.decode(base64.decode(b64), allowMalformed: true));
            }
          } catch (_) {}
        }
      }

      int uploadBytes = _parseIntOr(nativeUserInfo?['upload'], sub.uploadBytes);
      int downloadBytes = _parseIntOr(nativeUserInfo?['download'], sub.downloadBytes);
      int totalBytes = _parseIntOr(nativeUserInfo?['total'], sub.totalBytes);
      int expireUnix = _parseIntOr(nativeUserInfo?['expire'], sub.expireUnix);
      final userInfo = response?.headers.value('subscription-userinfo') ??
          response?.headers.value('Subscription-Userinfo') ??
          bodyUserInfo ??
          '';
      if (userInfo.isNotEmpty) {
        for (final part in userInfo.split(';')) {
          final kv = part.trim().split('=');
          if (kv.length == 2) {
            final k = kv[0].trim().toLowerCase();
            final v = int.tryParse(kv[1].trim()) ?? 0;
            if (k == 'upload') uploadBytes = v;
            if (k == 'download') downloadBytes = v;
            if (k == 'total') totalBytes = v;
            if (k == 'expire') expireUnix = v;
          }
        }
      }
      var parsedTitle = sub.name;
      if (parsedTitle.isEmpty) {
        final rawTitle = response?.headers.value('profile-title') ??
            response?.headers.value('Profile-Title') ??
            nativeProfileTitle ??
            bodyProfileTitle ??
            '';
        final decodedTitle = decodeMetaValue(rawTitle);
        if (decodedTitle.isNotEmpty) {
          parsedTitle = decodedTitle;
        }
      }
      final supportUrl = response?.headers.value('support-url') ??
          response?.headers.value('profile-web-page-url') ??
          nativeSupportUrl ??
          bodySupportUrl ??
          bodyWebUrl ??
          sub.supportUrl;

      // Заменяем старые профили этой подписки свежими (сохраняя пользовательские network_scope)
      final prevScopes = <String, String>{
        for (final p in _settings.profiles)
          if (p.subscriptionId == subId && p.networkScope != 'all')
            '${p.name}|${p.server}|${p.port}': p.networkScope,
      };
      final scopedFresh = prevScopes.isEmpty
          ? fresh
          : [
              for (final p in fresh)
                if (prevScopes.containsKey('${p.name}|${p.server}|${p.port}'))
                  Profile.fromJson({
                    ...p.toJson(),
                    'extra': {
                      ...p.extra,
                      'network_scope': prevScopes['${p.name}|${p.server}|${p.port}'],
                    },
                  })
                else
                  p,
            ];

      final prevSubOutboundsJson = jsonEncode(
        buildSubOutboundsForCache(_settings.profiles.where((p) => p.subscriptionId == subId).toList()),
      );
      final nextSubOutboundsList = buildSubOutboundsForCache(scopedFresh);
      final nextSubOutboundsJson = jsonEncode(nextSubOutboundsList);
      final nodesChanged = prevSubOutboundsJson != nextSubOutboundsJson;

      // Сохраняем файл кэша для ядра в виде готового списка outbounds (sing-box JSON)
      try {
        if (filesDirPath.isNotEmpty) {
          final cacheFile = File('$filesDirPath/subs/$subId.txt');
          await cacheFile.parent.create(recursive: true);
          await cacheFile.writeAsString(nextSubOutboundsJson);
        }
      } catch (_) {}

      final otherProfiles = _settings.profiles.where((p) => p.subscriptionId != subId).toList();
      final updatedProfiles = [...otherProfiles, ...scopedFresh];
      final keepSelected = _settings.selectedProfileId.startsWith('auto:') ||
          _settings.selectedProfileId.startsWith('bal:') ||
          updatedProfiles.any((p) => p.id == _settings.selectedProfileId);
      final newSelected = keepSelected
          ? _settings.selectedProfileId
          : updatedProfiles.first.id;
      final updatedSubs = [
        for (final s in _settings.subscriptions)
          if (s.id == subId)
            s.copyWith(
              name: parsedTitle,
              uploadBytes: uploadBytes,
              downloadBytes: downloadBytes,
              totalBytes: totalBytes,
              expireUnix: expireUnix,
              updatedAt: DateTime.now().millisecondsSinceEpoch,
              supportUrl: supportUrl,
            )
          else
            s,
      ];

      await _update(_settings.copyWith(
        profiles: updatedProfiles,
        selectedProfileId: newSelected,
        subscriptions: updatedSubs,
      ));

      final usesThisSub = newSelected == 'auto:all' ||
          newSelected == 'auto:$subId' ||
          scopedFresh.any((p) => p.id == newSelected);
      if (_tunnel.status.isActive &&
          _settings.routingMode != RoutingMode.desync &&
          usesThisSub &&
          nodesChanged) {
        await _restartActiveTunnel();
      }

      _lastError = '';
      return scopedFresh.length;
    } catch (e) {
      if (token.isCancelled) {
        return 0;
      }
      _lastError = 'Сбой сети: $e';
      notifyListeners();
      return 0;
    } finally {
      _loadingSubscription = false;
      if (ownsToken && identical(_subsCancelToken, token)) {
        _subsCancelToken = null;
      }
      notifyListeners();
    }
  }

  /// Отменяет текущее обновление подписок.
  void cancelSubscriptionsUpdate() {
    final token = _subsCancelToken;
    if (token != null && !token.isCancelled) {
      token.cancel();
      notifyListeners();
    }
  }

  /// Последовательно обновляет все включённые подписки с отслеживанием прогресса и отменой.
  Future<int> refreshAllSubscriptions() async {
    if (_updatingSubscriptions || _loadingSubscription) return 0;
    final enrolled = _deviceEnrollment.session;
    final enrolledSubId = enrolled != null ? deviceSubEntryId(enrolled.deviceId) : '';
    final targets = _settings.visibleSubscriptions.where((s) {
      if (!s.enabled || s.isCombinedGroup) return false;
      if (enrolledSubId.isNotEmpty && s.id == enrolledSubId) return true;
      return s.url.trim().isNotEmpty;
    }).toList(growable: false);
    if (targets.isEmpty) return 0;

    final token = CancellationToken();
    _subsCancelToken = token;
    _updatingSubscriptions = true;
    _subscriptionsUpdateDone = 0;
    _subscriptionsUpdateTotal = targets.length;
    _subscriptionsUpdateLabel = '';
    _lastError = '';
    notifyListeners();

    var totalServers = 0;
    try {
      for (final sub in targets) {
        if (token.isCancelled) break;
        _subscriptionsUpdateLabel = sub.name.isNotEmpty
            ? sub.name
            : (Uri.tryParse(sub.url)?.host ?? sub.id);
        notifyListeners();
        final count = await fetchSubscription(sub.id, cancelToken: token);
        if (token.isCancelled) break;
        totalServers += count;
        _subscriptionsUpdateDone++;
        notifyListeners();
      }
    } finally {
      _updatingSubscriptions = false;
      if (identical(_subsCancelToken, token)) {
        _subsCancelToken = null;
      }
      _subscriptionsUpdateLabel = '';
      notifyListeners();
    }
    return totalServers;
  }

  /// Редактирует подписку (URL, название, HWID, привязку к сети, фильтры или интервал) и обновляет её.
  Future<void> editSubscription(
    String id, {
    String? url,
    String? name,
    String? customHwid,
    String? networkScope,
    List<String>? excludedCountries,
    List<String>? excludedProtocols,
    int? autoUpdateHours,
    String? includeRegex,
    String? excludeRegex,
  }) async {
    final prev = _settings.subscriptions.where((s) => s.id == id).firstOrNull;
    final nextUrl = url?.trim() ?? prev?.url ?? '';
    final nextHwid = customHwid != null ? customHwid.trim() : (prev?.customHwid ?? '');
    final nextScope = networkScope != null
        ? ((networkScope == 'wifi' || networkScope == 'cellular') ? networkScope : 'all')
        : (prev?.networkScope ?? 'all');
    final nextExCountries = excludedCountries ?? prev?.excludedCountries ?? const <String>[];
    final nextExProtocols = excludedProtocols ?? prev?.excludedProtocols ?? const <String>[];
    final nextAutoHours = autoUpdateHours ?? prev?.autoUpdateHours ?? 0;
    final nextIncRegex = includeRegex != null ? includeRegex.trim() : (prev?.includeRegex ?? '');
    final nextExcRegex = excludeRegex != null ? excludeRegex.trim() : (prev?.excludeRegex ?? '');
    final shouldRefetch = prev == null ||
        prev.updatedAt == 0 ||
        (url != null && nextUrl != prev.url) ||
        (customHwid != null && nextHwid != prev.customHwid);
    final routingFilterChanged = prev != null &&
        (nextScope != prev.networkScope ||
            nextIncRegex != prev.includeRegex ||
            nextExcRegex != prev.excludeRegex ||
            jsonEncode(nextExCountries) != jsonEncode(prev.excludedCountries) ||
            jsonEncode(nextExProtocols) != jsonEncode(prev.excludedProtocols));

    await _update(_settings.copyWith(
      subscriptions: [
        for (final s in _settings.subscriptions)
          if (s.id == id)
            s.copyWith(
              url: nextUrl,
              name: name?.trim() ?? s.name,
              customHwid: nextHwid,
              networkScope: nextScope,
              excludedCountries: nextExCountries,
              excludedProtocols: nextExProtocols,
              autoUpdateHours: nextAutoHours,
              includeRegex: nextIncRegex,
              excludeRegex: nextExcRegex,
            )
          else
            s,
      ],
    ));
    if (nextUrl.isNotEmpty && shouldRefetch) {
      await fetchSubscription(id);
    }
    if (routingFilterChanged) {
      await _checkNetworkDesyncProfile(forceCheck: true);
    }
    if (routingFilterChanged &&
        _tunnel.status.isActive &&
        _settings.routingMode != RoutingMode.desync &&
        _settings.selectedProfileId.startsWith('auto:')) {
      await _restartActiveTunnel();
    }
  }

  /// Создаёт или обновляет объединённую группу из нескольких подписок (и/или отдельных серверов).
  Future<SubscriptionEntry> saveCombinedSubscriptionGroup({
    String? existingId,
    required String name,
    required List<String> memberIds,
    List<String> selectedProfileIds = const [],
    String networkScope = 'all',
    List<String> excludedCountries = const [],
    List<String> excludedProtocols = const [],
    String includeRegex = '',
    String excludeRegex = '',
    bool independentFilters = true,
    bool selectAfterCreate = false,
  }) async {
    final cleanMembers = memberIds
        .map((e) => e.trim())
        .where((e) => e.isNotEmpty)
        .toSet()
        .toList(growable: false);
    final cleanProfileIds = selectedProfileIds
        .map((e) => e.trim())
        .where((e) => e.isNotEmpty)
        .toSet()
        .toList(growable: false);
    final id = (existingId != null && existingId.isNotEmpty)
        ? existingId
        : 'group_${DateTime.now().millisecondsSinceEpoch}';
    final cleanScope = (networkScope == 'wifi' || networkScope == 'cellular')
        ? networkScope
        : 'all';
    final cleanName = name.trim().isNotEmpty ? name.trim() : 'Группа серверов';
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    final prev = _settings.subscriptions.where((s) => s.id == id).firstOrNull;
    final entry = (prev ?? SubscriptionEntry(id: id, url: 'group://$id')).copyWith(
      url: 'group://$id',
      name: cleanName,
      updatedAt: nowMs,
      networkScope: cleanScope,
      mergedSubscriptionIds: cleanMembers,
      selectedProfileIds: cleanProfileIds,
      excludedCountries: excludedCountries,
      excludedProtocols: excludedProtocols,
      includeRegex: includeRegex.trim(),
      excludeRegex: excludeRegex.trim(),
      independentFilters: independentFilters,
    );
    final List<SubscriptionEntry> updatedSubs;
    if (prev != null) {
      updatedSubs = [
        for (final s in _settings.subscriptions)
          if (s.id == id) entry else s,
      ];
    } else {
      updatedSubs = [entry, ..._settings.subscriptions];
    }
    final nextSelected =
        (prev == null && selectAfterCreate) ? 'auto:$id' : _settings.selectedProfileId;
    await _update(
      _settings.copyWith(
        subscriptions: updatedSubs,
        selectedProfileId: nextSelected,
      ),
    );
    final groupUsedInRouting = nextSelected == 'auto:$id' ||
        nextSelected == 'auto:all' ||
        _settings.wifiProfileId == 'auto:$id' ||
        _settings.cellularProfileId == 'auto:$id' ||
        _settings.serviceRoutes.values.contains('sub:$id') ||
        _settings.appRoutes.values.contains('sub:$id') ||
        _settings.ruleSets.any((r) => r.enabled && r.action == 'sub:$id') ||
        _settings.customRules.any((r) => r.enabled && r.action == 'sub:$id');
    if (_tunnel.status.isActive &&
        _settings.routingMode != RoutingMode.desync &&
        groupUsedInRouting) {
      await _restartActiveTunnel();
    }
    return entry;
  }

  /// Удаляет подписку, её серверы и её кэш (для объединённой группы удаляет только саму группу).
  Future<void> removeSubscription(String id) async {
    final targetSub = _settings.subscriptions.where((s) => s.id == id).firstOrNull;
    final isGroup = targetSub != null && targetSub.isCombinedGroup;
    if (!isGroup) {
      final file = File('$filesDirPath/subs/$id.txt');
      if (await file.exists()) {
        try {
          await file.delete();
        } catch (_) {}
      }
    }
    final removedProfileIds = isGroup
        ? const <String>{}
        : _settings.profiles
            .where((p) => p.subscriptionId == id)
            .map((p) => p.id)
            .toSet();
    final remainingProfiles = isGroup
        ? _settings.profiles
        : _settings.profiles
            .where((p) => p.subscriptionId != id)
            .toList(growable: false);
    final remainingSubs = _settings.subscriptions
        .where((sub) => sub.id != id)
        .map((sub) {
          if (!sub.isCombinedGroup) return sub;
          final nextMerged = sub.mergedSubscriptionIds
              .where((m) => m != id)
              .toList(growable: false);
          final nextSelectedIds = removedProfileIds.isEmpty
              ? sub.selectedProfileIds
              : sub.selectedProfileIds
                  .where((pid) => !removedProfileIds.contains(pid))
                  .toList(growable: false);
          if (nextMerged.length == sub.mergedSubscriptionIds.length &&
              nextSelectedIds.length == sub.selectedProfileIds.length) {
            return sub;
          }
          return sub.copyWith(
            mergedSubscriptionIds: nextMerged,
            selectedProfileIds: nextSelectedIds,
          );
        })
        .toList(growable: false);
    final currentSel = _settings.selectedProfileId;
    final keepSel = (currentSel == 'auto:all') ||
        (currentSel.startsWith('auto:') &&
            currentSel != 'auto:$id' &&
            remainingSubs.any((s) => 'auto:${s.id}' == currentSel)) ||
        remainingProfiles.any((p) => p.id == currentSel);
    final nextSelected = keepSel
        ? currentSel
        : (remainingProfiles.isNotEmpty ? remainingProfiles.first.id : '');

    await _update(_settings.copyWith(
      subscriptions: remainingSubs,
      profiles: remainingProfiles,
      selectedProfileId: nextSelected,
      wifiProfileId: _settings.wifiProfileId == 'auto:$id' ? '' : null,
      cellularProfileId: _settings.cellularProfileId == 'auto:$id' ? '' : null,
    ));
  }

  /// Включает или выключает подписку.
  Future<void> toggleSubscription(String id) async {
    await _update(_settings.copyWith(
      subscriptions: [
        for (final sub in _settings.subscriptions)
          if (sub.id == id) sub.copyWith(enabled: !sub.enabled) else sub,
      ],
    ));
  }

  /// Меняет порядок видимых подписок при перетаскивании в списке.
  Future<void> reorderSubscriptions(int oldIndex, int newIndex) async {
    final visible = [..._settings.visibleSubscriptions];
    if (oldIndex < 0 || oldIndex >= visible.length) return;
    var target = newIndex;
    if (target > oldIndex) target -= 1;
    target = target.clamp(0, visible.length - 1);
    if (target == oldIndex) return;
    final moved = visible.removeAt(oldIndex);
    visible.insert(target, moved);
    final hidden = _settings.subscriptions
        .where((s) => AppSettings.isFreeSubId(s.id))
        .toList(growable: false);
    await _update(_settings.copyWith(subscriptions: [...visible, ...hidden]));
  }

  /// Перемещает подписку [draggedId] на позицию подписки [targetId].
  Future<void> moveSubscriptionTo(String draggedId, String targetId) async {
    if (draggedId == targetId) return;
    final visible = [..._settings.visibleSubscriptions];
    final oldIndex = visible.indexWhere((s) => s.id == draggedId);
    final targetIndex = visible.indexWhere((s) => s.id == targetId);
    if (oldIndex < 0 || targetIndex < 0 || oldIndex == targetIndex) return;
    final moved = visible.removeAt(oldIndex);
    visible.insert(targetIndex, moved);
    final hidden = _settings.subscriptions
        .where((s) => AppSettings.isFreeSubId(s.id))
        .toList(growable: false);
    await _update(_settings.copyWith(subscriptions: [...visible, ...hidden]));
  }

  /// Меняет тему оформления: `dark` или `light`.
  Future<void> setThemeMode(String mode) async {
    await _update(_settings.copyWith(themeMode: mode));
  }

  Future<void> setLanguage(String lang) async {
    final normalized = lang.trim().toLowerCase() == 'en' ? 'en' : 'ru';
    AppLocale.setLocale(normalized);
    await _update(_settings.copyWith(language: normalized));
  }

  Future<void> setPrivacyMode(bool enabled) async {
    await _update(_settings.copyWith(privacyMode: enabled));
  }

  Future<void> setUpdateChannel(String channel) async {
    final normalized = switch (channel.trim().toLowerCase()) {
      'stable' => 'stable',
      'beta' => 'beta',
      _ => 'auto',
    };
    await _update(_settings.copyWith(updateChannel: normalized));
  }

  Future<void> setAdBlockEnabled(bool enabled) async {
    await _update(_settings.copyWith(adBlockEnabled: enabled));
    if (enabled) {
      unawaited(ensureRequiredListsDownloaded());
    }
    if (_tunnel.status.isActive) {
      await _restartActiveTunnel();
    }
  }

  Future<void> setAutoSuppressUpstreamFakeIp(bool enabled) async {
    await _update(_settings.copyWith(autoSuppressUpstreamFakeIp: enabled));
    if (_tunnel.status.isActive) {
      await _restartActiveTunnel();
    }
  }

  /// Меняет настройки десинхронизации пакетов (Desync).
  Future<void> setDesync(DesyncSettings desync) async {
    await _update(_settings.copyWith(desync: desync));
    if (_tunnel.status.isActive) {
      await _restartActiveTunnel();
    }
  }

  /// Меняет уровень журнала ядра.
  Future<void> setLogLevel(String level) async {
    await _update(_settings.copyWith(logLevel: level));
  }

  /// Меняет режим маршрутизации (по возможности мгновенно через Clash API `PATCH /configs`, без рестарта ядра).
  Future<void> setRoutingMode(RoutingMode mode) async {
    final prevMode = _settings.routingMode;
    final changed = prevMode != mode;
    await _update(_settings.copyWith(routingMode: mode));
    if (!changed) return;

    final targetClashMode = switch (mode) {
      RoutingMode.global => 'global',
      RoutingMode.bypass => 'direct',
      RoutingMode.rules => 'rule',
      RoutingMode.desync => 'rule',
    };
    if (_tunnel.status.isActive &&
        prevMode != RoutingMode.desync &&
        mode != RoutingMode.desync) {
      final switched = await setClashMode(
        targetClashMode,
        persistRoutingMode: false,
      );
      if (switched) return;
    }
    if (_tunnel.status.isActive) {
      await _restartActiveTunnel();
    }
  }

  /// Читает активный `mode` и доступный список `mode-list` из `GET /configs`.
  Future<void> refreshClashConfigs() async {
    if (!_tunnel.status.isActive) return;
    final res = await _clashApiJson('GET', '/configs');
    if (res == null) return;
    var changed = false;
    final mode = (res['mode'] ?? '').toString().trim().toLowerCase();
    if (mode.isNotEmpty && mode != _clashMode) {
      _clashMode = mode;
      changed = true;
    }
    final rawModes = res['mode-list'];
    if (rawModes is List) {
      final list = <String>[];
      final seen = <String>{};
      for (final item in rawModes) {
        final slug = item.toString().trim().toLowerCase();
        if (slug.isNotEmpty && seen.add(slug)) {
          list.add(slug);
        }
      }
      if (list.isNotEmpty && !_listEquals(list, _clashModeList)) {
        _clashModeList = list;
        changed = true;
      }
    }
    if (changed) {
      notifyListeners();
    }
  }

  static bool _listEquals(List<String> a, List<String> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  /// Быстро переключает `clash_mode` через `PATCH /configs {"mode": ...}` без перезапуска ядра.
  Future<bool> setClashMode(
    String mode, {
    bool persistRoutingMode = true,
  }) async {
    final clean = mode.trim().toLowerCase();
    if (clean.isEmpty) return false;
    if (_tunnel.status.isActive) {
      final ok = await _clashApiJson(
            'PATCH',
            '/configs',
            body: <String, dynamic>{'mode': clean},
          ) !=
          null;
      if (!ok) return false;
    }
    _clashMode = clean;
    if (!_clashModeList.contains(clean)) {
      _clashModeList = [..._clashModeList, clean];
    }
    if (persistRoutingMode) {
      final mapped = switch (clean) {
        'global' => RoutingMode.global,
        'direct' => RoutingMode.bypass,
        'rule' => RoutingMode.rules,
        _ => null,
      };
      if (mapped != null && _settings.routingMode != mapped) {
        await _update(_settings.copyWith(routingMode: mapped));
        return true;
      }
    }
    notifyListeners();
    return true;
  }

  /// Назначает встроенному сервису (YouTube, Discord и др.) конкретный маршрут:
  /// `desync`, `proxy`, `direct`, `block`, либо `off` (выключено).
  Future<void> setServiceRoute(String serviceId, String outbound) async {
    final routes = Map<String, String>.from(_settings.serviceRoutes);
    if (outbound.isEmpty || outbound == 'off') {
      routes.remove(serviceId);
    } else {
      routes[serviceId] = outbound;
    }
    await _update(_settings.copyWith(serviceRoutes: routes));
    if (outbound.isNotEmpty && outbound != 'off') {
      await ensureRequiredListsDownloaded(restartOnNew: false);
    }
    if (_tunnel.status.isActive) {
      await _restartActiveTunnel();
    }
  }

  /// Меняет режим по приложениям.
  Future<void> setAppsMode(AppsMode mode) async {
    await _update(_settings.copyWith(appsMode: mode));
    if (_tunnel.status.isActive) {
      await _restartActiveTunnel();
    }
  }

  /// Отмечает или снимает отметку с приложения.
  Future<void> toggleApp(String packageName) async {
    final packages = [..._settings.appPackages];
    if (packages.contains(packageName)) {
      packages.remove(packageName);
    } else {
      packages.add(packageName);
    }
    await _update(_settings.copyWith(appPackages: packages));
    if (_tunnel.status.isActive) {
      await _restartActiveTunnel();
    }
  }

  /// Меняет параметры DNS.
  Future<void> setDns(DnsSettings dns) async {
    await _update(_settings.copyWith(dns: dns));
    if (_tunnel.status.isActive) {
      await _restartActiveTunnel();
    }
  }

  /// Включает или выключает список правил.
  Future<void> toggleRuleSet(String id) async {
    var enabling = false;
    final sets = _settings.ruleSets.map((set) {
      if (set.id != id) return set;
      enabling = !set.enabled;
      return set.copyWith(enabled: !set.enabled);
    }).toList();
    await _update(_settings.copyWith(ruleSets: sets));
    if (enabling) {
      final path = lists.pathFor(id);
      if (path.isNotEmpty && !File(path).existsSync()) {
        await downloadList(id);
      }
    }
    if (_tunnel.status.isActive) {
      await _restartActiveTunnel();
    }
  }

  /// Меняет действие списка: в туннель, напрямую, блокировать или через конкретную подписку / сервер.
  Future<void> setRuleSetAction(String id, String action) async {
    var autoEnabled = false;
    final isPinnedTarget = action.startsWith('sub:') || action.startsWith('profile:');
    final sets = _settings.ruleSets.map((set) {
      if (set.id != id) return set;
      if (isPinnedTarget && !set.enabled) {
        autoEnabled = true;
        return set.copyWith(action: action, enabled: true);
      }
      return set.copyWith(action: action);
    }).toList();
    await _update(_settings.copyWith(ruleSets: sets));
    if (autoEnabled) {
      final path = lists.pathFor(id);
      if (path.isNotEmpty && !File(path).existsSync()) {
        await downloadList(id);
      }
    }
    if (_tunnel.status.isActive) {
      await _restartActiveTunnel();
    }
  }

  /// Обновляет каталог списков и подтягивает описание на диск.
  Future<void> refreshLists({CancellationToken? cancelToken}) async {
    _lastError = '';
    try {
      final catalog = await lists.refreshCatalog(cancelToken: cancelToken);
      cancelToken?.throwIfCancelled();
      final existing = {
        for (final set in _settings.ruleSets) set.id: set,
      };
      final merged = <RuleSetEntry>[];
      for (final entry in catalog.entries) {
        final previous = existing[entry.id];
        merged.add(
          RuleSetEntry(
            id: entry.id,
            title: entry.title,
            path: previous?.path ?? lists.pathFor(entry.id),
            action: previous?.action ?? entry.routeAction,
            enabled: previous?.enabled ?? false,
            sizeBytes: previous?.sizeBytes ?? 0,
            updatedAt: previous?.updatedAt ?? 0,
            ttlHours: previous?.ttlHours ?? 24,
          ),
        );
      }
      await _update(_settings.copyWith(ruleSets: merged));
    } on OperationCancelledException {
      return;
    } catch (error) {
      if (cancelToken?.isCancelled == true) return;
      _lastError = 'каталог списков недоступен: $error';
      notifyListeners();
    }
  }

  /// Скачивает список правил.
  Future<void> downloadList(
    String id, {
    CancellationToken? cancelToken,
  }) async {
    _lastError = '';
    notifyListeners();
    final String result;
    try {
      result = await lists.download(id, cancelToken: cancelToken);
    } on OperationCancelledException {
      return;
    }
    if (cancelToken?.isCancelled == true) return;
    if (result.startsWith('/') || result.contains(RegExp(r'^[A-Z]:'))) {
      final size = await lists.sizeOf(id);
      final sets = _settings.ruleSets.map((set) {
        if (set.id != id) return set;
        return set.copyWith(
          path: result,
          sizeBytes: size,
          updatedAt: DateTime.now().millisecondsSinceEpoch,
        );
      }).toList();
      await _update(_settings.copyWith(ruleSets: sets));
    } else {
      _lastError = result;
      notifyListeners();
    }
  }

  /// Отменяет текущее обновление каталога и списков правил (.trs).
  void cancelResourcesUpdate() {
    final token = _resourcesCancelToken;
    if (token != null && !token.isCancelled) {
      token.cancel();
      notifyListeners();
    }
  }

  /// Обновляет каталог и все активные/скачанные списки правил (.trs) с прогрессом и отменой.
  Future<int> refreshAllResources() async {
    if (_updatingResources) return 0;
    final token = CancellationToken();
    _resourcesCancelToken = token;
    _updatingResources = true;
    _resourcesUpdateDone = 0;
    _resourcesUpdateTotal = 0;
    _resourcesUpdateLabel = 'Каталог';
    _lastError = '';
    notifyListeners();

    final updatedIds = <String>{};
    try {
      await refreshLists(cancelToken: token);
      if (token.isCancelled) return 0;

      final targetSet = <String>{};
      for (final s in _settings.ruleSets) {
        final f = File(lists.pathFor(s.id));
        if (s.enabled || f.existsSync()) {
          targetSet.add(s.id);
        }
      }
      if (targetSet.isEmpty) {
        targetSet.addAll(_collectRequiredListIds());
      }
      final targets = targetSet.toList(growable: false);
      _resourcesUpdateTotal = targets.length;
      notifyListeners();

      for (final id in targets) {
        if (token.isCancelled) break;
        final title = _settings.ruleSets
                .where((s) => s.id == id)
                .firstOrNull
                ?.title ??
            id;
        _resourcesUpdateLabel = title.isNotEmpty ? title : id;
        notifyListeners();
        final prevUpdatedAt = _settings.ruleSets
                .where((s) => s.id == id)
                .firstOrNull
                ?.updatedAt ??
            0;
        await downloadList(id, cancelToken: token);
        if (token.isCancelled) break;
        final nextUpdatedAt = _settings.ruleSets
                .where((s) => s.id == id)
                .firstOrNull
                ?.updatedAt ??
            0;
        if (nextUpdatedAt != prevUpdatedAt) {
          updatedIds.add(id);
        }
        _resourcesUpdateDone++;
        notifyListeners();
      }
      if (!token.isCancelled && updatedIds.isNotEmpty) {
        _scheduleOrRunListRestart(updatedIds);
      }
    } on OperationCancelledException {
      return updatedIds.length;
    } finally {
      _updatingResources = false;
      if (identical(_resourcesCancelToken, token)) {
        _resourcesCancelToken = null;
      }
      _resourcesUpdateLabel = '';
      notifyListeners();
    }
    return updatedIds.length;
  }

  /// Приватный каталог: кэш подписок. Заполняется при загрузке.
  String filesDirPath = '';

  /// Собирает конфигурацию для текущих настроек.
  ///
  /// Возвращает null только когда нет ни профиля, ни подписок, ни режима DPI.
  RuntimeConfig? buildConfig() {
    final profile = selectedProfile;
    final hasProfile = profile != null && profile.server.isNotEmpty;
    final activeSubs = _settings.visibleSubscriptions;
    final hasSubs = activeSubs.any((sub) => sub.enabled);
    final hasDesync = _settings.routingMode == RoutingMode.desync ||
        _settings.desync.enabled ||
        _settings.serviceRoutes.values.contains('desync') ||
        _settings.appRoutes.values.contains('desync') ||
        _settings.customRules.any((r) => r.enabled && r.action == 'desync') ||
        _settings.routingSections.any((s) => s.enabled && s.target == 'desync');
    if (!hasProfile && !hasSubs && !hasDesync) return null;
    return RuntimeConfig(
      profile: profile ?? const Profile(id: '', name: '', type: 'direct', server: '', port: 0),
      routingMode: _settings.routingMode,
      dns: _settings.dns,
      ruleSets: _settings.ruleSets,
      logLevel: _settings.logLevel == 'warn' ? 'info' : _settings.logLevel,
      mtu: _settings.mtu,
      desync: _settings.desync,
      subscriptions: hasProfile ? const [] : activeSubs,
      allSubscriptions: activeSubs,
      filesDir: filesDirPath,
      appRoutes: _settings.appRoutes,
      serviceRoutes: _settings.serviceRoutes,
      customRules: _settings.customRules,
      allowLan: _settings.allowLan,
      proxyOnly: _settings.proxyOnly || _useRootDataplane,
      enableLocalDns: _useRootDataplane && _settings.rootDnsHijack,
      detourProfile: _settings.detourProfile,
      extraProfiles: _settings.visibleProfiles,
      proxyTlsFragment: _settings.proxyTlsFragment,
      balancer: _settings.balancer,
      activeNetworkType: _lastNetType,
      trustedWifiSsids: _settings.trustedWifiSsids,
      trustedWifiBssids: _settings.trustedWifiBssids,
      trustedWifiDirectRule: _settings.trustedWifiDirectRule,
      directOnExpensive: _settings.directOnExpensive,
      directOnConstrained: _settings.directOnConstrained,
      customBalancers: _settings.customBalancers,
      routingSections: _settings.routingSections,
    );
  }

  bool _isValidSelectableProfileId(String id) {
    if (id.isEmpty) return false;
    if (id == 'auto:all') return _settings.visibleProfiles.isNotEmpty;
    if (id.startsWith('bal:')) {
      final balId = id.substring(4);
      return _settings.customBalancers.any((b) => b.id == balId && b.enabled);
    }
    if (id.startsWith('auto:')) {
      final subId = id.substring(5);
      return _settings.visibleSubscriptions.any((s) => s.id == subId);
    }
    return _settings.visibleProfiles.any((p) => p.id == id);
  }

  /// Поднимает или опускает туннель.
  Future<void> toggleTunnel({
    bool fromFallback = false,
    bool forceStart = true,
  }) async {
    if (_tunnel.status.isBusy) return;

    if (_tunnel.status.isActive || _tunnel.isPausedByWifi) {
      _tunnelStartEpoch++;
      _lastConnectedAt = null;
      _consecutiveWatchdogFails = 0;
      _activeConfigTrsIds = const {};
      _clearPendingListRestart();
      _tunnel = _tunnel.copyWith(
        status: VpnStatus.disconnecting,
        pausedWifiSsid: '',
      );
      notifyListeners();
      await bridge.stop();
      _upSpeed = 0;
      _downSpeed = 0;
      _prevTrafficAt = null;
      _urlTestPing = null;
      _exitIp = '';
      _exitCountry = '';
      _exitCity = '';
      _exitFlag = '';
      _exitIsp = '';
      _activeBalancerWinner = null;
      _nodeTelemetry.clear();
      _latencyHistory.clear();
      _lastTunnelNetType = '';
      _tunnel = _tunnel.copyWith(
        status: VpnStatus.disconnected,
        pausedWifiSsid: '',
        clearStartedAt: true,
      );
      notifyListeners();
      return;
    }

    if (!fromFallback) {
      _forceVpnFallbackThisSession = false;
    }

    if (_useRootDataplane) {
      final probe = await probeRoot();
      if (!probe.rootAvailable) {
        if (_settings.rootFallbackToVpn) {
          _forceVpnFallbackThisSession = true;
          notifyListeners();
        } else {
          final reason = probe.reason.isNotEmpty
              ? probe.reason
              : 'root-доступ не предоставлен';
          _lastError = reason;
          _tunnel = _tunnel.copyWith(status: VpnStatus.failed, error: reason);
          notifyListeners();
          return;
        }
      }
    }

    _activeBalancerWinner = null;
    _nodeTelemetry.clear();
    await _checkNetworkDesyncProfile(forceCheck: true);
    final config = buildConfig();
    if (config == null) {
      _lastError = 'нет профиля или подписки';
      notifyListeners();
      return;
    }

    _tunnelStartEpoch++;
    _lastConnectedAt = null;
    _consecutiveWatchdogFails = 0;
    _clearPendingListRestart();
    _lastTunnelNetType = _lastNetType;
    final currentServer = _settings.routingMode == RoutingMode.desync
        ? 'Режим Десинхронизации (Desync)'
        : (selectedProfile?.name ?? (config.profile.name.isNotEmpty ? config.profile.name : ''));
    _tunnel = _tunnel.copyWith(
      status: VpnStatus.connecting,
      error: '',
      serverName: currentServer,
    );
    notifyListeners();

    await detectUpstreamFakeIp();
    unawaited(syncUidPackagesToCore());
    unawaited(_pushLiveNetworkStateToCore(force: true));

    final encodedConfig = config.encode(
      suppressFakeIp: _upstreamFakeIpDetected,
      adBlockEnabled: _settings.adBlockEnabled,
    );
    _activeConfigTrsIds = _extractLocalTrsTags(encodedConfig);

    final error = await bridge.start(
      encodedConfig,
      allowedApps: _allowedApps,
      disallowedApps: _disallowedApps,
      serverName: currentServer,
      mtu: config.effectiveTunMtu,
      proxyOnly: _settings.proxyOnly,
      tunnelMode: effectiveTunnelMode,
      bypassLan: _settings.bypassLan,
      rootDnsHijack: _settings.rootDnsHijack,
      rootUdpProxy: _settings.rootUdpProxy,
      rootFallback: _settings.rootFallbackToVpn,
      forceStart: forceStart,
    );
    if (error != null) {
      _activeConfigTrsIds = const {};
      _lastConnectedAt = null;
      _tunnelStartEpoch++;
      _clearPendingListRestart();
      _tunnel = _tunnel.copyWith(
        status: VpnStatus.failed,
        error: error,
        serverName: currentServer,
      );
      _lastError = error;
      notifyListeners();
      return;
    }

    // Дальше состояние придёт от нативного слоя: ядро сообщает "connected"
    // только когда оно действительно поднялось. Пока этого не случилось,
    // интерфейс остаётся в состоянии подключения.
    _tunnel = _tunnel.copyWith(serverName: currentServer.isNotEmpty ? currentServer : config.profile.name);
    notifyListeners();
    unawaited(ensureRequiredListsDownloaded());
  }

  /// Состояние от нативного слоя: оно авторитетнее локального.
  void _applyNativeState(TunnelState state) {
    final server = _settings.routingMode == RoutingMode.desync
        ? 'Режим Десинхронизации (Desync)'
        : (selectedProfile?.name ?? '');
    if (state.status == VpnStatus.connected) {
      final isNewConnection = _tunnel.status != VpnStatus.connected;
      if (isNewConnection || _lastConnectedAt == null) {
        _lastConnectedAt = _now();
        _consecutiveWatchdogFails = 0;
      }
      if (_lastTunnelNetType.isEmpty && _lastNetType.isNotEmpty) {
        _lastTunnelNetType = _lastNetType;
      }
      _tunnel = state.copyWith(
        serverName: server,
        startedAt: _tunnel.startedAt ?? _now(),
      );
      unawaited(_pollTrafficOnce());
      if (_trafficTimer != null) {
        unawaited(_connectTrafficWs());
      }
      unawaited(refreshClashConfigs());
      unawaited(_pushLiveNetworkStateToCore(force: true));
      unawaited(syncUidPackagesToCore());
      unawaited(refreshExitGeo());
      _maybeTriggerDeferredListRestart();
    } else {
      if (!state.status.isActive && !state.status.isBusy) {
        _closeTrafficWs();
        if (_activeRestartFuture == null) {
          _lastConnectedAt = null;
          _consecutiveWatchdogFails = 0;
          _activeConfigTrsIds = const {};
          _clearPendingListRestart();
          _tunnelStartEpoch++;
          _lastTunnelNetType = '';
        }
        _exitIp = '';
        _exitCountry = '';
        _exitCity = '';
        _exitFlag = '';
        _exitIsp = '';
        _urlTestPing = null;
        _activeBalancerWinner = null;
        _nodeTelemetry.clear();
        _clashMode = switch (_settings.routingMode) {
          RoutingMode.global => 'global',
          RoutingMode.bypass => 'direct',
          RoutingMode.rules || RoutingMode.desync => 'rule',
        };
      } else if (!state.status.isActive) {
        _closeTrafficWs();
      }
      _tunnel = _withServer(state);
    }
    notifyListeners();
  }

  /// Дописывает имя выбранного сервера к состоянию.
  TunnelState _withServer(TunnelState state) => state.copyWith(
        serverName: _settings.routingMode == RoutingMode.desync
            ? 'Режим Десинхронизации (Desync)'
            : (selectedProfile?.name ?? ''),
      );

  /// Приложения, которым разрешено ходить в туннель.
  ///
  /// В режиме «все» список пуст: в туннель идёт весь трафик. В режиме
  /// «только выбранные» — отмеченные пакеты. В режиме «кроме выбранных» —
  /// наоборот, отмеченные пакеты идут мимо туннеля.
  List<String> get _allowedApps {
    if (_settings.appsMode == AppsMode.allow) {
      final set = <String>{..._settings.appPackages};
      for (final entry in _settings.appRoutes.entries) {
        if (entry.key.isEmpty || entry.value.isEmpty) continue;
        if (entry.value == 'direct') {
          set.remove(entry.key);
        } else {
          set.add(entry.key);
        }
      }
      return set.toList(growable: false);
    }
    return const [];
  }

  /// Приложения, исключённые из туннеля.
  ///
  /// Включает как список `AppsMode.deny`, так и приложения с точечным правилом
  /// `direct` из `appRoutes` и пакеты сервисов с маршрутом `direct`
  /// (чтобы их трафик гарантированно шёл мимо VPN даже на ядрах Android с ограничением netlink UID-lookup).
  List<String> get _disallowedApps {
    final set = <String>{};
    if (_settings.appsMode == AppsMode.deny) {
      set.addAll(_settings.appPackages);
    }
    if (_settings.appsMode != AppsMode.allow) {
      for (final entry in _settings.appRoutes.entries) {
        if (entry.value == 'direct' && entry.key.isNotEmpty) {
          set.add(entry.key);
        }
      }
      for (final service in BuiltInService.catalog) {
        final action = _settings.serviceRoutes[service.id];
        if (action == 'direct' && service.packages.isNotEmpty) {
          for (final pkg in service.packages) {
            if (pkg.isNotEmpty && (_settings.appRoutes[pkg] ?? '').isEmpty) {
              set.add(pkg);
            }
          }
        }
      }
    }
    return set.toList(growable: false);
  }

  /// Проверяет конфигурацию движком, не запуская туннель.
  Future<String?> checkConfig() async {
    final config = buildConfig();
    if (config == null) return 'не выбран профиль';
    final result = await bridge.check(config.encode());
    return result.ok ? null : result.error;
  }

  /// Прогоняет проверку DNS-резолверов.
  Future<void> runDnsBenchmark() async {
    if (_dnsBenchmarkRunning) return;
    _dnsBenchmarkRunning = true;
    _dnsResults.clear();
    notifyListeners();

    try {
      final benchmark = DnsBenchmark();
      await benchmark.run(
        onResult: (result) {
          _dnsResults.add(result);
          notifyListeners();
        },
      );
    } catch (_) {
      // Сбой проверки резолверов не должен прерывать старт приложения.
    } finally {
      _dnsBenchmarkRunning = false;
      notifyListeners();
    }
  }

  /// Применяет лучшие найденные резолверы.
  ///
  /// Результат помечается временем проверки: когда он устареет, приложение
  /// предложит проверить резолверы заново.
  Future<void> applyDnsRecommendation() async {
    if (_dnsResults.isEmpty) return;
    final recommendation = DnsRecommendation.from(_dnsResults);
    await setDns(
      _settings.dns.copyWith(
        autoSelect: true,
        servers: recommendation.servers,
        bootstrap: recommendation.bootstrap,
        checkedAt: DateTime.now().millisecondsSinceEpoch,
      ),
    );
  }

  /// Нужно ли заново проверять резолверы.
  bool get needsDnsCheck => _settings.dns.isStale(DateTime.now());

  /// Время последней проверки резолверов.
  DateTime? get dnsCheckedAt {
    final at = _settings.dns.checkedAt;
    return at == 0 ? null : DateTime.fromMillisecondsSinceEpoch(at);
  }

  /// Статистика трафика: null, пока ядро не запущено.
  TrafficStats? get traffic => _traffic;

  Future<void> _pollTrafficOnce() async {
    if (_pollingTrafficInFlight) return;
    _pollingTrafficInFlight = true;
    final pollGen = _trafficPollGeneration;
    try {
      final next = await bridge.stats();
      if (pollGen != _trafficPollGeneration) return;
      final now = DateTime.now();
      if (next != null) {
        final wsLive = _trafficWs != null;
        if (!wsLive) {
          final dtMs = _prevTrafficAt == null
              ? 2000
              : now.difference(_prevTrafficAt!).inMilliseconds.clamp(250, 10000);
          final du = next.up - _prevUp;
          final dd = next.down - _prevDown;
          _upSpeed = du > 0 ? (du * 1000 ~/ dtMs) : 0;
          _downSpeed = dd > 0 ? (dd * 1000 ~/ dtMs) : 0;
          if (_downHistory.length >= 24) _downHistory.removeAt(0);
          _downHistory.add(_downSpeed);
          if (_upHistory.length >= 24) _upHistory.removeAt(0);
          _upHistory.add(_upSpeed);
        }
        _prevUp = next.up;
        _prevDown = next.down;
        _prevTrafficAt = now;
      } else {
        _upSpeed = 0;
        _downSpeed = 0;
        _prevUp = 0;
        _prevDown = 0;
        _prevTrafficAt = null;
      }
      _traffic = next;
      final prevWinnerId = _activeBalancerWinner?.id;
      final changedWinner = _syncBalancerTelemetry(next?.balancer);
      var changedMulti = false;
      if (_settings.balancer.multiServiceEnabled) {
        if (_tunnel.status.isActive &&
            (_settings.selectedProfileId.startsWith('auto:') ||
                _settings.selectedProfileId.startsWith('bal:') ||
                selectedProfile?.type == 'urltest')) {
          changedMulti = await _syncMultiServiceFromClashApi();
        } else {
          changedMulti = _refreshMultiServicePreview();
        }
      }
      _pollTickCount++;

      // Автоматическое переключение профиля/списка серверов и рецепта Desync при смене Wi-Fi <-> Мобильная сеть
      if (_settings.perNetworkDesync ||
          _settings.wifiProfileId.isNotEmpty ||
          _settings.cellularProfileId.isNotEmpty ||
          _hasNetworkScopedNodes) {
        unawaited(_checkNetworkDesyncProfile());
      }

      // Опрос текущего Wi-Fi, метаданных физической сети и состояния «Домашний интернет»
      unawaited(refreshWifiInfo());

      // Периодическая проверка расписания автообновления подписок (раз в минуту при 10-с тике)
      if (_pollTickCount % 6 == 0) {
        unawaited(_checkScheduledSubAutoUpdate());
      }

      // Watchdog / Smart Failover: проверка отклика при застое трафика (раз в 20 с)
      if (_tunnel.status.isActive &&
          _settings.routingMode != RoutingMode.desync &&
          _downSpeed == 0 &&
          _upSpeed < 2048 &&
          _pollTickCount % 2 == 0) {
        unawaited(_runFailoverCheck());
      }

      trafficRevision.value++;
      if (changedWinner ||
          changedMulti ||
          _activeBalancerWinner?.id != prevWinnerId) {
        notifyListeners();
      }
    } finally {
      _pollingTrafficInFlight = false;
    }
  }

  bool _syncBalancerTelemetry(BalancerRuntimeStatus? bal) {
    final prevWinnerId = _activeBalancerWinner?.id;
    final sel = selectedProfile;
    if (bal == null || sel == null || (!sel.id.startsWith('auto:') && sel.type != 'urltest')) {
      final hadWinner = _activeBalancerWinner != null;
      _activeBalancerWinner = null;
      _nodeTelemetry.clear();
      return hadWinner;
    }
    final candidates = RuntimeConfig.resolveAutoCandidates(
      sel,
      _settings.visibleProfiles,
      activeNetworkType: _lastNetType,
      subscriptions: _settings.visibleSubscriptions,
      balancer: _settings.balancer,
    );
    _activeBalancerWinner = null;
    _nodeTelemetry.clear();
    var anyProbedAlive = false;
    for (var i = 0; i < candidates.length; i++) {
      final tel = bal.telemetry['auto-srv-$i'];
      if (tel != null && tel.rttMs > 0 && !tel.quarantined) {
        anyProbedAlive = true;
        break;
      }
    }
    for (var i = 0; i < candidates.length; i++) {
      final tag = 'auto-srv-$i';
      final cand = candidates[i];
      if (bal.now == tag) {
        _activeBalancerWinner = cand;
      }
      final tel = bal.telemetry[tag];
      if (tel != null) {
        final prevTel = _nodeTelemetry[cand.id];
        final prevPing = _pings[cand.id];
        _nodeTelemetry[cand.id] = tel;
        if (tel.rttMs > 0 && !tel.quarantined) {
          _pings[cand.id] = tel.rttMs;
          if (bal.now == tag && !_testingUrlPing && (_urlTestPing == null || _urlTestPing! <= 0)) {
            _urlTestPing = tel.rttMs;
          }
        } else if (anyProbedAlive && (tel.quarantined || tel.lossPenaltyMs > 0)) {
          _pings[cand.id] = -1;
        }
        if (prevPing != _pings[cand.id] ||
            prevTel?.ewmaRttMs != tel.ewmaRttMs ||
            prevTel?.quarantined != tel.quarantined) {
          _bumpServerRevision(cand.id);
        }
      }
    }
    if (sel.isSubscriptionBalancer) {
      var bestMs = _activeBalancerWinner != null ? (_pings[_activeBalancerWinner!.id] ?? -1) : -1;
      if (bestMs <= 0) {
        for (final cand in candidates) {
          final p = _pings[cand.id] ?? -1;
          if (p > 0 && (bestMs <= 0 || p < bestMs)) {
            bestMs = p;
          }
        }
      }
      if (bestMs > 0) {
        final prevGroupPing = _pings[sel.id];
        _pings[sel.id] = bestMs;
        if (prevGroupPing != bestMs) {
          _bumpServerRevision(sel.id);
        }
      }
    }
    return _activeBalancerWinner?.id != prevWinnerId;
  }

  /// Возвращает текущий пул кандидатов для активного балансировщика (или глобального пула).
  List<Profile> currentBalancerCandidates() {
    final sel = selectedProfile;
    final target = (sel != null && (sel.id.startsWith('auto:') || sel.type == 'urltest'))
        ? sel
        : const Profile(
            id: 'auto:all',
            name: 'Автовыбор',
            type: 'urltest',
            server: 'auto',
            port: 0,
          );
    return RuntimeConfig.resolveAutoCandidates(
      target,
      _settings.visibleProfiles,
      activeNetworkType: _lastNetType,
      subscriptions: _settings.visibleSubscriptions,
      balancer: _settings.balancer,
    );
  }

  bool _refreshMultiServicePreview([List<Profile>? candidates]) {
    if (!_settings.balancer.multiServiceEnabled) {
      if (_serviceBalancerStatus.isEmpty) return false;
      _serviceBalancerStatus.clear();
      return true;
    }
    final cands = candidates ?? currentBalancerCandidates();
    var changed = false;

    for (final svcId in _settings.balancer.multiServices) {
      final rawRoute = svcId == 'https' ? null : _settings.serviceRoutes[svcId];
      if (rawRoute != null && rawRoute.startsWith('profile:')) {
        final profId = rawRoute.substring('profile:'.length);
        final pinned = _settings.visibleProfiles.where((p) => p.id == profId).firstOrNull;
        final lat = _serviceServerPings[svcId]?[profId] ?? _pings[profId] ?? -1;
        final prev = _serviceBalancerStatus[svcId];
        if (prev?.profile?.id != pinned?.id ||
            prev?.latencyMs != lat ||
            prev?.isPinned != true ||
            prev?.probing != _probingMultiServices) {
          _serviceBalancerStatus[svcId] = ServiceBalancerStatus(
            serviceId: svcId,
            profile: pinned,
            latencyMs: lat,
            isPinned: true,
            probing: _probingMultiServices,
          );
          changed = true;
        }
        continue;
      }

      Profile? best;
      var bestPing = -1;
      final svcMap = _serviceServerPings[svcId];
      if (svcMap != null && svcMap.isNotEmpty) {
        for (final cand in cands) {
          final p = svcMap[cand.id] ?? -1;
          if (p > 0 && (bestPing < 0 || p < bestPing)) {
            bestPing = p;
            best = cand;
          }
        }
      }
      if (best == null) {
        if (svcId == 'https' && _activeBalancerWinner != null) {
          best = _activeBalancerWinner;
          bestPing = _pings[best!.id] ?? _urlTestPing ?? -1;
        } else {
          for (final cand in cands) {
            final p = _pings[cand.id] ?? -1;
            if (p > 0 && (bestPing < 0 || p < bestPing)) {
              bestPing = p;
              best = cand;
            }
          }
          if (best == null && _activeBalancerWinner != null) {
            best = _activeBalancerWinner;
            bestPing = _pings[best!.id] ?? -1;
          }
        }
      }

      final prev = _serviceBalancerStatus[svcId];
      if (prev?.profile?.id != best?.id ||
          prev?.latencyMs != bestPing ||
          prev?.isPinned != false ||
          prev?.probing != _probingMultiServices) {
        _serviceBalancerStatus[svcId] = ServiceBalancerStatus(
          serviceId: svcId,
          profile: best,
          latencyMs: bestPing,
          isPinned: false,
          probing: _probingMultiServices,
        );
        changed = true;
      }
    }
    return changed;
  }

  Future<bool> _syncMultiServiceFromClashApi() async {
    final candidates = currentBalancerCandidates();
    if (candidates.isEmpty) return _refreshMultiServicePreview(candidates);

    final client = HttpClient()
      ..connectionTimeout = const Duration(milliseconds: 1000)
      ..idleTimeout = const Duration(milliseconds: 1000);
    try {
      final req = await client
          .getUrl(Uri.parse('http://127.0.0.1:19090/proxies'))
          .timeout(const Duration(milliseconds: 1200));
      final resp = await req.close().timeout(const Duration(milliseconds: 1200));
      if (resp.statusCode != 200) {
        await resp.drain<void>();
        return _refreshMultiServicePreview(candidates);
      }
      final body = await resp.transform(utf8.decoder).join().timeout(
            const Duration(milliseconds: 1200),
          );
      final decoded = jsonDecode(body);
      if (decoded is! Map || decoded['proxies'] is! Map) {
        return _refreshMultiServicePreview(candidates);
      }
      final proxies = decoded['proxies'] as Map;
      var changed = false;

      for (final svcId in _settings.balancer.multiServices) {
        final groupTag = svcId == 'https' ? 'proxy' : 'urltest-svc-$svcId';
        final groupObj = proxies[groupTag];
        final svcMap = _serviceServerPings.putIfAbsent(svcId, () => <String, int>{});
        Profile? groupWinner;
        var groupWinnerRtt = -1;

        if (groupObj is Map) {
          final nowTag = (groupObj['now'] as String?) ?? '';
          final rawTel = groupObj['telemetry'];
          if (rawTel is Map) {
            for (var i = 0; i < candidates.length; i++) {
              final mTag = 'auto-srv-$i';
              final cand = candidates[i];
              final t = rawTel[mTag];
              if (t is Map) {
                final rtt = (t['rtt_ms'] as num?)?.toInt() ?? 0;
                final quarantined = t['quarantined'] == true;
                if (rtt > 0 && !quarantined) {
                  svcMap[cand.id] = rtt;
                  if ((_pings[cand.id] ?? -1) <= 0) {
                    _pings[cand.id] = rtt;
                    _bumpServerRevision(cand.id);
                  }
                }
              }
              if (nowTag == mTag) {
                groupWinner = cand;
                groupWinnerRtt = svcMap[cand.id] ?? _pings[cand.id] ?? -1;
              }
            }
          }
        }

        final rawRoute = svcId == 'https' ? null : _settings.serviceRoutes[svcId];
        if (rawRoute != null && rawRoute.startsWith('profile:')) {
          final profId = rawRoute.substring('profile:'.length);
          final pinned = _settings.visibleProfiles.where((p) => p.id == profId).firstOrNull;
          final lat = svcMap[profId] ?? _pings[profId] ?? -1;
          final prev = _serviceBalancerStatus[svcId];
          if (prev?.profile?.id != pinned?.id ||
              prev?.latencyMs != lat ||
              prev?.isPinned != true ||
              prev?.probing != _probingMultiServices) {
            _serviceBalancerStatus[svcId] = ServiceBalancerStatus(
              serviceId: svcId,
              profile: pinned,
              latencyMs: lat,
              isPinned: true,
              probing: _probingMultiServices,
            );
            changed = true;
          }
          continue;
        }

        if (groupWinner == null) {
          for (final cand in candidates) {
            final p = svcMap[cand.id] ?? _pings[cand.id] ?? -1;
            if (p > 0 && (groupWinnerRtt < 0 || p < groupWinnerRtt)) {
              groupWinnerRtt = p;
              groupWinner = cand;
            }
          }
        }

        final prev = _serviceBalancerStatus[svcId];
        if (prev?.profile?.id != groupWinner?.id ||
            prev?.latencyMs != groupWinnerRtt ||
            prev?.isPinned != false ||
            prev?.probing != _probingMultiServices) {
          _serviceBalancerStatus[svcId] = ServiceBalancerStatus(
            serviceId: svcId,
            profile: groupWinner,
            latencyMs: groupWinnerRtt,
            isPinned: false,
            probing: _probingMultiServices,
          );
          changed = true;
        }
      }
      return changed;
    } catch (_) {
      return _refreshMultiServicePreview(candidates);
    } finally {
      client.close(force: true);
    }
  }

  /// Запускает мульти-URL проверку доступности и задержки выбранных сервисов
  /// (`youtube`, `telegram`, `discord`, `instagram`, `openai`, `https`) по пулу серверов балансировщика.
  Future<void> runMultiServiceUrlTest({String? onlyServiceId}) async {
    if (_probingMultiServices) return;
    _probingMultiServices = true;
    _refreshMultiServicePreview();
    notifyListeners();

    try {
      final isAutoActive = _tunnel.status.isActive &&
          _settings.balancer.multiServiceEnabled &&
          (_settings.selectedProfileId.startsWith('auto:') ||
              _settings.selectedProfileId.startsWith('bal:') ||
              selectedProfile?.type == 'urltest');
      if (isAutoActive) {
        final client = HttpClient()
          ..connectionTimeout = const Duration(seconds: 2)
          ..idleTimeout = const Duration(seconds: 6);
        try {
          final req = await client
              .postUrl(Uri.parse('http://127.0.0.1:19090/tachyon/failover'))
              .timeout(const Duration(seconds: 3));
          req.headers.set('Content-Type', 'application/json');
          final payload = <String, dynamic>{
            'probe': true,
            if (onlyServiceId != null && onlyServiceId.isNotEmpty)
              'group': onlyServiceId == 'https'
                  ? 'proxy'
                  : 'urltest-svc-$onlyServiceId',
          };
          req.add(utf8.encode(jsonEncode(payload)));
          final resp = await req.close().timeout(const Duration(seconds: 8));
          await resp.drain<void>();
        } catch (_) {
          // Откат к обычному опросу, если локальный контроллер ещё поднимается
        } finally {
          client.close(force: true);
        }
        await _syncMultiServiceFromClashApi();
      } else {
        final subId = _settings.selectedProfileId.startsWith('auto:')
            ? _settings.selectedProfileId.substring('auto:'.length)
            : 'all';
        await pingAllProfiles(subscriptionId: subId == 'all' ? null : subId);
        _refreshMultiServicePreview();
      }
    } finally {
      _probingMultiServices = false;
      _refreshMultiServicePreview();
      notifyListeners();
    }
  }

  /// Включает или выключает мульти-сервисный URL-тест балансировщика.
  Future<void> setMultiServiceBalancerEnabled(bool enabled) async {
    final nextBal = _settings.balancer.copyWith(multiServiceEnabled: enabled);
    await setBalancer(nextBal);
    if (enabled) {
      unawaited(ensureRequiredListsDownloaded());
      _refreshMultiServicePreview();
      notifyListeners();
      unawaited(runMultiServiceUrlTest());
    } else {
      _serviceBalancerStatus.clear();
      notifyListeners();
    }
  }

  /// Переключает участие сервиса (`youtube`, `telegram`, `discord`, `instagram`, `openai`, `https`)
  /// в мульти-URL балансировщике.
  Future<void> toggleMultiBalancerService(String serviceId) async {
    final current = [..._settings.balancer.multiServices];
    if (current.contains(serviceId)) {
      if (current.length <= 1) return;
      current.remove(serviceId);
      _serviceBalancerStatus.remove(serviceId);
    } else {
      current.add(serviceId);
    }
    await setBalancer(_settings.balancer.copyWith(multiServices: current));
    if (_settings.balancer.multiServiceEnabled) {
      unawaited(ensureRequiredListsDownloaded());
      _refreshMultiServicePreview();
      notifyListeners();
    }
  }

  /// Закрепляет за сервисом конкретный сервер (`profileId`) или возвращает автовыбор балансировщика (`null`).
  Future<void> pinServerForMultiService(String serviceId, String? profileId) async {
    if (serviceId == 'https') {
      if (profileId != null && profileId.isNotEmpty) {
        await selectProfile(profileId);
      } else if (!_settings.selectedProfileId.startsWith('auto:')) {
        await selectProfile('auto:all');
      }
      _refreshMultiServicePreview();
      notifyListeners();
      return;
    }
    final action = (profileId == null || profileId.isEmpty)
        ? 'proxy'
        : 'profile:$profileId';
    await setServiceRoute(serviceId, action);
    _refreshMultiServicePreview();
    notifyListeners();
  }

  /// Выбирает целевой сервер или список серверов для указанной сети (`'wifi'` или `'cellular'`).
  /// Учитывает как явные `wifiProfileId` / `cellularProfileId`, так и разметку `networkScope`
  /// у отдельных серверов и подписок.
  String _resolveAutoSwitchTargetForNetwork(String net) {
    final explicitId =
        net == 'wifi' ? _settings.wifiProfileId : _settings.cellularProfileId;
    if (_isValidSelectableProfileId(explicitId)) {
      return explicitId;
    }

    final currentId = _settings.selectedProfileId;
    if (currentId == 'auto:all') return '';

    String effectiveScopeOf(Profile p) {
      if (p.networkScope == 'wifi' || p.networkScope == 'cellular') {
        return p.networkScope;
      }
      if (p.subscriptionId.isNotEmpty) {
        final sub = _settings.subscriptions
            .where((s) => s.id == p.subscriptionId)
            .firstOrNull;
        if (sub != null &&
            (sub.networkScope == 'wifi' || sub.networkScope == 'cellular')) {
          return sub.networkScope;
        }
      }
      return 'all';
    }

    // 1. Если выбран авто-пул конкретной подписки (auto:<subId>)
    if (currentId.startsWith('auto:')) {
      final curSubId = currentId.substring(5);
      final curSub = _settings.visibleSubscriptions
          .where((s) => s.id == curSubId)
          .firstOrNull;
      if (curSub != null && curSub.networkScope == net) {
        return '';
      }
      final scopedSub = _settings.visibleSubscriptions
          .where((s) => s.enabled && s.networkScope == net)
          .firstOrNull;
      if (scopedSub != null) {
        return 'auto:${scopedSub.id}';
      }
      if (curSub != null &&
          curSub.networkScope != 'all' &&
          curSub.networkScope != net) {
        final fallbackSub = _settings.visibleSubscriptions
            .where((s) => s.enabled && s.networkScope == 'all')
            .firstOrNull;
        return fallbackSub != null ? 'auto:${fallbackSub.id}' : 'auto:all';
      }
      return '';
    }

    // 2. Если выбран конкретный сервер
    final curProfile =
        _settings.visibleProfiles.where((p) => p.id == currentId).firstOrNull;
    final curDirectScope = curProfile?.networkScope ?? 'all';
    final curEffScope =
        curProfile != null ? effectiveScopeOf(curProfile) : 'all';

    // Если есть серверы, явно помеченные для текущей сети (p.networkScope == net)
    final directMatches = sortProfiles(
      _settings.visibleProfiles
          .where((p) => p.networkScope == net && isProfileAllowedByFilters(p))
          .toList(growable: false),
    );
    if (directMatches.isNotEmpty) {
      if (curDirectScope == net) return '';
      return directMatches.first.id;
    }

    // Если есть подписка, помеченная для текущей сети (s.networkScope == net)
    final scopedSub = _settings.visibleSubscriptions
        .where((s) => s.enabled && s.networkScope == net)
        .firstOrNull;
    if (scopedSub != null) {
      if (curEffScope == net) return '';
      final subServers = sortProfiles(
        _settings.visibleProfiles
            .where((p) =>
                p.subscriptionId == scopedSub.id &&
                effectiveScopeOf(p) == net &&
                isProfileAllowedByFilters(p))
            .toList(growable: false),
      );
      if (subServers.isNotEmpty) {
        return subServers.first.id;
      }
      return 'auto:${scopedSub.id}';
    }

    // 3. Если текущий выбранный сервер привязан к другой сети (например, только Wi-Fi, а сейчас LTE)
    if (curEffScope != 'all' && curEffScope != net) {
      final allowedFallbacks = sortProfiles(
        _settings.visibleProfiles
            .where((p) {
              final sc = effectiveScopeOf(p);
              return (sc == 'all' || sc == net) && isProfileAllowedByFilters(p);
            })
            .toList(growable: false),
      );
      if (allowedFallbacks.isNotEmpty) {
        return allowedFallbacks.first.id;
      }
    }

    return '';
  }

  Future<void> _checkNetworkDesyncProfile({bool forceCheck = false}) async {
    try {
      var net = await bridge.networkType();
      if (net == 'ethernet') net = 'wifi';
      if (net != 'wifi' && net != 'cellular') return;
      final netChanged = net != _lastNetType;
      if (!forceCheck && !netChanged) return;
      _lastNetType = net;

      if (_settings.perNetworkDesync) {
        final targetPreset = net == 'wifi'
            ? _settings.desync.wifiPreset
            : _settings.desync.cellularPreset;
        if (targetPreset.isNotEmpty && targetPreset != _settings.desync.preset) {
          await setDesync(_settings.desync.copyWith(preset: targetPreset));
        }
      }

      final targetProfileId = _resolveAutoSwitchTargetForNetwork(net);
      if (_isValidSelectableProfileId(targetProfileId) &&
          targetProfileId != _settings.selectedProfileId) {
        await selectProfile(targetProfileId);
        return;
      }

      final tunnelNetMismatch =
          _lastTunnelNetType.isNotEmpty && _lastTunnelNetType != net;
      if ((netChanged || tunnelNetMismatch) &&
          _settings.selectedProfileId.startsWith('auto:') &&
          _hasNetworkScopedNodes) {
        _activeBalancerWinner = null;
        _nodeTelemetry.clear();
        if (_tunnel.status.isActive &&
            _settings.routingMode != RoutingMode.desync) {
          await _restartActiveTunnel();
          return;
        }
      }

      notifyListeners();
    } catch (_) {}
  }

  bool _reconnectingFailover = false;

  Future<void> _runFailoverCheck({bool immediate = false}) async {
    if (_testingUrlPing || _pingingAll || _reconnectingFailover) return;
    if (!_tunnel.status.isActive || _settings.routingMode == RoutingMode.desync) return;

    final connectedAt = _lastConnectedAt;
    if (connectedAt == null ||
        _now().difference(connectedAt) < failoverGracePeriod) {
      _consecutiveWatchdogFails = 0;
      return;
    }

    final ms = await testUrlPing();
    if (ms >= 0) {
      _consecutiveWatchdogFails = 0;
      return;
    }

    _consecutiveWatchdogFails++;
    if (immediate && _consecutiveWatchdogFails < 2) {
      await Future<void>.delayed(const Duration(milliseconds: 500));
      if (!_tunnel.status.isActive ||
          _settings.routingMode == RoutingMode.desync ||
          _reconnectingFailover) {
        return;
      }
      final confirmMs = await testUrlPing();
      if (confirmMs >= 0) {
        _consecutiveWatchdogFails = 0;
        return;
      }
      _consecutiveWatchdogFails++;
    }
    if (_consecutiveWatchdogFails < 2) {
      return;
    }
    _consecutiveWatchdogFails = 0;
    _reconnectingFailover = true;
    try {
      // 1. Режим балансировщика (`auto:`): если туннель потерял связность (например, после перезагрузки роутера),
      //    пингуем кандидатов и при ответе любого узла перезапускаем сессию туннеля.
      if (_settings.selectedProfileId.startsWith('auto:')) {
        final sel = selectedProfile;
        if (sel != null) {
          final candidates = RuntimeConfig.resolveAutoCandidates(
            sel,
            _settings.visibleProfiles,
            activeNetworkType: _lastNetType,
            subscriptions: _settings.visibleSubscriptions,
            balancer: _settings.balancer,
          );
          final probeTargets = candidates.take(6).toList(growable: false);
          var anyAlive = false;
          for (final cand in probeTargets) {
            final rtt = await pingProfile(cand.id, coalesce: true);
            if (rtt >= 0) {
              anyAlive = true;
              break;
            }
          }
          if (anyAlive && _tunnel.status.isActive) {
            await _restartActiveTunnel();
          }
        }
        return;
      }

      // 2. Одиночный выбранный профиль: сначала проверяем сам текущий сервер.
      //    Если роутер/сервер уже поднялся после перезагрузки (curPing >= 0),
      //    принудительно переустанавливаем туннельную сессию на нём же.
      final current = selectedProfile;
      if (current != null && current.server.isNotEmpty) {
        _nodeTelemetry.remove(current.id);
        final curPing = await pingProfile(current.id);
        if (curPing >= 0 && _tunnel.status.isActive) {
          await _restartActiveTunnel();
          return;
        }
      }

      // 3. Если текущий сервер всё ещё недоступен и включён Smart Failover — переключаемся на лучший живой.
      if (_settings.smartFailover && _settings.visibleProfiles.length > 1) {
        await autoSelectBestServer(forceRestart: true);
      }
    } finally {
      _reconnectingFailover = false;
    }
  }

  Future<void> _onNetworkRestored() async {
    await Future<void>.delayed(const Duration(milliseconds: 500));
    await refreshWifiInfo();
    await _checkNetworkDesyncProfile(forceCheck: true);
    if (_tunnel.status.isActive) {
      await _runFailoverCheck(immediate: true);
    }
  }

  Future<void> _onNetworkChanged() async {
    await refreshWifiInfo();
    await _checkNetworkDesyncProfile(forceCheck: true);
    await Future<void>.delayed(const Duration(milliseconds: 700));
    await refreshWifiInfo();
    await _checkNetworkDesyncProfile(forceCheck: true);
  }

  /// Вызывается при возвращении приложения на передний план.
  Future<void> onAppResumed() async {
    await refreshWifiInfo();
    await _checkNetworkDesyncProfile(forceCheck: true);
  }

  Uri _clashHttpUri(String path) {
    final base = Uri.parse(clashApiBase);
    final raw = path.startsWith('/') ? path : '/$path';
    final qIdx = raw.indexOf('?');
    if (qIdx >= 0) {
      return base.replace(
        path: raw.substring(0, qIdx),
        query: raw.substring(qIdx + 1),
      );
    }
    return base.replace(path: raw, query: null);
  }

  Uri _clashWsUri(String path) {
    final httpUri = _clashHttpUri(path);
    return httpUri.replace(
      scheme: httpUri.scheme == 'https' ? 'wss' : 'ws',
    );
  }

  /// Запускает WebSocket `/traffic` (вместо частого поллинга) + редкий фоновый опрос состояния.
  void startTrafficPolling() {
    stopTrafficPolling();
    _trafficPollGeneration++;
    unawaited(_pollTrafficOnce());
    if (_tunnel.status.isActive) {
      unawaited(_connectTrafficWs());
    }
    _trafficTimer = Timer.periodic(const Duration(seconds: 10), (_) {
      if (_tunnel.status.isActive && _trafficWs == null) {
        unawaited(_connectTrafficWs());
      }
      unawaited(_pollTrafficOnce());
    });
  }

  Future<void> _connectTrafficWs() async {
    if (_trafficWsConnecting || _trafficWs != null || !_tunnel.status.isActive) {
      return;
    }
    _trafficWsConnecting = true;
    final gen = _trafficPollGeneration;
    try {
      final ws = await WebSocket.connect(
        _clashWsUri('/traffic').toString(),
      ).timeout(const Duration(seconds: 3));
      if (gen != _trafficPollGeneration || !_tunnel.status.isActive) {
        await ws.close();
        return;
      }
      _trafficWs = ws;
      _trafficWsSub = ws.listen(
        (raw) {
          if (gen != _trafficPollGeneration || raw is! String) return;
          try {
            final decoded = jsonDecode(raw);
            if (decoded is! Map) return;
            final up = (decoded['up'] as num?)?.toInt() ?? 0;
            final down = (decoded['down'] as num?)?.toInt() ?? 0;
            _upSpeed = up < 0 ? 0 : up;
            _downSpeed = down < 0 ? 0 : down;
            if (_downHistory.length >= 24) _downHistory.removeAt(0);
            _downHistory.add(_downSpeed);
            if (_upHistory.length >= 24) _upHistory.removeAt(0);
            _upHistory.add(_upSpeed);
            final prev = _traffic;
            _traffic = TrafficStats(
              running: prev?.running ?? true,
              up: (prev?.up ?? 0) + _upSpeed,
              down: (prev?.down ?? 0) + _downSpeed,
              connections: prev?.connections ?? 0,
              balancer: prev?.balancer,
            );
            _prevUp = _traffic!.up;
            _prevDown = _traffic!.down;
            _prevTrafficAt = DateTime.now();
            trafficRevision.value++;
          } catch (_) {}
        },
        onError: (_) => _scheduleTrafficWsReconnect(gen),
        onDone: () => _scheduleTrafficWsReconnect(gen),
        cancelOnError: true,
      );
    } catch (_) {
      _scheduleTrafficWsReconnect(gen);
    } finally {
      _trafficWsConnecting = false;
    }
  }

  void _scheduleTrafficWsReconnect(int gen) {
    _closeTrafficWs();
    if (gen != _trafficPollGeneration || !_tunnel.status.isActive) return;
    _trafficWsReconnectTimer?.cancel();
    _trafficWsReconnectTimer = Timer(const Duration(seconds: 3), () {
      if (gen == _trafficPollGeneration && _tunnel.status.isActive) {
        unawaited(_connectTrafficWs());
      }
    });
  }

  void _closeTrafficWs() {
    _trafficWsReconnectTimer?.cancel();
    _trafficWsReconnectTimer = null;
    _trafficWsSub?.cancel();
    _trafficWsSub = null;
    final ws = _trafficWs;
    _trafficWs = null;
    if (ws != null) {
      unawaited(ws.close().catchError((_) {}));
    }
  }

  /// Останавливает поток и фоновый опрос статистики.
  void stopTrafficPolling() {
    _trafficPollGeneration++;
    _pollingTrafficInFlight = false;
    _closeTrafficWs();
    _trafficTimer?.cancel();
    _trafficTimer = null;
    _upSpeed = 0;
    _downSpeed = 0;
    _prevUp = 0;
    _prevDown = 0;
    _prevTrafficAt = null;
  }

  /// Читает журнал ядра.
  Future<void> refreshLogs() async {
    _logs = await bridge.logs();
    notifyListeners();
  }

  /// Очищает журнал ядра.
  Future<void> clearLogs() async {
    await bridge.clearLogs();
    _logs = const [];
    notifyListeners();
  }

  /// Открывает системное меню «Поделиться».
  Future<void> shareText(String text, {String subject = ''}) =>
      bridge.shareText(text, subject: subject);

  /// Открывает внешнюю ссылку в системном браузере.
  Future<bool> openUrl(String url) => bridge.openUrl(url);

  /// Сканирует QR-код камерой или из галереи и импортирует подписку/профили.
  /// Возвращает `null`, если сканирование отменено; `-1` при добавлении подписки;
  /// `> 0` — число добавленных серверов; `0` — ошибка разбора.
  Future<int?> scanAndImportQr({bool fromGallery = false}) async {
    final raw = await bridge.scanQr(fromGallery: fromGallery);
    if (raw == null || raw.trim().isEmpty) return null;
    return importProfiles(raw.trim());
  }

  /// Выполняет HTTPS-запрос через локальный mixed-инбаунд ядра (`127.0.0.1:2080`),
  /// если туннель активен, и возвращает время отклика в мс (или `-1` при ошибке).
  ///
  /// Так как сам пакет `app.tachyon.tachyon_proxy` добавлен в `addDisallowedApplication`
  /// в `TachyonVpnService` для защиты от петель маршрутизации, прямые сокеты из Dart
  /// идут мимо TUN. Направление проверочного запроса в `127.0.0.1:2080` гарантирует,
  /// что тест реально проходит через `tachyon-core` (включая `desync` и `proxy`).
  Future<int> _probeHttpsViaCore(
    String url, {
    Duration timeout = const Duration(milliseconds: 2800),
  }) async {
    final client = HttpClient()
      ..connectionTimeout = timeout
      ..idleTimeout = const Duration(seconds: 1)
      ..badCertificateCallback = (_, _, _) => true;
    if (_tunnel.status.isActive) {
      client.findProxy = (_) => 'PROXY 127.0.0.1:2080';
    }
    try {
      final sw = Stopwatch()..start();
      final req = await client.getUrl(Uri.parse(url)).timeout(timeout);
      req.headers.set('Cache-Control', 'no-cache');
      req.headers.set('Connection', 'close');
      final resp = await req.close().timeout(timeout);
      await resp.drain<void>().timeout(timeout);
      sw.stop();
      if (resp.statusCode > 0 && resp.statusCode < 500) {
        return sw.elapsedMilliseconds;
      }
      return -1;
    } catch (_) {
      return -1;
    } finally {
      client.close(force: true);
    }
  }

  /// Проверяет реальный сквозной HTTP 204 пинг через текущий маршрут/туннель.
  /// Сначала прогревает поток через локальный прокси, затем замеряет чистый 1-RTT отклик.
  Future<int> testUrlPing() async {
    if (_testingUrlPing) return _urlTestPing ?? -1;
    if (urlPingProbeOverride != null) {
      _testingUrlPing = true;
      notifyListeners();
      var result = -1;
      try {
        result = await urlPingProbeOverride!();
      } catch (_) {
        result = -1;
      } finally {
        _urlTestPing = result;
        _testingUrlPing = false;
        notifyListeners();
      }
      return result;
    }
    _testingUrlPing = true;
    notifyListeners();
    var result = -1;
    final client = HttpClient()
      ..connectionTimeout = const Duration(milliseconds: 2500)
      ..idleTimeout = const Duration(seconds: 5)
      ..badCertificateCallback = (_, _, _) => true;
    if (_tunnel.status.isActive) {
      client.findProxy = (_) => 'PROXY 127.0.0.1:2080';
    }
    try {
      final configuredUrl = _settings.balancer.url.trim();
      final probeUrl = (configuredUrl.startsWith('http://') || configuredUrl.startsWith('https://'))
          ? configuredUrl
          : 'http://cp.cloudflare.com/generate_204';
      final uri = Uri.parse(probeUrl);
      // 1. Прогрев туннельного соединения (установка потока до выходного узла)
      final warmSw = Stopwatch()..start();
      final warmReq = await client.getUrl(uri).timeout(const Duration(milliseconds: 2500));
      warmReq.headers.set('Cache-Control', 'no-cache');
      final warmResp = await warmReq.close().timeout(const Duration(milliseconds: 2500));
      await warmResp.drain<void>().timeout(const Duration(milliseconds: 1500));
      warmSw.stop();

      if (warmResp.statusCode > 0 && warmResp.statusCode < 500) {
        result = warmSw.elapsedMilliseconds;
        // 2. Замер чистого RTT по уже открытому keep-alive потоку туннеля
        try {
          final rttSw = Stopwatch()..start();
          final req = await client.getUrl(uri).timeout(const Duration(milliseconds: 1800));
          req.headers.set('Cache-Control', 'no-cache');
          final resp = await req.close().timeout(const Duration(milliseconds: 1800));
          await resp.drain<void>().timeout(const Duration(milliseconds: 1000));
          rttSw.stop();
          if (resp.statusCode > 0 && resp.statusCode < 500 && rttSw.elapsedMilliseconds > 0) {
            result = rttSw.elapsedMilliseconds;
          }
        } catch (_) {
          // Если повторный запрос не прошёл, оставляем результат первого
        }
      }
    } catch (_) {
      result = -1;
    } finally {
      client.close(force: true);
      _urlTestPing = result;
      if (result > 0) {
        if (_latencyHistory.length >= 24) _latencyHistory.removeAt(0);
        _latencyHistory.add(result);
        final sel = selectedProfile;
        if (sel != null) {
          if (!sel.id.startsWith('auto:') && sel.type != 'urltest') {
            _pings[sel.id] = result;
            _bumpServerRevision(sel.id);
          } else {
            if (sel.isSubscriptionBalancer) {
              _pings[sel.id] = result;
              _bumpServerRevision(sel.id);
            }
            if (_activeBalancerWinner == null && _tunnel.status.isActive) {
              unawaited(bridge.stats().then((st) {
                if (_syncBalancerTelemetry(st?.balancer) && _activeBalancerWinner != null) {
                  final winnerId = _activeBalancerWinner!.id;
                  _pings[winnerId] = result;
                  _bumpServerRevision(winnerId);
                  notifyListeners();
                }
              }));
            }
            if (_activeBalancerWinner != null) {
              final winnerId = _activeBalancerWinner!.id;
              _pings[winnerId] = result;
              _bumpServerRevision(winnerId);
            }
          }
        }
        if (_settings.balancer.multiServiceEnabled) {
          _refreshMultiServicePreview();
        }
      }
      _testingUrlPing = false;
      notifyListeners();
    }
    return result;
  }

  /// Определяет внешний IP-адрес, флаг страны, город и провайдера через активный туннель,
  /// а также обновляет историю задержки для спарклайна `ExitNodeCard`.
  Future<void> refreshExitGeo() async {
    if (_refreshingExitGeo) return;
    _refreshingExitGeo = true;
    notifyListeners();

    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 4)
      ..idleTimeout = const Duration(seconds: 1)
      ..badCertificateCallback = (_, _, _) => true;
    if (_tunnel.status.isActive) {
      client.findProxy = (_) => 'PROXY 127.0.0.1:2080';
    }

    try {
      // Замеряем живой пинг параллельно с определением GeoIP
      unawaited(testUrlPing());

      Future<Map<String, dynamic>?> fetchJson(String url) async {
        try {
          final req = await client.getUrl(Uri.parse(url)).timeout(const Duration(seconds: 4));
          req.headers.set('Accept', 'application/json');
          req.headers.set('User-Agent', 'Tachyon/0.0.10');
          final resp = await req.close().timeout(const Duration(seconds: 4));
          if (resp.statusCode != 200) {
            await resp.drain<void>();
            return null;
          }
          final body = await resp.transform(utf8.decoder).join().timeout(const Duration(seconds: 4));
          final decoded = jsonDecode(body);
          return decoded is Map<String, dynamic> ? decoded : null;
        } catch (_) {
          return null;
        }
      }

      var data = await fetchJson('https://ipwho.is/?lang=ru');
      if (data != null && data['success'] != false && (data['ip'] as String?)?.isNotEmpty == true) {
        _exitIp = (data['ip'] as String? ?? '').trim();
        _exitCountry = (data['country'] as String? ?? '').trim();
        _exitCity = (data['city'] as String? ?? '').trim();
        final cc = (data['country_code'] as String? ?? '').trim().toUpperCase();
        _exitFlag = _countryCodeToFlag(cc);
        final conn = data['connection'];
        _exitIsp = conn is Map ? (conn['isp']?.toString() ?? conn['org']?.toString() ?? '').trim() : '';
      } else {
        data = await fetchJson('http://ip-api.com/json/?fields=status,country,countryCode,city,isp,query&lang=ru');
        if (data != null && data['status'] == 'success') {
          _exitIp = (data['query'] as String? ?? '').trim();
          _exitCountry = (data['country'] as String? ?? '').trim();
          _exitCity = (data['city'] as String? ?? '').trim();
          final cc = (data['countryCode'] as String? ?? '').trim().toUpperCase();
          _exitFlag = _countryCodeToFlag(cc);
          _exitIsp = (data['isp'] as String? ?? '').trim();
        }
      }
    } finally {
      client.close(force: true);
      _refreshingExitGeo = false;
      notifyListeners();
    }
  }

  String _countryCodeToFlag(String code) {
    if (code.length != 2) return '';
    final a = code.codeUnitAt(0);
    final b = code.codeUnitAt(1);
    if (a < 65 || a > 90 || b < 65 || b > 90) return '';
    return code;
  }

  /// Автоподбор оптимального MTU для туннеля (по аналогии с MtuAutoScan в MSN-GUARD).
  /// Проверяет кандидатов от 1280 до 1460 байт без разрыва активных соединений
  /// и выставляет самый быстрый и стабильный MTU один раз в конце.
  Future<int> scanOptimalMtu() async {
    if (_scanningMtu) return _settings.mtu;
    _scanningMtu = true;
    _mtuScanStatus = 'Подготовка сканирования MTU...';
    notifyListeners();

    const candidates = [1460, 1420, 1400, 1380, 1360, 1320, 1280];
    final originalMtu = _settings.mtu;
    var bestMtu = 1400;
    var bestScore = 999999;

    try {
      for (var i = 0; i < candidates.length; i++) {
        final mtu = candidates[i];
        _mtuScanStatus = 'Проверка MTU $mtu (${i + 1}/${candidates.length})...';
        notifyListeners();

        final r1 = await _probeHttpsViaCore(
          'http://cp.cloudflare.com/generate_204',
          timeout: const Duration(milliseconds: 1500),
        );
        final r2 = await _probeHttpsViaCore(
          'https://www.gstatic.com/generate_204',
          timeout: const Duration(milliseconds: 1500),
        );

        final valid = [if (r1 > 0) r1, if (r2 > 0) r2];
        if (valid.isNotEmpty) {
          final avg = valid.reduce((a, b) => a + b) ~/ valid.length;
          final penalty = valid.length == 2 ? 0 : 120;
          final score = avg + penalty - ((mtu - 1280) ~/ 20);
          if (score < bestScore) {
            bestScore = score;
            bestMtu = mtu;
          }
        }
      }

      await setMtu(bestMtu);
      _mtuScanStatus =
          'Оптимальный MTU: $bestMtu байт (${bestScore < 999999 ? "$bestScore мс" : "применён"})';
      return bestMtu;
    } catch (e) {
      _mtuScanStatus = 'Ошибка автоподбора MTU: $e';
      return originalMtu;
    } finally {
      _scanningMtu = false;
      notifyListeners();
    }
  }

  /// Пингует серверы и автоматически переключается на самый быстрый рабочий сервер.
  Future<Profile?> autoSelectBestServer({
    String? subscriptionId,
    bool forceRestart = false,
  }) async {
    await pingAllProfiles(subscriptionId: subscriptionId);
    final rawCandidates = subscriptionId == null
        ? _settings.visibleProfiles
        : _settings.profilesForSubscription(subscriptionId);
    final filtered = rawCandidates.where(isProfileAllowedByFilters).toList(growable: false);
    final candidates = filtered.isNotEmpty ? filtered : rawCandidates;
    Profile? best;
    var bestMs = 999999;
    for (final p in candidates) {
      final ms = _pings[p.id];
      if (ms != null && ms >= 0 && ms < bestMs) {
        bestMs = ms;
        best = p;
      }
    }
    if (best != null) {
      final sameProfile = _settings.selectedProfileId == best.id;
      await selectProfile(best.id);
      if (forceRestart &&
          sameProfile &&
          _tunnel.status.isActive &&
          _settings.routingMode != RoutingMode.desync) {
        await _restartActiveTunnel();
      }
    }
    return best;
  }

  /// Удаляет недоступные серверы (с пингом < 0) из списка или конкретной подписки.
  Future<int> removeDeadProfiles({String? subscriptionId}) async {
    final before = _settings.profiles.length;
    final targetSub = subscriptionId == null
        ? null
        : _settings.subscriptions.where((s) => s.id == subscriptionId).firstOrNull;
    final remaining = _settings.profiles.where((p) {
      if (subscriptionId != null) {
        final inSub = targetSub != null
            ? targetSub.containsProfile(p)
            : p.subscriptionId == subscriptionId;
        if (!inSub) return true;
      }
      final ms = _pings[p.id];
      return ms == null || ms >= 0;
    }).toList();
    final removed = before - remaining.length;
    if (removed > 0) {
      final selectedExists = remaining.any((p) => p.id == _settings.selectedProfileId);
      await _update(_settings.copyWith(
        profiles: remaining,
        selectedProfileId: selectedExists
            ? _settings.selectedProfileId
            : (remaining.isNotEmpty ? remaining.first.id : ''),
      ));
    }
    return removed;
  }

  /// Возвращает профили, входящие в пул пользовательского балансировщика.
  List<Profile> effectiveProfilesForBalancer(CustomBalancer bal) {
    return RuntimeConfig.resolveBalancerCandidates(
      bal,
      _settings.visibleProfiles,
      activeNetworkType: _lastNetType,
      subscriptions: _settings.visibleSubscriptions,
    );
  }

  bool _isBalancerInUse(String id) {
    final target = 'bal:$id';
    return _settings.selectedProfileId == target ||
        _settings.serviceRoutes.values.contains(target) ||
        _settings.appRoutes.values.contains(target) ||
        _settings.customRules.any((r) => r.enabled && r.action == target) ||
        _settings.routingSections.any((s) => s.enabled && s.target == target) ||
        _settings.ruleSets.any((r) => r.enabled && r.action == target);
  }

  /// Создаёт или обновляет пользовательский балансировщик.
  Future<CustomBalancer> saveCustomBalancer(CustomBalancer balancer) async {
    final cleanId = balancer.id.trim().isNotEmpty
        ? balancer.id.trim()
        : 'b${_now().microsecondsSinceEpoch}';
    final normalized = balancer.copyWith(
      id: cleanId,
      name: balancer.name.trim().isEmpty ? 'Балансировщик' : balancer.name.trim(),
    );
    final idx = _settings.customBalancers.indexWhere((b) => b.id == cleanId);
    final next = idx >= 0
        ? [
            for (var i = 0; i < _settings.customBalancers.length; i++)
              if (i == idx) normalized else _settings.customBalancers[i],
          ]
        : [..._settings.customBalancers, normalized];
    await _update(_settings.copyWith(customBalancers: next));
    if (_tunnel.status.isActive && _isBalancerInUse(cleanId)) {
      await _restartActiveTunnel();
    }
    return normalized;
  }

  /// Переключает активность пользовательского балансировщика.
  Future<void> toggleCustomBalancer(String id, bool enabled) async {
    final next = _settings.customBalancers
        .map((b) => b.id == id ? b.copyWith(enabled: enabled) : b)
        .toList(growable: false);
    final nextSelected =
        (!enabled && _settings.selectedProfileId == 'bal:$id')
            ? (_settings.visibleProfiles.isNotEmpty
                ? _settings.visibleProfiles.first.id
                : '')
            : _settings.selectedProfileId;
    await _update(
      _settings.copyWith(
        customBalancers: next,
        selectedProfileId: nextSelected,
      ),
    );
    if (_tunnel.status.isActive) {
      await _restartActiveTunnel();
    }
  }

  /// Удаляет пользовательский балансировщик и очищает все ссылки `bal:<id>`.
  Future<void> removeCustomBalancer(String id) async {
    final target = 'bal:$id';
    final wasInUse = _isBalancerInUse(id);
    final nextBalancers = _settings.customBalancers
        .where((b) => b.id != id)
        .map((b) => b.fallbackTarget == target ? b.copyWith(fallbackTarget: '') : b)
        .toList(growable: false);
    final nextSelected = _settings.selectedProfileId == target
        ? (_settings.visibleProfiles.isNotEmpty
            ? _settings.visibleProfiles.first.id
            : '')
        : _settings.selectedProfileId;
    final nextServiceRoutes = Map<String, String>.from(_settings.serviceRoutes)
      ..removeWhere((_, v) => v == target);
    final nextAppRoutes = Map<String, String>.from(_settings.appRoutes)
      ..removeWhere((_, v) => v == target);
    final nextCustomRules = _settings.customRules
        .map((r) => r.action == target ? r.copyWith(action: 'proxy') : r)
        .toList(growable: false);
    final nextSections = _settings.routingSections
        .map((s) => s.target == target ? s.copyWith(target: 'proxy') : s)
        .toList(growable: false);
    final nextRuleSets = _settings.ruleSets
        .map((r) => r.action == target ? r.copyWith(action: 'proxy') : r)
        .toList(growable: false);

    await _update(
      _settings.copyWith(
        customBalancers: nextBalancers,
        selectedProfileId: nextSelected,
        serviceRoutes: nextServiceRoutes,
        appRoutes: nextAppRoutes,
        customRules: nextCustomRules,
        routingSections: nextSections,
        ruleSets: nextRuleSets,
      ),
    );
    if (_tunnel.status.isActive && wasInUse) {
      await _restartActiveTunnel();
    }
  }

  /// Создаёт или обновляет секцию маршрутизации с составными условиями.
  Future<RoutingSection> saveRoutingSection(RoutingSection section) async {
    final cleanId = section.id.trim().isNotEmpty
        ? section.id.trim()
        : 'sec${_now().microsecondsSinceEpoch}';
    final normalized = section.copyWith(
      id: cleanId,
      name: section.name.trim().isEmpty ? 'Секция' : section.name.trim(),
    );
    final idx = _settings.routingSections.indexWhere((s) => s.id == cleanId);
    final next = idx >= 0
        ? [
            for (var i = 0; i < _settings.routingSections.length; i++)
              if (i == idx) normalized else _settings.routingSections[i],
          ]
        : [..._settings.routingSections, normalized];
    await _update(_settings.copyWith(routingSections: next));
    if (_tunnel.status.isActive) {
      await _restartActiveTunnel();
    }
    return normalized;
  }

  /// Удаляет секцию маршрутизации.
  Future<void> removeRoutingSection(String id) async {
    final next = _settings.routingSections
        .where((s) => s.id != id)
        .toList(growable: false);
    await _update(_settings.copyWith(routingSections: next));
    if (_tunnel.status.isActive) {
      await _restartActiveTunnel();
    }
  }

  /// Переключает активность секции маршрутизации.
  Future<void> toggleRoutingSection(String id, bool enabled) async {
    final next = _settings.routingSections
        .map((s) => s.id == id ? s.copyWith(enabled: enabled) : s)
        .toList(growable: false);
    await _update(_settings.copyWith(routingSections: next));
    if (_tunnel.status.isActive) {
      await _restartActiveTunnel();
    }
  }

  /// Меняет порядок приоритета секций маршрутизации.
  Future<void> reorderRoutingSection(int oldIndex, int newIndex) async {
    final list = [..._settings.routingSections];
    if (oldIndex < 0 ||
        oldIndex >= list.length ||
        newIndex < 0 ||
        newIndex >= list.length ||
        oldIndex == newIndex) {
      return;
    }
    final moved = list.removeAt(oldIndex);
    list.insert(newIndex, moved);
    await _update(_settings.copyWith(routingSections: list));
    if (_tunnel.status.isActive) {
      await _restartActiveTunnel();
    }
  }

  /// Добавляет или обновляет пользовательское правило маршрутизации.
  Future<void> addCustomRule(CustomRule rule) async {
    final list = [..._settings.customRules.where((r) => r.id != rule.id), rule];
    await _update(_settings.copyWith(customRules: list));
    if (_tunnel.status.isActive) {
      await _restartActiveTunnel();
    }
  }

  /// Переключает активность пользовательского правила.
  Future<void> toggleCustomRule(String id) async {
    final list = _settings.customRules
        .map((r) => r.id == id ? r.copyWith(enabled: !r.enabled) : r)
        .toList(growable: false);
    await _update(_settings.copyWith(customRules: list));
    if (_tunnel.status.isActive) {
      await _restartActiveTunnel();
    }
  }

  /// Меняет действие пользовательского правила (proxy / direct / desync / block).
  Future<void> setCustomRuleAction(String id, String action) async {
    final list = _settings.customRules
        .map((r) => r.id == id ? r.copyWith(action: action) : r)
        .toList(growable: false);
    await _update(_settings.copyWith(customRules: list));
    if (_tunnel.status.isActive) {
      await _restartActiveTunnel();
    }
  }

  /// Удаляет пользовательское правило.
  Future<void> removeCustomRule(String id) async {
    final list = _settings.customRules.where((r) => r.id != id).toList(growable: false);
    await _update(_settings.copyWith(customRules: list));
    if (_tunnel.status.isActive) {
      await _restartActiveTunnel();
    }
  }

  /// Автоподбор оптимального рецепта Desync путём проверки TLS-соединения с YouTube/Discord.
  Future<String> autoPickDesyncPreset() async {
    final winner = await scanAllDesyncStrategies();
    return winner?.preset ?? _settings.desync.preset;
  }

  /// Глубокий сканер (Снайпер) стратегий Desync: тестирует 6 боевых связок
  /// `preset × fooling` с замером реального HTTPS-прохождения через `tachyon-core` (`127.0.0.1:2080`).
  Future<DesyncScanEntry?> scanAllDesyncStrategies() async {
    if (_testingDesync) return null;
    _testingDesync = true;
    _desyncScanResults = const [];
    _desyncTestStatus = 'Запуск снайпера стратегий Desync (7 профилей)...';
    notifyListeners();

    const candidates = [
      ('fake_disorder', 'autottl', 'Fake + Disorder (AutoTTL)'),
      ('fake_disorder', 'md5_badack', 'Fake + Disorder (MD5 + BadACK)'),
      ('multi_disorder', 'autottl', 'Multi-Disorder (7-точечный SNI)'),
      ('fake_split', 'autottl', 'Fake + Split (AutoTTL)'),
      ('fake_split', 'badseq_badack_badsum', 'Fake + Split (Triple Fooling)'),
      ('multi_split', 'autottl', 'Multi-Split (Дробление TLS)'),
      ('tlsrec', 'md5', 'TLS Record Split (До SNI)'),
    ];

    final results = <DesyncScanEntry>[];
    DesyncScanEntry? best;
    final prevRoutingMode = _settings.routingMode;

    try {
      final netType = await bridge.networkType();
      _lastNetType = netType;

      for (var i = 0; i < candidates.length; i++) {
        final (preset, fooling, label) = candidates[i];
        _desyncTestStatus = '[${i + 1}/${candidates.length}] Тест $label...';
        notifyListeners();

        // На время замера принудительно направляем трафик в desync и отключаем autoTune,
        // чтобы ядро применило именно тестируемую пару preset + fooling.
        await _update(_settings.copyWith(
          routingMode: RoutingMode.desync,
          desync: _settings.desync.copyWith(
            enabled: true,
            preset: preset,
            fooling: fooling,
            autoTune: false,
          ),
        ));
        if (_tunnel.status.isActive) {
          await _restartActiveTunnel();
        } else {
          await toggleTunnel();
          await _waitForLocalProxyReady();
        }

        // Замеряем скорость реального HTTPS-ответа от YouTube и Discord через 127.0.0.1:2080
        final ytMs = await _probeHttpsViaCore(
          'https://www.youtube.com/generate_204',
          timeout: const Duration(milliseconds: 2600),
        );
        final dcMs = await _probeHttpsViaCore(
          'https://discord.com/api/v9/experiments',
          timeout: const Duration(milliseconds: 2600),
        );

        final scoreMs = (ytMs >= 0 && dcMs >= 0)
            ? ((ytMs + dcMs) ~/ 2)
            : (ytMs >= 0 ? ytMs : dcMs);

        final entry = DesyncScanEntry(
          preset: preset,
          fooling: fooling,
          label: label,
          youtubeMs: ytMs,
          discordMs: dcMs,
          avgMs: scoreMs,
        );
        results.add(entry);
        _desyncScanResults = [...results];
        if (scoreMs >= 0 && (best == null || scoreMs < best.avgMs)) {
          best = entry;
        }
        notifyListeners();
      }

      final winnerPreset = best?.preset ?? 'fake_disorder';
      final winnerFooling = best?.fooling ?? 'autottl';
      await _update(_settings.copyWith(
        routingMode: prevRoutingMode,
        desync: _settings.desync.copyWith(
          enabled: true,
          preset: winnerPreset,
          fooling: winnerFooling,
          autoTune: true,
          wifiPreset: netType == 'wifi' ? winnerPreset : _settings.desync.wifiPreset,
          cellularPreset: netType == 'cellular' ? winnerPreset : _settings.desync.cellularPreset,
        ),
      ));
      if (_tunnel.status.isActive) {
        await _restartActiveTunnel();
      }
      _desyncTestStatus = best != null
          ? 'Лучший: ${best.label} (${best.avgMs} мс)'
          : 'Применён надёжный профиль: $winnerPreset ($winnerFooling)';
      return best;
    } finally {
      if (_settings.routingMode != prevRoutingMode) {
        await _update(_settings.copyWith(routingMode: prevRoutingMode));
      }
      _testingDesync = false;
      notifyListeners();
    }
  }

  /// Быстрые шаблоны маршрутизации приложений в 1 клик.
  Future<int> applyAppPreset(String preset, List<InstalledApp> installed) async {
    final routes = Map<String, String>.from(_settings.appRoutes);
    var count = 0;
    if (preset == 'clear') {
      final prev = routes.length;
      routes.clear();
      await _update(_settings.copyWith(appRoutes: routes));
      if (_tunnel.status.isActive) {
        await _restartActiveTunnel();
      }
      return prev;
    }
    const ruKeywords = [
      'ru.sberbank',
      'sberbankonline',
      'com.idamob.tinkoff',
      'tbank',
      'ru.alfabank',
      'ru.vtb24',
      'vtb',
      'raiffeisen',
      'sovcombank',
      'gazprombank',
      'psbank',
      'rshb',
      'uralsib',
      'pochtabank',
      'mtsbank',
      'ozonbank',
      'yoomoney',
      'ru.rostel',
      'ru.gosuslugi',
      'com.vkontakte',
      'com.vk.im',
      'ru.ok.android',
      'ru.yandex',
      'com.yandex',
      'ru.ozon',
      'com.wildberries',
      'ru.beru',
      'megamarket',
      'samokat',
      'kuper',
      'sbermarket',
      'dodo',
      'pyaterochka',
      'magnit',
      'perekrestok',
      'vkusvill',
      'ru.avito',
      'ru.cian',
      'ru.hh.android',
      'ru.dublgis',
      'dgis',
      'ru.pochta',
      'cdek',
      'ru.nalog',
      'ru.mos',
      'emias',
      'rzd',
      'kinopoisk',
      'okko',
      'ivi',
      'wink',
      'rutube',
      'ru.mirpay',
      'com.sbp',
      'sberpay',
    ];
    const dpiKeywords = [
      'com.google.android.youtube',
      'app.revanced',
      'com.discord',
      'com.aliucord',
      'com.vendetta',
    ];
    for (final app in installed) {
      final pkg = app.packageName.toLowerCase();
      if (preset == 'ru_direct') {
        if (pkg.startsWith('ru.') || ruKeywords.any(pkg.contains)) {
          routes[app.packageName] = 'direct';
          count++;
        }
      } else if (preset == 'yt_discord_desync') {
        if (dpiKeywords.any(pkg.contains)) {
          routes[app.packageName] = 'desync';
          count++;
        }
      }
    }
    await _update(_settings.copyWith(appRoutes: routes));
    if (_tunnel.status.isActive) {
      await _restartActiveTunnel();
    }
    return count;
  }

  /// Настройки MTU, Allow LAN, автозапуска и автообновления подписок.
  Future<void> setMtu(int mtu) => _update(_settings.copyWith(mtu: mtu));
  Future<void> setAllowLan(bool value) async {
    await _update(_settings.copyWith(allowLan: value));
    if (_tunnel.status.isActive) {
      await _restartActiveTunnel();
    }
  }
  Future<void> setAutoStart(bool value) => _update(_settings.copyWith(autoStart: value));
  Future<void> setAutoUpdateSubs(bool value) =>
      _update(_settings.copyWith(autoUpdateSubs: value));
  Future<void> setAutoUpdateIntervalMinutes(int minutes) =>
      _update(_settings.copyWith(autoUpdateIntervalMinutes: minutes.clamp(15, 10080)));
  Future<void> setProxyOnly(bool value) async {
    await _update(_settings.copyWith(proxyOnly: value));
    if (_tunnel.status.isActive) {
      await _restartActiveTunnel();
    }
  }

  Future<void> setBroadcastControl(bool value) =>
      _update(_settings.copyWith(broadcastControl: value));

  Future<void> setBypassLan(bool value) async {
    await _update(_settings.copyWith(bypassLan: value));
    if (_tunnel.status.isActive) {
      await _restartActiveTunnel();
    }
  }

  Future<void> setTunnelMode(String mode) async {
    final norm = switch (mode.trim().toLowerCase()) {
      'ebpf' => 'ebpf',
      'tproxy' => 'tproxy',
      _ => 'vpn',
    };
    _forceVpnFallbackThisSession = false;
    final nextProxyOnly = norm == 'vpn' ? _settings.proxyOnly : false;
    await _update(
      _settings.copyWith(
        tunnelMode: norm,
        proxyOnly: nextProxyOnly,
      ),
    );
    if (norm != 'vpn' && Platform.isAndroid) {
      unawaited(probeRoot());
    }
    if (_tunnel.status.isActive) {
      await _restartActiveTunnel();
    }
  }

  Future<void> setRootDnsHijack(bool value) async {
    await _update(_settings.copyWith(rootDnsHijack: value));
    if (_tunnel.status.isActive && _useRootDataplane) {
      await _restartActiveTunnel();
    }
  }

  Future<void> setRootUdpProxy(bool value) async {
    await _update(_settings.copyWith(rootUdpProxy: value));
    if (_tunnel.status.isActive && _useRootDataplane) {
      await _restartActiveTunnel();
    }
  }

  Future<void> setRootFallbackToVpn(bool value) =>
      _update(_settings.copyWith(rootFallbackToVpn: value));

  Future<RootProbeInfo> probeRoot() async {
    if (!Platform.isAndroid) {
      const unsupported = RootProbeInfo.unsupported('доступно только на Android');
      _rootProbe = unsupported;
      notifyListeners();
      return unsupported;
    }
    if (_probingRoot && _rootProbe != null) return _rootProbe!;
    _probingRoot = true;
    notifyListeners();
    try {
      final info = await bridge.probeRoot();
      _rootProbe = info;
      return info;
    } finally {
      _probingRoot = false;
      notifyListeners();
    }
  }

  Future<bool> cleanupRootRules() async {
    if (!Platform.isAndroid) return false;
    return bridge.rootCleanup();
  }

  Future<void> setSmartFailover(bool value) =>
      _update(_settings.copyWith(smartFailover: value));

  Future<void> setDetourProfile(String profileId) async {
    await _update(_settings.copyWith(detourProfileId: profileId));
    if (_tunnel.status.isActive) {
      await _restartActiveTunnel();
    }
  }

  Future<void> setPerNetworkDesync(bool value) async {
    await _update(_settings.copyWith(perNetworkDesync: value));
    if (value) {
      await _checkNetworkDesyncProfile();
    }
  }

  /// Включает или выключает фрагментацию TLS ClientHello на прокси-соединениях (LTE).
  Future<void> setProxyTlsFragment(bool value) async {
    await _update(_settings.copyWith(proxyTlsFragment: value));
    if (_tunnel.status.isActive) {
      await _restartActiveTunnel();
    }
  }

  /// Обновляет настройки нативного балансировщика `tachyon-core` 0.3.9+.
  Future<void> setBalancer(BalancerSettings balancer) async {
    await _update(_settings.copyWith(balancer: balancer));
    if (_tunnel.status.isActive &&
        _settings.routingMode != RoutingMode.desync &&
        _settings.selectedProfileId.startsWith('auto:')) {
      await _restartActiveTunnel();
    }
  }

  /// Обновляет данные о текущем Wi-Fi SSID/BSSID, метаданных сети, разрешениях и списке сетей вокруг.
  Future<void> refreshWifiInfo({bool requestPermission = false}) async {
    try {
      if (requestPermission) {
        await bridge.requestWifiPermission();
      }
      final info = await bridge.wifiInfo();
      final resolvedNetType = info.networkType.isNotEmpty
          ? info.networkType
          : (_lastNetType.isNotEmpty
              ? _lastNetType
              : (info.isWifi ? 'wifi' : 'other'));
      final coreNetType = (resolvedNetType == 'wifi' ||
              resolvedNetType == 'cellular' ||
              resolvedNetType == 'ethernet')
          ? resolvedNetType
          : 'other';
      final ssidOrNetChanged = _currentWifiSsid != info.ssid ||
          _currentWifiBssid != info.bssid ||
          _isWifiConnected != info.isWifi ||
          _isNetworkExpensive != info.isExpensive ||
          _isNetworkConstrained != info.isConstrained ||
          (_lastNetType.isNotEmpty && _lastNetType != coreNetType);
      final changed = ssidOrNetChanged ||
          _hasWifiPermission != info.hasPermission ||
          _wifiLocationEnabled != info.locationEnabled ||
          _nearbyWifiSsids.length != info.nearbySsids.length ||
          _tunnel.pausedWifiSsid != info.pausedWifiSsid;
      _currentWifiSsid = info.ssid;
      _currentWifiBssid = info.bssid;
      _isNetworkExpensive = info.isExpensive;
      _isNetworkConstrained = info.isConstrained;
      if (info.networkType.isNotEmpty && info.networkType != 'none') {
        _lastNetType = coreNetType;
      }
      _isWifiConnected = info.isWifi;
      _hasWifiPermission = info.hasPermission;
      _wifiLocationEnabled = info.locationEnabled;
      _nearbyWifiSsids = info.nearbySsids;
      if (_tunnel.pausedWifiSsid != info.pausedWifiSsid) {
        _tunnel = _tunnel.copyWith(pausedWifiSsid: info.pausedWifiSsid);
      }
      await _pushLiveNetworkStateToCore(force: ssidOrNetChanged);
      if (ssidOrNetChanged && _settings.homeWifiMode) {
        unawaited(
          bridge.recheckHomeWifi(
            homeWifiMode: _settings.homeWifiMode,
            trustedWifiSsids: _settings.trustedWifiSsids,
            trustedWifiBssids: _settings.trustedWifiBssids,
          ),
        );
      }
      if (ssidOrNetChanged &&
          (_settings.wifiProfileId.isNotEmpty ||
              _settings.cellularProfileId.isNotEmpty ||
              _hasNetworkScopedNodes ||
              _settings.perNetworkDesync)) {
        unawaited(_checkNetworkDesyncProfile());
      }
      if (changed || requestPermission) {
        notifyListeners();
      }
    } catch (_) {}
  }

  /// Отправляет актуальное состояние физической сети в ядро (через JNI/C ABI и `PUT /tachyon/network-state`).
  Future<void> _pushLiveNetworkStateToCore({bool force = false}) async {
    final coreType = (_lastNetType == 'wifi' ||
            _lastNetType == 'cellular' ||
            _lastNetType == 'ethernet')
        ? _lastNetType
        : (_isWifiConnected ? 'wifi' : 'other');
    final payload = <String, dynamic>{
      'network_type': coreType,
      'wifi_ssid': coreType == 'wifi' ? _currentWifiSsid : '',
      'wifi_bssid': coreType == 'wifi' ? _currentWifiBssid : '',
      'network_is_expensive': _isNetworkExpensive,
      'network_is_constrained': _isNetworkConstrained,
    };
    final sig = jsonEncode(payload);
    if (!force && sig == _lastPushedNetSignature) return;
    _lastPushedNetSignature = sig;
    unawaited(bridge.setNetworkState(payload));
    if (_tunnel.status.isActive) {
      unawaited(_clashApiJson('PUT', '/tachyon/network-state', body: payload));
    }
  }

  /// Синхронизирует карту `UID -> package_name` с нативным ядром (`setUidPackages` / `PUT /tachyon/android-packages`).
  Future<int> syncUidPackagesToCore([Map<String, String>? explicitMap]) async {
    if (explicitMap != null && explicitMap.isNotEmpty) {
      final count = await bridge.setUidPackages(explicitMap);
      if (_tunnel.status.isActive) {
        unawaited(
          _clashApiJson('PUT', '/tachyon/android-packages', body: explicitMap),
        );
      }
      return count;
    }
    return bridge.setUidPackages();
  }

  /// Добавляет BSSID (MAC точки доступа) доверенной Wi-Fi сети.
  Future<void> addTrustedWifiBssid(String rawBssid) async {
    final clean = rawBssid.trim().toLowerCase();
    if (clean.isEmpty) return;
    final exists = _settings.trustedWifiBssids.any(
      (b) => b.trim().toLowerCase() == clean,
    );
    if (exists) return;
    final next = [..._settings.trustedWifiBssids, clean];
    await _update(_settings.copyWith(trustedWifiBssids: next));
    await refreshWifiInfo();
    await bridge.recheckHomeWifi(
      homeWifiMode: _settings.homeWifiMode,
      trustedWifiSsids: _settings.trustedWifiSsids,
      trustedWifiBssids: next,
      clearForceOverride: _settings.homeWifiMode,
    );
    if (_settings.homeWifiMode &&
        !_tunnel.status.isActive &&
        !_tunnel.isPausedByWifi &&
        isCurrentWifiTrusted &&
        canConnect) {
      await toggleTunnel(forceStart: false);
    } else if (_tunnel.status.isActive && _settings.trustedWifiDirectRule) {
      await _restartActiveTunnel();
    }
  }

  /// Удаляет BSSID доверенной Wi-Fi сети.
  Future<void> removeTrustedWifiBssid(String bssid) async {
    final target = bssid.trim().toLowerCase();
    final next = _settings.trustedWifiBssids
        .where((b) => b.trim().toLowerCase() != target)
        .toList(growable: false);
    await _update(_settings.copyWith(trustedWifiBssids: next));
    await bridge.recheckHomeWifi(
      homeWifiMode: _settings.homeWifiMode,
      trustedWifiSsids: _settings.trustedWifiSsids,
      trustedWifiBssids: next,
    );
    if (_tunnel.status.isActive && _settings.trustedWifiDirectRule) {
      await _restartActiveTunnel();
    }
  }

  Future<void> setTrustedWifiDirectRule(bool enabled) async {
    await _update(_settings.copyWith(trustedWifiDirectRule: enabled));
    if (_tunnel.status.isActive) {
      await _restartActiveTunnel();
    }
  }

  Future<void> setDirectOnExpensive(bool enabled) async {
    await _update(_settings.copyWith(directOnExpensive: enabled));
    if (_tunnel.status.isActive) {
      await _restartActiveTunnel();
    }
  }

  Future<void> setDirectOnConstrained(bool enabled) async {
    await _update(_settings.copyWith(directOnConstrained: enabled));
    if (_tunnel.status.isActive) {
      await _restartActiveTunnel();
    }
  }

  /// Открывает системные настройки геолокации (требуется Android для чтения SSID).
  Future<void> openLocationSettings() => bridge.openLocationSettings();

  /// Включает или выключает режим «Домашний интернет» (авто-пауза в доверенных Wi-Fi сетях).
  Future<void> setHomeWifiMode(bool enabled) async {
    if (enabled && !_hasWifiPermission) {
      await bridge.requestWifiPermission();
    }
    await _update(_settings.copyWith(homeWifiMode: enabled));
    await refreshWifiInfo();
    await bridge.recheckHomeWifi(
      homeWifiMode: enabled,
      trustedWifiSsids: _settings.trustedWifiSsids,
      trustedWifiBssids: _settings.trustedWifiBssids,
      clearForceOverride: enabled,
    );
    if (enabled &&
        !_tunnel.status.isActive &&
        !_tunnel.isPausedByWifi &&
        isCurrentWifiTrusted &&
        canConnect) {
      await toggleTunnel(forceStart: false);
    }
  }

  /// Добавляет Wi-Fi сеть (SSID) в список доверенных домашних/офисных сетей.
  Future<void> addTrustedWifiSsid(String rawSsid) async {
    var clean = rawSsid.trim();
    if (clean.length >= 2 && clean.startsWith('"') && clean.endsWith('"')) {
      clean = clean.substring(1, clean.length - 1).trim();
    }
    if (clean.isEmpty) return;
    final exists = _settings.trustedWifiSsids.any(
      (s) => s.trim().toLowerCase() == clean.toLowerCase(),
    );
    final next = exists
        ? _settings.trustedWifiSsids
        : [..._settings.trustedWifiSsids, clean];
    await _update(
      _settings.copyWith(
        homeWifiMode: true,
        trustedWifiSsids: next,
      ),
    );
    await refreshWifiInfo();
    await bridge.recheckHomeWifi(
      homeWifiMode: true,
      trustedWifiSsids: next,
      trustedWifiBssids: _settings.trustedWifiBssids,
      clearForceOverride: true,
    );
    if (!_tunnel.status.isActive &&
        !_tunnel.isPausedByWifi &&
        isCurrentWifiTrusted &&
        canConnect) {
      await toggleTunnel(forceStart: false);
    }
  }

  /// Удаляет Wi-Fi сеть (SSID) из списка доверенных сетей.
  Future<void> removeTrustedWifiSsid(String ssid) async {
    final target = ssid.trim().toLowerCase();
    final next = _settings.trustedWifiSsids
        .where((s) => s.trim().toLowerCase() != target)
        .toList(growable: false);
    await _update(_settings.copyWith(trustedWifiSsids: next));
    await bridge.recheckHomeWifi(
      homeWifiMode: _settings.homeWifiMode,
      trustedWifiSsids: next,
      trustedWifiBssids: _settings.trustedWifiBssids,
    );
    await refreshWifiInfo();
  }

  /// Принудительно включает маршрутизацию, несмотря на активный домашний Wi-Fi.
  Future<void> forceResumeFromHomeWifi() async {
    await bridge.forceResumeFromWifi();
    await Future<void>.delayed(const Duration(milliseconds: 250));
    await refreshWifiInfo();
  }

  /// Экспортирует все настройки приложения в форматированный JSON.
  String exportSettingsJson() =>
      const JsonEncoder.withIndent('  ').convert(_settings.toJson());

  /// Импортирует настройки из резервной копии JSON.
  Future<bool> importSettingsJson(String raw) async {
    try {
      final decoded = jsonDecode(raw.trim());
      if (decoded is! Map) return false;
      final imported = AppSettings.fromJson(Map<String, Object?>.from(decoded));
      AppLocale.setLocale(imported.language);
      await _update(imported);
      return true;
    } catch (e) {
      _lastError = 'Ошибка импорта настроек: $e';
      notifyListeners();
      return false;
    }
  }

  static List<ConnectionEntry> _parseConnectionsFromLogs(List<String> lines) {
    final result = <ConnectionEntry>[];
    final seen = <String>{};
    for (var i = lines.length - 1; i >= 0; i--) {
      final line = lines[i];
      if (!line.contains('CONNECT') && !line.contains('hijack-dns')) continue;
      final entry = ConnectionEntry.tryParse(line);
      if (entry != null && seen.add('${entry.network}|${entry.target}')) {
        result.add(entry);
        if (result.length >= 120) break;
      }
    }
    return result;
  }

  /// Возвращает разобранный список недавних соединений из журнала ядра.
  List<ConnectionEntry> get parsedConnections =>
      _parseConnectionsFromLogs(_logs);

  static List<ConnectionEntry> _parseConnectionsSnapshot(Map<dynamic, dynamic> decoded) {
    final list = decoded['connections'];
    if (list is! List) return const [];
    final result = <ConnectionEntry>[];
    final seen = <String>{};
    for (final item in list) {
      if (item is! Map) continue;
      final meta = item['metadata'] is Map ? item['metadata'] as Map : const {};
      final rawHost = (meta['host'] ?? '').toString().trim();
      final rawIp = (meta['destinationIP'] ?? '').toString().trim();
      final host = rawHost.isNotEmpty ? rawHost : rawIp;
      if (host.isEmpty) continue;
      final rawNet = (meta['network'] ?? 'tcp').toString().trim().toUpperCase();
      final network = rawNet.isEmpty ? 'TCP' : rawNet;
      final rawPort = meta['destinationPort'];
      final port = rawPort is num
          ? rawPort.toInt()
          : (int.tryParse(rawPort?.toString() ?? '') ?? 0);
      final target = '$host:$port';
      if (!seen.add('$network|$target')) continue;
      final startRaw = (item['start'] ?? '').toString().trim();
      final parsedStart = DateTime.tryParse(startRaw);
      final timestamp = parsedStart != null
          ? () {
              final dt = parsedStart.toLocal();
              return '${dt.hour.toString().padLeft(2, '0')}:'
                  '${dt.minute.toString().padLeft(2, '0')}:'
                  '${dt.second.toString().padLeft(2, '0')}';
            }()
          : startRaw;
      final chainsRaw = item['chains'] is List
          ? (item['chains'] as List).join(' ').toLowerCase()
          : '';
      final ruleRaw = (item['rule'] ?? '').toString().toLowerCase();
      final routeHint = '$chainsRaw $ruleRaw';
      var route = 'proxy';
      if (routeHint.contains('hijack-dns') || routeHint.contains('dns')) {
        route = 'dns';
      } else if (routeHint.contains('direct')) {
        route = 'direct';
      } else if (routeHint.contains('desync')) {
        route = 'desync';
      } else if (routeHint.contains('block') || routeHint.contains('reject')) {
        route = 'block';
      }
      result.add(
        ConnectionEntry(
          timestamp: timestamp,
          network: network,
          target: target,
          host: host,
          port: port,
          route: route,
        ),
      );
      if (result.length >= 120) break;
    }
    return result;
  }

  /// Поток активных соединений через WebSocket `/connections` с автоматическим fallback на журнал.
  Stream<List<ConnectionEntry>> watchLiveConnections({
    Duration interval = const Duration(seconds: 1),
  }) {
    late final StreamController<List<ConnectionEntry>> controller;
    WebSocket? activeWs;
    StreamSubscription<dynamic>? wsSub;
    Timer? retryTimer;
    var closed = false;

    Future<void> connect() async {
      if (closed) return;
      if (!_tunnel.status.isActive) {
        final fallback = await fetchLiveConnections();
        if (!closed) controller.add(fallback);
        return;
      }
      try {
        final ws = await WebSocket.connect(
          _clashWsUri('/connections?interval=${interval.inMilliseconds}').toString(),
        ).timeout(const Duration(seconds: 3));
        if (closed) {
          await ws.close();
          return;
        }
        activeWs = ws;
        wsSub = ws.listen(
          (raw) {
            if (closed || raw is! String) return;
            try {
              final decoded = jsonDecode(raw);
              if (decoded is! Map) return;
              final entries = _parseConnectionsSnapshot(decoded);
              final prev = _traffic;
              final upTotal = (decoded['uploadTotal'] as num?)?.toInt();
              final downTotal = (decoded['downloadTotal'] as num?)?.toInt();
              final connLen = (decoded['connections'] as List?)?.length;
              if (upTotal != null || downTotal != null || connLen != null) {
                _traffic = TrafficStats(
                  running: prev?.running ?? true,
                  up: upTotal ?? prev?.up ?? 0,
                  down: downTotal ?? prev?.down ?? 0,
                  connections: connLen ?? prev?.connections ?? entries.length,
                  balancer: prev?.balancer,
                );
                trafficRevision.value++;
              }
              controller.add(entries);
            } catch (_) {}
          },
          onError: (_) async {
            if (closed) return;
            final fallback = await fetchLiveConnections();
            if (!closed) controller.add(fallback);
            retryTimer?.cancel();
            retryTimer = Timer(const Duration(seconds: 2), connect);
          },
          onDone: () {
            if (closed) return;
            retryTimer?.cancel();
            retryTimer = Timer(const Duration(seconds: 2), connect);
          },
          cancelOnError: true,
        );
      } catch (_) {
        if (closed) return;
        final fallback = await fetchLiveConnections();
        if (!closed) controller.add(fallback);
        if (_tunnel.status.isActive) {
          retryTimer?.cancel();
          retryTimer = Timer(const Duration(seconds: 2), connect);
        }
      }
    }

    controller = StreamController<List<ConnectionEntry>>(
      onListen: () {
        unawaited(connect());
      },
      onCancel: () {
        closed = true;
        retryTimer?.cancel();
        wsSub?.cancel();
        unawaited(activeWs?.close().catchError((_) {}));
      },
    );
    return controller.stream;
  }

  /// Поток живых строк журнала через WebSocket `/logs`.
  Stream<String> watchLiveLogs({String level = ''}) {
    late final StreamController<String> controller;
    WebSocket? activeWs;
    StreamSubscription<dynamic>? wsSub;
    Timer? retryTimer;
    var closed = false;

    Future<void> connect() async {
      if (closed || !_tunnel.status.isActive) return;
      final path = level.trim().isNotEmpty
          ? '/logs?level=${Uri.encodeQueryComponent(level.trim())}'
          : '/logs';
      try {
        final ws = await WebSocket.connect(
          _clashWsUri(path).toString(),
        ).timeout(const Duration(seconds: 3));
        if (closed) {
          await ws.close();
          return;
        }
        activeWs = ws;
        wsSub = ws.listen(
          (raw) {
            if (closed || raw is! String) return;
            try {
              final decoded = jsonDecode(raw);
              if (decoded is Map) {
                final type = (decoded['type'] ?? 'info').toString().trim().toUpperCase();
                final payload = (decoded['payload'] ?? '').toString().trimRight();
                if (payload.isNotEmpty) {
                  controller.add('[$type] $payload');
                }
                return;
              }
            } catch (_) {}
            if (raw.trim().isNotEmpty) {
              controller.add(raw.trimRight());
            }
          },
          onError: (_) {
            if (closed) return;
            retryTimer?.cancel();
            retryTimer = Timer(const Duration(seconds: 2), connect);
          },
          onDone: () {
            if (closed) return;
            retryTimer?.cancel();
            retryTimer = Timer(const Duration(seconds: 2), connect);
          },
          cancelOnError: true,
        );
      } catch (_) {
        if (!closed && _tunnel.status.isActive) {
          retryTimer?.cancel();
          retryTimer = Timer(const Duration(seconds: 3), connect);
        }
      }
    }

    controller = StreamController<String>(
      onListen: () {
        unawaited(connect());
      },
      onCancel: () {
        closed = true;
        retryTimer?.cancel();
        wsSub?.cancel();
        unawaited(activeWs?.close().catchError((_) {}));
      },
    );
    return controller.stream;
  }

  /// Получает список активных соединений через Clash API или из журнала ядра
  /// без вызова глобального `notifyListeners()`.
  Future<List<ConnectionEntry>> fetchLiveConnections() async {
    if (_tunnel.status.isActive) {
      final client = HttpClient()
        ..connectionTimeout = const Duration(milliseconds: 800)
        ..idleTimeout = const Duration(milliseconds: 800);
      try {
        final req = await client
            .getUrl(_clashHttpUri('/connections'))
            .timeout(const Duration(milliseconds: 800));
        final resp = await req.close().timeout(const Duration(milliseconds: 800));
        if (resp.statusCode == 200) {
          final body = await resp
              .transform(utf8.decoder)
              .join()
              .timeout(const Duration(milliseconds: 800));
          final decoded = jsonDecode(body);
          if (decoded is Map) {
            final result = _parseConnectionsSnapshot(decoded);
            if (result.isNotEmpty) return result;
          }
        } else {
          await resp.drain<void>();
        }
      } catch (_) {
        // Clash API недоступен — переходим на чтение журнала ядра.
      } finally {
        client.close(force: true);
      }
    }

    try {
      final rawLogs = await bridge.logs(limit: 400);
      return _parseConnectionsFromLogs(rawLogs);
    } catch (_) {
      return const [];
    }
  }

  /// Назначает приложению конкретный outbound: proxy / direct / desync / block.
  /// Пустая строка убирает точечное правило — приложение наследует общий режим.
  Future<void> setAppRoute(String packageName, String outbound) async {
    final routes = Map<String, String>.from(_settings.appRoutes);
    if (outbound.isEmpty) {
      routes.remove(packageName);
    } else {
      routes[packageName] = outbound;
    }
    await _update(_settings.copyWith(appRoutes: routes));
    if (_tunnel.status.isActive) {
      await _restartActiveTunnel();
    }
  }

  static Uint8List _buildTlsClientHello(String sni) {
    final rng = Random();
    final exts = BytesBuilder(copy: false);

    final cleanSni = sni.trim();
    if (cleanSni.isNotEmpty && InternetAddress.tryParse(cleanSni) == null) {
      final hostBytes = ascii.encode(cleanSni);
      final nameListLen = hostBytes.length + 3;
      final extLen = nameListLen + 2;
      exts.add([
        0x00, 0x00,
        (extLen >> 8) & 0xff, extLen & 0xff,
        (nameListLen >> 8) & 0xff, nameListLen & 0xff,
        0x00,
        (hostBytes.length >> 8) & 0xff, hostBytes.length & 0xff,
        ...hostBytes,
      ]);
    }

    exts.add(const [
      0x00, 0x10, 0x00, 0x0e, 0x00, 0x0c,
      0x02, 0x68, 0x32,
      0x08, 0x68, 0x74, 0x74, 0x70, 0x2f, 0x31, 0x2e, 0x31,
    ]);
    exts.add(const [0x00, 0x17, 0x00, 0x00, 0xff, 0x01, 0x00, 0x01, 0x00]);
    exts.add(const [
      0x00, 0x0a, 0x00, 0x08, 0x00, 0x06,
      0x00, 0x1d, 0x00, 0x17, 0x00, 0x18,
    ]);
    exts.add(const [0x00, 0x0b, 0x00, 0x02, 0x01, 0x00]);
    exts.add(const [
      0x00, 0x0d, 0x00, 0x12, 0x00, 0x10,
      0x04, 0x03, 0x05, 0x03, 0x06, 0x03,
      0x08, 0x04, 0x08, 0x05, 0x08, 0x06,
      0x04, 0x01, 0x08, 0x07,
    ]);
    exts.add(const [0x00, 0x2b, 0x00, 0x05, 0x04, 0x03, 0x04, 0x03, 0x03]);
    exts.add(const [0x00, 0x2d, 0x00, 0x02, 0x01, 0x01]);
    final keyShare = List<int>.generate(32, (_) => rng.nextInt(256));
    keyShare[0] &= 248;
    keyShare[31] = (keyShare[31] & 127) | 64;
    exts.add([
      0x00, 0x33, 0x00, 0x26, 0x00, 0x24, 0x00, 0x1d, 0x00, 0x20,
      ...keyShare,
    ]);

    final extBytes = exts.takeBytes();
    final body = BytesBuilder(copy: false);
    body.add(const [0x03, 0x03]);
    body.add(List<int>.generate(32, (_) => rng.nextInt(256)));
    body.addByte(32);
    body.add(List<int>.generate(32, (_) => rng.nextInt(256)));
    body.add(const [
      0x00, 0x12,
      0x13, 0x01, 0x13, 0x02, 0x13, 0x03,
      0xc0, 0x2b, 0xc0, 0x2f, 0xc0, 0x2c,
      0xc0, 0x30, 0xcc, 0xa9, 0xcc, 0xaa,
    ]);
    body.add(const [0x01, 0x00]);
    body.add([(extBytes.length >> 8) & 0xff, extBytes.length & 0xff]);
    body.add(extBytes);

    final bodyBytes = body.takeBytes();
    final hsLen = bodyBytes.length;
    final recLen = hsLen + 4;
    final record = BytesBuilder(copy: false);
    record.add([
      0x16, 0x03, 0x01,
      (recLen >> 8) & 0xff, recLen & 0xff,
      0x01,
      (hsLen >> 16) & 0xff, (hsLen >> 8) & 0xff, hsLen & 0xff,
    ]);
    record.add(bodyBytes);
    return record.takeBytes();
  }

  /// Проверяет доступность и задержку до сервера профиля или участников балансировщика подписки.
  Future<int> pingProfile(String id, {bool coalesce = false}) async {
    final profile = _settings.profiles.where((p) => p.id == id).firstOrNull;
    if (profile == null || (profile.server.isEmpty && !profile.isSubscriptionBalancer)) {
      return -1;
    }
    _pingingIds.add(id);
    _bumpServerRevision(id);
    if (!coalesce && _sortByPing) {
      notifyListeners();
    }
    var result = -1;
    var recordPing = true;
    try {
      if (profile.isSubscriptionBalancer) {
        if (_tunnel.status.isActive && _settings.selectedProfileId == id) {
          final winnerId = _activeBalancerWinner?.id;
          if (winnerId != null) {
            final tel = _nodeTelemetry[winnerId];
            if (tel != null && tel.rttMs > 0 && !tel.quarantined) {
              result = tel.rttMs;
            }
          }
          if (result < 0) {
            result = await _probeClashProxyDelay('proxy');
          }
        }
        if (result < 0) {
          final members = profile.subscriptionBalancerMembers.take(6).toList(growable: false);
          if (members.isNotEmpty) {
            final probes = await Future.wait([
              for (final member in members) _probeSingleProfile(member),
            ]);
            var best = -1;
            for (final probe in probes) {
              if (probe.rtt > 0 && (best < 0 || probe.rtt < best)) {
                best = probe.rtt;
              }
            }
            result = best;
          }
        }
      } else {
        if (_tunnel.status.isActive && _nodeTelemetry.containsKey(id)) {
          final tel = _nodeTelemetry[id]!;
          final anyAlive = _nodeTelemetry.values.any((t) => t.rttMs > 0 && !t.quarantined);
          if (tel.rttMs > 0 && !tel.quarantined) {
            result = tel.rttMs;
            return result;
          } else if (anyAlive && (tel.quarantined || tel.lossPenaltyMs > 0)) {
            result = -1;
            return result;
          }
        }
        final probe = await _probeSingleProfile(profile);
        result = probe.rtt;
        recordPing = probe.recordPing;
        if (!recordPing) {
          _pings.remove(id);
        }
      }
    } catch (_) {
      result = -1;
    } finally {
      if (result < 0 && _tunnel.status.isActive && (_urlTestPing ?? -1) > 0) {
        if (_settings.selectedProfileId == id || _activeBalancerWinner?.id == id) {
          result = _urlTestPing!;
          recordPing = true;
        }
      }
      if (recordPing) {
        _pings[id] = result;
      }
      _pingingIds.remove(id);
      _bumpServerRevision(id);
      if (_settings.balancer.multiServiceEnabled) {
        _refreshMultiServicePreview();
      }
      if (coalesce) {
        _schedulePingCoalescedNotify();
      } else if (_sortByPing) {
        notifyListeners();
      }
    }
    return result;
  }

  /// Выполняет изолированный замер RTT до одиночного узла (TCP+TLS ClientHello / QUIC / Clash API).
  Future<({int rtt, bool recordPing})> _probeSingleProfile(Profile profile) async {
    if (profile.server.isEmpty) return (rtt: -1, recordPing: true);
    var result = -1;
    var recordPing = true;
    Socket? socket;
    try {
      // Если профиль использует цепочку прокси (detour), проверяем первый входной узел цепочки
      var targetHost = profile.server.trim();
      var targetPort = profile.port;
      var hopType = profile.type.toLowerCase();
      var hopTransport = profile.transport.toLowerCase();
      var hopQuic = profile.extra['quic'] == true ||
          profile.extra['network']?.toString().toLowerCase() == 'udp';
      var useTlsProbe = profile.hasTls &&
          hopType != 'hysteria2' &&
          hopType != 'hysteria' &&
          hopType != 'tuic' &&
          hopType != 'masque' &&
          hopType != 'wireguard';
      var probeSni = profile.sni.trim().isNotEmpty ? profile.sni.trim() : targetHost;

      final chain = profile.extra['chain_outbounds'];
      if (chain is List && chain.isNotEmpty && chain.last is Map) {
        final entryHop = chain.last as Map;
        final h = (entryHop['server'] ?? '').toString().trim();
        final p = (entryHop['server_port'] as num?)?.toInt() ?? 0;
        if (h.isNotEmpty && p > 0) {
          targetHost = h;
          targetPort = p;
          hopType = (entryHop['type'] ?? '').toString().toLowerCase();
          final hopTr = entryHop['transport'];
          hopTransport = hopTr is Map
              ? (hopTr['type'] ?? 'tcp').toString().toLowerCase()
              : (hopTr is String ? hopTr.toLowerCase() : 'tcp');
          hopQuic = entryHop['quic'] == true ||
              entryHop['network']?.toString().toLowerCase() == 'udp';
          final hopTls = entryHop['tls'];
          if (hopTls is Map && hopTls['enabled'] == true) {
            useTlsProbe = hopType != 'hysteria2' &&
                hopType != 'hysteria' &&
                hopType != 'tuic' &&
                hopType != 'masque' &&
                hopType != 'wireguard';
            final hopSni = (hopTls['server_name'] ?? '').toString().trim();
            probeSni = hopSni.isNotEmpty ? hopSni : targetHost;
          } else {
            useTlsProbe = false;
          }
        }
      }

      final isQuicProbe = hopType == 'hysteria2' ||
          hopType == 'hysteria' ||
          hopType == 'tuic' ||
          hopType == 'masque' ||
          hopTransport == 'quic' ||
          (hopType == 'naive' && hopQuic);

      // WDTT / CSQTT / qWDTT устанавливает сессию поверх DTLS/TURN/VK API, поэтому
      // прямой TCP connect до IP сервера (особенно в мобильной сети с белыми списками)
      // даёт ложный отказ: при активном туннеле измеряем через Clash API, оффлайн — не рисуем X.
      if (hopType == 'wdtt') {
        if (_tunnel.status.isActive) {
          final clashTag = _resolveLoadedClashProxyTag(profile.id);
          if (clashTag != null) {
            result = await _probeClashProxyDelay(clashTag);
          }
        }
        return (rtt: result, recordPing: result >= 0);
      }

      // Резолвим IP заранее вне замера RTT (IPv4 приоритетнее IPv6 для dual-stack сетей)
      final targetAddresses = <InternetAddress>[];
      final parsedIp = InternetAddress.tryParse(targetHost);
      if (parsedIp != null) {
        targetAddresses.add(parsedIp);
      } else {
        final resolved = await InternetAddress.lookup(targetHost)
            .timeout(const Duration(milliseconds: 2000));
        targetAddresses.addAll(resolved.where((a) => a.type == InternetAddressType.IPv4));
        targetAddresses.addAll(resolved.where((a) => a.type == InternetAddressType.IPv6));
      }

      Future<int> probeTcpTls() async {
        final targets = targetAddresses.isEmpty
            ? <Object>[targetHost]
            : targetAddresses.take(2).toList();
        for (final connectTarget in targets) {
          Socket? attemptSocket;
          try {
            final sw = Stopwatch()..start();
            attemptSocket = await Socket.connect(
              connectTarget,
              targetPort,
              timeout: const Duration(milliseconds: 2200),
            );
            socket = attemptSocket;
            sw.stop();
            final tcpMs = sw.elapsedMilliseconds.clamp(1, 9999);

            if (useTlsProbe) {
              attemptSocket.add(_buildTlsClientHello(probeSni));
              final chunk = await attemptSocket.first.timeout(const Duration(milliseconds: 2200));
              if (chunk.length >= 2 && chunk[0] == 0x16 && chunk[1] == 0x03) {
                return tcpMs;
              }
              attemptSocket.destroy();
              socket = null;
              continue;
            }
            return tcpMs;
          } catch (_) {
            attemptSocket?.destroy();
            if (identical(socket, attemptSocket)) socket = null;
          }
        }
        return -1;
      }

      Future<int> probeQuicTargets() async {
        for (final addr in targetAddresses.take(2)) {
          final r = await _probeQuicLatency(addr, targetPort);
          if (r > 0) return r;
        }
        return -1;
      }

      if (hopType == 'wireguard') {
        if (_tunnel.status.isActive) {
          final clashTag = _resolveLoadedClashProxyTag(profile.id);
          if (clashTag != null) {
            result = await _probeClashProxyDelay(clashTag);
          }
        }
        if (result < 0) {
          if (targetAddresses.isEmpty) {
            result = -1;
          } else {
            recordPing = false;
          }
        }
      } else if (isQuicProbe && targetAddresses.isNotEmpty) {
        result = await probeQuicTargets();
        if (result < 0 && hopType == 'naive') {
          result = await probeTcpTls();
        }
      } else if (hopType == 'naive' && targetAddresses.isNotEmpty) {
        final completer = Completer<int>();
        var pending = 2;
        void handleProbe(int r) {
          pending--;
          if (r > 0 && !completer.isCompleted) {
            completer.complete(r);
          } else if (pending == 0 && !completer.isCompleted) {
            completer.complete(-1);
          }
        }

        unawaited(probeQuicTargets().then(handleProbe));
        unawaited(probeTcpTls().then(handleProbe));
        result = await completer.future;
      } else {
        result = await probeTcpTls();
      }
      if (hopType != 'wireguard' && result < 0 && _tunnel.status.isActive) {
        final clashTag = _resolveLoadedClashProxyTag(profile.id);
        if (clashTag != null) {
          result = await _probeClashProxyDelay(clashTag);
        }
      }
    } catch (_) {
      result = -1;
    } finally {
      socket?.destroy();
    }
    return (rtt: result, recordPing: recordPing);
  }

  String? _resolveLoadedClashProxyTag(String profileId) {
    final sel = selectedProfile;
    if (sel != null) {
      if (sel.id == profileId &&
          ((!sel.id.startsWith('auto:') && sel.type != 'urltest') ||
              sel.isSubscriptionBalancer)) {
        return 'proxy';
      }
      if (sel.id.startsWith('auto:') || sel.type == 'urltest') {
        final candidates = RuntimeConfig.resolveAutoCandidates(
          sel,
          _settings.visibleProfiles,
          activeNetworkType: _lastNetType,
          subscriptions: _settings.visibleSubscriptions,
          balancer: _settings.balancer,
        );
        final idx = candidates.indexWhere((c) => c.id == profileId);
        if (idx >= 0) return 'auto-srv-$idx';
      }
    }
    final pinnedVal = 'profile:$profileId';
    if (_settings.appRoutes.values.contains(pinnedVal) ||
        _settings.serviceRoutes.values.contains(pinnedVal)) {
      return 'srv-$profileId';
    }
    return null;
  }

  Future<int> _probeClashProxyDelay(String proxyTag) async {
    final client = HttpClient()..connectionTimeout = const Duration(milliseconds: 1200);
    try {
      final configuredUrl = _settings.balancer.url.trim();
      final probeUrl = (configuredUrl.startsWith('http://') || configuredUrl.startsWith('https://'))
          ? configuredUrl
          : 'http://cp.cloudflare.com/generate_204';
      final uri = Uri.parse(
        'http://127.0.0.1:19090/proxies/${Uri.encodeComponent(proxyTag)}/delay'
        '?timeout=3500&url=${Uri.encodeQueryComponent(probeUrl)}',
      );
      final req = await client.getUrl(uri).timeout(const Duration(milliseconds: 3800));
      final resp = await req.close().timeout(const Duration(milliseconds: 3800));
      if (resp.statusCode != 200) {
        await resp.drain<void>();
        return -1;
      }
      final body = await resp.transform(utf8.decoder).join().timeout(
            const Duration(milliseconds: 1000),
          );
      final decoded = jsonDecode(body);
      if (decoded is Map && decoded['delay'] is num) {
        final ms = (decoded['delay'] as num).toInt();
        return ms > 0 ? ms : -1;
      }
      return -1;
    } catch (_) {
      return -1;
    } finally {
      client.close(force: true);
    }
  }

  /// Проверяет доступность и RTT до QUIC-сервера (NaiveProxy QUIC, Hysteria2, TUIC, MASQUE)
  /// путём отправки 1200-байтного пакета QUIC Long Header (RFC 9000 Version Negotiation Probe)
  /// и замера времени прихода ответного пакета от сервера по UDP.
  Future<int> _probeQuicLatency(InternetAddress target, int port) async {
    RawDatagramSocket? udp;
    Timer? retryTimer;
    Timer? timeoutTimer;
    try {
      final bindAddr = target.type == InternetAddressType.IPv6
          ? InternetAddress.anyIPv6
          : InternetAddress.anyIPv4;
      udp = await RawDatagramSocket.bind(bindAddr, 0);

      // RFC 9000 Section 6 & 14.1: 1200-byte Long Header packet with reserved version 0x0a0a0a0a
      final pkt = Uint8List(1200);
      pkt[0] = 0xc0; // Header Form = 1 (Long), Fixed Bit = 1
      pkt[1] = 0x0a;
      pkt[2] = 0x0a;
      pkt[3] = 0x0a;
      pkt[4] = 0x0a;
      pkt[5] = 0x08; // DCID len = 8
      for (var i = 0; i < 8; i++) {
        pkt[6 + i] = 0x10 + i;
      }
      pkt[14] = 0x08; // SCID len = 8
      for (var i = 0; i < 8; i++) {
        pkt[15 + i] = 0x20 + i;
      }

      final completer = Completer<int>();
      var sw = Stopwatch()..start();

      udp.listen(
        (event) {
          if (event != RawSocketEvent.read || completer.isCompleted) return;
          final dg = udp?.receive();
          if (dg == null || dg.data.isEmpty) return;
          // Ответ QUIC Long Header (Version Negotiation / Initial / Retry) имеет старший бит 0x80
          if ((dg.data[0] & 0x80) != 0) {
            sw.stop();
            completer.complete(sw.elapsedMilliseconds.clamp(1, 9999));
          }
        },
        onError: (_) {
          if (!completer.isCompleted) completer.complete(-1);
        },
      );

      udp.send(pkt, target, port);
      retryTimer = Timer(const Duration(milliseconds: 900), () {
        if (!completer.isCompleted && udp != null) {
          sw = Stopwatch()..start();
          udp.send(pkt, target, port);
        }
      });
      timeoutTimer = Timer(const Duration(milliseconds: 2200), () {
        if (!completer.isCompleted) completer.complete(-1);
      });

      return await completer.future;
    } catch (_) {
      return -1;
    } finally {
      retryTimer?.cancel();
      timeoutTimer?.cancel();
      udp?.close();
    }
  }

  /// Пингует все серверы (или серверы конкретной подписки) пулом из 8 параллельных
  /// воркеров (освободившийся слот сразу берёт следующий сервер) с коалесценцией UI.
  Future<void> pingAllProfiles({String? subscriptionId}) async {
    if (_pingingAll) return;
    final sub = subscriptionId == null
        ? null
        : _settings.subscriptions.where((s) => s.id == subscriptionId).firstOrNull;
    final targets = subscriptionId == null
        ? _settings.visibleProfiles
        : (sub != null
            ? effectiveProfilesForSubscription(sub)
            : _settings.profilesForSubscription(subscriptionId));
    if (targets.isEmpty) return;

    _pingingAll = true;
    notifyListeners();

    try {
      const concurrency = 8;
      var cursor = 0;
      Future<void> worker() async {
        while (true) {
          final idx = cursor++;
          if (idx >= targets.length) break;
          await pingProfile(targets[idx].id, coalesce: true);
        }
      }

      final workerCount = targets.length < concurrency ? targets.length : concurrency;
      await Future.wait(List.generate(workerCount, (_) => worker()));

      // Если текущий выбранный сервер недоступен или не выбран — автоматически выбираем самый быстрый рабочий
      Profile? best;
      var bestPing = -1;
      for (final candidate in targets) {
        final p = _pings[candidate.id];
        if (p != null && p >= 0 && (bestPing < 0 || p < bestPing)) {
          bestPing = p;
          best = candidate;
        }
      }
      final currentPing = _pings[_settings.selectedProfileId];
      if (best != null &&
          (_settings.selectedProfileId.isEmpty || (currentPing != null && currentPing < 0))) {
        await selectProfile(best.id);
      }
    } finally {
      _pingCoalesceTimer?.cancel();
      _pingingAll = false;
      notifyListeners();
    }
  }

  /// Обрабатывает внешние команды из нативного слоя (Intent `--es cmd ...`).
  Future<void> _handleExternalCommand(String cmd) async {
    switch (cmd.trim()) {
      case 'connect':
        if (!_tunnel.status.isActive && !_tunnel.status.isBusy) {
          await toggleTunnel();
        }
      case 'disconnect':
        if (_tunnel.status.isActive && !_tunnel.status.isBusy) {
          await toggleTunnel();
        }
      case 'toggle':
        await toggleTunnel();
      case 'next_server':
        final list = sortProfiles(_settings.profiles);
        if (list.length > 1) {
          final idx = list.indexWhere((p) => p.id == _settings.selectedProfileId);
          final next = list[(idx + 1) % list.length];
          await selectProfile(next.id);
        }
      case 'mode:desync':
        await setRoutingMode(RoutingMode.desync);
      case 'mode:rules':
        await setRoutingMode(RoutingMode.rules);
      case 'mode:global':
        await setRoutingMode(RoutingMode.global);
      case 'ping_all':
        await pingAllProfiles();
      case 'refresh_sub':
        if (_settings.subscriptions.isNotEmpty) {
          await fetchSubscription(_settings.subscriptions.first.id);
        }
      case 'subscriptions_update':
        unawaited(refreshAllSubscriptions());
      case 'subscriptions_update_cancel':
        cancelSubscriptionsUpdate();
      case 'resources_update':
        unawaited(refreshAllResources());
      case 'resources_update_cancel':
        cancelResourcesUpdate();
      case 'fallback_to_vpn':
        if (Platform.isAndroid &&
            _settings.rootFallbackToVpn &&
            !_forceVpnFallbackThisSession) {
          _forceVpnFallbackThisSession = true;
          notifyListeners();
          if (_tunnel.status.isActive) {
            await _restartActiveTunnel();
          } else if (!_tunnel.status.isBusy) {
            await toggleTunnel(fromFallback: true);
          }
        }
      case 'network_restored':
        unawaited(_onNetworkRestored());
      case 'network_changed':
        unawaited(_onNetworkChanged());
    }
  }

  /// Принудительно обновляет подписку по её ID без отключения активного VPN-туннеля.
  Future<int> refreshSubscription(String id) {
    return fetchSubscription(id);
  }

  /// Версия нативного ядра.
  Future<String> coreVersion() async {
    final v = await bridge.coreVersion();
    _installedCoreVersion = v.replaceFirst(RegExp(r'^v'), '').trim();
    return v;
  }

  static bool _isPrerelease(String v) {
    final clean = v.trim().replaceFirst(RegExp(r'^v', caseSensitive: false), '');
    final withoutBuild = clean.split('+').first;
    return withoutBuild.contains('-');
  }

  static int _majorOfVersion(String v) {
    final clean = v.trim().replaceFirst(RegExp(r'^v', caseSensitive: false), '');
    final core = clean.split('+').first.split('-').first;
    final parts = core.split('.');
    return parts.isNotEmpty ? (int.tryParse(parts.first) ?? 0) : 0;
  }

  static int compareSemver(String a, String b) {
    String strip(String s) =>
        s.trim().replaceFirst(RegExp(r'^v', caseSensitive: false), '').split('+').first;
    final sa = strip(a);
    final sb = strip(b);
    final idxA = sa.indexOf('-');
    final idxB = sb.indexOf('-');
    final coreA = idxA >= 0 ? sa.substring(0, idxA) : sa;
    final coreB = idxB >= 0 ? sb.substring(0, idxB) : sb;
    final preA = idxA >= 0 ? sa.substring(idxA + 1) : '';
    final preB = idxB >= 0 ? sb.substring(idxB + 1) : '';

    final numsA = coreA.split('.');
    final numsB = coreB.split('.');
    final len = numsA.length > numsB.length ? numsA.length : numsB.length;
    for (var i = 0; i < len; i++) {
      final na = i < numsA.length ? (int.tryParse(numsA[i]) ?? 0) : 0;
      final nb = i < numsB.length ? (int.tryParse(numsB[i]) ?? 0) : 0;
      if (na != nb) return na.compareTo(nb);
    }

    if (preA.isEmpty && preB.isEmpty) return 0;
    if (preA.isEmpty) return 1;
    if (preB.isEmpty) return -1;

    final pa = preA.split('.');
    final pb = preB.split('.');
    final preLen = pa.length > pb.length ? pa.length : pb.length;
    for (var i = 0; i < preLen; i++) {
      if (i >= pa.length) return -1;
      if (i >= pb.length) return 1;
      final ia = int.tryParse(pa[i]);
      final ib = int.tryParse(pb[i]);
      if (ia != null && ib != null) {
        if (ia != ib) return ia.compareTo(ib);
      } else if (ia != null) {
        return -1;
      } else if (ib != null) {
        return 1;
      } else {
        final cmp = pa[i].compareTo(pb[i]);
        if (cmp != 0) return cmp;
      }
    }
    return 0;
  }

  static int _compareSemver(String a, String b) => compareSemver(a, b);

  /// Вспомогательный запрос текста/JSON с автоповтором через туннель и напрямую.
  Future<String?> _fetchTextWithFallback(
    String url, {
    Map<String, String> headers = const {},
    Duration timeout = const Duration(seconds: 10),
  }) async {
    final modes = <bool>[
      if (_tunnel.status.isActive) true,
      false,
    ];
    for (final useProxy in modes) {
      final client = HttpClient()..connectionTimeout = timeout;
      if (useProxy) {
        client.findProxy = (_) => 'PROXY 127.0.0.1:2080';
      }
      try {
        var curr = url;
        for (var hop = 0; hop < 6; hop++) {
          final req = await client.getUrl(Uri.parse(curr)).timeout(timeout);
          req.headers.set('User-Agent', 'TachyonProxy/$installedAppVersion');
          headers.forEach(req.headers.set);
          req.followRedirects = false;
          final resp = await req.close().timeout(timeout);
          if (resp.statusCode >= 300 && resp.statusCode < 400) {
            final loc = resp.headers.value(HttpHeaders.locationHeader);
            await resp.drain<void>();
            if (loc != null && loc.isNotEmpty) {
              curr = Uri.parse(curr).resolve(loc).toString();
              continue;
            }
          }
          if (resp.statusCode == 200) {
            return await resp.transform(utf8.decoder).join().timeout(timeout);
          }
          await resp.drain<void>();
          break;
        }
      } catch (_) {
        // Пробуем следующий режим
      } finally {
        client.close(force: true);
      }
    }
    return null;
  }

  Map<String, dynamic>? _pickGithubRelease(
    String rawBody, {
    required bool includePrereleases,
  }) {
    final decoded = jsonDecode(rawBody);
    final list = decoded is List
        ? decoded
        : (decoded is Map ? [decoded] : const <dynamic>[]);
    Map<String, dynamic>? best;
    var bestVer = '';
    for (final item in list) {
      if (item is! Map) continue;
      if (item['draft'] == true) continue;
      final tag = (item['tag_name'] ?? '').toString().trim();
      final ver = tag.replaceFirst(RegExp(r'^v', caseSensitive: false), '');
      if (ver.isEmpty || ver.toLowerCase() == 'latest') continue;
      final isPre = item['prerelease'] == true || _isPrerelease(ver);
      if (!includePrereleases && isPre) continue;
      if (best == null || compareSemver(ver, bestVer) > 0) {
        best = Map<String, dynamic>.from(item);
        bestVer = ver;
      }
    }
    return best;
  }

  /// Проверяет наличие новых релизов `tachyon-core` и `tachyon-proxy` на GitHub.
  Future<void> checkUpdates() async {
    if (_checkingUpdates) return;
    _checkingUpdates = true;
    _updateStatusText = 'Проверка релизов на GitHub...';
    _latestCoreSha256 = '';
    _latestApkSha256 = '';
    _latestIpaSha256 = '';
    _latestCoreMinAppVersion = '';
    _latestAppDownloadTag = '';
    notifyListeners();

    try {
      if (_installedAppVersion.isEmpty) {
        final nativeAppVer = _normalizeAppVersion(await bridge.appVersion());
        if (nativeAppVer.isNotEmpty) {
          _installedAppVersion = nativeAppVer;
        }
      }
      final currCore = await bridge.coreVersion();
      _installedCoreVersion = currCore.replaceFirst(RegExp(r'^v'), '').trim();
      final abi = await bridge.deviceAbi();
      final abiSuffix = switch (abi) {
        'armeabi-v7a' || 'armeabi' => 'armeabi-v7a',
        'x86_64' => 'x86_64',
        _ => 'arm64-v8a',
      };
      final chan = _settings.updateChannel;
      final includeBetaApp = chan == 'beta' ||
          (chan == 'auto' && _isPrerelease(installedAppVersion));
      final includeBetaCore = chan == 'beta' ||
          (chan == 'auto' &&
              (_isPrerelease(installedAppVersion) ||
                  _isPrerelease(_installedCoreVersion)));

      // 1. Проверяем последний релиз ядра Dushnilin/tachyon-core с учётом канала
      final coreUrl = includeBetaCore
          ? 'https://api.github.com/repos/Dushnilin/tachyon-core/releases?per_page=15'
          : 'https://api.github.com/repos/Dushnilin/tachyon-core/releases/latest';
      final coreBody = await _fetchTextWithFallback(
        coreUrl,
        headers: const {'Accept': 'application/vnd.github+json'},
      );
      if (coreBody != null) {
        final rel = _pickGithubRelease(
          coreBody,
          includePrereleases: includeBetaCore,
        );
        if (rel != null && rel['tag_name'] != null) {
          _latestCoreVersion = rel['tag_name']
              .toString()
              .replaceFirst(RegExp(r'^v'), '')
              .trim();
          final assets = rel['assets'];
          if (assets is List) {
            for (final a in assets) {
              if (a is Map) {
                final name = (a['name'] ?? '').toString().toLowerCase();
                final dlUrl = (a['browser_download_url'] ?? '').toString();
                if (dlUrl.isNotEmpty &&
                    name.endsWith('.so') &&
                    name.contains(abiSuffix.toLowerCase())) {
                  _latestCoreSoUrl = dlUrl;
                  break;
                }
              }
            }
          }
        }
      }

      // 2. Проверяем version.json и релизы Dushnilin/tachyon-proxy с учётом канала
      final ts = DateTime.now().millisecondsSinceEpoch;
      final verBody = await _fetchTextWithFallback(
            'https://github.com/Dushnilin/tachyon-proxy/releases/download/latest/version.json?t=$ts',
            headers: const {'Cache-Control': 'no-cache'},
          ) ??
          await _fetchTextWithFallback(
            'https://github.com/Dushnilin/tachyon-proxy/releases/latest/download/version.json?t=$ts',
            headers: const {'Cache-Control': 'no-cache'},
          );
      if (verBody != null) {
        final json = jsonDecode(verBody);
        if (json is Map) {
          final av = (json['app_version'] ?? '')
              .toString()
              .replaceFirst(RegExp(r'^v'), '')
              .trim();
          final cv = (json['core_version'] ?? '')
              .toString()
              .replaceFirst(RegExp(r'^v'), '')
              .trim();
          final minApp = (json['min_app_version'] ?? '')
              .toString()
              .replaceFirst(RegExp(r'^v'), '')
              .trim();
          if (minApp.isNotEmpty) _latestCoreMinAppVersion = minApp;
          if (av.isNotEmpty && (includeBetaApp || !_isPrerelease(av))) {
            _latestAppVersion = av;
          }
          if (cv.isNotEmpty &&
              (includeBetaCore || !_isPrerelease(cv)) &&
              (_latestCoreVersion.isEmpty ||
                  _compareSemver(cv, _latestCoreVersion) > 0)) {
            _latestCoreVersion = cv;
          }
          _latestCoreSha256 = _extractSha256FromVersionJson(
            json,
            abiSuffix,
            kind: 'core',
          );
          _latestApkSha256 = _extractSha256FromVersionJson(
            json,
            abiSuffix,
            kind: 'apk',
          );
          _latestIpaSha256 = _extractSha256FromVersionJson(
            json,
            abiSuffix,
            kind: 'ipa',
          );
        }
      }

      final appRelUrl = includeBetaApp
          ? 'https://api.github.com/repos/Dushnilin/tachyon-proxy/releases?per_page=15'
          : 'https://api.github.com/repos/Dushnilin/tachyon-proxy/releases/latest';
      final appBody = await _fetchTextWithFallback(
        appRelUrl,
        headers: const {'Accept': 'application/vnd.github+json'},
      );
      if (appBody != null) {
        final rel = _pickGithubRelease(
          appBody,
          includePrereleases: includeBetaApp,
        );
        if (rel != null && rel['tag_name'] != null) {
          final rawTag = rel['tag_name'].toString().trim();
          final ver = rawTag.replaceFirst(RegExp(r'^v'), '').trim();
          if (ver.isNotEmpty &&
              (_latestAppVersion.isEmpty ||
                  _compareSemver(ver, _latestAppVersion) >= 0)) {
            _latestAppVersion = ver;
            _latestAppDownloadTag = rawTag;
          }
        }
      }

      if (_latestAppVersion.isEmpty) _latestAppVersion = installedAppVersion;
      if (_latestCoreVersion.isEmpty) _latestCoreVersion = _installedCoreVersion;

      if (hasCoreUpdate || hasAppUpdate) {
        _updateStatusText =
            'Доступно обновление ($chan): Приложение v$_latestAppVersion · Ядро v$_latestCoreVersion';
      } else {
        _updateStatusText =
            'Установлены актуальные версии ($chan): Приложение v$installedAppVersion · Ядро v$_installedCoreVersion';
      }
    } catch (e) {
      _updateStatusText = 'Не удалось проверить обновления: $e';
    } finally {
      _checkingUpdates = false;
      notifyListeners();
    }
  }

  static String _normalizeSha256Hex(Object? raw) {
    if (raw is! String) return '';
    final s = raw.trim().toLowerCase();
    return RegExp(r'^[0-9a-f]{64}$').hasMatch(s) ? s : '';
  }

  static String _extractSha256FromVersionJson(
    Map json,
    String abiSuffix, {
    required String kind,
  }) {
    final shortAbi = switch (abiSuffix) {
      'armeabi-v7a' => 'armv7',
      'x86_64' => 'x86_64',
      _ => 'arm64',
    };
    final candidateKeys = switch (kind) {
      'core' => <String>[
        'core_sha256',
        'so_sha256',
        'core_sha256_$abiSuffix',
        'core_sha256_$shortAbi',
        'so_sha256_$abiSuffix',
        'so_sha256_$shortAbi',
      ],
      'ipa' => <String>[
        'ipa_sha256',
        'ios_sha256',
        'ipa_sha256_ios',
        'sha256',
      ],
      _ => <String>[
        'apk_sha256',
        'apk_sha256_$abiSuffix',
        'apk_sha256_$shortAbi',
        'sha256',
      ],
    };
    final mapLookupKeys = switch (kind) {
      'core' => <String>[
        'core_$abiSuffix',
        'core_$shortAbi',
        'so_$abiSuffix',
        'so_$shortAbi',
        abiSuffix,
        shortAbi,
        'core',
        'so',
      ],
      'ipa' => <String>['ipa_ios', 'ipa', 'ios'],
      _ => <String>[
        'apk_$abiSuffix',
        'apk_$shortAbi',
        abiSuffix,
        shortAbi,
        'apk',
      ],
    };
    for (final key in candidateKeys) {
      final val = json[key];
      final direct = _normalizeSha256Hex(val);
      if (direct.isNotEmpty) return direct;
      if (val is Map) {
        for (final mk in mapLookupKeys) {
          final nested = _normalizeSha256Hex(val[mk]);
          if (nested.isNotEmpty) return nested;
        }
      }
    }
    if (kind == 'core' && json['sha256'] is Map) {
      final m = json['sha256'] as Map;
      for (final mk in <String>[
        'core_$abiSuffix',
        'core_$shortAbi',
        'so_$abiSuffix',
        'so_$shortAbi',
        'core',
        'so',
      ]) {
        final nested = _normalizeSha256Hex(m[mk]);
        if (nested.isNotEmpty) return nested;
      }
    }
    return '';
  }

  static Future<bool> _verifyFileSha256(
    File file,
    String? expectedSha256,
  ) async {
    final expected = expectedSha256?.trim().toLowerCase() ?? '';
    if (expected.isEmpty) return true;
    if (!RegExp(r'^[0-9a-f]{64}$').hasMatch(expected)) return false;
    final digest = await sha256.bind(file.openRead()).first;
    return digest.toString().toLowerCase() == expected;
  }

  /// Вспомогательный загрузчик файлов с поддержкой GitHub-редиректов,
  /// автоматическим переключением туннель/напрямую и прогресс-баром.
  Future<bool> _downloadUpdateFile(
    String url,
    File targetFile,
    String label, {
    String? expectedSha256,
  }) async {
    _updateStatusText = '$label...';
    _updateProgress = 0.05;
    notifyListeners();

    final proxyModes = <bool>[
      if (_tunnel.status.isActive) true,
      false,
    ];

    for (final useProxy in proxyModes) {
      final client = HttpClient()..connectionTimeout = const Duration(seconds: 15);
      if (useProxy) {
        client.findProxy = (_) => 'PROXY 127.0.0.1:2080';
      }

      IOSink? sink;
      try {
        final ts = DateTime.now().millisecondsSinceEpoch;
        var currUrl = url.contains('?') ? '$url&t=$ts' : '$url?t=$ts';
        HttpClientResponse? resp;
        for (var i = 0; i < 8; i++) {
          final req = await client
              .getUrl(Uri.parse(currUrl))
              .timeout(const Duration(seconds: 15));
          req.headers.set('User-Agent', 'TachyonProxy/$installedAppVersion');
          req.headers.set('Cache-Control', 'no-cache, no-store, must-revalidate');
          req.headers.set('Pragma', 'no-cache');
          req.followRedirects = false;
          resp = await req.close().timeout(const Duration(seconds: 20));
          if (resp.statusCode >= 300 && resp.statusCode < 400) {
            final loc = resp.headers.value(HttpHeaders.locationHeader);
            await resp.drain<void>();
            if (loc != null && loc.isNotEmpty) {
              currUrl = Uri.parse(currUrl).resolve(loc).toString();
              continue;
            }
          }
          break;
        }
        if (resp == null || resp.statusCode != 200) {
          await resp?.drain<void>();
          continue;
        }
        final total = resp.contentLength;
        var received = 0;
        var lastNotifiedPct = -1;
        var lastNotifiedMs = 0;
        final progressSw = Stopwatch()..start();
        final partFile = File('${targetFile.path}.part');
        sink = partFile.openWrite();
        await for (final chunk in resp.timeout(const Duration(seconds: 45))) {
          sink.add(chunk);
          received += chunk.length;
          final nowMs = progressSw.elapsedMilliseconds;
          var pct = -1;
          if (total > 0) {
            _updateProgress = (received / total).clamp(0.05, 0.98);
            pct = (_updateProgress * 100).round();
          } else {
            _updateProgress =
                (received / (25 * 1024 * 1024)).clamp(0.08, 0.95);
          }
          if ((pct != lastNotifiedPct && nowMs - lastNotifiedMs >= 100) ||
              nowMs - lastNotifiedMs >= 150) {
            lastNotifiedPct = pct;
            lastNotifiedMs = nowMs;
            final mb = (received / (1024 * 1024)).toStringAsFixed(1);
            if (total > 0) {
              final totalMb = (total / (1024 * 1024)).toStringAsFixed(1);
              _updateStatusText = '$label: $mb / $totalMb МБ ($pct%)';
            } else {
              _updateStatusText = '$label: скачано $mb МБ...';
            }
            notifyListeners();
          }
        }
        await sink.flush();
        await sink.close();
        sink = null;
        if (total > 0 && received != total) {
          try {
            if (partFile.existsSync()) partFile.deleteSync();
          } catch (_) {}
          continue;
        }
        if (partFile.existsSync() &&
            _verifyDownloadedBinary(partFile, targetFile.path) &&
            await _verifyFileSha256(partFile, expectedSha256)) {
          if (targetFile.existsSync()) {
            targetFile.deleteSync();
          }
          partFile.renameSync(targetFile.path);
          return true;
        }
        try {
          if (partFile.existsSync()) partFile.deleteSync();
        } catch (_) {}
      } catch (_) {
        // Пробуем следующий режим/зеркало
      } finally {
        try {
          await sink?.close();
        } catch (_) {}
        client.close(force: true);
      }
    }
    return false;
  }

  /// Проверяет целостность скачанного архива APK / IPA (ZIP-сигнатура + EOCD) или бинарника ядра `.so` (ELF).
  static bool _verifyDownloadedBinary(File file, String targetPath) {
    try {
      final len = file.lengthSync();
      final lower = targetPath.toLowerCase();
      if (lower.endsWith('.apk') || lower.endsWith('.ipa')) {
        if (len < 5 * 1024 * 1024) return false;
        final raf = file.openSync(mode: FileMode.read);
        try {
          final head = raf.readSync(4);
          if (head.length < 4 ||
              head[0] != 0x50 ||
              head[1] != 0x4B ||
              head[2] != 0x03 ||
              head[3] != 0x04) {
            return false;
          }
          final tailSize = len < 65558 ? len : 65558;
          raf.setPositionSync(len - tailSize);
          final tail = raf.readSync(tailSize);
          for (var i = tail.length - 22; i >= 0; i--) {
            if (tail[i] == 0x50 &&
                tail[i + 1] == 0x4B &&
                tail[i + 2] == 0x05 &&
                tail[i + 3] == 0x06) {
              return true;
            }
          }
          return false;
        } finally {
          raf.closeSync();
        }
      }
      if (lower.endsWith('.so')) {
        if (len < 1024 * 1024) return false;
        final raf = file.openSync(mode: FileMode.read);
        try {
          final head = raf.readSync(4);
          return head.length == 4 &&
              head[0] == 0x7F &&
              head[1] == 0x45 &&
              head[2] == 0x4C &&
              head[3] == 0x46;
        } finally {
          raf.closeSync();
        }
      }
      return len > 500000;
    } catch (_) {
      return false;
    }
  }

  /// Отдельное обновление ТОЛЬКО нативного ядра (`libtachyon.so`) через внутренний загрузчик.
  Future<void> updateEngineOnly() async {
    if (isAnyUpdateRunning) return;
    if (Platform.isIOS) {
      await updateAppOnly();
      return;
    }
    if (_latestCoreVersion.isNotEmpty &&
        _compareSemver(_latestCoreVersion, minRequiredCoreVersion) < 0) {
      _updateStatusText =
          'Для приложения v$installedAppVersion требуется ядро tachyon-core v$minRequiredCoreVersion или новее (на сервере: v$_latestCoreVersion)';
      notifyListeners();
      return;
    }
    if (_latestCoreVersion.isNotEmpty &&
        _majorOfVersion(_latestCoreVersion) > maxCompatibleCoreMajor) {
      _updateStatusText =
          'Ядро v$_latestCoreVersion имеет несовместимый ABI (major > $maxCompatibleCoreMajor) — сначала обновите приложение';
      notifyListeners();
      return;
    }
    if (_latestCoreMinAppVersion.isNotEmpty &&
        _compareSemver(installedAppVersion, _latestCoreMinAppVersion) < 0) {
      _updateStatusText =
          'Ядро v$_latestCoreVersion требует приложение v$_latestCoreMinAppVersion или новее (сейчас v$installedAppVersion)';
      notifyListeners();
      return;
    }
    _updatingEngine = true;
    _updateProgress = 0.02;
    _updateStatusText = 'Подготовка загрузчика ядра tachyon-core...';
    notifyListeners();

    try {
      final abi = await bridge.deviceAbi();
      final fDir = await bridge.filesDir();
      if (fDir.isEmpty) {
        _updateStatusText = 'Ошибка: каталог приложения недоступен';
        return;
      }
      final updateDir = Directory('$fDir/update');
      if (!updateDir.existsSync()) {
        updateDir.createSync(recursive: true);
      }

      final abiSuffix = switch (abi) {
        'armeabi-v7a' || 'armeabi' => 'armeabi-v7a',
        'x86_64' => 'x86_64',
        _ => 'arm64-v8a',
      };

      final soFile = File('${updateDir.path}/libtachyon.so');
      final candidateUrls = <String>[
        if (_latestCoreSoUrl.isNotEmpty) _latestCoreSoUrl,
        'https://github.com/Dushnilin/tachyon-core/releases/latest/download/libtachyon-$abiSuffix.so',
        'https://ghfast.top/https://github.com/Dushnilin/tachyon-core/releases/latest/download/libtachyon-$abiSuffix.so',
      ];

      var downloaded = false;
      for (final soUrl in candidateUrls) {
        downloaded = await _downloadUpdateFile(
          soUrl,
          soFile,
          'Скачивание ядра libtachyon ($abiSuffix)',
          expectedSha256: _latestCoreSha256,
        );
        if (downloaded) break;
      }

      if (!downloaded) {
        _updateStatusText =
            'Не удалось скачать бинарник ядра libtachyon-$abiSuffix.so с GitHub Releases';
        return;
      }

      _updateStatusText = 'Горячая установка нового ядра в загрузчик...';
      _updateProgress = 0.99;
      notifyListeners();
      if (_tunnel.status.isActive) {
        await bridge.stop();
      }
      final res = await bridge.installEngineSo(soFile.path);
      if (res == 'ok') {
        if (_latestCoreVersion.isNotEmpty) {
          _installedCoreVersion = _latestCoreVersion;
        }
        _updateProgress = 1.0;
        _updateStatusText =
            'Ядро tachyon-core v$_installedCoreVersion успешно обновлено — перезапуск...';
      } else if (res == 'requires_apk') {
        _updatingEngine = false;
        _updateStatusText =
            'Загрузчик .so требует обновления базового пакета — скачиваем и запускаем установку APK...';
        notifyListeners();
        await updateAppOnly();
        return;
      } else {
        _updateStatusText = 'Ошибка установки ядра: $res';
      }
    } catch (e) {
      _updateStatusText = 'Ошибка обновления ядра: $e';
    } finally {
      _updatingEngine = false;
      notifyListeners();
    }
  }

  /// Отдельное обновление ТОЛЬКО приложения (`APK` / `IPA`) через системный установщик.
  Future<void> updateAppOnly() async {
    if (isAnyUpdateRunning) return;
    _updatingApp = true;
    _updateProgress = 0.02;
    _updateStatusText = Platform.isIOS
        ? 'Подготовка загрузки пакета IPA...'
        : 'Подготовка загрузчика APK...';
    notifyListeners();

    try {
      final abi = await bridge.deviceAbi();
      final fDir = await bridge.filesDir();
      if (fDir.isEmpty) {
        _updateStatusText = 'Ошибка: каталог приложения недоступен';
        return;
      }
      final updateDir = Directory('$fDir/update');
      if (!updateDir.existsSync()) {
        updateDir.createSync(recursive: true);
      }

      if (Platform.isIOS) {
        const ipaName = 'tachyon-proxy-ios.ipa';
        final ipaFile = File('${updateDir.path}/$ipaName');
        final candidateIpaUrls = <String>[
          if (_latestAppDownloadTag.isNotEmpty) ...[
            'https://github.com/Dushnilin/tachyon-proxy/releases/download/$_latestAppDownloadTag/tachyon-proxy-ios.ipa',
            'https://ghfast.top/https://github.com/Dushnilin/tachyon-proxy/releases/download/$_latestAppDownloadTag/tachyon-proxy-ios.ipa',
          ],
          'https://github.com/Dushnilin/tachyon-proxy/releases/latest/download/tachyon-proxy-ios.ipa',
          'https://github.com/Dushnilin/tachyon-proxy/releases/download/latest/tachyon-proxy-ios.ipa',
          'https://ghfast.top/https://github.com/Dushnilin/tachyon-proxy/releases/latest/download/tachyon-proxy-ios.ipa',
          'https://ghfast.top/https://github.com/Dushnilin/tachyon-proxy/releases/download/latest/tachyon-proxy-ios.ipa',
        ];
        var okIpa = false;
        for (final ipaUrl in candidateIpaUrls) {
          okIpa = await _downloadUpdateFile(
            ipaUrl,
            ipaFile,
            'Скачивание IPA приложения (iOS arm64)',
            expectedSha256: _latestIpaSha256,
          );
          if (okIpa) break;
        }
        if (!okIpa) {
          _updateStatusText =
              'Не удалось скачать IPA приложения с GitHub Releases';
          return;
        }
        _updateProgress = 1.0;
        _updateStatusText = 'Открытие меню установки / экспорта IPA...';
        notifyListeners();
        final res = await bridge.installApk(ipaName);
        if (res != 'ok') {
          _updateStatusText = 'Ошибка открытия IPA: $res';
        } else {
          _updateStatusText =
              'IPA скачан — выберите TrollStore / SideStore / AltStore или сохраните в Файлы';
        }
        return;
      }

      final abiSuffix = switch (abi) {
        'armeabi-v7a' || 'armeabi' => 'armeabi-v7a',
        'x86_64' => 'x86_64',
        _ => 'arm64-v8a',
      };

      const apkName = 'tachyon-update.apk';
      final apkFile = File('${updateDir.path}/$apkName');
      if (apkFile.existsSync()) {
        try {
          apkFile.deleteSync();
        } catch (_) {}
      }
      final candidateApkUrls = <String>[
        if (_latestAppDownloadTag.isNotEmpty) ...[
          'https://github.com/Dushnilin/tachyon-proxy/releases/download/$_latestAppDownloadTag/tachyon-proxy-$abiSuffix.apk',
          'https://ghfast.top/https://github.com/Dushnilin/tachyon-proxy/releases/download/$_latestAppDownloadTag/tachyon-proxy-$abiSuffix.apk',
        ],
        'https://github.com/Dushnilin/tachyon-proxy/releases/latest/download/tachyon-proxy-$abiSuffix.apk',
        'https://github.com/Dushnilin/tachyon-proxy/releases/download/latest/tachyon-proxy-$abiSuffix.apk',
        'https://ghfast.top/https://github.com/Dushnilin/tachyon-proxy/releases/latest/download/tachyon-proxy-$abiSuffix.apk',
        'https://ghfast.top/https://github.com/Dushnilin/tachyon-proxy/releases/download/latest/tachyon-proxy-$abiSuffix.apk',
      ];

      var okApk = false;
      for (final apkUrl in candidateApkUrls) {
        okApk = await _downloadUpdateFile(
          apkUrl,
          apkFile,
          'Скачивание APK приложения ($abiSuffix)',
          expectedSha256: _latestApkSha256,
        );
        if (okApk) break;
      }
      if (!okApk) {
        _updateStatusText =
            'Не удалось скачать APK приложения с GitHub Releases';
        return;
      }

      _updateProgress = 1.0;
      _updateStatusText = 'Запуск системного установщика Android...';
      notifyListeners();
      final res = await bridge.installApk(apkName);
      if (res != 'ok') {
        _updateStatusText = 'Ошибка установки APK: $res';
      } else {
        _updateStatusText =
            'Пакет скачан — подтвердите установку обновления в окне Android';
      }
    } catch (e) {
      _updateStatusText = 'Ошибка обновления APK: $e';
    } finally {
      _updatingApp = false;
      notifyListeners();
    }
  }

  /// Отдельное обновление всех списков маршрутизации (`tachyon-lists` `.trs`).
  Future<void> updateListsOnly() async {
    if (isAnyUpdateRunning) return;
    _updatingLists = true;
    _updateProgress = 0.05;
    _updateStatusText = 'Обновление каталога tachyon-lists...';
    notifyListeners();

    try {
      await refreshLists();
      final idsToUpdate = <String>{};
      for (final entry in _settings.serviceRoutes.entries) {
        if (entry.value.isNotEmpty && entry.value != 'off') {
          final svc = BuiltInService.catalog
              .where((s) => s.id == entry.key)
              .firstOrNull;
          if (svc != null && svc.trsId.isNotEmpty) {
            idsToUpdate.add(svc.trsId);
          }
        }
      }
      for (final rs in _settings.ruleSets) {
        if (rs.enabled || rs.sizeBytes > 0) {
          idsToUpdate.add(rs.id);
        }
      }
      if (_settings.adBlockEnabled) {
        idsToUpdate.add('ads_hagezi_pro');
        if (Platform.isAndroid) {
          idsToUpdate.add('android_ads_block');
        }
      }
      if (idsToUpdate.isEmpty) {
        for (final svc in BuiltInService.catalog) {
          if (svc.trsId.isNotEmpty) {
            idsToUpdate.add(svc.trsId);
          }
        }
      }

      final list = idsToUpdate.toList();
      for (var i = 0; i < list.length; i++) {
        final id = list[i];
        _updateProgress = ((i + 1) / list.length).clamp(0.1, 0.99);
        _updateStatusText =
            'Скачивание списка $id.trs (${i + 1}/${list.length})...';
        notifyListeners();
        await downloadList(id);
      }

      if (_tunnel.status.isActive) {
        await _restartActiveTunnel();
      }
      _updateProgress = 1.0;
      _updateStatusText =
          'Списки tachyon-lists успешно обновлены (${list.length} шт.)';
    } catch (e) {
      _updateStatusText = 'Ошибка обновления списков: $e';
    } finally {
      _updatingLists = false;
      notifyListeners();
    }
  }

  /// Совместимый метод установки обновления.
  Future<void> installUpdate({bool preferEngineOnly = false}) =>
      preferEngineOnly ? updateEngineOnly() : updateAppOnly();

  static bool _isFakeIpAddress(InternetAddress addr) {
    final raw = addr.rawAddress;
    if (addr.type == InternetAddressType.IPv4 && raw.length == 4) {
      return raw[0] == 198 && (raw[1] == 18 || raw[1] == 19);
    }
    if (addr.type == InternetAddressType.IPv6 && raw.length == 16) {
      return raw[0] == 0xfc && (raw[1] & 0xc0) == 0x00;
    }
    return false;
  }

  /// Проверяет, используется ли FakeIP выше по маршруту (например, на роутере),
  /// чтобы автоматически подавить локальный FakeIP и избежать конфликта DNS.
  Future<bool> detectUpstreamFakeIp() async {
    if (!_settings.autoSuppressUpstreamFakeIp || !_settings.dns.fakeIp) {
      _upstreamFakeIpDetected = false;
      return false;
    }
    try {
      final addrs = await InternetAddress.lookup('cloudflare.com')
          .timeout(const Duration(milliseconds: 350));
      final found = addrs.any(_isFakeIpAddress);
      _upstreamFakeIpDetected = found;
      return found;
    } catch (_) {
      _upstreamFakeIpDetected = false;
      return false;
    }
  }

  Future<Map<String, dynamic>?> _clashApiJson(
    String method,
    String path, {
    Map<String, dynamic>? body,
    Duration timeout = const Duration(seconds: 3),
  }) async {
    final client = HttpClient()..connectionTimeout = timeout;
    try {
      final uri = _clashHttpUri(path);
      final req = await client.openUrl(method, uri).timeout(timeout);
      req.headers.set('Accept', 'application/json');
      if (body != null) {
        req.headers.set('Content-Type', 'application/json; charset=utf-8');
        req.write(jsonEncode(body));
      }
      final resp = await req.close().timeout(timeout);
      final text = await resp.transform(utf8.decoder).join().timeout(timeout);
      if (resp.statusCode < 200 || resp.statusCode >= 300) return null;
      if (text.trim().isEmpty) return <String, dynamic>{'status': 'ok'};
      final decoded = jsonDecode(text);
      if (decoded is Map<String, dynamic>) return decoded;
      if (decoded is Map) return Map<String, dynamic>.from(decoded);
      if (decoded is List) return <String, dynamic>{'items': decoded};
      return <String, dynamic>{'value': decoded};
    } catch (_) {
      return null;
    } finally {
      client.close(force: true);
    }
  }

  Future<Map<String, dynamic>?> fetchFlightLog() =>
      _clashApiJson('GET', '/tachyon/flight');

  Future<bool> clearFlightLog() async =>
      await _clashApiJson('DELETE', '/tachyon/flight') != null;

  Future<Map<String, dynamic>?> routeExplain(String host) {
    final clean = host.trim();
    if (clean.isEmpty) return Future.value(null);
    return _clashApiJson(
      'GET',
      '/tachyon/route-check?host=${Uri.encodeQueryComponent(clean)}',
    );
  }

  Future<Map<String, dynamic>?> runLeakAudit() =>
      _clashApiJson('GET', '/tachyon/leak', timeout: const Duration(seconds: 8));

  Future<Map<String, dynamic>?> fetchCoreMemory() =>
      _clashApiJson('GET', '/tachyon/memory');

  Future<Map<String, dynamic>?> trimCoreMemory() =>
      _clashApiJson('POST', '/tachyon/memory/trim');

  Future<Map<String, dynamic>?> fetchAdaptiveDesyncDomains() =>
      _clashApiJson('GET', '/tachyon/desync/domains');

  Future<bool> pinAdaptiveDesyncDomain(String domain, int recipeId) async =>
      await _clashApiJson(
        'POST',
        '/tachyon/desync/domains',
        body: <String, dynamic>{
          'host': domain.trim(),
          'action': 'pin',
          'recipe_id': recipeId,
        },
      ) !=
      null;

  Future<bool> clearAdaptiveDesyncDomains() async =>
      await _clashApiJson('DELETE', '/tachyon/desync/domains') != null;

  /// Возвращает статус активных Tailscale mesh-эндпоинтов и пиров (`GET /tailscale`).
  Future<List<TailscaleEndpointStatus>> fetchTailscaleStatus() async {
    final res = await _clashApiJson('GET', '/tailscale');
    final rawEndpoints = res?['endpoints'];
    if (rawEndpoints is! List) return const [];
    return rawEndpoints
        .whereType<Map>()
        .map(
          (e) => TailscaleEndpointStatus.fromJson(
            e.map((k, v) => MapEntry(k.toString(), v)),
          ),
        )
        .toList(growable: false);
  }

  /// Измеряет задержку и транспорт до узла Tailscale (`GET /tailscale/{name}/ping`).
  Future<TailscalePingResult?> pingTailscalePeer(
    String endpointTag,
    String address, {
    int timeoutMs = 4000,
    bool? peerActive,
  }) async {
    final tag = endpointTag.trim();
    final addr = address.trim();
    if (tag.isEmpty || addr.isEmpty) return null;
    final res = await _clashApiJson(
      'GET',
      '/tailscale/${Uri.encodeComponent(tag)}/ping'
          '?address=${Uri.encodeQueryComponent(addr)}&timeout=$timeoutMs',
      timeout: Duration(milliseconds: timeoutMs + 1000),
    );
    if (res == null) return null;
    return TailscalePingResult.fromJson(res, peerActiveHint: peerActive);
  }

  Future<Profile?> provisionWarpProfile({required bool useMasque}) async {
    try {
      final profile = await WarpProvisioner.registerViaCoreApi(
        useMasque: useMasque,
      );
      await addProfile(profile);
      await selectProfile(profile.id);
      return profile;
    } catch (e) {
      _lastError = e.toString();
      notifyListeners();
      return null;
    }
  }

  Future<Map<String, dynamic>?> loadCrashReport() => bridge.crashReport();

  String buildSupportBundle({
    Map<String, dynamic>? health,
    Map<String, dynamic>? leakAudit,
    Map<String, dynamic>? memoryStats,
    List<dynamic>? flightEntries,
    Map<String, dynamic>? crashReport,
  }) =>
      SupportBundleBuilder.buildJson(
        appVersion: installedAppVersion,
        coreVersion: _installedCoreVersion,
        abi: Platform.isIOS ? 'ios-arm64' : Platform.operatingSystem,
        settingsJson: _settings.toJson(),
        logs: _logs,
        health: health,
        leakAudit: leakAudit,
        memoryStats: memoryStats,
        flightEntries: flightEntries,
        crashReport: crashReport,
      );

  /// Список установленных приложений.
  Future<List<InstalledApp>> installedApps() => bridge.installedApps();

  /// Экспорт конфигурации в единый URI-билет `tachyon://ticket/...`.
  String exportTransferTicket() {
    final subs = [
      for (final s in _settings.subscriptions)
        if (s.url.trim().isNotEmpty)
          TransferTicketSubscription(
            name: s.name.trim(),
            url: s.url.trim(),
            intervalMin: (s.autoUpdateHours > 0 ? s.autoUpdateHours : 6) * 60,
          ),
    ];
    final nodes = <String>[
      for (final p in _settings.profiles)
        if (p.subscriptionId.isEmpty && p.type != 'urltest' && p.type != 'selector')
          p.toShareUri(),
    ];
    final trsLists = [
      for (final rs in _settings.ruleSets)
        if (rs.enabled && rs.action != 'off') rs.id,
    ];
    final customDomains = <String>[];
    final bypassDomains = <String>[];
    for (final rule in _settings.customRules) {
      if (!rule.enabled || rule.value.trim().isEmpty) continue;
      if (rule.action == 'direct') {
        bypassDomains.add(rule.value.trim());
      } else {
        customDomains.add(rule.value.trim());
      }
    }
    final ticket = ClientTransferTicket(
      v: 1,
      source: 'mobile',
      name: 'Tachyon Proxy',
      subscriptions: subs,
      nodes: nodes,
      trsLists: trsLists,
      customDomains: customDomains,
      bypassDomains: bypassDomains,
      dns: TransferTicketDns(
        upstream: _settings.dns.servers.isNotEmpty ? _settings.dns.servers.first : '',
        fakeip: _settings.dns.fakeIp,
      ),
    );
    return ticket.encode();
  }

  /// Импорт единого билета переноса `tachyon://ticket/...` (слияние подписок, узлов и правил).
  Future<int> importTransferTicket(String raw) async {
    final ticket = ClientTransferTicket.decode(raw);
    var added = 0;

    final parser = LinkParser();
    final newProfiles = <Profile>[];
    for (final link in ticket.nodes) {
      final p = parser.parse(link);
      if (p != null && !_settings.profiles.any((ex) => ex.id == p.id)) {
        newProfiles.add(p);
        added++;
      }
    }

    final existingRules = List<CustomRule>.from(_settings.customRules);
    for (final d in ticket.customDomains) {
      final clean = d.trim();
      if (clean.isNotEmpty && !existingRules.any((r) => r.value == clean && r.action == 'proxy')) {
        existingRules.add(CustomRule(
          id: 'tk_p_${existingRules.length}_${clean.hashCode.abs()}',
          type: 'domain_suffix',
          value: clean,
          action: 'proxy',
        ));
        added++;
      }
    }
    for (final d in ticket.bypassDomains) {
      final clean = d.trim();
      if (clean.isNotEmpty && !existingRules.any((r) => r.value == clean && r.action == 'direct')) {
        existingRules.add(CustomRule(
          id: 'tk_d_${existingRules.length}_${clean.hashCode.abs()}',
          type: 'domain_suffix',
          value: clean,
          action: 'direct',
        ));
        added++;
      }
    }

    final updatedRuleSets = [
      for (final rs in _settings.ruleSets)
        ticket.trsLists.contains(rs.id) && !rs.enabled
            ? rs.copyWith(enabled: true, action: 'proxy')
            : rs,
    ];

    var dns = _settings.dns;
    if (ticket.dns.upstream.trim().isNotEmpty && !dns.servers.contains(ticket.dns.upstream.trim())) {
      dns = dns.copyWith(
        autoSelect: false,
        servers: [ticket.dns.upstream.trim(), ...dns.servers],
      );
    }

    await _update(_settings.copyWith(
      profiles: [..._settings.profiles, ...newProfiles],
      customRules: existingRules,
      ruleSets: updatedRuleSets,
      dns: dns,
    ));

    for (final sub in ticket.subscriptions) {
      final u = sub.url.trim();
      if (u.isEmpty || _settings.subscriptions.any((ex) => ex.url == u)) continue;
      await addSubscription(u);
      added++;
    }
    notifyListeners();
    return added;
  }

  /// Начинает привязку устройства по протоколу #17 (`tachyon://invite/...`, `tachyon://enroll/...` или URL панели).
  Future<PendingEnrollmentState?> startTelegramDeviceEnrollment({
    String? inviteUriOrUrl,
    String? panelUrl,
    String? inviteToken,
  }) async {
    _deviceEnrollBusy = true;
    _deviceEnrollError = '';
    _deviceEnrollNotice = '';
    notifyListeners();

    try {
      final rawInput = (inviteUriOrUrl ?? panelUrl ?? '').trim();
      if (rawInput.isEmpty) {
        throw const DeviceEnrollmentException(
          'Вставьте ссылку приглашения tachyon://invite/... или адрес панели',
        );
      }

      if (DeviceEnrollmentService.isDeviceEnrollmentUri(rawInput)) {
        final invite = InvitePayload.decode(rawInput);
        final nowSecs = _now().millisecondsSinceEpoch ~/ 1000;
        if (invite.expiresAt > 0 && nowSecs >= invite.expiresAt) {
          throw const DeviceEnrollmentException('Срок действия приглашения истёк');
        }
        if (invite.deliveryMode == deliveryModeTgOnly || invite.panelUrl.isEmpty) {
          final off = await _deviceEnrollment.createOfflineEnrollRequest(
            deviceName: _deviceHostLabel,
            platform: _devicePlatformName,
            appName: 'Tachyon Proxy',
            appVersion: _effectiveDeviceAppVersion(),
            panelUrl: invite.panelUrl,
            botUsername: invite.botUsername,
            pinnedPanelPubKey: invite.panelPubKey,
            pinnedPanelFp: invite.panelFp,
            deliveryMode: invite.deliveryMode,
          );
          _lastOfflineReqUri = off.uri;
          _lastOfflineReqJson = off.requestJson;
          _deviceEnrollNotice =
              'Создан офлайн-запрос (код ${formatUserCode(off.userCode)}). Отправьте его боту в Telegram.';
          return off.pending;
        }

        try {
          final pending = await _deviceEnrollment.startOnlineEnrollment(
            panelUrl: invite.panelUrl,
            inviteToken: invite.token,
            pinnedPanelPubKey: invite.panelPubKey,
            pinnedPanelFp: invite.panelFp,
            botUsername: invite.botUsername,
            deliveryMode: invite.deliveryMode,
            deviceName: _deviceHostLabel,
            platform: _devicePlatformName,
            appName: 'Tachyon Proxy',
            appVersion: _effectiveDeviceAppVersion(),
          );
          _deviceEnrollNotice =
              'Подтвердите привязку в Telegram-боте. Код: ${pending.formattedCode}';
          return pending;
        } on DeviceEnrollmentException catch (e) {
          if (e.statusCode == 400 || e.statusCode == 403 || e.statusCode == 429) {
            rethrow;
          }
          if (invite.deliveryMode == deliveryModeHttpsTgFallback) {
            final off = await _deviceEnrollment.createOfflineEnrollRequest(
              deviceName: _deviceHostLabel,
              platform: _devicePlatformName,
              appName: 'Tachyon Proxy',
              appVersion: _effectiveDeviceAppVersion(),
              panelUrl: invite.panelUrl,
              botUsername: invite.botUsername,
              pinnedPanelPubKey: invite.panelPubKey,
              pinnedPanelFp: invite.panelFp,
              deliveryMode: invite.deliveryMode,
            );
            _lastOfflineReqUri = off.uri;
            _lastOfflineReqJson = off.requestJson;
            _deviceEnrollNotice =
                'Панель недоступна по HTTPS. Создан офлайн-запрос (код ${formatUserCode(off.userCode)}).';
            return off.pending;
          }
          rethrow;
        } catch (e) {
          if (invite.deliveryMode == deliveryModeHttpsTgFallback) {
            final off = await _deviceEnrollment.createOfflineEnrollRequest(
              deviceName: _deviceHostLabel,
              platform: _devicePlatformName,
              appName: 'Tachyon Proxy',
              appVersion: _effectiveDeviceAppVersion(),
              panelUrl: invite.panelUrl,
              botUsername: invite.botUsername,
              pinnedPanelPubKey: invite.panelPubKey,
              pinnedPanelFp: invite.panelFp,
              deliveryMode: invite.deliveryMode,
            );
            _lastOfflineReqUri = off.uri;
            _lastOfflineReqJson = off.requestJson;
            _deviceEnrollNotice =
                'Панель недоступна по HTTPS. Создан офлайн-запрос (код ${formatUserCode(off.userCode)}).';
            return off.pending;
          }
          throw DeviceEnrollmentException('Сбой подключения к панели: $e');
        }
      }

      final info = await _deviceEnrollment.fetchPanelInfo(rawInput);
      final pending = await _deviceEnrollment.startOnlineEnrollment(
        panelUrl: info.panelPublicUrl.isNotEmpty ? info.panelPublicUrl : rawInput,
        inviteToken: (inviteToken ?? '').trim(),
        pinnedPanelPubKey: info.panelPubKey,
        pinnedPanelFp: info.panelFp,
        botUsername: info.botUsername,
        deliveryMode: deliveryModeHttpsTgFallback,
        deviceName: _deviceHostLabel,
        platform: _devicePlatformName,
        appName: 'Tachyon Proxy',
        appVersion: _effectiveDeviceAppVersion(),
      );
      _deviceEnrollNotice =
          'Подтвердите привязку в Telegram-боте. Код: ${pending.formattedCode}';
      return pending;
    } catch (e) {
      _deviceEnrollError = e.toString();
      return null;
    } finally {
      _deviceEnrollBusy = false;
      notifyListeners();
    }
  }

  /// Проверяет статус подтверждения онлайн-привязки устройства и при успехе загружает профиль.
  Future<EnrollPollOutcome?> pollTelegramDeviceEnrollment() async {
    _deviceEnrollError = '';
    try {
      final outcome = await _deviceEnrollment.pollOnlineEnrollment();
      if (outcome.status == 'completed' && outcome.session != null) {
        _deviceEnrollNotice = 'Устройство привязано (${outcome.session!.deviceId}). Загружаем профиль...';
        notifyListeners();
        await syncEnrolledDeviceProfile();
      } else {
        notifyListeners();
      }
      return outcome;
    } catch (e) {
      _deviceEnrollError = e.toString();
      notifyListeners();
      return null;
    }
  }

  /// Синхронизирует профиль привязанного устройства по HTTPS + DPoP и отправляет ack.
  Future<bool> syncEnrolledDeviceProfile({bool silent = false}) async {
    final session = _deviceEnrollment.session;
    if (session == null) {
      if (!silent) {
        _deviceEnrollError = 'Устройство не привязано';
        notifyListeners();
      }
      return false;
    }
    if (!session.canUseHttps) {
      if (!silent) {
        _deviceEnrollError =
            'Для этого устройства включён офлайн-режим доставки через Telegram (.tachyon-bundle)';
        notifyListeners();
      }
      return false;
    }

    if (!silent) {
      _deviceEnrollBusy = true;
      _deviceEnrollError = '';
      _deviceEnrollNotice = '';
      notifyListeners();
    }

    try {
      var activeSession = session;
      if (activeSession.pendingHttpsAck && activeSession.installedVersion > 0) {
        try {
          await _deviceEnrollment.sendDeviceAck(
            overrideSession: activeSession,
            appliedVersion: activeSession.installedVersion,
            status: 'applied',
            channel: 'https',
            vpnConnected: _tunnel.status == VpnStatus.connected,
          );
          activeSession = activeSession.copyWith(pendingHttpsAck: false);
          await _deviceEnrollment.saveSession(activeSession);
        } catch (_) {}
      }

      final fetched = await _deviceEnrollment.fetchDeviceProfile(activeSession);
      if (fetched.upToDate) {
        final nowSecs = _now().millisecondsSinceEpoch ~/ 1000;
        await _deviceEnrollment.saveSession(
          activeSession.copyWith(lastSyncAt: nowSecs, lastSyncChannel: 'https'),
        );
        if (!silent) {
          _deviceEnrollNotice =
              'Профиль устройства актуален (v${fetched.profileVersion > 0 ? fetched.profileVersion : activeSession.installedVersion})';
        }
        return true;
      }

      final payload = fetched.profilePayload;
      if (payload == null) {
        throw const DeviceEnrollmentException('Панель не передала содержимое профиля');
      }

      await _applyEnrolledProfilePayload(
        session: activeSession,
        payload: payload,
        profileVersion: fetched.profileVersion,
        subRemark: fetched.subRemark,
        subExpiresAt: fetched.subExpiresAt,
      );

      final nowSecs = _now().millisecondsSinceEpoch ~/ 1000;
      var updatedSession = activeSession.copyWith(
        deliveryMode: fetched.deliveryMode.isNotEmpty
            ? fetched.deliveryMode
            : activeSession.deliveryMode,
        installedVersion: fetched.profileVersion,
        lastBundleId: fetched.bundleId.isNotEmpty ? fetched.bundleId : activeSession.lastBundleId,
        lastSyncAt: nowSecs,
        lastSyncChannel: 'https',
        subRemark: fetched.subRemark.isNotEmpty ? fetched.subRemark : activeSession.subRemark,
        subExpiresAt: fetched.subExpiresAt,
        credentialsExpiresAt: fetched.credentialsExpiresAt,
        sharedCredentialProtocols: _extractSharedCredentialProtocols(payload),
        pendingHttpsAck: false,
      );
      try {
        await _deviceEnrollment.sendDeviceAck(
          overrideSession: updatedSession,
          appliedVersion: fetched.profileVersion,
          status: 'applied',
          channel: 'https',
          vpnConnected: _tunnel.status == VpnStatus.connected,
        );
      } catch (_) {
        updatedSession = updatedSession.copyWith(pendingHttpsAck: true);
      }
      await _deviceEnrollment.saveSession(updatedSession);
      _deviceEnrollNotice = 'Профиль устройства обновлён до v${fetched.profileVersion}';
      return true;
    } catch (e) {
      if (!silent) {
        _deviceEnrollError = e.toString();
      }
      return false;
    } finally {
      if (!silent) {
        _deviceEnrollBusy = false;
      }
      notifyListeners();
    }
  }

  /// Генерирует офлайн-запрос привязки (`tachyon://enroll-req/...` и `.tachyon-req` JSON).
  Future<OfflineEnrollResult?> generateOfflineEnrollRequest({String? inviteUriOrUrl}) async {
    _deviceEnrollBusy = true;
    _deviceEnrollError = '';
    _deviceEnrollNotice = '';
    notifyListeners();

    try {
      var panelUrl = _deviceEnrollment.pending?.panelUrl ?? _deviceEnrollment.session?.panelUrl ?? '';
      var botUsername =
          _deviceEnrollment.pending?.botUsername ?? _deviceEnrollment.session?.botUsername ?? '';
      var panelPubKey =
          _deviceEnrollment.pending?.panelPubKey ?? _deviceEnrollment.session?.panelPubKey ?? '';
      var panelFp =
          _deviceEnrollment.pending?.panelFp ?? _deviceEnrollment.session?.panelFp ?? '';
      var deliveryMode = deliveryModeTgOnly;

      final raw = inviteUriOrUrl?.trim() ?? '';
      if (raw.isNotEmpty) {
        if (DeviceEnrollmentService.isDeviceEnrollmentUri(raw)) {
          final inv = InvitePayload.decode(raw);
          panelUrl = inv.panelUrl;
          botUsername = inv.botUsername;
          panelPubKey = inv.panelPubKey;
          panelFp = inv.panelFp;
          deliveryMode = inv.deliveryMode;
        } else if (raw.startsWith('http://') || raw.startsWith('https://')) {
          panelUrl = DeviceEnrollmentService.normalizePanelBaseUrl(raw);
          try {
            final info = await _deviceEnrollment.fetchPanelInfo(panelUrl);
            panelPubKey = info.panelPubKey;
            panelFp = info.panelFp;
            if (info.botUsername.isNotEmpty) botUsername = info.botUsername;
          } catch (_) {}
        }
      }

      final res = await _deviceEnrollment.createOfflineEnrollRequest(
        deviceName: _deviceHostLabel,
        platform: _devicePlatformName,
        appName: 'Tachyon Proxy',
        appVersion: _effectiveDeviceAppVersion(),
        panelUrl: panelUrl,
        botUsername: botUsername,
        pinnedPanelPubKey: panelPubKey,
        pinnedPanelFp: panelFp,
        deliveryMode: deliveryMode,
      );
      _lastOfflineReqUri = res.uri;
      _lastOfflineReqJson = res.requestJson;
      _deviceEnrollNotice =
          'Офлайн-запрос создан (код ${formatUserCode(res.userCode)}). Отправьте его в Telegram-бот.';
      return res;
    } catch (e) {
      _deviceEnrollError = e.toString();
      return null;
    } finally {
      _deviceEnrollBusy = false;
      notifyListeners();
    }
  }

  /// Импортирует зашифрованный и подписанный пакет `.tachyon-bundle` (`TACHYON-BUNDLE-V1`).
  /// При любой ошибке проверки или валидации сохраняет действующий LKG-профиль без изменений.
  Future<bool> importEncryptedDeviceBundle(
    String rawJson, {
    String? trustedPanelPubKey,
    String? expectedPanelFp,
    int? nowUnixSecs,
  }) async {
    _deviceEnrollBusy = true;
    _deviceEnrollError = '';
    _deviceEnrollNotice = '';
    notifyListeners();

    try {
      final outcome = await _deviceEnrollment.importEncryptedBundle(
        rawJson,
        trustedPanelPubKey: trustedPanelPubKey,
        expectedPanelFp: expectedPanelFp,
        nowUnixSecs: nowUnixSecs,
      );

      await _applyEnrolledProfilePayload(
        session: outcome.candidateSession,
        payload: outcome.opened.payload,
        profileVersion: outcome.opened.header.profileVersion,
        subRemark: outcome.opened.header.subRemark,
        subExpiresAt: outcome.opened.header.subExpiresAt,
      );

      var finalSession = outcome.candidateSession;
      await _deviceEnrollment.commitImportedBundleSession(finalSession);

      final ack = await _deviceEnrollment.createOfflineVersionAck(
        overrideSession: finalSession,
        appliedVersion: outcome.opened.header.profileVersion,
        bundleId: outcome.opened.header.bundleId,
      );
      _lastOfflineAckUri = ack.uri;
      _lastOfflineAckJson = ack.ackJson;

      if (finalSession.canUseHttps) {
        try {
          await _deviceEnrollment.sendDeviceAck(
            overrideSession: finalSession,
            appliedVersion: outcome.opened.header.profileVersion,
            status: 'applied',
            channel: 'https',
            vpnConnected: _tunnel.status == VpnStatus.connected,
          );
          finalSession = finalSession.copyWith(pendingHttpsAck: false);
          await _deviceEnrollment.saveSession(finalSession);
        } catch (_) {}
      }

      _deviceEnrollNotice =
          'Пакет .tachyon-bundle применён (профиль v${outcome.opened.header.profileVersion})';
      return true;
    } catch (e) {
      _deviceEnrollError = e.toString();
      return false;
    } finally {
      _deviceEnrollBusy = false;
      notifyListeners();
    }
  }

  /// Формирует подписанную квитанцию `.tachyon-ack` (`tachyon://ack/...`) о применённой версии.
  Future<OfflineAckResult?> generateOfflineVersionAck() async {
    _deviceEnrollError = '';
    try {
      final ack = await _deviceEnrollment.createOfflineVersionAck();
      _lastOfflineAckUri = ack.uri;
      _lastOfflineAckJson = ack.ackJson;
      _deviceEnrollNotice = 'Квитанция .tachyon-ack для версии v${ack.appliedVersion} готова';
      notifyListeners();
      return ack;
    } catch (e) {
      _deviceEnrollError = e.toString();
      notifyListeners();
      return null;
    }
  }

  /// Отвязывает текущее устройство, удаляя его профиль и ключи из защищённого хранилища.
  Future<void> unlinkEnrolledDevice() async {
    _deviceEnrollBusy = true;
    _deviceEnrollError = '';
    _deviceEnrollNotice = '';
    notifyListeners();

    try {
      final existing = _deviceEnrollment.session;
      if (existing != null) {
        final subId = deviceSubEntryId(existing.deviceId);
        final nextProfiles =
            _settings.profiles.where((p) => p.subscriptionId != subId).toList(growable: false);
        final nextSubs =
            _settings.subscriptions.where((s) => s.id != subId).toList(growable: false);
        var nextSelected = _settings.selectedProfileId;
        if (nextSelected == 'auto:$subId' ||
            (nextSelected.isNotEmpty &&
                !nextSelected.startsWith('auto:') &&
                !nextProfiles.any((p) => p.id == nextSelected))) {
          nextSelected = nextProfiles.isNotEmpty ? nextProfiles.first.id : '';
        }
        await _update(
          _settings.copyWith(
            profiles: nextProfiles,
            subscriptions: nextSubs,
            selectedProfileId: nextSelected,
          ),
        );
        if (filesDirPath.isNotEmpty) {
          try {
            final cacheFile = File('$filesDirPath/subs/$subId.txt');
            if (await cacheFile.exists()) {
              await cacheFile.delete();
            }
          } catch (_) {}
        }
      }
      await _deviceEnrollment.clearEnrollment(rotateKeys: true);
      _lastOfflineReqUri = '';
      _lastOfflineReqJson = '';
      _lastOfflineAckUri = '';
      _lastOfflineAckJson = '';
      _deviceEnrollNotice = 'Устройство отвязано';
    } finally {
      _deviceEnrollBusy = false;
      notifyListeners();
    }
  }

  List<String> _extractSharedCredentialProtocols(Map<String, dynamic> payload) {
    final raw = payload['shared_credential_protocols'];
    if (raw is! List) return const [];
    return [
      for (final item in raw)
        if (item != null && item.toString().trim().isNotEmpty) item.toString().trim(),
    ];
  }

  Future<void> _applyEnrolledProfilePayload({
    required EnrolledDeviceSession session,
    required Map<String, dynamic> payload,
    required int profileVersion,
    String subRemark = '',
    int subExpiresAt = 0,
  }) async {
    final schemaVersion = (payload['schema_version'] as num?)?.toInt() ?? 0;
    if (schemaVersion != deviceAuthProtocolVersion) {
      throw FormatException('Неподдерживаемая схема профиля устройства: $schemaVersion');
    }

    final subId = deviceSubEntryId(session.deviceId);
    final parser = LinkParser();
    var parsed = <Profile>[];

    final rawConfig = payload['config'];
    if (rawConfig is Map) {
      final cfgMap = Map<String, dynamic>.from(rawConfig);
      final nodeMaps = <Map<String, dynamic>>[];
      void collectNodes(Object? rawList) {
        if (rawList is! List) return;
        for (final item in rawList) {
          if (item is! Map) continue;
          final m = Map<String, dynamic>.from(item);
          final ty = (m['type'] ?? '').toString().trim().toLowerCase();
          if (ty.isEmpty || const {'direct', 'block', 'dns', 'selector'}.contains(ty)) {
            continue;
          }
          nodeMaps.add(m);
        }
      }

      collectNodes(cfgMap['outbounds']);
      collectNodes(cfgMap['endpoints']);
      if (nodeMaps.isNotEmpty) {
        parsed = parser.parseEngineNodes(nodeMaps, const [], subscriptionId: subId);
      }
      if (parsed.isEmpty) {
        parsed = parser.parseSubscription(jsonEncode(cfgMap), subscriptionId: subId);
      }
    }

    if (parsed.isEmpty && payload['uris'] is List) {
      final uris = [
        for (final u in payload['uris'] as List)
          if (u != null && u.toString().trim().isNotEmpty) u.toString().trim(),
      ];
      if (uris.isNotEmpty) {
        parsed = parser.parseSubscription(uris.join('\n'), subscriptionId: subId);
      }
    }

    if (parsed.isEmpty) {
      throw const FormatException('Профиль устройства не содержит ни одного рабочего узла');
    }

    // Валидируем кандидатную конфигурацию до замены активного LKG-профиля.
    final prevSub = _settings.subscriptions.where((s) => s.id == subId).firstOrNull;
    final subTitle = subRemark.trim().isNotEmpty
        ? subRemark.trim()
        : (prevSub?.name.isNotEmpty == true
            ? prevSub!.name
            : (session.subId.isNotEmpty ? 'Telegram (${session.subId})' : 'Telegram'));
    final candidateSub = (prevSub ?? SubscriptionEntry(id: subId, url: '')).copyWith(
      url: '',
      name: subTitle,
      expireUnix: subExpiresAt > 0 ? subExpiresAt : (prevSub?.expireUnix ?? 0),
      updatedAt: _now().millisecondsSinceEpoch,
    );

    final candidateConfig = RuntimeConfig(
      profile: parsed.first,
      routingMode: _settings.routingMode,
      dns: _settings.dns,
      ruleSets: _settings.ruleSets,
      logLevel: _settings.logLevel == 'warn' ? 'info' : _settings.logLevel,
      mtu: _settings.mtu,
      desync: _settings.desync,
      subscriptions: const [],
      allSubscriptions: [
        for (final s in _settings.subscriptions)
          if (s.id != subId) s,
        candidateSub,
      ],
      filesDir: filesDirPath,
      appRoutes: _settings.appRoutes,
      serviceRoutes: _settings.serviceRoutes,
      customRules: _settings.customRules,
      allowLan: _settings.allowLan,
      proxyOnly: _settings.proxyOnly || _useRootDataplane,
      enableLocalDns: _useRootDataplane && _settings.rootDnsHijack,
      detourProfile: _settings.detourProfile,
      extraProfiles: parsed,
      proxyTlsFragment: _settings.proxyTlsFragment,
      balancer: _settings.balancer,
      activeNetworkType: _lastNetType,
      trustedWifiSsids: _settings.trustedWifiSsids,
      trustedWifiBssids: _settings.trustedWifiBssids,
      trustedWifiDirectRule: _settings.trustedWifiDirectRule,
      directOnExpensive: _settings.directOnExpensive,
      directOnConstrained: _settings.directOnConstrained,
    );

    final encodedCandidate = candidateConfig.encode(
      suppressFakeIp: _upstreamFakeIpDetected,
      adBlockEnabled: _settings.adBlockEnabled,
    );
    final check = await bridge.check(encodedCandidate);
    if (!check.ok && !check.error.contains('MissingPluginException')) {
      throw FormatException('Конфигурация v$profileVersion отклонена движком: ${check.error}');
    }

    final prevScopes = <String, String>{
      for (final p in _settings.profiles)
        if (p.subscriptionId == subId && p.networkScope != 'all')
          '${p.name}|${p.server}|${p.port}': p.networkScope,
    };
    final scopedFresh = prevScopes.isEmpty
        ? parsed
        : [
            for (final p in parsed)
              if (prevScopes.containsKey('${p.name}|${p.server}|${p.port}'))
                Profile.fromJson({
                  ...p.toJson(),
                  'extra': {
                    ...p.extra,
                    'network_scope': prevScopes['${p.name}|${p.server}|${p.port}'],
                  },
                })
              else
                p,
          ];

    final prevOutboundsJson = jsonEncode(
      buildSubOutboundsForCache(_settings.profiles.where((p) => p.subscriptionId == subId).toList()),
    );
    final nextOutboundsList = buildSubOutboundsForCache(scopedFresh);
    final nextOutboundsJson = jsonEncode(nextOutboundsList);
    final nodesChanged = prevOutboundsJson != nextOutboundsJson;

    if (filesDirPath.isNotEmpty) {
      try {
        final cacheFile = File('$filesDirPath/subs/$subId.txt');
        await cacheFile.parent.create(recursive: true);
        await cacheFile.writeAsString(nextOutboundsJson);
      } catch (_) {}
    }

    final otherProfiles = _settings.profiles.where((p) => p.subscriptionId != subId).toList();
    final updatedProfiles = [...otherProfiles, ...scopedFresh];
    final updatedSubs = [
      for (final s in _settings.subscriptions)
        if (s.id != subId) s,
      candidateSub,
    ];

    final keepSelected = _settings.selectedProfileId.startsWith('auto:') ||
        _settings.selectedProfileId.startsWith('bal:') ||
        updatedProfiles.any((p) => p.id == _settings.selectedProfileId);
    final nextSelected = keepSelected ? _settings.selectedProfileId : scopedFresh.first.id;

    await _update(
      _settings.copyWith(
        profiles: updatedProfiles,
        subscriptions: updatedSubs,
        selectedProfileId: nextSelected,
      ),
    );

    final usesThisSub = nextSelected == 'auto:all' ||
        nextSelected == 'auto:$subId' ||
        scopedFresh.any((p) => p.id == nextSelected);
    if (_tunnel.status.isActive &&
        _settings.routingMode != RoutingMode.desync &&
        usesThisSub &&
        nodesChanged) {
      await _restartActiveTunnel();
    }
  }

  /// Поиск роутера Tachyon в локальной сети по `:1680/api/discovery` с таймаутом 800 мс.
  Future<Map<String, dynamic>?> discoverLocalTachyonRouter() async {
    final candidates = <String>{
      '192.168.1.1',
      '192.168.0.1',
      '10.0.0.1',
    };
    try {
      final interfaces = await NetworkInterface.list(type: InternetAddressType.IPv4);
      for (final iface in interfaces) {
        for (final addr in iface.addresses) {
          final parts = addr.address.split('.');
          if (parts.length == 4 &&
              (parts[0] == '192' || parts[0] == '10' || parts[0] == '172')) {
            candidates.add('${parts[0]}.${parts[1]}.${parts[2]}.1');
          }
        }
      }
    } catch (_) {}

    final client = HttpClient()
      ..connectionTimeout = const Duration(milliseconds: 800);
    try {
      Map<String, dynamic>? found;
      await Future.wait(candidates.map((ip) async {
        try {
          final uri = Uri.parse('http://$ip:1680/api/discovery');
          final req = await client.getUrl(uri).timeout(const Duration(milliseconds: 800));
          final resp = await req.close().timeout(const Duration(milliseconds: 800));
          if (resp.statusCode == 200) {
            final body = await resp.transform(utf8.decoder).join();
            final map = jsonDecode(body);
            if (map is Map && map['service'] == 'tachyon-router') {
              found ??= Map<String, dynamic>.from(map);
            }
          } else {
            await resp.drain();
          }
        } catch (_) {}
      }));
      return found;
    } finally {
      client.close(force: true);
    }
  }

  /// Калибровка Auto-TTL маркировки исходящих пакетов для режима десинхронизации.
  Future<String> calibrateAutoTtl() async {
    final prevMode = _settings.routingMode;
    _desyncTestStatus = AppLocale.tr(
      'Калибровка Auto-TTL (проверка меток пакетов)...',
      'Calibrating Auto-TTL packet fooling...',
    );
    notifyListeners();
    try {
      const modes = [
        ('autottl', 'AutoTTL'),
        ('badseq', 'BadSeq'),
        ('md5', 'TCP MD5'),
        ('badsum', 'BadSum'),
      ];
      String bestFooling = 'autottl';
      String bestLabel = 'AutoTTL';
      var bestMs = 1 << 30;
      for (final (fooling, label) in modes) {
        await _update(_settings.copyWith(
          routingMode: RoutingMode.desync,
          desync: _settings.desync.copyWith(
            enabled: true,
            fooling: fooling,
            autoTune: false,
          ),
        ));
        if (_tunnel.status.isActive) {
          await _restartActiveTunnel();
        }
        final ms = await _probeHttpsViaCore(
          'https://www.youtube.com/generate_204',
          timeout: const Duration(milliseconds: 2000),
        );
        if (ms >= 0 && ms < bestMs) {
          bestMs = ms;
          bestFooling = fooling;
          bestLabel = label;
        }
      }
      await _update(_settings.copyWith(
        routingMode: prevMode,
        desync: _settings.desync.copyWith(
          enabled: true,
          fooling: bestFooling,
          autoTune: bestFooling == 'autottl',
        ),
      ));
      if (_tunnel.status.isActive) {
        await _restartActiveTunnel();
      }
      _desyncTestStatus = bestMs < (1 << 29)
          ? AppLocale.tr(
              'Калибровка завершена: $bestLabel ($bestMs мс)',
              'Calibration done: $bestLabel ($bestMs ms)',
            )
          : AppLocale.tr(
              'Установлен режим маркировки: AutoTTL',
              'Applied fooling mode: AutoTTL',
            );
    return bestFooling;
    } finally {
      if (_settings.routingMode != prevMode) {
        await _update(_settings.copyWith(routingMode: prevMode));
      }
      notifyListeners();
    }
  }

  // -------------------------------------------------------------------------
  // Объединённый Инспектор пути и подборщик стратегий
  // -------------------------------------------------------------------------

  Future<ClashApiResult> _clashApiRequest(
    String method,
    String path, {
    Map<String, dynamic>? body,
    Duration timeout = const Duration(seconds: 3),
    CancellationToken? token,
  }) async {
    token?.throwIfCancelled();
    final client = HttpClient()..connectionTimeout = timeout;
    void cancelCb() => client.close(force: true);
    token?.onCancel(cancelCb);
    try {
      final uri = _clashHttpUri(path);
      final req = await client.openUrl(method, uri).timeout(timeout);
      req.headers.set('Accept', 'application/json');
      if (body != null) {
        req.headers.set('Content-Type', 'application/json; charset=utf-8');
        req.write(jsonEncode(body));
      }
      final resp = await req.close().timeout(timeout);
      final text = await resp.transform(utf8.decoder).join().timeout(timeout);
      token?.throwIfCancelled();
      Map<String, dynamic>? jsonMap;
      if (text.trim().isNotEmpty) {
        try {
          final decoded = jsonDecode(text);
          if (decoded is Map<String, dynamic>) {
            jsonMap = decoded;
          } else if (decoded is Map) {
            jsonMap = Map<String, dynamic>.from(decoded);
          } else if (decoded is List) {
            jsonMap = <String, dynamic>{'items': decoded};
          }
        } catch (_) {}
      }
      return ClashApiResult(statusCode: resp.statusCode, json: jsonMap);
    } on OperationCancelledException {
      rethrow;
    } catch (e) {
      return ClashApiResult(statusCode: 0, error: e.toString());
    } finally {
      token?.removeListener(cancelCb);
      client.close(force: true);
    }
  }

  Future<void> loadInspectorHistory({bool force = false}) async {
    if (_inspectorHistoryLoaded && !force) return;
    _inspectorHistoryLoaded = true;
    final raw = await store.loadInspectorHistory();
    if (_disposed) return;
    final parsed = <StrategyInspectorReport>[];
    for (final item in raw) {
      try {
        parsed.add(StrategyInspectorReport.fromJson(item));
      } catch (_) {}
    }
    _inspectorHistory = parsed;
    _strategyInspectorReport ??= parsed.firstOrNull;
    notifyListeners();
  }

  Future<void> clearInspectorHistory() async {
    _inspectorHistory = const [];
    _strategyInspectorReport = null;
    notifyListeners();
    await store.clearInspectorHistory();
  }

  void selectInspectorHistoryReport(StrategyInspectorReport report) {
    _strategyInspectorReport = report;
    _strategyInspectorError = '';
    notifyListeners();
  }

  void cancelStrategyInspector() {
    _strategyInspectorToken?.cancel();
  }

  Future<bool> _ensureTunnelForInspector() async {
    if (_tunnel.status.isActive) return true;
    final hasNodes = _settings.profiles.isNotEmpty ||
        _settings.subscriptions.any((s) => s.enabled && s.url.trim().isNotEmpty);
    if (!hasNodes &&
        !_settings.desync.enabled &&
        _settings.routingMode != RoutingMode.desync) {
      await _update(
        _settings.copyWith(
          desync: _settings.desync.copyWith(enabled: true),
        ),
      );
    }
    await toggleTunnel();
    await _waitForLocalProxyReady();
    return _tunnel.status.isActive;
  }

  Future<({bool ok, bool verified32k, int rttMs, int goodputBps})>
      _probeBytesViaCore(
    String url, {
    Duration timeout = const Duration(milliseconds: 2800),
    CancellationToken? token,
  }) async {
    token?.throwIfCancelled();
    final client = HttpClient()
      ..connectionTimeout = timeout
      ..idleTimeout = const Duration(seconds: 1)
      ..badCertificateCallback = (_, _, _) => true;
    if (_tunnel.status.isActive) {
      client.findProxy = (_) => 'PROXY 127.0.0.1:2080';
    }
    void cancelCb() => client.close(force: true);
    token?.onCancel(cancelCb);
    final sw = Stopwatch()..start();
    try {
      final req = await client.getUrl(Uri.parse(url)).timeout(timeout);
      req.headers.set('Cache-Control', 'no-cache');
      req.headers.set('Connection', 'close');
      req.headers.set('Accept-Encoding', 'identity');
      final resp = await req.close().timeout(timeout);
      var bytes = 0;
      await for (final chunk in resp.timeout(timeout)) {
        token?.throwIfCancelled();
        bytes += chunk.length;
        if (bytes >= 33 * 1024) break;
      }
      sw.stop();
      final elapsedMs = sw.elapsedMilliseconds.clamp(1, 60000);
      final ok = resp.statusCode > 0 && resp.statusCode < 500;
      final goodputBps = bytes > 0 ? ((bytes * 8) * 1000) ~/ elapsedMs : 0;
      return (
        ok: ok,
        verified32k: ok && bytes >= 28672,
        rttMs: ok ? elapsedMs : 0,
        goodputBps: goodputBps,
      );
    } on OperationCancelledException {
      rethrow;
    } catch (_) {
      return (ok: false, verified32k: false, rttMs: 0, goodputBps: 0);
    } finally {
      token?.removeListener(cancelCb);
      client.close(force: true);
    }
  }

  Future<List<StrategyCandidateResult>> _compatProbeStrategies({
    required List<TargetAuditResult> targets,
    required List<
            ({String preset, String fooling, String label, bool tlsrecFirst})>
        candidates,
    required InspectorProgressCallback onProgress,
    required CancellationToken token,
  }) async {
    final prevRoutingMode = _settings.routingMode;
    final prevDesync = _settings.desync;
    final results = <StrategyCandidateResult>[];
    var changedConfig = false;

    try {
      for (var i = 0; i < candidates.length; i++) {
        token.throwIfCancelled();
        final item = candidates[i];
        onProgress(StrategyInspectorProgress(
          phase: InspectorPhase.strategySweep,
          step: i + 1,
          total: candidates.length,
          message:
              'Совместимый подбор [${i + 1}/${candidates.length}]: ${item.label}...',
          fraction: 0.45 + 0.50 * ((i + 1) / candidates.length),
        ));

        changedConfig = true;
        await _update(_settings.copyWith(
          routingMode: RoutingMode.desync,
          desync: _settings.desync.copyWith(
            enabled: true,
            preset: item.preset,
            fooling: item.fooling,
            tlsrecFirst: item.tlsrecFirst,
            autoTune: false,
          ),
        ));
        if (_tunnel.status.isActive) {
          await _restartActiveTunnel();
        } else {
          await toggleTunnel();
          await _waitForLocalProxyReady();
        }
        token.throwIfCancelled();

        final passed = <String>[];
        final failed = <String>[];
        var v32 = 0;
        var rttSum = 0;
        var rttCnt = 0;
        var bpsSum = 0;
        var bpsCnt = 0;

        for (final t in targets) {
          token.throwIfCancelled();
          final path = t.host == 'discord.com'
              ? '/api/v9/experiments'
              : (t.host == 'www.youtube.com' ? '/generate_204' : '/');
          final probe = await _probeBytesViaCore(
            'https://${t.host}:${t.port}$path',
            timeout: const Duration(milliseconds: 2600),
            token: token,
          );
          if (probe.ok) {
            passed.add(t.host);
            if (probe.verified32k) v32++;
            if (probe.rttMs > 0) {
              rttSum += probe.rttMs;
              rttCnt++;
            }
            if (probe.goodputBps > 0) {
              bpsSum += probe.goodputBps;
              bpsCnt++;
            }
          } else {
            failed.add(t.host);
          }
        }

        results.add(StrategyCandidateResult(
          key: 'c:${item.preset}:${item.fooling}',
          preset: item.preset,
          fooling: item.fooling,
          tlsrecFirst: item.tlsrecFirst,
          label: item.label,
          rawMode: item.preset,
          rawFooling: item.fooling,
          passedHosts: passed,
          failedHosts: failed,
          verified32kCount: v32,
          avgRttMs: rttCnt > 0 ? rttSum ~/ rttCnt : 0,
          avgGoodputBps: bpsCnt > 0 ? bpsSum ~/ bpsCnt : 0,
        ));
      }
      return results;
    } finally {
      if (changedConfig) {
        await _update(_settings.copyWith(
          routingMode: prevRoutingMode,
          desync: prevDesync,
        ));
        if (_tunnel.status.isActive) {
          await _restartActiveTunnel();
        }
      }
    }
  }

  Future<StrategyInspectorReport?> runStrategyInspector({
    required List<String> suiteIds,
    String customTargets = '',
    InspectorRunMode mode = InspectorRunMode.smart,
    bool probeProtocols = true,
    bool stream192k = false,
    bool autoApplyBest = false,
    bool autoStartTunnel = false,
  }) async {
    if (_runningStrategyInspector) return _strategyInspectorReport;

    final token = CancellationToken();
    _strategyInspectorToken = token;
    _runningStrategyInspector = true;
    _strategyInspectorError = '';
    _strategyInspectorProgress = const StrategyInspectorProgress(
      phase: InspectorPhase.networkProbes,
      step: 0,
      total: 1,
      message: 'Подготовка инспектора пути...',
      fraction: 0.02,
    );
    notifyListeners();

    try {
      await loadInspectorHistory();
      if (autoStartTunnel &&
          mode != InspectorRunMode.inspectOnly &&
          !_tunnel.status.isActive) {
        await _ensureTunnelForInspector();
      }
      final netType = await bridge.networkType();
      _lastNetType = netType;
      var rawAvailable = false;
      try {
        final rootInfo = await bridge.probeRoot();
        rawAvailable = rootInfo.rootAvailable;
      } catch (_) {}

      final service = StrategyInspectorService(
        clashRequest: _clashApiRequest,
        isIos: Platform.isIOS,
        coreVersion: _installedCoreVersion,
        networkType: netType,
        rawSocketsLikelyAvailable: rawAvailable,
      );

      final report = await service.runFull(
        suiteIds: suiteIds,
        customTargets: customTargets,
        runMode: mode,
        probeProtocols: probeProtocols,
        stream192k: stream192k,
        tunnelActive: _tunnel.status.isActive,
        compatProbe: _compatProbeStrategies,
        onProgress: (p) {
          if (_disposed) return;
          _strategyInspectorProgress = p;
          notifyListeners();
        },
        onPartialReport: (partial) {
          if (_disposed) return;
          _strategyInspectorReport = partial;
          notifyListeners();
        },
        token: token,
      );

      if (_disposed) return report;
      _strategyInspectorReport = report;
      _inspectorHistory = [
        report,
        ..._inspectorHistory.where((h) => h.id != report.id),
      ].take(20).toList(growable: false);
      unawaited(store.saveInspectorHistory(
        _inspectorHistory.map((e) => e.toJson()).toList(growable: false),
      ));

      if (autoApplyBest && report.bestStrategy != null) {
        await applyStrategyInspectorCandidate(
          report.bestStrategy!,
          pinDomains: report.coreSupportsDesyncApi,
          ttlCalibration: report.ttlCalibration,
        );
      }
      return report;
    } on OperationCancelledException {
      _strategyInspectorProgress = StrategyInspectorProgress(
        phase: InspectorPhase.cancelled,
        step: _strategyInspectorProgress.step,
        total: _strategyInspectorProgress.total,
        message: 'Проверка остановлена пользователем',
        fraction: _strategyInspectorProgress.fraction,
      );
      return _strategyInspectorReport;
    } catch (e) {
      _strategyInspectorError = e.toString();
      _strategyInspectorProgress = const StrategyInspectorProgress(
        phase: InspectorPhase.failed,
        step: 0,
        total: 1,
        message: 'Ошибка инспектора',
        fraction: 0.0,
      );
      return _strategyInspectorReport;
    } finally {
      _runningStrategyInspector = false;
      if (identical(_strategyInspectorToken, token)) {
        _strategyInspectorToken = null;
      }
      if (!_disposed) {
        notifyListeners();
      }
    }
  }

  /// Запускает туннель (если остановлен) и выполняет Фазу 2 подбора поверх текущего отчёта.
  Future<StrategyInspectorReport?> runStrategyPickerForCurrentReport({
    InspectorRunMode mode = InspectorRunMode.smart,
    bool stream192k = false,
    bool autoApplyBest = false,
  }) async {
    final existing = _strategyInspectorReport;
    if (existing == null || _runningStrategyInspector) return existing;

    final token = CancellationToken();
    _strategyInspectorToken = token;
    _runningStrategyInspector = true;
    _strategyInspectorError = '';
    _strategyInspectorProgress = const StrategyInspectorProgress(
      phase: InspectorPhase.strategySweep,
      step: 0,
      total: 1,
      message: 'Запуск туннеля и переход к подбору стратегий...',
      fraction: 0.45,
    );
    notifyListeners();

    try {
      final started = await _ensureTunnelForInspector();
      if (!started) {
        _strategyInspectorError = 'Не удалось запустить туннель для подбора';
        return existing;
      }
      final netType = await bridge.networkType();
      _lastNetType = netType;
      var rawAvailable = false;
      try {
        final rootInfo = await bridge.probeRoot();
        rawAvailable = rootInfo.rootAvailable;
      } catch (_) {}

      final service = StrategyInspectorService(
        clashRequest: _clashApiRequest,
        isIos: Platform.isIOS,
        coreVersion: _installedCoreVersion,
        networkType: netType,
        rawSocketsLikelyAvailable: rawAvailable,
      );

      final report = await service.runSweepOnExistingReport(
        existing,
        runMode: mode,
        stream192k: stream192k,
        tunnelActive: _tunnel.status.isActive,
        compatProbe: _compatProbeStrategies,
        onProgress: (p) {
          if (_disposed) return;
          _strategyInspectorProgress = p;
          notifyListeners();
        },
        onPartialReport: (partial) {
          if (_disposed) return;
          _strategyInspectorReport = partial;
          notifyListeners();
        },
        token: token,
      );

      if (_disposed) return report;
      _strategyInspectorReport = report;
      _inspectorHistory = [
        report,
        ..._inspectorHistory.where((h) => h.id != report.id),
      ].take(20).toList(growable: false);
      unawaited(store.saveInspectorHistory(
        _inspectorHistory.map((e) => e.toJson()).toList(growable: false),
      ));

      if (autoApplyBest && report.bestStrategy != null) {
        await applyStrategyInspectorCandidate(
          report.bestStrategy!,
          pinDomains: report.coreSupportsDesyncApi,
          ttlCalibration: report.ttlCalibration,
        );
      }
      return report;
    } on OperationCancelledException {
      _strategyInspectorProgress = StrategyInspectorProgress(
        phase: InspectorPhase.cancelled,
        step: _strategyInspectorProgress.step,
        total: _strategyInspectorProgress.total,
        message: 'Подбор остановлен пользователем',
        fraction: _strategyInspectorProgress.fraction,
      );
      return _strategyInspectorReport;
    } catch (e) {
      _strategyInspectorError = e.toString();
      return _strategyInspectorReport;
    } finally {
      _runningStrategyInspector = false;
      if (identical(_strategyInspectorToken, token)) {
        _strategyInspectorToken = null;
      }
      if (!_disposed) {
        notifyListeners();
      }
    }
  }

  /// Применяет выбранную стратегию к `DesyncSettings` (и привязывает домены в AdaptiveBrain).
  Future<void> applyStrategyInspectorCandidate(
    StrategyCandidateResult candidate, {
    bool pinDomains = true,
    TtlCalibrationResult? ttlCalibration,
    bool keepAutoTune = true,
  }) async {
    final netType = await bridge.networkType();
    final nextFakeTtl =
        (ttlCalibration != null && ttlCalibration.optimalTtl > 0)
            ? ttlCalibration.optimalTtl
            : _settings.desync.fakeTtl;

    await _update(_settings.copyWith(
      desync: _settings.desync.copyWith(
        enabled: true,
        preset: candidate.preset,
        fooling: candidate.fooling,
        tlsrecFirst: candidate.tlsrecFirst,
        fakeTtl: nextFakeTtl,
        autoTune: keepAutoTune,
        wifiPreset:
            netType == 'wifi' ? candidate.preset : _settings.desync.wifiPreset,
        cellularPreset: netType == 'cellular'
            ? candidate.preset
            : _settings.desync.cellularPreset,
      ),
    ));

    if (_tunnel.status.isActive) {
      await _restartActiveTunnel();
      if (pinDomains && candidate.recipeId != null) {
        await Future<void>.delayed(const Duration(milliseconds: 250));
        for (final host in candidate.passedHosts) {
          await pinAdaptiveDesyncDomain(host, candidate.recipeId!);
        }
      }
    }
  }

  /// Закрепляет в нативном AdaptiveBrain лучший `recipe_id` по каждому домену из отчёта.
  Future<int> pinStrategyInspectorDomains(
    StrategyInspectorReport report,
  ) async {
    if (!_tunnel.status.isActive) return 0;
    var pinned = 0;
    for (final t in report.targets) {
      if (t.status == TargetAuditStatus.solvedByDesync &&
          t.solvedByRecipeId != null) {
        if (await pinAdaptiveDesyncDomain(t.host, t.solvedByRecipeId!)) {
          pinned++;
        }
      }
    }
    return pinned;
  }

  /// Отключает QUIC на маршруте десинхронизации для принудительного перехода в TCP.
  Future<void> applyStrategyInspectorQuicAction() async {
    await _update(_settings.copyWith(
      desync: _settings.desync.copyWith(
        quicDesync: false,
        quicMode: 'reject',
      ),
    ));
    if (_tunnel.status.isActive) {
      await _restartActiveTunnel();
    }
  }

  /// Добавляет нерешённые домены в пользовательские правила маршрута `proxy`.
  Future<int> routeInspectorDomainsToProxy(List<String> domains) async {
    final list = List<CustomRule>.from(_settings.customRules);
    var added = 0;
    for (final raw in domains) {
      final clean = raw.trim().toLowerCase();
      if (clean.isEmpty) continue;
      final exists = list.any(
        (r) =>
            r.value.trim().toLowerCase() == clean &&
            r.action == 'proxy' &&
            (r.type == 'domain_suffix' || r.type == 'domain'),
      );
      if (exists) continue;
      list.add(CustomRule(
        id: 'insp_${DateTime.now().millisecondsSinceEpoch}_${clean.hashCode.abs()}',
        type: 'domain_suffix',
        value: clean,
        action: 'proxy',
        enabled: true,
      ));
      added++;
    }
    if (added > 0) {
      await _update(_settings.copyWith(customRules: list));
      if (_tunnel.status.isActive) {
        await _restartActiveTunnel();
      }
    }
    return added;
  }

  /// Формирует компактный JSON-отчёт для экспорта с учётом `privacyMode`.
  String exportInspectorReportJson(StrategyInspectorReport report) {
    final rawMap = report.toCompactExportMap();
    if (!_settings.privacyMode) {
      return const JsonEncoder.withIndent('  ').convert(rawMap);
    }
    final maskedTargets = report.targets
        .map((t) {
          final m = t.toJson();
          if (t.ip != null && t.ip!.isNotEmpty) {
            m['ip'] = PrivacyMask.maskIp(t.ip!);
          }
          if (t.detail != null && t.detail!.isNotEmpty) {
            m['detail'] = PrivacyMask.redactLogLine(t.detail!);
          }
          return m;
        })
        .toList(growable: false);
    rawMap['targets'] = maskedTargets;
    final redacted = PrivacyMask.redactJsonValue(rawMap);
    return const JsonEncoder.withIndent('  ').convert(redacted);
  }

  /// Приватный каталог приложения: туда кладутся списки правил.
  Future<String> filesDirectory() => bridge.filesDir();

  @override
  void dispose() {
    _disposed = true;
    cancelStrategyInspector();
    cancelSubscriptionsUpdate();
    cancelResourcesUpdate();
    _pingCoalesceTimer?.cancel();
    _deferredListRestartTimer?.cancel();
    _deferredListRestartTimer = null;
    stopTrafficPolling();
    themeModeNotifier.dispose();
    trafficRevision.dispose();
    pingRevision.dispose();
    for (final n in _serverRevisions.values) {
      n.dispose();
    }
    _serverRevisions.clear();
    lists.close();
    super.dispose();
  }
}

/// Запись об активном/недавнем соединении из журнала ядра.
class ConnectionEntry {
  const ConnectionEntry({
    required this.timestamp,
    required this.network,
    required this.target,
    required this.host,
    required this.port,
    required this.route,
  });

  final String timestamp;
  final String network;
  final String target;
  final String host;
  final int port;
  final String route;

  static final RegExp _connectRe = RegExp(
    r'(\d{2}:\d{2}:\d{2}).*?\b(tcp|udp)\b\s+([^\s]+\s*->\s*)?([a-zA-Z0-9._-]+|\[\:?[0-9a-fA-F:]+\]):(\d+)',
    caseSensitive: false,
  );

  static ConnectionEntry? tryParse(String line) {
    final m = _connectRe.firstMatch(line);
    if (m == null) return null;
    final time = m.group(1) ?? '';
    final net = (m.group(2) ?? 'tcp').toUpperCase();
    final host = m.group(4) ?? '';
    final port = int.tryParse(m.group(5) ?? '0') ?? 0;
    var route = 'proxy';
    final lower = line.toLowerCase();
    if (lower.contains('hijack-dns')) {
      route = 'dns';
    } else if (lower.contains('direct')) {
      route = 'direct';
    } else if (lower.contains('desync')) {
      route = 'desync';
    } else if (lower.contains('block')) {
      route = 'block';
    }
    return ConnectionEntry(
      timestamp: time,
      network: net,
      target: '$host:$port',
      host: host,
      port: port,
      route: route,
    );
  }
}

/// Результат тестирования одной связки `preset × fooling` в снайпере DPI.
class DesyncScanEntry {
  const DesyncScanEntry({
    required this.preset,
    required this.fooling,
    required this.label,
    required this.youtubeMs,
    required this.discordMs,
    required this.avgMs,
  });

  final String preset;
  final String fooling;
  final String label;
  final int youtubeMs;
  final int discordMs;
  final int avgMs;

  bool get ok => avgMs >= 0;
}

/// Состояние привязки и задержки сервера для отдельного сервиса в мульти-URL балансировщике.
class ServiceBalancerStatus {
  const ServiceBalancerStatus({
    required this.serviceId,
    this.profile,
    this.latencyMs = -1,
    this.isPinned = false,
    this.probing = false,
  });

  final String serviceId;
  final Profile? profile;
  final int latencyMs;
  final bool isPinned;
  final bool probing;
}

/// Узел (пир) сети Tailscale по данным `GET /tailscale`.
class TailscalePeerStatus {
  const TailscalePeerStatus({
    this.hostName = '',
    this.dnsName = '',
    this.tailscaleIps = const [],
    this.online = false,
    this.active = false,
    this.rxBytes = 0,
    this.txBytes = 0,
    this.exitNode = false,
    this.exitNodeOption = false,
    this.lastSeen = '',
    this.expired = false,
  });

  final String hostName;
  final String dnsName;
  final List<String> tailscaleIps;
  final bool online;
  final bool active;
  final int rxBytes;
  final int txBytes;
  final bool exitNode;
  final bool exitNodeOption;
  final String lastSeen;
  final bool expired;

  String get displayName => hostName.isNotEmpty
      ? hostName
      : (dnsName.isNotEmpty ? dnsName.split('.').first : primaryIp);

  String get primaryIp => tailscaleIps.isNotEmpty ? tailscaleIps.first : '';

  static TailscalePeerStatus fromJson(Map<String, dynamic> json) =>
      TailscalePeerStatus(
        hostName: (json['host_name'] ?? '').toString(),
        dnsName: (json['dns_name'] ?? '').toString(),
        tailscaleIps: ((json['tailscale_ips'] as List?) ?? const [])
            .map((e) => e.toString())
            .toList(growable: false),
        online: json['online'] == true,
        active: json['active'] == true,
        rxBytes: (json['rx_bytes'] as num?)?.toInt() ?? 0,
        txBytes: (json['tx_bytes'] as num?)?.toInt() ?? 0,
        exitNode: json['exit_node'] == true,
        exitNodeOption: json['exit_node_option'] == true,
        lastSeen: (json['last_seen'] ?? '').toString(),
        expired: json['expired'] == true,
      );
}

/// Состояние эндпоинта Tailscale по данным `GET /tailscale`.
class TailscaleEndpointStatus {
  const TailscaleEndpointStatus({
    this.tag = '',
    this.state = '',
    this.magicDnsSuffix = '',
    this.selfIps = const [],
    this.peers = const [],
  });

  final String tag;
  final String state;
  final String magicDnsSuffix;
  final List<String> selfIps;
  final List<TailscalePeerStatus> peers;

  static TailscaleEndpointStatus fromJson(Map<String, dynamic> json) {
    final selfObj = json['self'];
    final selfIps = selfObj is Map && selfObj['tailscale_ips'] is List
        ? (selfObj['tailscale_ips'] as List)
            .map((e) => e.toString())
            .toList(growable: false)
        : const <String>[];
    final rawPeers = json['peers'] as List? ?? const [];
    return TailscaleEndpointStatus(
      tag: (json['tag'] ?? '').toString(),
      state: (json['state'] ?? '').toString(),
      magicDnsSuffix: (json['magic_dns_suffix'] ?? '').toString(),
      selfIps: selfIps,
      peers: rawPeers
          .whereType<Map>()
          .map(
            (e) => TailscalePeerStatus.fromJson(
              e.map((k, v) => MapEntry(k.toString(), v)),
            ),
          )
          .toList(growable: false),
    );
  }
}

/// Результат пинга узла Tailscale (`GET /tailscale/{name}/ping`).
class TailscalePingResult {
  const TailscalePingResult({
    required this.latencyMs,
    required this.transportMode,
    this.relay = '',
  });

  final double latencyMs;

  /// `'direct'` (прямой UDP), `'derp'` (DERP relay) или `'unknown'`.
  final String transportMode;
  final String relay;

  bool get isDirect => transportMode == 'direct';
  bool get isDerp => transportMode == 'derp';

  static TailscalePingResult fromJson(
    Map<String, dynamic> json, {
    bool? peerActiveHint,
  }) {
    final latency = (json['latency'] as num?)?.toDouble() ?? 0.0;
    final rawMode = (json['mode'] ?? json['transport'] ?? '').toString().trim().toLowerCase();
    final relay = (json['derp'] ?? json['relay'] ?? '').toString().trim();
    final String transportMode;
    if (json['direct'] == true || rawMode == 'direct' || rawMode == 'udp') {
      transportMode = 'direct';
    } else if (json['direct'] == false ||
        relay.isNotEmpty ||
        rawMode.contains('derp') ||
        rawMode.contains('relay')) {
      transportMode = 'derp';
    } else if (peerActiveHint == true) {
      transportMode = 'direct';
    } else if (peerActiveHint == false) {
      transportMode = 'derp';
    } else {
      transportMode = 'unknown';
    }
    return TailscalePingResult(
      latencyMs: latency,
      transportMode: transportMode,
      relay: relay,
    );
  }
}

