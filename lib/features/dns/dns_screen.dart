import 'package:flutter/material.dart';

import '../../app/app.dart';
import '../../app/theme/tokens.dart';
import '../../app/widgets/morphe.dart';
import '../../core/app_controller.dart';
import '../../core/l10n/app_locale.dart';
import '../../core/models/runtime_config.dart';
import '../../core/services/dns_benchmark.dart';

/// Экран DNS: список резолверов, быстрые пресеты, FakeIP, режим маршрутизации и проверка.
class DnsScreen extends StatelessWidget {
  const DnsScreen({super.key});

  /// Заготовки резолверов, которые предлагает приложение.
  static const presets = <(String, String)>[
    ('Google DoH', 'https://dns.google/dns-query'),
    ('Cloudflare DoH', 'https://cloudflare-dns.com/dns-query'),
    ('Quad9 DoH', 'https://dns.quad9.net/dns-query'),
    ('AdGuard DoH', 'https://dns.adguard-dns.com/dns-query'),
    ('Comss DNS', 'https://dns.comss.one/dns-query'),
    ('Яндекс 77.88.8.8', '77.88.8.8'),
    ('Cloudflare 1.1.1.1', '1.1.1.1'),
  ];

  static const _routeModes = <(String, String, String)>[
    ('split_ru', 'Раздельный (.ru напрямую)', 'Зарубежные домены через прокси, РФ — напрямую'),
    ('proxy', 'Всегда через прокси', 'Максимальная приватность без утечек DNS'),
    ('direct', 'Напрямую', 'Быстрое разрешение через загрузочный DNS'),
  ];

  static const _strategies = <(String, String)>[
    ('prefer_ipv4', 'Prefer IPv4'),
    ('prefer_ipv6', 'Prefer IPv6'),
    ('ipv4_only', 'Только IPv4'),
    ('ipv6_only', 'Только IPv6'),
    ('as_is', 'Как есть'),
  ];

  @override
  Widget build(BuildContext context) {
    final controller = AppScope.of(context);
    final tokens = context.tokens;
    final dns = controller.settings.dns;
    final results = controller.dnsResults;

    return Scaffold(
      backgroundColor: tokens.surface,
      appBar: AppBar(title: const Text('DNS')),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(Space.lg, Space.sm, Space.lg, Space.xxl),
        children: [
          const SectionLabel('Режим DNS и анти-утечки'),
          HairlineCard(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                SwitchRow(
                  title: dns.ipv6
                      ? 'FakeIP (198.18.0.0/15 + fc00::/18)'
                      : 'FakeIP (198.18.0.0/15)',
                  subtitle:
                      'Мгновенно выдаёт виртуальные IP и исключает DNS-утечки при подключении',
                  value: dns.fakeIp,
                  onChanged: (value) => controller.setDns(
                    dns.copyWith(fakeIp: value),
                  ),
                ),
                const Hairline(),
                SwitchRow(
                  title: 'Сквозной IPv6 и FakeIPv6',
                  subtitle:
                      'Добавляет IPv6-стек на TUN (fdfe:dcba:9876::1/126) и диапазон FakeIPv6 (fc00::/18)',
                  value: dns.ipv6,
                  onChanged: (value) => controller.setDns(
                    dns.copyWith(ipv6: value),
                  ),
                ),
                const Hairline(),
                SwitchRow(
                  title: 'Оптимистичный кэш (optimistic)',
                  subtitle:
                      'Мгновенно отдаёт просроченный ответ из кэша и обновляет его в фоне',
                  value: dns.optimistic,
                  onChanged: (value) => controller.setDns(
                    dns.copyWith(optimistic: value),
                  ),
                ),
                const Hairline(),
                SwitchRow(
                  title: 'Резерв кэша при сбое (serve_stale)',
                  subtitle:
                      'Использует кэшированный IP при временной недоступности резолвера',
                  value: dns.serveStale,
                  onChanged: (value) => controller.setDns(
                    dns.copyWith(serveStale: value),
                  ),
                ),
                const Hairline(),
                SwitchRow(
                  title: 'Хранить RDRC-таблицу (store_rdrc)',
                  subtitle:
                      'Запоминает в cache.db домены, потребовавшие перенаправления DNS',
                  value: dns.storeRdrc,
                  onChanged: (value) => controller.setDns(
                    dns.copyWith(storeRdrc: value),
                  ),
                ),
                const Hairline(),
                SwitchRow(
                  title: 'Защита ответа DNS (match_response)',
                  subtitle:
                      'Проверяет прямой DNS-ответ и переотправляет на защищённый сервер при подмене или NXDOMAIN',
                  value: dns.matchResponseFallback,
                  onChanged: (value) => controller.setDns(
                    dns.copyWith(matchResponseFallback: value),
                  ),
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
                  value: controller.settings.autoSuppressUpstreamFakeIp,
                  onChanged: controller.setAutoSuppressUpstreamFakeIp,
                ),
                const Hairline(),
                SwitchRow(
                  title: AppLocale.tr(
                    'Фильтрация рекламы (AdBlock)',
                    'Ad blocking (AdBlock)',
                  ),
                  subtitle: AppLocale.tr(
                    'Локальные правила reject и списки ads_hagezi_pro',
                    'Local reject rules and ads_hagezi_pro lists',
                  ),
                  value: controller.settings.adBlockEnabled,
                  onChanged: controller.setAdBlockEnabled,
                ),
                const Hairline(),
                const SizedBox(height: Space.sm),
                Text(
                  'Стратегия адресов (DNS Strategy)',
                  style: Theme.of(context).textTheme.labelSmall,
                ),
                const SizedBox(height: Space.xs),
                Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  children: [
                    for (final (stratKey, label) in _strategies)
                      ChoiceChip(
                        visualDensity: VisualDensity.compact,
                        label: Text(label, style: const TextStyle(fontSize: 11.5)),
                        selected: dns.strategy == stratKey,
                        onSelected: (selected) {
                          if (selected) {
                            controller.setDns(dns.copyWith(strategy: stratKey));
                          }
                        },
                      ),
                  ],
                ),
                const SizedBox(height: Space.sm),
                const Hairline(),
                const SizedBox(height: Space.sm),
                Text(
                  'Маршрутизация DNS-запросов',
                  style: Theme.of(context).textTheme.labelSmall,
                ),
                const SizedBox(height: Space.xs),
                for (final (modeKey, title, hint) in _routeModes)
                  RadioListTile<String>(
                    value: modeKey,
                    // ignore: deprecated_member_use
                    groupValue: dns.routeMode,
                    // ignore: deprecated_member_use
                    onChanged: (val) {
                      if (val != null) {
                        controller.setDns(dns.copyWith(routeMode: val));
                      }
                    },
                    dense: true,
                    contentPadding: EdgeInsets.zero,
                    activeColor: tokens.accent,
                    title: Text(title, style: Theme.of(context).textTheme.bodyMedium),
                    subtitle: Text(hint, style: Theme.of(context).textTheme.bodySmall),
                  ),
              ],
            ),
          ),
          const SizedBox(height: Space.xl),
          const SectionLabel('Резолверы'),
          HairlineCard(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                SwitchRow(
                  title: 'Подбирать автоматически',
                  subtitle: 'Выбирать самый быстрый по результатам проверки',
                  value: dns.autoSelect,
                  onChanged: (value) => controller.setDns(
                    dns.copyWith(autoSelect: value),
                  ),
                ),
                const Hairline(),
                const SizedBox(height: Space.sm),
                if (dns.servers.isEmpty)
                  Text(
                    'Список пуст — используется системный резолвер.',
                    style: Theme.of(context).textTheme.bodyMedium,
                  )
                else
                  for (final server in dns.servers) ...[
                    _ServerRow(
                      address: server,
                      onRemove: () => controller.setDns(
                        dns.copyWith(
                          servers: dns.servers.where((s) => s != server).toList(),
                        ),
                      ),
                    ),
                    const Hairline(),
                  ],
                const SizedBox(height: Space.sm),
                _AddServerRow(controller: controller),
                const SizedBox(height: Space.md),
                Text(
                  'Быстрое добавление популярных резолверов:',
                  style: Theme.of(context).textTheme.bodySmall,
                ),
                const SizedBox(height: Space.xs),
                Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  children: [
                    for (final (label, addr) in presets)
                      ActionChip(
                        visualDensity: VisualDensity.compact,
                        avatar: Icon(
                          dns.servers.contains(addr) ? Icons.check : Icons.add,
                          size: 14,
                          color: dns.servers.contains(addr)
                              ? tokens.success
                              : tokens.accent,
                        ),
                        label: Text(label, style: const TextStyle(fontSize: 11.5)),
                        onPressed: () {
                          final next = dns.servers.contains(addr)
                              ? dns.servers.where((s) => s != addr).toList()
                              : [...dns.servers, addr];
                          controller.setDns(dns.copyWith(servers: next));
                        },
                      ),
                  ],
                ),
                const SizedBox(height: Space.md),
                _CheckedAtRow(controller: controller),
              ],
            ),
          ),
          const SizedBox(height: Space.xl),
          const SectionLabel('Проверка'),
          HairlineCard(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(
                  'Замеряется задержка до каждого резолвера: '
                  'результат показывает, кто отвечает быстрее.',
                  style: Theme.of(context).textTheme.bodyMedium,
                ),
                const SizedBox(height: Space.lg),
                FilledButton(
                  onPressed: controller.dnsBenchmarkRunning
                      ? null
                      : controller.runDnsBenchmark,
                  child: controller.dnsBenchmarkRunning
                      ? const SizedBox(
                          width: 18,
                          height: 18,
                          child: CircularProgressIndicator(
                            strokeWidth: 2,
                            color: Colors.white,
                          ),
                        )
                      : const Text('Проверить резолверы'),
                ),
                if (results.isNotEmpty) ...[
                  const SizedBox(height: Space.lg),
                  for (final result in results) _ResultRow(result: result),
                  const SizedBox(height: Space.md),
                  OutlinedButton(
                    onPressed: controller.applyDnsRecommendation,
                    child: const Text('Применить лучшие'),
                  ),
                ],
              ],
            ),
          ),
          const SizedBox(height: Space.xl),
          const SectionLabel('Загрузочные серверы'),
          HairlineCard(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(
                  'Ими разрешаются имена DoH-резолверов и домены, '
                  'которые идут напрямую.',
                  style: Theme.of(context).textTheme.bodyMedium,
                ),
                const SizedBox(height: Space.md),
                Wrap(
                  spacing: Space.sm,
                  runSpacing: Space.sm,
                  children: [
                    for (final address in dns.bootstrap)
                      Pill(label: address, color: tokens.muted),
                  ],
                ),
              ],
            ),
          ),
          const SizedBox(height: Space.xl),
          const SectionLabel('Корпоративный Split-DNS (OpenVPN / OpenConnect)'),
          HairlineCard(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(
                  'Указанные внутренние домены будут разрешаться через DNS активного корпоративного туннеля OpenVPN или OpenConnect.',
                  style: Theme.of(context).textTheme.bodySmall,
                ),
                if (dns.corpDomains.isNotEmpty) ...[
                  const SizedBox(height: Space.sm),
                  Wrap(
                    spacing: 6,
                    runSpacing: 6,
                    children: [
                      for (final dom in dns.corpDomains)
                        InputChip(
                          label: Text(
                            dom,
                            style: const TextStyle(
                              fontSize: 12,
                              fontFamily: 'monospace',
                            ),
                          ),
                          onDeleted: () => controller.setDns(
                            dns.copyWith(
                              corpDomains: dns.corpDomains
                                  .where((d) => d != dom)
                                  .toList(growable: false),
                            ),
                          ),
                        ),
                    ],
                  ),
                ],
                const SizedBox(height: Space.md),
                _AddCorpDomainRow(controller: controller),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _AddCorpDomainRow extends StatefulWidget {
  const _AddCorpDomainRow({required this.controller});

  final AppController controller;

  @override
  State<_AddCorpDomainRow> createState() => _AddCorpDomainRowState();
}

class _AddCorpDomainRowState extends State<_AddCorpDomainRow> {
  final _ctrl = TextEditingController();

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  void _submit() {
    final clean = _ctrl.text.trim().toLowerCase().replaceFirst(RegExp(r'^\.+'), '');
    if (clean.isEmpty) return;
    final dns = widget.controller.settings.dns;
    if (!dns.corpDomains.contains(clean)) {
      widget.controller.setDns(
        dns.copyWith(corpDomains: [...dns.corpDomains, clean]),
      );
    }
    _ctrl.clear();
  }

  @override
  Widget build(BuildContext context) {
    return Row(
      children: [
        Expanded(
          child: TextField(
            controller: _ctrl,
            decoration: const InputDecoration(
              isDense: true,
              hintText: 'corp.local, internal.company',
              labelText: 'Доменный суффикс',
            ),
            onSubmitted: (_) => _submit(),
          ),
        ),
        const SizedBox(width: Space.sm),
        FilledButton.tonal(
          onPressed: _submit,
          child: const Text('Добавить'),
        ),
      ],
    );
  }
}

/// Строка выбранного резолвера.
class _ServerRow extends StatelessWidget {
  const _ServerRow({required this.address, required this.onRemove});

  final String address;
  final VoidCallback onRemove;

  static String _displayAddress(String raw) {
    final trimmed = raw.trim();
    if (!trimmed.toLowerCase().startsWith('tdns://')) return raw;
    final clean = trimmed.split('#').first.trim();
    final uri = Uri.tryParse(clean);
    if (uri != null && uri.host.isNotEmpty) {
      final portPart = uri.hasPort && uri.port > 0 ? ':${uri.port}' : '';
      return 'tdns://***@${uri.host}$portPart${uri.path}';
    }
    return 'tdns://***';
  }

  @override
  Widget build(BuildContext context) {
    final tokens = context.tokens;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: Space.sm),
      child: Row(
        children: [
          Icon(Icons.dns_outlined, size: 16, color: tokens.muted),
          const SizedBox(width: Space.md),
          Expanded(
            child: Text(
              _displayAddress(address),
              style: const TextStyle(fontSize: 13, fontFamily: 'monospace'),
            ),
          ),
          IconButton(
            onPressed: onRemove,
            icon: Icon(Icons.close, size: 16, color: tokens.faint),
          ),
        ],
      ),
    );
  }
}

/// Строка: когда последний раз проверяли резолверы.
class _CheckedAtRow extends StatelessWidget {
  const _CheckedAtRow({required this.controller});

  final AppController controller;

  @override
  Widget build(BuildContext context) {
    final tokens = context.tokens;
    final checkedAt = controller.dnsCheckedAt;
    final stale = controller.needsDnsCheck;

    final String text;
    if (checkedAt == null) {
      text = 'Резолверы ещё не проверялись';
    } else {
      final local = checkedAt.toLocal();
      final stamp = '${local.day.toString().padLeft(2, '0')}.'
          '${local.month.toString().padLeft(2, '0')} '
          '${local.hour.toString().padLeft(2, '0')}:'
          '${local.minute.toString().padLeft(2, '0')}';
      text = 'Последняя проверка: $stamp';
    }

    return Row(
      children: [
        Icon(
          stale ? Icons.schedule : Icons.check_circle_outline,
          size: 15,
          color: stale ? tokens.warning : tokens.faint,
        ),
        const SizedBox(width: Space.md),
        Expanded(
          child: Text(
            text,
            style: TextStyle(fontSize: 12, color: tokens.faint),
          ),
        ),
        if (stale)
          Text(
            'нужна проверка',
            style: TextStyle(fontSize: 12, color: tokens.warning),
          ),
      ],
    );
  }
}

/// Строка добавления резолвера.
class _AddServerRow extends StatefulWidget {
  const _AddServerRow({required this.controller});

  final AppController controller;

  @override
  State<_AddServerRow> createState() => _AddServerRowState();
}

class _AddServerRowState extends State<_AddServerRow> {
  final _text = TextEditingController();

  @override
  void dispose() {
    _text.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final dns = widget.controller.settings.dns;

    return Row(
      children: [
        Expanded(
          child: TextField(
            controller: _text,
            style: const TextStyle(fontSize: 13, fontFamily: 'monospace'),
            decoration: const InputDecoration(
              hintText: 'https://dns.google/dns-query',
              isDense: true,
            ),
            onSubmitted: (_) => _add(dns),
          ),
        ),
        const SizedBox(width: Space.sm),
        IconButton(
          onPressed: () => _add(dns),
          icon: const Icon(Icons.add),
        ),
      ],
    );
  }

  void _add(DnsSettings dns) {
    final value = _text.text.trim();
    if (value.isEmpty) return;
    if (!dns.servers.contains(value)) {
      widget.controller.setDns(dns.copyWith(servers: [...dns.servers, value]));
    }
    _text.clear();
  }
}

/// Результат замера одного резолвера.
class _ResultRow extends StatelessWidget {
  const _ResultRow({required this.result});

  final DnsResult result;

  @override
  Widget build(BuildContext context) {
    final tokens = context.tokens;
    final tone = result.ok
        ? (result.latencyMs <= 80 ? tokens.success : tokens.warning)
        : tokens.danger;

    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 5),
      child: Row(
        children: [
          Container(
            width: 6,
            height: 6,
            decoration: BoxDecoration(color: tone, shape: BoxShape.circle),
          ),
          const SizedBox(width: Space.md),
          Expanded(
            child: Text(
              result.candidate.address,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontSize: 12.5, fontFamily: 'monospace'),
            ),
          ),
          Text(
            result.ok ? '${result.latencyMs} мс' : 'нет ответа',
            style: TextStyle(fontSize: 12.5, color: tone),
          ),
        ],
      ),
    );
  }
}
