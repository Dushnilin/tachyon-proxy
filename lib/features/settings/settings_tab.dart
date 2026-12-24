import 'dart:async' show unawaited;
import 'dart:io' show InternetAddressType, NetworkInterface, Platform;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../app/app.dart';
import '../../app/theme/tokens.dart';
import '../../app/widgets/morphe.dart';
import '../../app/widgets/qr_code_view.dart';
import '../../core/app_controller.dart';
import '../../core/l10n/app_locale.dart';
import '../../core/models/app_rules.dart';
import '../../core/services/core_bridge.dart';
import '../../core/services/privacy_mask.dart';
import '../../features/apps/apps_screen.dart';
import '../../features/connections/connections_screen.dart';
import '../../features/diagnostics/diagnostics_screen.dart';
import '../../features/dns/dns_screen.dart';
import '../../features/logs/logs_screen.dart';
import '../../features/profiles/profiles_tab.dart' show showBalancerSettingsSheet;

enum _SettingsSubPage {
  network('Сеть и диагностика'),
  tunnel('Туннель и Desync'),
  system('Система и бэкап');

  const _SettingsSubPage(this.label);
  final String label;
}

/// Экран настроек: оформление, сеть, системные параметры, резервное копирование и сведения о сборке.
class SettingsTab extends StatefulWidget {
  const SettingsTab({super.key});

  @override
  State<SettingsTab> createState() => _SettingsTabState();
}

class _SettingsTabState extends State<SettingsTab> {
  String _version = '';
  _SettingsSubPage _page = _SettingsSubPage.network;
  List<String> _lanAddresses = const [];
  Map<String, dynamic>? _coreMemory;
  bool _loadingCoreMemory = false;

  Future<void> _refreshCoreMemory(AppController controller) async {
    if (_loadingCoreMemory) return;
    setState(() => _loadingCoreMemory = true);
    final mem = await controller.fetchCoreMemory();
    if (!mounted) return;
    setState(() {
      _coreMemory = mem;
      _loadingCoreMemory = false;
    });
  }

  Future<void> _trimCoreMemory(AppController controller) async {
    setState(() => _loadingCoreMemory = true);
    final res = await controller.trimCoreMemory();
    final mem = await controller.fetchCoreMemory();
    if (!mounted) return;
    setState(() {
      _coreMemory = mem ?? res;
      _loadingCoreMemory = false;
    });
    ScaffoldMessenger.maybeOf(context)?.showSnackBar(
      SnackBar(
        content: Text(
          res != null
              ? AppLocale.tr(
                  'Память ядра освобождена (trim)',
                  'Core memory trimmed',
                )
              : AppLocale.tr(
                  'Ядро не активно или trim недоступен',
                  'Core inactive or trim unavailable',
                ),
        ),
      ),
    );
  }

  Future<void> _refreshLanIps() async {
    try {
      final interfaces = await NetworkInterface.list(
        type: InternetAddressType.IPv4,
        includeLinkLocal: false,
      );
      final found = <String>[];
      for (final iface in interfaces) {
        final name = iface.name.toLowerCase();
        if (name.contains('tun') ||
            name.contains('ppp') ||
            name.contains('wg') ||
            name == 'lo') {
          continue;
        }
        for (final addr in iface.addresses) {
          final ip = addr.address;
          if (ip.startsWith('127.') ||
              ip.startsWith('10.10.0.') ||
              ip.startsWith('172.19.0.')) {
            continue;
          }
          if (!found.contains(ip)) found.add(ip);
        }
      }
      if (mounted) {
        setState(() => _lanAddresses = found);
      }
    } catch (_) {}
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      final controller = AppScope.read(context);
      unawaited(controller.refreshWifiInfo());
      if (controller.settings.allowLan) {
        unawaited(_refreshLanIps());
      }
      final version = await controller.coreVersion();
      if (mounted) setState(() => _version = version);
    });
  }

  @override
  Widget build(BuildContext context) {
    final controller = AppScope.of(context);
    final tokens = context.tokens;
    final settings = controller.settings;

    final isLight = settings.themeMode == 'light';

    return Scaffold(
      backgroundColor: tokens.surface,
      appBar: AppBar(
        title: const Text('Настройки'),
        actions: [
          IconButton(
            tooltip: 'Проверить конфигурацию ядра',
            onPressed: () => _checkConfig(context, controller),
            icon: const Icon(Icons.verified_outlined, size: 20),
          ),
          IconButton(
            tooltip: isLight ? 'Включить тёмную тему' : 'Включить светлую тему',
            onPressed: () => controller.setThemeMode(isLight ? 'dark' : 'light'),
            icon: Icon(
              isLight ? Icons.dark_mode_outlined : Icons.light_mode_outlined,
              size: 20,
            ),
          ),
        ],
      ),
      body: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(Space.lg, 2, Space.lg, Space.xs),
            child: HairlineCard(
              padding: const EdgeInsets.all(3),
              child: Row(
                children: [
                  for (final subPage in _SettingsSubPage.values)
                    Expanded(
                      child: FocusableTap(
                        borderRadius: BorderRadius.circular(Radii.control),
                        onTap: () => setState(() => _page = subPage),
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                            vertical: 7,
                            horizontal: 4,
                          ),
                          decoration: BoxDecoration(
                            color: _page == subPage
                                ? tokens.accentSoft
                                : Colors.transparent,
                            borderRadius: BorderRadius.circular(Radii.control),
                            border: Border.all(
                              color: _page == subPage
                                  ? tokens.accent
                                  : Colors.transparent,
                            ),
                          ),
                          child: Text(
                            subPage.label,
                            textAlign: TextAlign.center,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 11.5,
                              fontWeight: _page == subPage
                                  ? FontWeight.w600
                                  : FontWeight.w400,
                              color: _page == subPage ? tokens.ink : tokens.muted,
                            ),
                          ),
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ),
          Expanded(
            child: ListView(
              padding: const EdgeInsets.fromLTRB(Space.lg, Space.xs, Space.lg, Space.xl),
              children: [
                if (_page == _SettingsSubPage.network) ...[
                  const SectionLabel('Инструменты и маршрутизация'),
                  Row(
                    children: [
                      Expanded(
                        child: _CompactToolCard(
                          icon: Icons.bolt_rounded,
                          title: 'Балансировщик',
                          subtitle:
                              '${settings.balancer.modeOption.shortLabel} · Top-${settings.balancer.pool}',
                          accent: true,
                          onTap: () => showBalancerSettingsSheet(context, controller),
                        ),
                      ),
                      const SizedBox(width: Space.sm),
                      Expanded(
                        child: _CompactToolCard(
                          icon: Icons.dns_outlined,
                          title: 'DNS и FakeIP',
                          subtitle: settings.dns.servers.isEmpty
                              ? 'системный${settings.dns.fakeIp ? " · FakeIP" : ""}'
                              : '${settings.dns.servers.length} серв.${settings.dns.fakeIp ? " · FakeIP" : ""}',
                          onTap: () => Navigator.of(context).push(
                            MaterialPageRoute<void>(builder: (_) => const DnsScreen()),
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: Space.sm),
                  Row(
                    children: [
                      Expanded(
                        child: _CompactToolCard(
                          icon: Icons.apps_outlined,
                          title: 'Приложения',
                          subtitle: settings.appRoutes.isNotEmpty
                              ? '${settings.appRoutes.length} правил'
                              : (settings.appsMode == AppsMode.all
                                  ? 'весь трафик'
                                  : '${settings.appPackages.length} выбр.'),
                          onTap: () => Navigator.of(context).push(
                            MaterialPageRoute<void>(builder: (_) => const AppsScreen()),
                          ),
                        ),
                      ),
                      const SizedBox(width: Space.sm),
                      Expanded(
                        child: _CompactToolCard(
                          icon: Icons.hub_outlined,
                          title: 'Соединения',
                          subtitle: 'живой монитор',
                          onTap: () => Navigator.of(context).push(
                            MaterialPageRoute<void>(
                              builder: (_) => const ConnectionsScreen(),
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: Space.sm),
                  Row(
                    children: [
                      Expanded(
                        child: _CompactToolCard(
                          icon: Icons.speed_rounded,
                          title: 'Диагностика',
                          subtitle: 'IP, пинг, спидтест',
                          onTap: () => Navigator.of(context).push(
                            MaterialPageRoute<void>(
                              builder: (_) => const DiagnosticsScreen(),
                            ),
                          ),
                        ),
                      ),
                      const SizedBox(width: Space.sm),
                      Expanded(
                        child: _CompactToolCard(
                          icon: Icons.article_outlined,
                          title: 'Журнал ядра',
                          subtitle: 'уровень: ${settings.logLevel.toUpperCase()}',
                          onTap: () => Navigator.of(context).push(
                            MaterialPageRoute<void>(builder: (_) => const LogsScreen()),
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: Space.md),
                  const SectionLabel('Домашний Wi-Fi (Авто-пауза)'),
                  _HomeWifiSettingsCard(controller: controller),
                ],
                if (_page == _SettingsSubPage.tunnel) ...[
                  const SectionLabel('Режимы туннеля и отказоустойчивость'),
                  HairlineCard(
                    padding: const EdgeInsets.symmetric(
                      horizontal: Space.md,
                      vertical: Space.xs,
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        SwitchRow(
                          title: 'Умная отказоустойчивость (Smart Failover)',
                          subtitle: 'Автопереключение при недоступности узла',
                          value: settings.smartFailover,
                          onChanged: controller.setSmartFailover,
                        ),
                        const Hairline(),
                        SwitchRow(
                          title: 'Фрагментация TLS до прокси (LTE)',
                          subtitle: 'Дробить TLS ClientHello до прокси-узлов',
                          value: settings.proxyTlsFragment,
                          onChanged: controller.setProxyTlsFragment,
                        ),
                        const Hairline(),
                        SwitchRow(
                          title: 'Десинхронизация пакетов (Desync)',
                          subtitle:
                              'Рецепт: ${settings.desync.preset} · ${settings.desync.fooling}',
                          value: settings.desync.enabled,
                          onChanged: (value) => controller.setDesync(
                            settings.desync.copyWith(enabled: value),
                          ),
                        ),
                        const Hairline(),
                        SwitchRow(
                          title: 'Только локальный прокси (:2080 без TUN)',
                          subtitle: 'SOCKS5/HTTP без системного VPN-интерфейса',
                          value: settings.proxyOnly,
                          onChanged: controller.setProxyOnly,
                        ),
                        if (Platform.isAndroid) ...[
                          const Hairline(),
                          SwitchRow(
                            title: AppLocale.tr(
                              'Обходить локальные сети и точку доступа',
                              'Bypass LAN and hotspot subnets',
                            ),
                            subtitle: AppLocale.tr(
                              'Исключать LAN, tethering и мультикаст из перехвата',
                              'Exclude LAN, tethering and multicast from capture',
                            ),
                            value: settings.bypassLan,
                            onChanged: controller.setBypassLan,
                          ),
                          const Hairline(),
                          _RootDataplaneSection(controller: controller),
                        ],
                        const Hairline(),
                        SwitchRow(
                          title: AppLocale.tr(
                            'Фильтрация рекламы (AdBlock)',
                            'Ad blocking (AdBlock)',
                          ),
                          subtitle: AppLocale.tr(
                            'Локальные правила reject + списки ads_hagezi_pro',
                            'Local reject rules + ads_hagezi_pro lists',
                          ),
                          value: settings.adBlockEnabled,
                          onChanged: controller.setAdBlockEnabled,
                        ),
                        const Hairline(),
                        SwitchRow(
                          title: AppLocale.tr(
                            'Авто-подавление upstream FakeIP',
                            'Auto-suppress upstream FakeIP',
                          ),
                          subtitle: controller.upstreamFakeIpDetected
                              ? AppLocale.tr(
                                  'Обнаружен FakeIP на роутере — локальный FakeIP подавлен',
                                  'Upstream FakeIP detected — local FakeIP suppressed',
                                )
                              : AppLocale.tr(
                                  'Отключать локальный FakeIP при работе за роутером с FakeIP',
                                  'Disable local FakeIP when upstream router already uses FakeIP',
                                ),
                          value: settings.autoSuppressUpstreamFakeIp,
                          onChanged: controller.setAutoSuppressUpstreamFakeIp,
                        ),
                        const Hairline(),
                        SwitchRow(
                          title: 'Раздавать прокси в LAN (0.0.0.0:2080)',
                          subtitle: 'Доступ для устройств в домашней сети',
                          value: settings.allowLan,
                          onChanged: (value) async {
                            await controller.setAllowLan(value);
                            if (value) await _refreshLanIps();
                          },
                        ),
                        if (settings.allowLan)
                          Padding(
                            padding: const EdgeInsets.only(bottom: Space.sm),
                            child: Container(
                              width: double.infinity,
                              padding: const EdgeInsets.all(10),
                              decoration: BoxDecoration(
                                color: tokens.accentSoft.withValues(alpha: 0.45),
                                borderRadius: BorderRadius.circular(Radii.control),
                                border: Border.all(color: tokens.line),
                              ),
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Row(
                                    children: [
                                      Expanded(
                                        child: Text(
                                          _lanAddresses.isEmpty
                                              ? 'IP не определён — проверьте Wi-Fi или точку доступа'
                                              : 'Адрес прокси: ${_lanAddresses.map((ip) => '${controller.privacyMode ? PrivacyMask.maskIp(ip) : ip}:2080').join(' · ')}',
                                          style: TextStyle(
                                            fontSize: 12,
                                            fontWeight: FontWeight.w600,
                                            color: tokens.ink,
                                            fontFeatures: const [
                                              FontFeature.tabularFigures(),
                                            ],
                                          ),
                                        ),
                                      ),
                                      IconButton(
                                        tooltip: 'Обновить IP',
                                        visualDensity: VisualDensity.compact,
                                        icon: const Icon(Icons.refresh_rounded, size: 17),
                                        onPressed: _refreshLanIps,
                                      ),
                                      if (_lanAddresses.isNotEmpty)
                                        IconButton(
                                          tooltip: 'Скопировать IP',
                                          visualDensity: VisualDensity.compact,
                                          icon: const Icon(Icons.copy_rounded, size: 16),
                                          onPressed: () {
                                            Clipboard.setData(
                                              ClipboardData(text: _lanAddresses.first),
                                            );
                                            ScaffoldMessenger.maybeOf(context)?.showSnackBar(
                                              SnackBar(
                                                content: Text(
                                                  'Скопировано: ${controller.privacyMode ? PrivacyMask.maskIp(_lanAddresses.first) : _lanAddresses.first} (порт 2080)',
                                                ),
                                              ),
                                            );
                                          },
                                        ),
                                    ],
                                  ),
                                  const SizedBox(height: 4),
                                  Text(
                                    'HTTP / SOCKS5 без пароля. На клиенте укажите этот IP и порт 2080 (при раздаче точки доступа — IP из строки «Маршрутизатор» в настройках Wi-Fi клиента).',
                                    style: TextStyle(
                                      fontSize: 11,
                                      height: 1.35,
                                      color: tokens.muted,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                        const Hairline(),
                        SwitchRow(
                          title: 'Автозапуск при старте системы',
                          subtitle: 'Восстанавливать туннель после перезагрузки',
                          value: settings.autoStart,
                          onChanged: controller.setAutoStart,
                        ),
                        if (Platform.isAndroid) ...[
                          const Hairline(),
                          SwitchRow(
                            title: AppLocale.tr(
                              'Внешнее управление (Broadcast)',
                              'External control (Broadcast)',
                            ),
                            subtitle: AppLocale.tr(
                              'Tasker, MacroDroid, ADB-скрипты',
                              'Tasker, MacroDroid, ADB automation',
                            ),
                            value: settings.broadcastControl,
                            onChanged: controller.setBroadcastControl,
                          ),
                          if (settings.broadcastControl)
                            _BroadcastControlHint(tokens: tokens),
                        ],
                        if (Platform.isAndroid) ...[
                          const Hairline(),
                          FocusableTap(
                            onTap: () => CoreBridge.instance.openNotificationSettings(),
                            child: Padding(
                              padding: const EdgeInsets.symmetric(vertical: 10),
                              child: Row(
                                children: [
                                  Expanded(
                                    child: Column(
                                      crossAxisAlignment: CrossAxisAlignment.start,
                                      children: [
                                        Text(
                                          'Уведомление туннеля',
                                          style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                                                fontWeight: FontWeight.w500,
                                              ),
                                        ),
                                        const SizedBox(height: 2),
                                        Text(
                                          'Можно смахнуть в шторке — появится при смене сервера; нажмите для системных настроек',
                                          style: TextStyle(
                                            fontSize: 11.5,
                                            color: tokens.muted,
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                  Icon(
                                    Icons.chevron_right_rounded,
                                    size: 18,
                                    color: tokens.muted,
                                  ),
                                ],
                              ),
                            ),
                          ),
                        ],
                        const Hairline(),
                        SwitchRow(
                          title: 'Автообновление подписок',
                          subtitle: settings.autoUpdateSubs
                              ? (settings.autoUpdateIntervalMinutes % 60 == 0
                                  ? 'Каждые ${settings.autoUpdateIntervalMinutes ~/ 60} ч'
                                  : 'Каждые ${settings.autoUpdateIntervalMinutes} мин')
                              : 'Фоновая синхронизация списков серверов',
                          value: settings.autoUpdateSubs,
                          onChanged: controller.setAutoUpdateSubs,
                        ),
                        if (settings.autoUpdateSubs)
                          Padding(
                            padding: const EdgeInsets.fromLTRB(
                              Space.md,
                              0,
                              Space.md,
                              Space.sm,
                            ),
                            child: Wrap(
                              spacing: 6,
                              runSpacing: 6,
                              children: [
                                for (final preset in const [
                                  (60, '1 ч'),
                                  (180, '3 ч'),
                                  (360, '6 ч'),
                                  (720, '12 ч'),
                                  (1440, '24 ч'),
                                ])
                                  ChoiceChip(
                                    label: Text(preset.$2),
                                    selected:
                                        settings.autoUpdateIntervalMinutes == preset.$1,
                                    onSelected: (_) => controller
                                        .setAutoUpdateIntervalMinutes(preset.$1),
                                  ),
                                ActionChip(
                                  avatar: const Icon(Icons.schedule_rounded, size: 15),
                                  label: Text(
                                    const [60, 180, 360, 720, 1440]
                                            .contains(settings.autoUpdateIntervalMinutes)
                                        ? 'Своё...'
                                        : '${settings.autoUpdateIntervalMinutes} мин',
                                  ),
                                  onPressed: () async {
                                    final hoursInit =
                                        settings.autoUpdateIntervalMinutes ~/ 60;
                                    final minsInit =
                                        settings.autoUpdateIntervalMinutes % 60;
                                    final hCtrl = TextEditingController(
                                      text: hoursInit > 0 ? '$hoursInit' : '',
                                    );
                                    final mCtrl = TextEditingController(
                                      text: minsInit > 0 ? '$minsInit' : '',
                                    );
                                    final totalMins = await showDialog<int>(
                                      context: context,
                                      builder: (dCtx) => AlertDialog(
                                        title: const Text('Интервал автообновления'),
                                        content: Row(
                                          children: [
                                            Expanded(
                                              child: TextField(
                                                controller: hCtrl,
                                                keyboardType: TextInputType.number,
                                                decoration: const InputDecoration(
                                                  labelText: 'Часы',
                                                  hintText: '0–168',
                                                ),
                                              ),
                                            ),
                                            const SizedBox(width: Space.sm),
                                            Expanded(
                                              child: TextField(
                                                controller: mCtrl,
                                                keyboardType: TextInputType.number,
                                                decoration: const InputDecoration(
                                                  labelText: 'Минуты',
                                                  hintText: '15–59',
                                                ),
                                              ),
                                            ),
                                          ],
                                        ),
                                        actions: [
                                          TextButton(
                                            onPressed: () =>
                                                Navigator.of(dCtx).pop(),
                                            child: const Text('Отмена'),
                                          ),
                                          FilledButton(
                                            onPressed: () {
                                              final h =
                                                  int.tryParse(hCtrl.text.trim()) ?? 0;
                                              final m =
                                                  int.tryParse(mCtrl.text.trim()) ?? 0;
                                              final mins = (h * 60 + m).clamp(15, 10080);
                                              Navigator.of(dCtx).pop(mins);
                                            },
                                            child: const Text('Сохранить'),
                                          ),
                                        ],
                                      ),
                                    );
                                    hCtrl.dispose();
                                    mCtrl.dispose();
                                    if (totalMins != null) {
                                      await controller
                                          .setAutoUpdateIntervalMinutes(totalMins);
                                    }
                                  },
                                ),
                              ],
                            ),
                          ),
                        const Hairline(),
                        _ManualUpdatesSection(controller: controller),
                      ],
                    ),
                  ),
                  const SizedBox(height: Space.md),
                  const SectionLabel('Пакетный буфер (MTU) и журнал'),
                  HairlineCard(
                    padding: const EdgeInsets.symmetric(
                      horizontal: Space.md,
                      vertical: Space.sm,
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            SizedBox(
                              width: 54,
                              child: Text(
                                'MTU',
                                style: TextStyle(
                                  fontSize: 12,
                                  fontWeight: FontWeight.w600,
                                  color: tokens.muted,
                                ),
                              ),
                            ),
                            Expanded(
                              child: Wrap(
                                spacing: 6,
                                runSpacing: 4,
                                children: [
                                  for (final mtu in const [1280, 1360, 1400, 1420, 1500, 9000])
                                    FocusableTap(
                                      onTap: () => controller.setMtu(mtu),
                                      child: Pill(
                                        label: '$mtu',
                                        color: settings.mtu == mtu
                                            ? tokens.accent
                                            : tokens.faint,
                                        filled: settings.mtu == mtu,
                                      ),
                                    ),
                                ],
                              ),
                            ),
                          ],
                        ),
                        const Padding(
                          padding: EdgeInsets.symmetric(vertical: 6),
                          child: Hairline(),
                        ),
                        Row(
                          children: [
                            SizedBox(
                              width: 54,
                              child: Text(
                                'Логи',
                                style: TextStyle(
                                  fontSize: 12,
                                  fontWeight: FontWeight.w600,
                                  color: tokens.muted,
                                ),
                              ),
                            ),
                            Expanded(
                              child: Wrap(
                                spacing: 6,
                                runSpacing: 4,
                                children: [
                                  for (final level in const ['error', 'warn', 'info', 'debug'])
                                    FocusableTap(
                                      onTap: () => controller.setLogLevel(level),
                                      child: Pill(
                                        label: level.toUpperCase(),
                                        color: settings.logLevel == level
                                            ? tokens.accent
                                            : tokens.faint,
                                        filled: settings.logLevel == level,
                                      ),
                                    ),
                                ],
                              ),
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),
                ],
                if (_page == _SettingsSubPage.system) ...[
                  const SectionLabel('Центр обновлений'),
                  HairlineCard(
                    padding: const EdgeInsets.all(Space.md),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Row(
                          children: [
                            Icon(Icons.memory_rounded, size: 17, color: tokens.muted),
                            const SizedBox(width: Space.sm),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    'Ядро tachyon-core',
                                    style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                                          fontWeight: FontWeight.w600,
                                        ),
                                  ),
                                  Builder(
                                    builder: (context) {
                                      final shownVer =
                                          controller.installedCoreVersion.isNotEmpty
                                              ? controller.installedCoreVersion
                                              : _version;
                                      return Text(
                                        shownVer.isEmpty
                                            ? 'Чтение версии...'
                                            : (controller.hasCoreUpdate
                                                ? '$shownVer → доступно v${controller.latestCoreVersion}'
                                                : 'Установлено: $shownVer'),
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: TextStyle(
                                          fontSize: 11,
                                          color: controller.hasCoreUpdate
                                              ? tokens.accent
                                              : tokens.muted,
                                          fontFeatures: const [
                                            FontFeature.tabularFigures(),
                                          ],
                                        ),
                                      );
                                    },
                                  ),
                                ],
                              ),
                            ),
                            FilledButton.tonalIcon(
                              style: FilledButton.styleFrom(
                                visualDensity: VisualDensity.compact,
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 10,
                                  vertical: 4,
                                ),
                              ),
                              onPressed: controller.isAnyUpdateRunning
                                  ? null
                                  : () => controller.updateEngineOnly(),
                              icon: controller.updatingEngine
                                  ? const SizedBox(
                                      width: 12,
                                      height: 12,
                                      child: CircularProgressIndicator(strokeWidth: 2),
                                    )
                                  : const Icon(Icons.bolt_rounded, size: 14),
                              label: const Text('Ядро', style: TextStyle(fontSize: 11.5)),
                            ),
                          ],
                        ),
                        const Padding(
                          padding: EdgeInsets.symmetric(vertical: 8),
                          child: Hairline(),
                        ),
                        Row(
                          children: [
                            Icon(
                              Icons.install_mobile_rounded,
                              size: 17,
                              color: tokens.muted,
                            ),
                            const SizedBox(width: Space.sm),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    Platform.isIOS
                                        ? 'Приложение (IPA)'
                                        : 'Приложение (APK)',
                                    style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                                          fontWeight: FontWeight.w600,
                                        ),
                                  ),
                                  Text(
                                    controller.hasAppUpdate
                                        ? 'v${controller.installedAppVersion} → доступно v${controller.latestAppVersion}'
                                        : 'Версия v${controller.installedAppVersion}',
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontSize: 11,
                                      color: controller.hasAppUpdate
                                          ? tokens.accent
                                          : tokens.muted,
                                      fontFeatures: const [
                                        FontFeature.tabularFigures(),
                                      ],
                                    ),
                                  ),
                                ],
                              ),
                            ),
                            FilledButton.tonalIcon(
                              style: FilledButton.styleFrom(
                                visualDensity: VisualDensity.compact,
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 10,
                                  vertical: 4,
                                ),
                              ),
                              onPressed: controller.isAnyUpdateRunning
                                  ? null
                                  : () => controller.updateAppOnly(),
                              icon: controller.updatingApp
                                  ? const SizedBox(
                                      width: 12,
                                      height: 12,
                                      child: CircularProgressIndicator(strokeWidth: 2),
                                    )
                                  : const Icon(Icons.system_update_alt_rounded, size: 14),
                              label: Text(
                                Platform.isIOS ? 'IPA' : 'APK',
                                style: const TextStyle(fontSize: 11.5),
                              ),
                            ),
                          ],
                        ),
                        const Padding(
                          padding: EdgeInsets.symmetric(vertical: 8),
                          child: Hairline(),
                        ),
                        Row(
                          children: [
                            Icon(
                              Icons.rule_folder_outlined,
                              size: 17,
                              color: tokens.muted,
                            ),
                            const SizedBox(width: Space.sm),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    'Списки правил (.trs)',
                                    style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                                          fontWeight: FontWeight.w600,
                                        ),
                                  ),
                                  Text(
                                    'Базы доменов и подсетей tachyon-lists',
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontSize: 11,
                                      color: tokens.muted,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                            FilledButton.tonalIcon(
                              style: FilledButton.styleFrom(
                                visualDensity: VisualDensity.compact,
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 10,
                                  vertical: 4,
                                ),
                              ),
                              onPressed: controller.isAnyUpdateRunning
                                  ? null
                                  : () => controller.updateListsOnly(),
                              icon: controller.updatingLists
                                  ? const SizedBox(
                                      width: 12,
                                      height: 12,
                                      child: CircularProgressIndicator(strokeWidth: 2),
                                    )
                                  : const Icon(Icons.cloud_download_outlined, size: 14),
                              label: const Text('Списки', style: TextStyle(fontSize: 11.5)),
                            ),
                          ],
                        ),
                        if (controller.updateStatusText.isNotEmpty) ...[
                          const SizedBox(height: Space.xs),
                          Text(
                            controller.updateStatusText,
                            style: TextStyle(
                              fontSize: 11.5,
                              color: (controller.hasCoreUpdate || controller.hasAppUpdate)
                                  ? tokens.accent
                                  : tokens.muted,
                            ),
                          ),
                        ],
                        if (controller.isAnyUpdateRunning) ...[
                          const SizedBox(height: 6),
                          ClipRRect(
                            borderRadius: BorderRadius.circular(4),
                            child: LinearProgressIndicator(
                              value: controller.updateProgress > 0
                                  ? controller.updateProgress
                                  : null,
                              minHeight: 5,
                            ),
                          ),
                        ],
                        const SizedBox(height: Space.sm),
                        Row(
                          children: [
                            Text(
                              AppLocale.tr('Канал:', 'Channel:'),
                              style: TextStyle(fontSize: 12, color: tokens.muted),
                            ),
                            const SizedBox(width: Space.sm),
                            Expanded(
                              child: Wrap(
                                spacing: 6,
                                runSpacing: 4,
                                children: [
                                  for (final ch in const [
                                    ('auto', 'auto'),
                                    ('stable', 'stable'),
                                    ('beta', 'beta (+rc)'),
                                  ])
                                    FocusableTap(
                                      onTap: () async {
                                        await controller.setUpdateChannel(ch.$1);
                                        await controller.checkUpdates();
                                      },
                                      child: Pill(
                                        label: ch.$2,
                                        color: settings.updateChannel == ch.$1
                                            ? tokens.accent
                                            : tokens.faint,
                                        filled: settings.updateChannel == ch.$1,
                                      ),
                                    ),
                                ],
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: Space.sm),
                        OutlinedButton.icon(
                          style: OutlinedButton.styleFrom(
                            visualDensity: VisualDensity.compact,
                          ),
                          onPressed: (controller.checkingUpdates ||
                                  controller.isAnyUpdateRunning)
                              ? null
                              : () => controller.checkUpdates(),
                          icon: controller.checkingUpdates
                              ? const SizedBox(
                                  width: 12,
                                  height: 12,
                                  child: CircularProgressIndicator(strokeWidth: 2),
                                )
                              : const Icon(Icons.sync_rounded, size: 15),
                          label: const Text(
                            'Проверить обновления на GitHub',
                            style: TextStyle(fontSize: 12),
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: Space.md),
                  SectionLabel(
                    AppLocale.tr(
                      'Интерфейс, приватность и память ядра',
                      'Interface, privacy & core memory',
                    ),
                  ),
                  HairlineCard(
                    padding: const EdgeInsets.symmetric(
                      horizontal: Space.md,
                      vertical: Space.sm,
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Row(
                          children: [
                            Text(
                              AppLocale.tr('Язык / Language', 'Language'),
                              style: TextStyle(
                                fontSize: 13,
                                fontWeight: FontWeight.w500,
                                color: tokens.ink,
                              ),
                            ),
                            const Spacer(),
                            for (final lang in const [('ru', 'RU'), ('en', 'EN')]) ...[
                              FocusableTap(
                                onTap: () => controller.setLanguage(lang.$1),
                                child: Pill(
                                  label: lang.$2,
                                  color: settings.language == lang.$1
                                      ? tokens.accent
                                      : tokens.faint,
                                  filled: settings.language == lang.$1,
                                ),
                              ),
                              if (lang.$1 == 'ru') const SizedBox(width: 6),
                            ],
                          ],
                        ),
                        const Padding(
                          padding: EdgeInsets.symmetric(vertical: 6),
                          child: Hairline(),
                        ),
                        SwitchRow(
                          title: AppLocale.tr('Режим приватности', 'Privacy Mode'),
                          subtitle: AppLocale.tr(
                            'Скрывать IP, серверы, подписки и SSID в интерфейсе',
                            'Mask IPs, server hosts, subscription URLs and SSIDs',
                          ),
                          value: settings.privacyMode,
                          onChanged: controller.setPrivacyMode,
                        ),
                        const Hairline(),
                        Padding(
                          padding: const EdgeInsets.only(top: 8),
                          child: Row(
                            children: [
                              Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Text(
                                      AppLocale.tr('Память ядра', 'Core Memory'),
                                      style: const TextStyle(
                                        fontSize: 13,
                                        fontWeight: FontWeight.w500,
                                      ),
                                    ),
                                    const SizedBox(height: 2),
                                    Text(
                                      _coreMemory != null
                                          ? _coreMemory!.entries
                                              .take(4)
                                              .map((e) => '${e.key}: ${e.value}')
                                              .join(' · ')
                                          : (controller.tunnel.status.isActive
                                              ? AppLocale.tr(
                                                  'Нажмите для запроса /tachyon/memory',
                                                  'Tap to query /tachyon/memory',
                                                )
                                              : AppLocale.tr(
                                                  'Доступно при активном туннеле',
                                                  'Available while tunnel is active',
                                                )),
                                      maxLines: 2,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        fontSize: 11,
                                        color: tokens.muted,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                              IconButton(
                                tooltip: AppLocale.tr('Обновить', 'Refresh'),
                                visualDensity: VisualDensity.compact,
                                onPressed: controller.tunnel.status.isActive &&
                                        !_loadingCoreMemory
                                    ? () => _refreshCoreMemory(controller)
                                    : null,
                                icon: const Icon(Icons.refresh_rounded, size: 17),
                              ),
                              const SizedBox(width: 4),
                              FilledButton.tonal(
                                onPressed: controller.tunnel.status.isActive &&
                                        !_loadingCoreMemory
                                    ? () => _trimCoreMemory(controller)
                                    : null,
                                child: Text(
                                  AppLocale.tr('Trim Memory', 'Trim Memory'),
                                  style: const TextStyle(fontSize: 11.5),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: Space.md),
                  const SectionLabel('Резервная копия и проект'),
                  Row(
                    children: [
                      Expanded(
                        child: _CompactToolCard(
                          icon: Icons.upload_file_outlined,
                          title: 'Экспорт JSON',
                          subtitle: 'сохранить бэкап',
                          onTap: () => _showExportDialog(context, controller),
                        ),
                      ),
                      const SizedBox(width: Space.sm),
                      Expanded(
                        child: _CompactToolCard(
                          icon: Icons.download_for_offline_outlined,
                          title: 'Импорт JSON',
                          subtitle: 'восстановить',
                          onTap: () => _showImportBackupDialog(context, controller),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: Space.sm),
                  _CompactToolCard(
                    icon: Icons.medical_information_outlined,
                    title: 'Support Bundle (без секретов)',
                    subtitle: 'обезличенный JSON-отчёт и хвост логов для поддержки',
                    onTap: () async {
                      final crashReport = await controller.loadCrashReport();
                      final bundle = controller.buildSupportBundle(
                        crashReport: crashReport,
                      );
                      await Clipboard.setData(ClipboardData(text: bundle));
                      await controller.shareText(
                        bundle,
                        subject: 'Tachyon Support Bundle',
                      );
                      if (context.mounted) {
                        ScaffoldMessenger.maybeOf(context)?.showSnackBar(
                          SnackBar(
                            content: Text(
                              AppLocale.tr(
                                'Обезличенный Support Bundle скопирован в буфер',
                                'Redacted Support Bundle copied to clipboard',
                              ),
                            ),
                          ),
                        );
                      }
                    },
                  ),
                  const SizedBox(height: Space.sm),
                  Row(
                    children: [
                      Expanded(
                        child: _CompactToolCard(
                          icon: Icons.favorite_border_rounded,
                          title: 'Поддержать',
                          subtitle: 'СБП, Boosty, крипто',
                          onTap: () => _showDonateDialog(context, controller),
                        ),
                      ),
                      const SizedBox(width: Space.sm),
                      Expanded(
                        child: _CompactToolCard(
                          icon: Icons.send_outlined,
                          title: 'Telegram-канал',
                          subtitle: '@tachyon_proxy',
                          onTap: () async {
                            final opened = await controller.openUrl(
                              'https://t.me/tachyon_proxy',
                            );
                            if (!opened && context.mounted) {
                              Clipboard.setData(
                                const ClipboardData(
                                  text: 'https://t.me/tachyon_proxy',
                                ),
                              );
                              ScaffoldMessenger.of(context).showSnackBar(
                                const SnackBar(
                                  content: Text(
                                    'Ссылка https://t.me/tachyon_proxy скопирована в буфер',
                                  ),
                                ),
                              );
                            }
                          },
                        ),
                      ),
                    ],
                  ),
                ],
                if (controller.lastError.isNotEmpty) ...[
                  const SizedBox(height: Space.md),
                  HairlineCard(
                    padding: const EdgeInsets.all(Space.md),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Icon(Icons.error_outline, size: 16, color: tokens.danger),
                        const SizedBox(width: Space.sm),
                        Expanded(
                          child: Text(
                            controller.lastError,
                            style: TextStyle(fontSize: 12, color: tokens.danger),
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }

  Future<void> _showExportDialog(
    BuildContext context,
    AppController controller,
  ) async {
    final jsonText = controller.exportSettingsJson();
    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Экспорт настроек'),
        content: SizedBox(
          width: 420,
          child: TextField(
            controller: TextEditingController(text: jsonText),
            readOnly: true,
            maxLines: 8,
            style: const TextStyle(fontSize: 11.5, fontFamily: 'monospace'),
          ),
        ),
        actions: [
          TextButton.icon(
            onPressed: () {
              Clipboard.setData(ClipboardData(text: jsonText));
              Navigator.pop(ctx);
              ScaffoldMessenger.of(context).showSnackBar(
                const SnackBar(content: Text('Резервная копия скопирована в буфер')),
              );
            },
            icon: const Icon(Icons.copy, size: 16),
            label: const Text('Копировать'),
          ),
          FilledButton.icon(
            onPressed: () {
              Navigator.pop(ctx);
              controller.shareText(
                jsonText,
                subject: 'tachyon-backup.json',
              );
            },
            icon: const Icon(Icons.share, size: 16),
            label: const Text('Поделиться'),
          ),
        ],
      ),
    );
  }

  Future<void> _showImportBackupDialog(
    BuildContext context,
    AppController controller,
  ) async {
    final textCtrl = TextEditingController();
    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Импорт резервной копии'),
        content: SizedBox(
          width: 420,
          child: TextField(
            controller: textCtrl,
            maxLines: 8,
            minLines: 4,
            style: const TextStyle(fontSize: 11.5, fontFamily: 'monospace'),
            decoration: InputDecoration(
              hintText: 'Вставьте JSON резервной копии...',
              suffixIcon: IconButton(
                tooltip: 'Вставить из буфера',
                icon: const Icon(Icons.content_paste_rounded),
                onPressed: () async {
                  final d = await Clipboard.getData(Clipboard.kTextPlain);
                  if (d?.text != null) {
                    textCtrl.text = d!.text!;
                  }
                },
              ),
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('Отмена'),
          ),
          FilledButton(
            onPressed: () async {
              final raw = textCtrl.text.trim();
              if (raw.isEmpty) return;
              Navigator.pop(ctx);
              final ok = await controller.importSettingsJson(raw);
              if (!context.mounted) return;
              ScaffoldMessenger.of(context).showSnackBar(
                SnackBar(
                  content: Text(
                    ok
                        ? 'Настройки успешно восстановлены'
                        : 'Не удалось разобрать JSON резервной копии',
                  ),
                ),
              );
            },
            child: const Text('Восстановить'),
          ),
        ],
      ),
    );
    textCtrl.dispose();
  }

  Future<void> _checkConfig(
    BuildContext context,
    AppController controller,
  ) async {
    final messenger = ScaffoldMessenger.of(context);
    final error = await controller.checkConfig();
    messenger.showSnackBar(
      SnackBar(
        content: Text(
          error == null ? 'Конфигурация принята движком' : 'Ошибка: $error',
        ),
      ),
    );
  }

  Future<void> _showDonateDialog(
    BuildContext context,
    AppController controller,
  ) async {
    const cloudTipsUrl = 'https://pay.cloudtips.ru/p/449c5ef9';
    const ozonSbpUrl =
        'https://finance.ozon.ru/apps/sbp/ozonbankpay/019af2ed-d158-77a9-a698-2805a5e61be5';
    const boostyUrl = 'https://boosty.to/tachyon';
    const telegramUrl = 'https://t.me/tachyon_proxy';
    const wallets = <({String name, String address})>[
      (
        name: 'Bitcoin (BTC)',
        address: 'bc1q9ehdv7y9g948jejyflkq7xmau3tytgunxgh35h',
      ),
      (
        name: 'TON',
        address: 'UQDPhLRjMz5KltDLACAT3YXXHDVEtIDOHky2i33ZIOtsMEoR',
      ),
      (
        name: 'Ethereum (ETH / ERC-20)',
        address: '0x6CB7a4547eD62EF64990D5C6B5D9fdA58EB223E6',
      ),
      (
        name: 'Solana (SOL)',
        address: '3csTGaNeU9KjhCKHEKAU3XLS5UfVjEeBVhXihpsETZwh',
      ),
    ];

    String? qrTitle;
    String? qrData;

    await showDialog<void>(
      context: context,
      builder: (dialogCtx) => StatefulBuilder(
        builder: (ctx, setStateLocal) {
          final tokens = ctx.tokens;

          Future<void> openOrCopy(String title, String url) async {
            final opened = await controller.openUrl(url);
            if (!opened && ctx.mounted) {
              Clipboard.setData(ClipboardData(text: url));
              ScaffoldMessenger.of(ctx).showSnackBar(
                SnackBar(content: Text('Ссылка $title скопирована: $url')),
              );
            }
          }

          Widget linkTile({
            required IconData icon,
            required String title,
            required String subtitle,
            required String url,
          }) {
            return Container(
              margin: const EdgeInsets.only(bottom: Space.sm),
              decoration: BoxDecoration(
                color: tokens.surface,
                borderRadius: BorderRadius.circular(Radii.control),
                border: Border.all(color: tokens.line),
              ),
              child: InkWell(
                borderRadius: BorderRadius.circular(Radii.control),
                onTap: () => openOrCopy(title, url),
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: Space.md,
                    vertical: 10,
                  ),
                  child: Row(
                    children: [
                      Icon(icon, size: 18, color: tokens.accent),
                      const SizedBox(width: Space.md),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              title,
                              style: TextStyle(
                                fontSize: 13.5,
                                fontWeight: FontWeight.w500,
                                color: tokens.ink,
                              ),
                            ),
                            const SizedBox(height: 2),
                            Text(
                              subtitle,
                              style: TextStyle(
                                fontSize: 11.5,
                                color: tokens.muted,
                              ),
                            ),
                          ],
                        ),
                      ),
                      IconButton(
                        visualDensity: VisualDensity.compact,
                        tooltip: 'Показать QR-код',
                        icon: Icon(
                          Icons.qr_code_2_rounded,
                          size: 18,
                          color: qrData == url ? tokens.accent : tokens.muted,
                        ),
                        onPressed: () => setStateLocal(() {
                          if (qrData == url) {
                            qrData = null;
                            qrTitle = null;
                          } else {
                            qrTitle = title;
                            qrData = url;
                          }
                        }),
                      ),
                      Icon(
                        Icons.open_in_new_rounded,
                        size: 16,
                        color: tokens.faint,
                      ),
                    ],
                  ),
                ),
              ),
            );
          }

          return AlertDialog(
            title: Row(
              children: [
                Icon(
                  Icons.favorite_border_rounded,
                  size: 20,
                  color: tokens.accent,
                ),
                const SizedBox(width: Space.sm),
                const Expanded(
                  child: Text('Поддержать проект'),
                ),
              ],
            ),
            content: SizedBox(
              width: 420,
              child: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      'Если Tachyon помогает вам и делает работу в сети комфортной, вы можете поддержать развитие проекта и автора:',
                      style: Theme.of(ctx).textTheme.bodyMedium,
                    ),
                    const SizedBox(height: Space.md),
                    if (qrData != null) ...[
                      Container(
                        width: double.infinity,
                        margin: const EdgeInsets.only(bottom: Space.md),
                        padding: const EdgeInsets.all(Space.md),
                        decoration: BoxDecoration(
                          color: tokens.surface,
                          borderRadius: BorderRadius.circular(Radii.card),
                          border: Border.all(
                            color: tokens.accent.withValues(alpha: 0.4),
                          ),
                        ),
                        child: Column(
                          children: [
                            Text(
                              qrTitle ?? '',
                              style: TextStyle(
                                fontSize: 12.5,
                                fontWeight: FontWeight.w600,
                                color: tokens.ink,
                              ),
                            ),
                            const SizedBox(height: Space.sm),
                            QrCodeView(data: qrData!, size: 176),
                            const SizedBox(height: Space.xs),
                            Text(
                              qrData!,
                              textAlign: TextAlign.center,
                              style: TextStyle(
                                fontSize: 10.5,
                                fontFamily: 'monospace',
                                color: tokens.muted,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                    linkTile(
                      icon: Icons.qr_code_rounded,
                      title: 'СБП (Ozon Банк)',
                      subtitle: 'Мгновенный перевод по СБП без комиссии',
                      url: ozonSbpUrl,
                    ),
                    linkTile(
                      icon: Icons.credit_card_rounded,
                      title: 'Карты РФ / СБП / Tinkoff Pay',
                      subtitle: 'pay.cloudtips.ru/p/449c5ef9',
                      url: cloudTipsUrl,
                    ),
                    linkTile(
                      icon: Icons.star_outline_rounded,
                      title: 'Boosty (подписки и донаты)',
                      subtitle: 'boosty.to/tachyon',
                      url: boostyUrl,
                    ),
                    linkTile(
                      icon: Icons.send_outlined,
                      title: 'Telegram-канал проекта',
                      subtitle: 't.me/tachyon_proxy',
                      url: telegramUrl,
                    ),
                    const SizedBox(height: Space.sm),
                    Text(
                      'Криптовалюта (нажмите для копирования):',
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w500,
                        color: tokens.muted,
                      ),
                    ),
                    const SizedBox(height: Space.xs),
                    for (final w in wallets)
                      Container(
                        margin: const EdgeInsets.only(bottom: 6),
                        decoration: BoxDecoration(
                          color: tokens.surface,
                          borderRadius: BorderRadius.circular(Radii.control),
                          border: Border.all(color: tokens.line),
                        ),
                        child: InkWell(
                          borderRadius: BorderRadius.circular(Radii.control),
                          onTap: () {
                            Clipboard.setData(ClipboardData(text: w.address));
                            ScaffoldMessenger.of(ctx).showSnackBar(
                              SnackBar(
                                content: Text('Адрес ${w.name} скопирован'),
                              ),
                            );
                          },
                          child: Padding(
                            padding: const EdgeInsets.symmetric(
                              horizontal: Space.md,
                              vertical: 8,
                            ),
                            child: Row(
                              children: [
                                Expanded(
                                  child: Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      Text(
                                        w.name,
                                        style: TextStyle(
                                          fontSize: 12,
                                          fontWeight: FontWeight.w500,
                                          color: tokens.ink,
                                        ),
                                      ),
                                      const SizedBox(height: 2),
                                      Text(
                                        w.address,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: TextStyle(
                                          fontSize: 11,
                                          fontFamily: 'monospace',
                                          color: tokens.muted,
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                                IconButton(
                                  visualDensity: VisualDensity.compact,
                                  tooltip: 'QR-код кошелька',
                                  icon: Icon(
                                    Icons.qr_code_2_rounded,
                                    size: 18,
                                    color: qrData == w.address
                                        ? tokens.accent
                                        : tokens.muted,
                                  ),
                                  onPressed: () => setStateLocal(() {
                                    if (qrData == w.address) {
                                      qrData = null;
                                      qrTitle = null;
                                    } else {
                                      qrTitle = w.name;
                                      qrData = w.address;
                                    }
                                  }),
                                ),
                                Icon(
                                  Icons.copy_rounded,
                                  size: 15,
                                  color: tokens.faint,
                                ),
                              ],
                            ),
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            ),
            actions: [
              FilledButton(
                onPressed: () => Navigator.pop(dialogCtx),
                child: const Text('Закрыть'),
              ),
            ],
          );
        },
      ),
    );
  }
}

/// Компактная плитка инструмента в сетке 2xN (с поддержкой фокуса Android TV).
class _CompactToolCard extends StatelessWidget {
  const _CompactToolCard({
    required this.icon,
    required this.title,
    required this.subtitle,
    required this.onTap,
    this.accent = false,
  });

  final IconData icon;
  final String title;
  final String subtitle;
  final VoidCallback onTap;
  final bool accent;

  @override
  Widget build(BuildContext context) {
    final tokens = context.tokens;

    return HairlineCard(
      onTap: onTap,
      padding: const EdgeInsets.symmetric(
        horizontal: Space.md,
        vertical: 10,
      ),
      child: Row(
        children: [
          Container(
            width: 30,
            height: 30,
            decoration: BoxDecoration(
              color: accent
                  ? tokens.accent.withValues(alpha: 0.14)
                  : tokens.surface,
              borderRadius: BorderRadius.circular(6),
              border: Border.all(
                color: accent
                    ? tokens.accent.withValues(alpha: 0.35)
                    : tokens.line,
              ),
            ),
            alignment: Alignment.center,
            child: Icon(
              icon,
              size: 16,
              color: accent ? tokens.accent : tokens.muted,
            ),
          ),
          const SizedBox(width: Space.sm),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                    color: tokens.ink,
                  ),
                ),
                const SizedBox(height: 1),
                Text(
                  subtitle,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 11,
                    color: accent ? tokens.accent : tokens.muted,
                  ),
                ),
              ],
            ),
          ),
          Icon(Icons.chevron_right, size: 16, color: tokens.faint),
        ],
      ),
    );
  }
}

/// Компактная карточка настройки режима «Домашний интернет».
class _HomeWifiSettingsCard extends StatelessWidget {
  const _HomeWifiSettingsCard({required this.controller});

  final AppController controller;

  Future<void> _showAddSsidDialog(BuildContext context) async {
    final textCtrl = TextEditingController();
    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Добавить Wi-Fi сеть (SSID)'),
        content: SizedBox(
          width: 380,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                'Введите точное название Wi-Fi сети (например, домашнего или офисного роутера).',
                style: Theme.of(ctx).textTheme.bodySmall,
              ),
              const SizedBox(height: Space.md),
              TextField(
                controller: textCtrl,
                autofocus: true,
                decoration: const InputDecoration(
                  hintText: 'Например: Keenetic-5G, Home_WiFi, Office',
                  prefixIcon: Icon(Icons.wifi_rounded, size: 18),
                ),
                onSubmitted: (val) {
                  final clean = val.trim();
                  if (clean.isNotEmpty) {
                    controller.addTrustedWifiSsid(clean);
                    Navigator.pop(ctx);
                  }
                },
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('Отмена'),
          ),
          FilledButton(
            onPressed: () {
              final clean = textCtrl.text.trim();
              if (clean.isNotEmpty) {
                controller.addTrustedWifiSsid(clean);
              }
              Navigator.pop(ctx);
            },
            child: const Text('Добавить'),
          ),
        ],
      ),
    );
    textCtrl.dispose();
  }

  Future<void> _showAddBssidDialog(BuildContext context) async {
    final textCtrl = TextEditingController();
    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Добавить Wi-Fi BSSID (MAC)'),
        content: SizedBox(
          width: 380,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                'Введите BSSID роутера (MAC-адрес точки доступа, например aa:bb:cc:dd:ee:ff).',
                style: Theme.of(ctx).textTheme.bodySmall,
              ),
              const SizedBox(height: Space.md),
              TextField(
                controller: textCtrl,
                autofocus: true,
                decoration: const InputDecoration(
                  hintText: 'aa:bb:cc:dd:ee:ff',
                  prefixIcon: Icon(Icons.router_outlined, size: 18),
                ),
                onSubmitted: (val) {
                  final clean = val.trim().toLowerCase();
                  if (clean.isNotEmpty) {
                    controller.addTrustedWifiBssid(clean);
                    Navigator.pop(ctx);
                  }
                },
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('Отмена'),
          ),
          FilledButton(
            onPressed: () {
              final clean = textCtrl.text.trim().toLowerCase();
              if (clean.isNotEmpty) {
                controller.addTrustedWifiBssid(clean);
              }
              Navigator.pop(ctx);
            },
            child: const Text('Добавить'),
          ),
        ],
      ),
    );
    textCtrl.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final tokens = context.tokens;
    final settings = controller.settings;
    final trusted = settings.trustedWifiSsids;
    final trustedBssids = settings.trustedWifiBssids;
    final currentSsid = controller.currentWifiSsid;
    final currentBssid = controller.currentWifiBssid;
    final isWifi = controller.isWifiConnected;
    final hasPerm = controller.hasWifiPermission;
    final locEnabled = controller.wifiLocationEnabled;
    final isCurrentTrusted = controller.isCurrentWifiTrusted;
    final pausedSsid = controller.tunnel.pausedWifiSsid;

    final nearbySuggestions = controller.nearbyWifiSsids
        .where(
          (s) => !trusted.any(
            (t) => t.trim().toLowerCase() == s.trim().toLowerCase(),
          ),
        )
        .toList(growable: false);

    return HairlineCard(
      padding: const EdgeInsets.symmetric(
        horizontal: Space.md,
        vertical: Space.xs,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SwitchRow(
            title: 'Авто-пауза в домашних Wi-Fi сетях',
            subtitle: trusted.isEmpty && trustedBssids.isEmpty
                ? 'Отключать VPN при входе в выбранные сети (роутер с Tachyon)'
                : 'Активно для сетей: ${[...trusted, ...trustedBssids].map((s) => controller.privacyMode ? PrivacyMask.maskSsid(s) : s).join(", ")}',
            value: settings.homeWifiMode,
            onChanged: controller.setHomeWifiMode,
          ),
          const Hairline(),
          SwitchRow(
            title: 'Прямой маршрут ядра (wifi_ssid / wifi_bssid)',
            subtitle:
                'Направлять трафик доверенных Wi-Fi в direct без остановки туннеля',
            value: settings.trustedWifiDirectRule,
            onChanged: controller.setTrustedWifiDirectRule,
          ),
          const Hairline(),
          SwitchRow(
            title: 'Экономия на лимитных сетях (network_is_expensive)',
            subtitle:
                'Автоматически переводить трафик в direct на тарифицируемом подключении${controller.isNetworkExpensive ? " · сейчас: лимитная" : ""}',
            value: settings.directOnExpensive,
            onChanged: controller.setDirectOnExpensive,
          ),
          const Hairline(),
          SwitchRow(
            title: 'Режим экономии трафика ОС (network_is_constrained)',
            subtitle:
                'Направлять трафик в direct при включённом Data Saver / Low Data Mode${controller.isNetworkConstrained ? " · сейчас: активен" : ""}',
            value: settings.directOnConstrained,
            onChanged: controller.setDirectOnConstrained,
          ),
          const Hairline(),
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 6),
            child: Row(
              children: [
                Icon(
                  isWifi ? Icons.wifi_rounded : Icons.signal_cellular_alt_rounded,
                  size: 16,
                  color: isWifi
                      ? (isCurrentTrusted ? tokens.accent : tokens.success)
                      : tokens.muted,
                ),
                const SizedBox(width: Space.xs),
                Expanded(
                  child: Text(
                    pausedSsid.isNotEmpty
                        ? 'Авто-пауза: ${controller.privacyMode ? PrivacyMask.maskSsid(pausedSsid) : pausedSsid}'
                        : currentSsid.isNotEmpty
                            ? 'Сеть: ${controller.privacyMode ? PrivacyMask.maskSsid(currentSsid) : currentSsid}${isCurrentTrusted ? " (домашняя)" : ""}'
                            : (isWifi
                                ? (!hasPerm
                                    ? 'Нужен доступ к геолокации для чтения SSID'
                                    : (!locEnabled
                                        ? 'Включите геолокацию для чтения SSID'
                                        : 'Wi-Fi подключён'))
                                : 'Мобильная сеть / Wi-Fi выключен'),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 12,
                      color: (pausedSsid.isNotEmpty || isCurrentTrusted)
                          ? tokens.accent
                          : tokens.muted,
                    ),
                  ),
                ),
                if (currentSsid.isNotEmpty && !isCurrentTrusted)
                  TextButton.icon(
                    style: TextButton.styleFrom(
                      minimumSize: const Size(0, 28),
                      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    ),
                    onPressed: () => controller.addTrustedWifiSsid(currentSsid),
                    icon: const Icon(Icons.add_rounded, size: 14),
                    label: const Text('В домашние', style: TextStyle(fontSize: 11.5)),
                  )
                else if (isWifi && currentSsid.isEmpty && !hasPerm)
                  TextButton(
                    style: TextButton.styleFrom(
                      minimumSize: const Size(0, 28),
                      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    ),
                    onPressed: () =>
                        controller.refreshWifiInfo(requestPermission: true),
                    child: const Text('Разрешить', style: TextStyle(fontSize: 11.5)),
                  )
                else if (isWifi && currentSsid.isEmpty && !locEnabled)
                  TextButton(
                    style: TextButton.styleFrom(
                      minimumSize: const Size(0, 28),
                      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    ),
                    onPressed: controller.openLocationSettings,
                    child: const Text('Геолокация', style: TextStyle(fontSize: 11.5)),
                  ),
                TextButton.icon(
                  style: TextButton.styleFrom(
                    minimumSize: const Size(0, 28),
                    padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  ),
                  onPressed: () => _showAddSsidDialog(context),
                  icon: const Icon(Icons.add_rounded, size: 14),
                  label: const Text('SSID', style: TextStyle(fontSize: 11.5)),
                ),
                TextButton.icon(
                  style: TextButton.styleFrom(
                    minimumSize: const Size(0, 28),
                    padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  ),
                  onPressed: () => _showAddBssidDialog(context),
                  icon: const Icon(Icons.add_rounded, size: 14),
                  label: const Text('BSSID', style: TextStyle(fontSize: 11.5)),
                ),
                if (currentBssid.isNotEmpty &&
                    !trustedBssids.any(
                      (b) => b.trim().toLowerCase() == currentBssid.trim().toLowerCase(),
                    ))
                  TextButton(
                    style: TextButton.styleFrom(
                      minimumSize: const Size(0, 28),
                      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    ),
                    onPressed: () => controller.addTrustedWifiBssid(currentBssid),
                    child: const Text('+Текущ. MAC', style: TextStyle(fontSize: 11)),
                  ),
              ],
            ),
          ),
          if (trusted.isNotEmpty || trustedBssids.isNotEmpty || nearbySuggestions.isNotEmpty) ...[
            Padding(
              padding: const EdgeInsets.only(bottom: 6),
              child: Wrap(
                spacing: 6,
                runSpacing: 6,
                children: [
                  for (final ssid in trusted)
                    InkWell(
                      borderRadius: BorderRadius.circular(4),
                      onTap: () => controller.removeTrustedWifiSsid(ssid),
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 7,
                          vertical: 3,
                        ),
                        decoration: BoxDecoration(
                          color: tokens.accent.withValues(alpha: 0.12),
                          borderRadius: BorderRadius.circular(4),
                          border: Border.all(
                            color: tokens.accent.withValues(alpha: 0.4),
                          ),
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(Icons.home_rounded, size: 12, color: tokens.accent),
                            const SizedBox(width: 4),
                            Text(
                              controller.privacyMode
                                  ? PrivacyMask.maskSsid(ssid)
                                  : ssid,
                              style: TextStyle(
                                fontSize: 11,
                                fontFamily: 'monospace',
                                color: tokens.ink,
                              ),
                            ),
                            const SizedBox(width: 4),
                            Icon(Icons.close_rounded, size: 12, color: tokens.muted),
                          ],
                        ),
                      ),
                    ),
                  for (final bssid in trustedBssids)
                    InkWell(
                      borderRadius: BorderRadius.circular(4),
                      onTap: () => controller.removeTrustedWifiBssid(bssid),
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 7,
                          vertical: 3,
                        ),
                        decoration: BoxDecoration(
                          color: tokens.success.withValues(alpha: 0.12),
                          borderRadius: BorderRadius.circular(4),
                          border: Border.all(
                            color: tokens.success.withValues(alpha: 0.4),
                          ),
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(Icons.router_outlined, size: 12, color: tokens.success),
                            const SizedBox(width: 4),
                            Text(
                              controller.privacyMode
                                  ? PrivacyMask.maskSsid(bssid)
                                  : bssid,
                              style: TextStyle(
                                fontSize: 11,
                                fontFamily: 'monospace',
                                color: tokens.ink,
                              ),
                            ),
                            const SizedBox(width: 4),
                            Icon(Icons.close_rounded, size: 12, color: tokens.muted),
                          ],
                        ),
                      ),
                    ),
                  for (final near in nearbySuggestions.take(4))
                    FocusableTap(
                      onTap: () => controller.addTrustedWifiSsid(near),
                      child: Pill(
                        label: '+ ${controller.privacyMode ? PrivacyMask.maskSsid(near) : near}',
                        color: tokens.muted,
                      ),
                    ),
                ],
              ),
            ),
          ],
        ],
      ),
    );
  }
}

class _RootDataplaneSection extends StatelessWidget {
  const _RootDataplaneSection({required this.controller});

  final AppController controller;

  @override
  Widget build(BuildContext context) {
    final tokens = context.tokens;
    final settings = controller.settings;
    final probe = controller.rootProbe;
    final tunnel = controller.tunnel;
    final isRootMode =
        settings.tunnelMode == 'ebpf' || settings.tunnelMode == 'tproxy';

    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            AppLocale.tr(
              'Режим перехвата трафика',
              'Traffic capture mode',
            ),
            style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                  fontWeight: FontWeight.w500,
                ),
          ),
          const SizedBox(height: 2),
          Text(
            settings.proxyOnly
                ? AppLocale.tr(
                    'Активен режим «Только локальный прокси (:2080)»',
                    'Local proxy only (:2080) mode is active',
                  )
                : AppLocale.tr(
                    'VPN работает без root; eBPF и TPROXY требуют Magisk / KernelSU',
                    'VPN works without root; eBPF and TPROXY require Magisk / KernelSU',
                  ),
            style: TextStyle(fontSize: 11.5, color: tokens.muted),
          ),
          const SizedBox(height: Space.sm),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: [
              for (final item in const [
                ('vpn', 'VPN (TUN)'),
                ('ebpf', 'eBPF (Root)'),
                ('tproxy', 'TPROXY (Root)'),
              ])
                ChoiceChip(
                  label: Text(item.$2),
                  selected: settings.tunnelMode == item.$1,
                  onSelected: (_) => controller.setTunnelMode(item.$1),
                ),
            ],
          ),
          if (isRootMode || probe != null) ...[
            const SizedBox(height: Space.sm),
            Container(
              width: double.infinity,
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: tokens.accentSoft.withValues(alpha: 0.35),
                borderRadius: BorderRadius.circular(Radii.control),
                border: Border.all(color: tokens.line),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          probe == null
                              ? AppLocale.tr(
                                  'Окружение ещё не проверено',
                                  'Environment not probed yet',
                                )
                              : (probe.rootAvailable
                                  ? 'Root: OK · ${probe.kernel.isNotEmpty ? probe.kernel : 'Linux'}'
                                  : AppLocale.tr(
                                      'Root недоступен: ${probe.reason}',
                                      'Root unavailable: ${probe.reason}',
                                    )),
                          style: TextStyle(
                            fontSize: 11.5,
                            fontWeight: FontWeight.w600,
                            color: tokens.ink,
                          ),
                        ),
                      ),
                      TextButton(
                        onPressed: controller.probingRoot
                            ? null
                            : () => controller.probeRoot(),
                        child: Text(
                          controller.probingRoot
                              ? AppLocale.tr('Проверка...', 'Probing...')
                              : AppLocale.tr('Проверить', 'Probe'),
                        ),
                      ),
                      TextButton(
                        onPressed: () async {
                          final ok = await controller.cleanupRootRules();
                          if (context.mounted) {
                            ScaffoldMessenger.maybeOf(context)?.showSnackBar(
                              SnackBar(
                                content: Text(
                                  ok
                                      ? AppLocale.tr(
                                          'Системные правила root-режима очищены',
                                          'Root dataplane rules cleaned up',
                                        )
                                      : AppLocale.tr(
                                          'Не удалось очистить правила (проверьте root)',
                                          'Cleanup failed (check root)',
                                        ),
                                ),
                              ),
                            );
                          }
                        },
                        child: Text(AppLocale.tr('Сброс', 'Cleanup')),
                      ),
                    ],
                  ),
                  if (probe != null && probe.rootAvailable) ...[
                    const SizedBox(height: 4),
                    Wrap(
                      spacing: 6,
                      runSpacing: 4,
                      children: [
                        Pill(
                          label: probe.ebpfSupported
                              ? (probe.bpfLink ? 'eBPF · link' : 'eBPF · legacy')
                              : 'eBPF: —',
                          color: probe.ebpfSupported ? tokens.success : tokens.muted,
                          filled: probe.ebpfSupported,
                        ),
                        Pill(
                          label: probe.tproxySupported ? 'TPROXY · OK' : 'TPROXY: —',
                          color: probe.tproxySupported ? tokens.success : tokens.muted,
                          filled: probe.tproxySupported,
                        ),
                        if (probe.cgroup2Path.isNotEmpty)
                          Pill(
                            label: 'cgroup2',
                            color: tokens.accent,
                          ),
                      ],
                    ),
                    if (!probe.ebpfSupported && probe.reason.isNotEmpty) ...[
                      const SizedBox(height: 4),
                      Text(
                        'eBPF: ${probe.reason}',
                        style: TextStyle(
                          fontSize: 10.5,
                          color: tokens.muted,
                        ),
                      ),
                    ],
                  ],
                  if (tunnel.activeDataplane.isNotEmpty) ...[
                    const SizedBox(height: 6),
                    Text(
                      'Активно: ${tunnel.activeDataplane.toUpperCase()}'
                      '${tunnel.activeUdpMode.isNotEmpty ? ' · UDP: ${tunnel.activeUdpMode}' : ''}',
                      style: TextStyle(
                        fontSize: 11,
                        color: tokens.muted,
                        fontFeatures: const [FontFeature.tabularFigures()],
                      ),
                    ),
                  ],
                  if (tunnel.fallbackNotice.isNotEmpty) ...[
                    const SizedBox(height: 4),
                    Text(
                      tunnel.fallbackNotice,
                      style: TextStyle(
                        fontSize: 11,
                        color: tokens.warning,
                      ),
                    ),
                  ],
                ],
              ),
            ),
            if (isRootMode) ...[
              const SizedBox(height: 4),
              SwitchRow(
                title: AppLocale.tr(
                  'Перехват системного DNS (53 -> ядро)',
                  'Intercept system DNS (53 -> core)',
                ),
                subtitle: AppLocale.tr(
                  'Изолирует DNS-запросы без сторонних модулей',
                  'Routes system DNS queries through core resolver',
                ),
                value: settings.rootDnsHijack,
                onChanged: controller.setRootDnsHijack,
              ),
              const Hairline(),
              SwitchRow(
                title: AppLocale.tr(
                  'Проксировать UDP (TPROXY -> SOCKS5)',
                  'Proxy UDP (TPROXY -> SOCKS5)',
                ),
                subtitle: AppLocale.tr(
                  'Прочий UDP кроме порта 53 (QUIC, игры, звонки)',
                  'Non-DNS UDP traffic (QUIC, games, voice)',
                ),
                value: settings.rootUdpProxy,
                onChanged: controller.setRootUdpProxy,
              ),
              const Hairline(),
              SwitchRow(
                title: AppLocale.tr(
                  'Авто-откат (eBPF -> TPROXY -> VPN)',
                  'Auto-fallback (eBPF -> TPROXY -> VPN)',
                ),
                subtitle: AppLocale.tr(
                  'Переключаться на резервный режим при отказе ядра',
                  'Fallback to alternative dataplane if kernel rejects hooks',
                ),
                value: settings.rootFallbackToVpn,
                onChanged: controller.setRootFallbackToVpn,
              ),
            ],
          ],
        ],
      ),
    );
  }
}

class _BroadcastControlHint extends StatelessWidget {
  const _BroadcastControlHint({required this.tokens});

  final TachyonTokens tokens;

  static const _sampleCmd =
      'adb shell am broadcast -n app.tachyon.tachyon_proxy/org.tachyon.vpn.BroadcastControlReceiver -a app.tachyon.proxy.action.PROXY_TOGGLE';

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(bottom: Space.sm),
      child: Container(
        width: double.infinity,
        padding: const EdgeInsets.all(10),
        decoration: BoxDecoration(
          color: tokens.accentSoft.withValues(alpha: 0.35),
          borderRadius: BorderRadius.circular(Radii.control),
          border: Border.all(color: tokens.line),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Expanded(
                  child: Text(
                    'app.tachyon.proxy.action.*',
                    style: TextStyle(
                      fontSize: 11.5,
                      fontWeight: FontWeight.w600,
                      fontFamily: 'monospace',
                      color: tokens.ink,
                    ),
                  ),
                ),
                IconButton(
                  tooltip: AppLocale.tr('Копировать команду ADB', 'Copy ADB command'),
                  visualDensity: VisualDensity.compact,
                  icon: const Icon(Icons.copy_rounded, size: 16),
                  onPressed: () {
                    Clipboard.setData(const ClipboardData(text: _sampleCmd));
                    ScaffoldMessenger.maybeOf(context)?.showSnackBar(
                      SnackBar(
                        content: Text(
                          AppLocale.tr(
                            'Команда ADB скопирована',
                            'ADB command copied',
                          ),
                        ),
                      ),
                    );
                  },
                ),
              ],
            ),
            const SizedBox(height: 2),
            Text(
              'PROXY_START · PROXY_STOP · PROXY_TOGGLE · SUBSCRIPTION_UPDATE · SUBSCRIPTION_UPDATE_CANCEL · RESOURCE_UPDATE · RESOURCE_UPDATE_CANCEL',
              style: TextStyle(
                fontSize: 10.5,
                height: 1.35,
                fontFamily: 'monospace',
                color: tokens.muted,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _ManualUpdatesSection extends StatelessWidget {
  const _ManualUpdatesSection({required this.controller});

  final AppController controller;

  @override
  Widget build(BuildContext context) {
    final tokens = context.tokens;
    final subDone = controller.subscriptionsUpdateDone;
    final subTotal = controller.subscriptionsUpdateTotal;
    final resDone = controller.resourcesUpdateDone;
    final resTotal = controller.resourcesUpdateTotal;

    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      AppLocale.tr('Подписки', 'Subscriptions'),
                      style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                            fontWeight: FontWeight.w500,
                          ),
                    ),
                    Text(
                      controller.updatingSubscriptions
                          ? (subTotal > 0
                              ? '$subDone/$subTotal · ${controller.subscriptionsUpdateLabel}'
                              : AppLocale.tr('Обновление...', 'Updating...'))
                          : AppLocale.tr(
                              'Обновить серверы из активных подписок',
                              'Refresh servers from enabled subscriptions',
                            ),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 11.5,
                        color: tokens.muted,
                        fontFeatures: const [FontFeature.tabularFigures()],
                      ),
                    ),
                  ],
                ),
              ),
              if (controller.updatingSubscriptions)
                TextButton(
                  onPressed: controller.subscriptionsUpdateCancelRequested
                      ? null
                      : controller.cancelSubscriptionsUpdate,
                  child: Text(AppLocale.tr('Отмена', 'Cancel')),
                )
              else
                TextButton(
                  onPressed: () => controller.refreshAllSubscriptions(),
                  child: Text(AppLocale.tr('Обновить', 'Update')),
                ),
            ],
          ),
          if (controller.updatingSubscriptions)
            Padding(
              padding: const EdgeInsets.only(top: 4, bottom: 6),
              child: LinearProgressIndicator(
                value: subTotal > 0 ? (subDone / subTotal).clamp(0.0, 1.0) : null,
                minHeight: 2,
              ),
            ),
          const Hairline(),
          Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      AppLocale.tr('Списки правил (.trs)', 'Rule lists (.trs)'),
                      style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                            fontWeight: FontWeight.w500,
                          ),
                    ),
                    Text(
                      controller.updatingResources
                          ? (resTotal > 0
                              ? '$resDone/$resTotal · ${controller.resourcesUpdateLabel}'
                              : controller.resourcesUpdateLabel)
                          : AppLocale.tr(
                              'Обновить каталог и активные списки',
                              'Refresh catalog and enabled lists',
                            ),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 11.5,
                        color: tokens.muted,
                        fontFeatures: const [FontFeature.tabularFigures()],
                      ),
                    ),
                  ],
                ),
              ),
              if (controller.updatingResources)
                TextButton(
                  onPressed: controller.resourcesUpdateCancelRequested
                      ? null
                      : controller.cancelResourcesUpdate,
                  child: Text(AppLocale.tr('Отмена', 'Cancel')),
                )
              else
                TextButton(
                  onPressed: () => controller.refreshAllResources(),
                  child: Text(AppLocale.tr('Обновить', 'Update')),
                ),
            ],
          ),
          if (controller.updatingResources)
            Padding(
              padding: const EdgeInsets.only(top: 4, bottom: 2),
              child: LinearProgressIndicator(
                value: resTotal > 0 ? (resDone / resTotal).clamp(0.0, 1.0) : null,
                minHeight: 2,
              ),
            ),
        ],
      ),
    );
  }
}
