import 'dart:async' show unawaited;
import 'dart:io' show InternetAddressType, NetworkInterface, Platform;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../app/app.dart';
import '../../app/theme/tokens.dart';
import '../../app/widgets/morphe.dart';
import '../../core/app_controller.dart';
import '../../core/l10n/app_locale.dart';
import '../../core/services/privacy_mask.dart';

/// Подэкран режима перехвата трафика, MTU и раздачи прокси в локальную сеть.
class TunnelNetworkSettingsScreen extends StatefulWidget {
  const TunnelNetworkSettingsScreen({super.key});

  @override
  State<TunnelNetworkSettingsScreen> createState() =>
      _TunnelNetworkSettingsScreenState();
}

class _TunnelNetworkSettingsScreenState
    extends State<TunnelNetworkSettingsScreen> {
  List<String> _lanAddresses = const [];

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (AppScope.read(context).settings.allowLan) {
        unawaited(_refreshLanIps());
      }
    });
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
  Widget build(BuildContext context) {
    final controller = AppScope.of(context);
    final tokens = context.tokens;
    final settings = controller.settings;

    return Scaffold(
      backgroundColor: tokens.surface,
      appBar: AppBar(title: const Text('Режим перехвата и сеть')),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(Space.lg, Space.sm, Space.lg, Space.xxl),
        children: [
          const SectionLabel('Режим перехвата'),
          HairlineCard(
            padding: const EdgeInsets.symmetric(
              horizontal: Space.md,
              vertical: Space.xs,
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (Platform.isAndroid) ...[
                  _RootDataplaneSection(controller: controller),
                  const Hairline(),
                ],
                SwitchRow(
                  title: 'Только локальный прокси (:2080 без TUN)',
                  subtitle: 'SOCKS5/HTTP без системного VPN-интерфейса',
                  value: settings.proxyOnly,
                  onChanged: controller.setProxyOnly,
                ),
              ],
            ),
          ),
          const SizedBox(height: Space.md),
          const SectionLabel('Пакетный буфер (MTU)'),
          HairlineCard(
            padding: const EdgeInsets.symmetric(
              horizontal: Space.md,
              vertical: Space.sm,
            ),
            child: Row(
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
          ),
          const SizedBox(height: Space.md),
          const SectionLabel('Локальная сеть и раздача'),
          HairlineCard(
            padding: const EdgeInsets.symmetric(
              horizontal: Space.md,
              vertical: Space.xs,
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (Platform.isAndroid) ...[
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
                ],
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
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// Подэкран настройки домашнего Wi-Fi, автопаузы и поведения на лимитных сетях.
class HomeWifiSettingsScreen extends StatefulWidget {
  const HomeWifiSettingsScreen({super.key});

  @override
  State<HomeWifiSettingsScreen> createState() => _HomeWifiSettingsScreenState();
}

class _HomeWifiSettingsScreenState extends State<HomeWifiSettingsScreen> {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      unawaited(AppScope.read(context).refreshWifiInfo());
    });
  }

  @override
  Widget build(BuildContext context) {
    final controller = AppScope.of(context);
    final tokens = context.tokens;

    return Scaffold(
      backgroundColor: tokens.surface,
      appBar: AppBar(title: const Text('Домашний Wi-Fi и авто-пауза')),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(Space.lg, Space.sm, Space.lg, Space.xxl),
        children: [
          const SectionLabel('Домашние сети и экономия трафика'),
          _HomeWifiSettingsCard(controller: controller),
        ],
      ),
    );
  }
}

/// Подэкран оптимизации транспорта и автоматизации.
class TransportAutomationScreen extends StatelessWidget {
  const TransportAutomationScreen({super.key});

  @override
  Widget build(BuildContext context) {
    final controller = AppScope.of(context);
    final tokens = context.tokens;
    final settings = controller.settings;

    return Scaffold(
      backgroundColor: tokens.surface,
      appBar: AppBar(title: const Text('Транспорт и автоматизация')),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(Space.lg, Space.sm, Space.lg, Space.xxl),
        children: [
          const SectionLabel('Оптимизация транспорта'),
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
              ],
            ),
          ),
          const SizedBox(height: Space.md),
          const SectionLabel('Автоматизация'),
          HairlineCard(
            padding: const EdgeInsets.symmetric(
              horizontal: Space.md,
              vertical: Space.xs,
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                SwitchRow(
                  title: 'Автозапуск при старте системы',
                  subtitle: 'Восстанавливать туннель после перезагрузки',
                  value: settings.autoStart,
                  onChanged: controller.setAutoStart,
                ),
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
                                    onPressed: () => Navigator.of(dCtx).pop(),
                                    child: const Text('Отмена'),
                                  ),
                                  FilledButton(
                                    onPressed: () {
                                      final h =
                                          int.tryParse(hCtrl.text.trim()) ?? 0;
                                      final m =
                                          int.tryParse(mCtrl.text.trim()) ?? 0;
                                      final mins =
                                          (h * 60 + m).clamp(15, 10080);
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
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// Единый центр обновлений: ядро, приложение, списки правил и ручная синхронизация.
class UpdatesSettingsScreen extends StatefulWidget {
  const UpdatesSettingsScreen({super.key});

  @override
  State<UpdatesSettingsScreen> createState() => _UpdatesSettingsScreenState();
}

class _UpdatesSettingsScreenState extends State<UpdatesSettingsScreen> {
  String _version = '';

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      final version = await AppScope.read(context).coreVersion();
      if (mounted) setState(() => _version = version);
    });
  }

  @override
  Widget build(BuildContext context) {
    final controller = AppScope.of(context);
    final tokens = context.tokens;
    final settings = controller.settings;
    final shownCoreVer = controller.installedCoreVersion.isNotEmpty
        ? controller.installedCoreVersion
        : _version;

    return Scaffold(
      backgroundColor: tokens.surface,
      appBar: AppBar(title: const Text('Центр обновлений')),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(Space.lg, Space.sm, Space.lg, Space.xxl),
        children: [
          const SectionLabel('Обновления с GitHub'),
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
                            style: Theme.of(context)
                                .textTheme
                                .bodyMedium
                                ?.copyWith(fontWeight: FontWeight.w600),
                          ),
                          Text(
                            shownCoreVer.isEmpty
                                ? 'Чтение версии...'
                                : (controller.hasCoreUpdate
                                    ? '$shownCoreVer → доступно v${controller.latestCoreVersion}'
                                    : 'Установлено: $shownCoreVer'),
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
                            style: Theme.of(context)
                                .textTheme
                                .bodyMedium
                                ?.copyWith(fontWeight: FontWeight.w600),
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
                          : const Icon(
                              Icons.system_update_alt_rounded,
                              size: 14,
                            ),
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
                            style: Theme.of(context)
                                .textTheme
                                .bodyMedium
                                ?.copyWith(fontWeight: FontWeight.w600),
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
                      label:
                          const Text('Списки', style: TextStyle(fontSize: 11.5)),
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
          const SectionLabel('Ручное обновление данных'),
          HairlineCard(
            padding: const EdgeInsets.symmetric(
              horizontal: Space.md,
              vertical: Space.xs,
            ),
            child: _ManualUpdatesSection(controller: controller),
          ),
        ],
      ),
    );
  }
}

/// Подэкран проверки конфигурации, управления памятью ядра и выгрузки отчёта.
class MaintenanceSettingsScreen extends StatefulWidget {
  const MaintenanceSettingsScreen({super.key});

  @override
  State<MaintenanceSettingsScreen> createState() =>
      _MaintenanceSettingsScreenState();
}

class _MaintenanceSettingsScreenState extends State<MaintenanceSettingsScreen> {
  Map<String, dynamic>? _coreMemory;
  bool _loadingCoreMemory = false;
  bool _checkingConfig = false;
  String? _checkResult;
  bool _checkOk = false;

  Future<void> _runCheckConfig(AppController controller) async {
    if (_checkingConfig) return;
    setState(() => _checkingConfig = true);
    final error = await controller.checkConfig();
    if (!mounted) return;
    setState(() {
      _checkingConfig = false;
      _checkOk = error == null;
      _checkResult =
          error == null ? 'Конфигурация принята движком' : 'Ошибка: $error';
    });
  }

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

  @override
  Widget build(BuildContext context) {
    final controller = AppScope.of(context);
    final tokens = context.tokens;

    return Scaffold(
      backgroundColor: tokens.surface,
      appBar: AppBar(title: const Text('Обслуживание и отчёт')),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(Space.lg, Space.sm, Space.lg, Space.xxl),
        children: [
          const SectionLabel('Проверка и память ядра'),
          HairlineCard(
            padding: const EdgeInsets.all(Space.md),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          const Text(
                            'Проверка конфигурации ядра',
                            style: TextStyle(
                              fontSize: 13,
                              fontWeight: FontWeight.w500,
                            ),
                          ),
                          const SizedBox(height: 2),
                          Text(
                            _checkResult ?? 'Валидация текущего JSON до запуска',
                            style: TextStyle(
                              fontSize: 11.5,
                              color: _checkResult == null
                                  ? tokens.muted
                                  : (_checkOk ? tokens.success : tokens.danger),
                            ),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(width: Space.sm),
                    FilledButton.tonalIcon(
                      onPressed: _checkingConfig
                          ? null
                          : () => _runCheckConfig(controller),
                      icon: _checkingConfig
                          ? const SizedBox(
                              width: 12,
                              height: 12,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            )
                          : const Icon(Icons.verified_outlined, size: 15),
                      label: const Text(
                        'Проверить',
                        style: TextStyle(fontSize: 11.5),
                      ),
                    ),
                  ],
                ),
                const Padding(
                  padding: EdgeInsets.symmetric(vertical: 10),
                  child: Hairline(),
                ),
                Row(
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
                              fontFeatures: const [
                                FontFeature.tabularFigures(),
                              ],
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
              ],
            ),
          ),
          const SizedBox(height: Space.md),
          const SectionLabel('Отчёт для диагностики'),
          HairlineCard(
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
            padding: const EdgeInsets.symmetric(
              horizontal: Space.md,
              vertical: 12,
            ),
            child: Row(
              children: [
                Icon(
                  Icons.medical_information_outlined,
                  size: 18,
                  color: tokens.accent,
                ),
                const SizedBox(width: Space.md),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const Text(
                        'Support Bundle (без секретов)',
                        style: TextStyle(
                          fontSize: 13.5,
                          fontWeight: FontWeight.w500,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        'Обезличенный JSON-отчёт и хвост логов для диагностики',
                        style: TextStyle(
                          fontSize: 11.5,
                          color: tokens.muted,
                        ),
                      ),
                    ],
                  ),
                ),
                Icon(Icons.share_outlined, size: 17, color: tokens.muted),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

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
            title: 'Прямой маршрут без остановки туннеля',
            subtitle:
                'Направлять трафик доверенных Wi-Fi в direct без разрыва VPN',
            value: settings.trustedWifiDirectRule,
            onChanged: controller.setTrustedWifiDirectRule,
          ),
          const Hairline(),
          SwitchRow(
            title: 'Прямой маршрут в лимитных сетях',
            subtitle:
                'Переводить трафик в direct на тарифицируемом подключении${controller.isNetworkExpensive ? " · сейчас: лимитная" : ""}',
            value: settings.directOnExpensive,
            onChanged: controller.setDirectOnExpensive,
          ),
          const Hairline(),
          SwitchRow(
            title: 'Прямой маршрут при экономии трафика ОС',
            subtitle:
                'Переводить трафик в direct при активном Data Saver / Low Data Mode${controller.isNetworkConstrained ? " · сейчас: активен" : ""}',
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
                      padding:
                          const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    ),
                    onPressed: () => controller.addTrustedWifiSsid(currentSsid),
                    icon: const Icon(Icons.add_rounded, size: 14),
                    label:
                        const Text('В домашние', style: TextStyle(fontSize: 11.5)),
                  )
                else if (isWifi && currentSsid.isEmpty && !hasPerm)
                  TextButton(
                    style: TextButton.styleFrom(
                      minimumSize: const Size(0, 28),
                      padding:
                          const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    ),
                    onPressed: () =>
                        controller.refreshWifiInfo(requestPermission: true),
                    child:
                        const Text('Разрешить', style: TextStyle(fontSize: 11.5)),
                  )
                else if (isWifi && currentSsid.isEmpty && !locEnabled)
                  TextButton(
                    style: TextButton.styleFrom(
                      minimumSize: const Size(0, 28),
                      padding:
                          const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    ),
                    onPressed: controller.openLocationSettings,
                    child: const Text('Геолокация',
                        style: TextStyle(fontSize: 11.5)),
                  ),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.only(bottom: 4),
            child: Wrap(
              spacing: 4,
              runSpacing: 2,
              children: [
                TextButton.icon(
                  style: TextButton.styleFrom(
                    minimumSize: const Size(0, 28),
                    padding:
                        const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  ),
                  onPressed: () => _showAddSsidDialog(context),
                  icon: const Icon(Icons.add_rounded, size: 14),
                  label: const Text('SSID', style: TextStyle(fontSize: 11.5)),
                ),
                TextButton.icon(
                  style: TextButton.styleFrom(
                    minimumSize: const Size(0, 28),
                    padding:
                        const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  ),
                  onPressed: () => _showAddBssidDialog(context),
                  icon: const Icon(Icons.add_rounded, size: 14),
                  label: const Text('BSSID', style: TextStyle(fontSize: 11.5)),
                ),
                if (currentBssid.isNotEmpty &&
                    !trustedBssids.any(
                      (b) =>
                          b.trim().toLowerCase() ==
                          currentBssid.trim().toLowerCase(),
                    ))
                  TextButton(
                    style: TextButton.styleFrom(
                      minimumSize: const Size(0, 28),
                      padding:
                          const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    ),
                    onPressed: () =>
                        controller.addTrustedWifiBssid(currentBssid),
                    child:
                        const Text('+Текущ. MAC', style: TextStyle(fontSize: 11)),
                  ),
              ],
            ),
          ),
          if (trusted.isNotEmpty ||
              trustedBssids.isNotEmpty ||
              nearbySuggestions.isNotEmpty) ...[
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
                            Icon(
                              Icons.home_rounded,
                              size: 12,
                              color: tokens.accent,
                            ),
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
                            Icon(
                              Icons.close_rounded,
                              size: 12,
                              color: tokens.muted,
                            ),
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
                            Icon(
                              Icons.router_outlined,
                              size: 12,
                              color: tokens.success,
                            ),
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
                            Icon(
                              Icons.close_rounded,
                              size: 12,
                              color: tokens.muted,
                            ),
                          ],
                        ),
                      ),
                    ),
                  for (final near in nearbySuggestions.take(4))
                    FocusableTap(
                      onTap: () => controller.addTrustedWifiSsid(near),
                      child: Pill(
                        label:
                            '+ ${controller.privacyMode ? PrivacyMask.maskSsid(near) : near}',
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
            AppLocale.tr('Режим перехвата трафика', 'Traffic capture mode'),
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
                              ? (probe.bpfLink
                                  ? 'eBPF · link'
                                  : 'eBPF · legacy')
                              : 'eBPF: —',
                          color: probe.ebpfSupported
                              ? tokens.success
                              : tokens.muted,
                          filled: probe.ebpfSupported,
                        ),
                        Pill(
                          label: probe.tproxySupported
                              ? 'TPROXY · OK'
                              : 'TPROXY: —',
                          color: probe.tproxySupported
                              ? tokens.success
                              : tokens.muted,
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
                  tooltip: AppLocale.tr(
                    'Копировать команду ADB',
                    'Copy ADB command',
                  ),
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
                value:
                    subTotal > 0 ? (subDone / subTotal).clamp(0.0, 1.0) : null,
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
                value:
                    resTotal > 0 ? (resDone / resTotal).clamp(0.0, 1.0) : null,
                minHeight: 2,
              ),
            ),
        ],
      ),
    );
  }
}
