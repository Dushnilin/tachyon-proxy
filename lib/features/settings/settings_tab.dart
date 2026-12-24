import 'dart:async' show unawaited;
import 'dart:io' show Platform;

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
import '../../features/profiles/profiles_tab.dart'
    show showBalancerSettingsSheet;
import 'settings_subscreens.dart';

/// Главный экран настроек: 5 сгруппированных категорий с переходом к подэкранам.
class SettingsTab extends StatefulWidget {
  const SettingsTab({super.key});

  @override
  State<SettingsTab> createState() => _SettingsTabState();
}

class _SettingsTabState extends State<SettingsTab> {
  String _version = '';

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      final controller = AppScope.read(context);
      unawaited(controller.refreshWifiInfo());
      final version = await controller.coreVersion();
      if (mounted) setState(() => _version = version);
    });
  }

  String _captureSummary(AppController controller) {
    final settings = controller.settings;
    if (settings.proxyOnly) {
      return 'Локальный прокси (:2080) · MTU ${settings.mtu}';
    }
    final mode = switch (settings.tunnelMode) {
      'ebpf' => 'eBPF (Root)',
      'tproxy' => 'TPROXY (Root)',
      _ => 'VPN (TUN)',
    };
    return '$mode · MTU ${settings.mtu}';
  }

  String _dnsSummary(AppController controller) {
    final dns = controller.settings.dns;
    final parts = <String>[
      dns.servers.isEmpty ? 'системный' : '${dns.servers.length} серв.',
      if (dns.fakeIp) 'FakeIP',
      if (controller.settings.adBlockEnabled) 'AdBlock',
    ];
    return parts.join(' · ');
  }

  String _appsSummary(AppController controller) {
    final settings = controller.settings;
    if (settings.appRoutes.isNotEmpty) {
      return '${settings.appRoutes.length} правил';
    }
    if (settings.appsMode == AppsMode.all) {
      return 'весь трафик';
    }
    return '${settings.appPackages.length} выбр.';
  }

  String _homeWifiSummary(AppController controller) {
    final settings = controller.settings;
    final paused = controller.tunnel.pausedWifiSsid;
    if (paused.isNotEmpty) {
      final shown = controller.privacyMode
          ? PrivacyMask.maskSsid(paused)
          : paused;
      return 'Пауза: $shown';
    }
    if (!settings.homeWifiMode) {
      return 'Выкл';
    }
    final count =
        settings.trustedWifiSsids.length + settings.trustedWifiBssids.length;
    return count == 0 ? 'Вкл · сети не выбраны' : 'Вкл · $count сетей';
  }

  String _transportSummary(AppController controller) {
    final settings = controller.settings;
    final active = <String>[
      if (settings.smartFailover) 'Failover',
      if (settings.proxyTlsFragment) 'TLS-frag',
      if (settings.desync.enabled) 'Desync',
      if (settings.autoStart) 'Автозапуск',
      if (settings.autoUpdateSubs) 'Автообновление',
    ];
    return active.isEmpty ? 'по умолчанию' : active.join(' · ');
  }

  String _updatesSummary(AppController controller) {
    final coreVer = controller.installedCoreVersion.isNotEmpty
        ? controller.installedCoreVersion
        : _version;
    final appPart = controller.installedAppVersion.isNotEmpty
        ? 'v${controller.installedAppVersion}'
        : '—';
    return coreVer.isEmpty ? appPart : '$appPart · ядро $coreVer';
  }

  void _open(BuildContext context, Widget screen) {
    Navigator.of(context).push(
      MaterialPageRoute<void>(builder: (_) => screen),
    );
  }

  @override
  Widget build(BuildContext context) {
    final controller = AppScope.of(context);
    final tokens = context.tokens;
    final settings = controller.settings;
    final hasUpdate = controller.hasCoreUpdate || controller.hasAppUpdate;

    return Scaffold(
      backgroundColor: tokens.surface,
      appBar: AppBar(title: const Text('Настройки')),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(Space.lg, Space.xs, Space.lg, Space.xxl),
        children: [
          const SectionLabel('Подключение и маршрутизация'),
          HairlineCard(
            padding: const EdgeInsets.symmetric(horizontal: Space.md),
            child: Column(
              children: [
                _SettingsNavRow(
                  icon: Icons.tune_rounded,
                  title: 'Режим перехвата и сеть',
                  subtitle: _captureSummary(controller),
                  onTap: () => _open(
                    context,
                    const TunnelNetworkSettingsScreen(),
                  ),
                ),
                const Hairline(),
                _SettingsNavRow(
                  icon: Icons.bolt_rounded,
                  title: 'Балансировщик',
                  subtitle:
                      '${settings.balancer.modeOption.shortLabel} · Top-${settings.balancer.pool}',
                  onTap: () => showBalancerSettingsSheet(context, controller),
                ),
                const Hairline(),
                _SettingsNavRow(
                  icon: Icons.dns_outlined,
                  title: 'DNS и фильтрация',
                  subtitle: _dnsSummary(controller),
                  onTap: () => _open(context, const DnsScreen()),
                ),
                const Hairline(),
                _SettingsNavRow(
                  icon: Icons.apps_outlined,
                  title: 'Приложения',
                  subtitle: _appsSummary(controller),
                  onTap: () => _open(context, const AppsScreen()),
                ),
              ],
            ),
          ),
          const SizedBox(height: Space.md),
          const SectionLabel('Сеть и автоматизация'),
          HairlineCard(
            padding: const EdgeInsets.symmetric(horizontal: Space.md),
            child: Column(
              children: [
                _SettingsNavRow(
                  icon: Icons.wifi_rounded,
                  title: 'Домашний Wi-Fi и авто-пауза',
                  subtitle: _homeWifiSummary(controller),
                  accentSubtitle: controller.tunnel.isPausedByWifi,
                  onTap: () => _open(context, const HomeWifiSettingsScreen()),
                ),
                const Hairline(),
                _SettingsNavRow(
                  icon: Icons.alt_route_rounded,
                  title: 'Транспорт и автоматизация',
                  subtitle: _transportSummary(controller),
                  onTap: () => _open(
                    context,
                    const TransportAutomationScreen(),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: Space.md),
          const SectionLabel('Диагностика и журнал'),
          HairlineCard(
            padding: const EdgeInsets.symmetric(horizontal: Space.md),
            child: Column(
              children: [
                _SettingsNavRow(
                  icon: Icons.hub_outlined,
                  title: 'Соединения',
                  subtitle: 'живой монитор',
                  onTap: () => _open(context, const ConnectionsScreen()),
                ),
                const Hairline(),
                _SettingsNavRow(
                  icon: Icons.speed_rounded,
                  title: 'Диагностика и инспектор',
                  subtitle: 'IP, пинг, спидтест, стратегии',
                  onTap: () => _open(context, const DiagnosticsScreen()),
                ),
                const Hairline(),
                _SettingsNavRow(
                  icon: Icons.article_outlined,
                  title: 'Журнал ядра',
                  subtitle: 'уровень: ${settings.logLevel.toUpperCase()}',
                  onTap: () => _open(context, const LogsScreen()),
                ),
                const Hairline(),
                _SettingsNavRow(
                  icon: Icons.build_outlined,
                  title: 'Обслуживание и отчёт',
                  subtitle: 'проверка конфига, память ядра, Support Bundle',
                  onTap: () => _open(
                    context,
                    const MaintenanceSettingsScreen(),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: Space.md),
          const SectionLabel('Обновления и резервная копия'),
          HairlineCard(
            padding: const EdgeInsets.symmetric(horizontal: Space.md),
            child: Column(
              children: [
                _SettingsNavRow(
                  icon: Icons.system_update_alt_rounded,
                  title: 'Центр обновлений',
                  subtitle: _updatesSummary(controller),
                  accentSubtitle: hasUpdate,
                  badge: hasUpdate ? 'Обновление' : null,
                  onTap: () => _open(context, const UpdatesSettingsScreen()),
                ),
                const Hairline(),
                _SettingsNavRow(
                  icon: Icons.upload_file_outlined,
                  title: 'Экспорт JSON',
                  subtitle: 'сохранить резервную копию настроек',
                  onTap: () => _showExportDialog(context, controller),
                ),
                const Hairline(),
                _SettingsNavRow(
                  icon: Icons.download_for_offline_outlined,
                  title: 'Импорт JSON',
                  subtitle: 'восстановить из резервной копии',
                  onTap: () => _showImportBackupDialog(context, controller),
                ),
              ],
            ),
          ),
          const SizedBox(height: Space.md),
          const SectionLabel('Приложение'),
          HairlineCard(
            padding: const EdgeInsets.symmetric(horizontal: Space.md),
            child: Column(
              children: [
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 10),
                  child: Row(
                    children: [
                      Icon(
                        Icons.contrast_rounded,
                        size: 18,
                        color: tokens.muted,
                      ),
                      const SizedBox(width: Space.md),
                      Expanded(
                        child: Text(
                          'Тема',
                          style: TextStyle(
                            fontSize: 13.5,
                            fontWeight: FontWeight.w500,
                            color: tokens.ink,
                          ),
                        ),
                      ),
                      for (final mode in const [
                        ('dark', 'Тёмная'),
                        ('light', 'Светлая'),
                      ]) ...[
                        FocusableTap(
                          onTap: () => controller.setThemeMode(mode.$1),
                          child: Pill(
                            label: mode.$2,
                            color: settings.themeMode == mode.$1
                                ? tokens.accent
                                : tokens.faint,
                            filled: settings.themeMode == mode.$1,
                          ),
                        ),
                        if (mode.$1 == 'dark') const SizedBox(width: 6),
                      ],
                    ],
                  ),
                ),
                const Hairline(),
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 10),
                  child: Row(
                    children: [
                      Icon(
                        Icons.translate_rounded,
                        size: 18,
                        color: tokens.muted,
                      ),
                      const SizedBox(width: Space.md),
                      Expanded(
                        child: Text(
                          AppLocale.tr('Язык / Language', 'Language'),
                          style: TextStyle(
                            fontSize: 13.5,
                            fontWeight: FontWeight.w500,
                            color: tokens.ink,
                          ),
                        ),
                      ),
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
                ),
                const Hairline(),
                SwitchRow(
                  title: AppLocale.tr('Режим приватности', 'Privacy Mode'),
                  subtitle: AppLocale.tr(
                    'Скрывать IP, серверы, подписки и SSID в интерфейсе',
                    'Mask IPs, server hosts, subscription URLs and SSIDs',
                  ),
                  value: settings.privacyMode,
                  onChanged: controller.setPrivacyMode,
                ),
                if (Platform.isAndroid) ...[
                  const Hairline(),
                  _SettingsNavRow(
                    icon: Icons.notifications_none_rounded,
                    title: 'Уведомление туннеля',
                    subtitle: 'системные настройки канала уведомлений',
                    onTap: () => CoreBridge.instance.openNotificationSettings(),
                  ),
                ],
                const Hairline(),
                _SettingsNavRow(
                  icon: Icons.favorite_border_rounded,
                  title: 'Поддержать проект',
                  subtitle: 'СБП, Boosty, крипто',
                  onTap: () => _showDonateDialog(context, controller),
                ),
                const Hairline(),
                _SettingsNavRow(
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
              ],
            ),
          ),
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
                const SnackBar(
                  content: Text('Резервная копия скопирована в буфер'),
                ),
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

/// Строка навигации в сгруппированном списке настроек (с поддержкой фокуса Android TV).
class _SettingsNavRow extends StatelessWidget {
  const _SettingsNavRow({
    required this.icon,
    required this.title,
    required this.subtitle,
    required this.onTap,
    this.accentSubtitle = false,
    this.badge,
  });

  final IconData icon;
  final String title;
  final String subtitle;
  final VoidCallback onTap;
  final bool accentSubtitle;
  final String? badge;

  @override
  Widget build(BuildContext context) {
    final tokens = context.tokens;

    return FocusableTap(
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 11),
        child: Row(
          children: [
            Icon(icon, size: 18, color: tokens.muted),
            const SizedBox(width: Space.md),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 13.5,
                      fontWeight: FontWeight.w500,
                      color: tokens.ink,
                    ),
                  ),
                  const SizedBox(height: 1),
                  Text(
                    subtitle,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 11.5,
                      color: accentSubtitle ? tokens.accent : tokens.muted,
                      fontFeatures: const [FontFeature.tabularFigures()],
                    ),
                  ),
                ],
              ),
            ),
            if (badge != null) ...[
              const SizedBox(width: Space.xs),
              Pill(label: badge!, color: tokens.accent, filled: true),
            ],
            const SizedBox(width: Space.xs),
            Icon(Icons.chevron_right_rounded, size: 18, color: tokens.faint),
          ],
        ),
      ),
    );
  }
}
