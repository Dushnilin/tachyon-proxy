import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../app/app.dart';
import '../../app/theme/tokens.dart';
import '../../app/widgets/morphe.dart';
import '../../core/app_controller.dart';
import '../../core/l10n/app_locale.dart';
import '../../core/models/strategy_inspector_models.dart';
import '../../core/services/privacy_mask.dart';

/// Объединённый экран Инспектора пути и Подборщика стратегий.
class StrategyInspectorScreen extends StatefulWidget {
  const StrategyInspectorScreen({super.key, this.initialSuite});

  final String? initialSuite;

  @override
  State<StrategyInspectorScreen> createState() => _StrategyInspectorScreenState();
}

class _StrategyInspectorScreenState extends State<StrategyInspectorScreen> {
  int _tabIndex = 0;
  late final Set<String> _selectedSuites;
  final TextEditingController _customTargetsCtrl = TextEditingController();
  InspectorRunMode _runMode = InspectorRunMode.smart;
  bool _probeProtocols = true;
  bool _stream192k = false;
  bool _autoApplyBest = false;
  final Set<String> _expandedHosts = <String>{};

  @override
  void initState() {
    super.initState();
    final initial = widget.initialSuite?.trim();
    _selectedSuites = {
      if (initial != null &&
          initial.isNotEmpty &&
          StrategySuites.byId(initial) != null)
        initial
      else ...{'youtube_suite', 'discord_suite'},
    };
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      unawaited(AppScope.read(context).loadInspectorHistory());
    });
  }

  @override
  void dispose() {
    _customTargetsCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final controller = AppScope.of(context);
    final tokens = context.tokens;
    final report = controller.strategyInspectorReport;
    final running = controller.runningStrategyInspector;

    return Scaffold(
      backgroundColor: tokens.surface,
      appBar: AppBar(
        title: Text(
          AppLocale.tr(
            'Инспектор и подбор стратегий',
            'Path Inspector & Strategy Picker',
          ),
        ),
        actions: [
          if (report != null)
            IconButton(
              tooltip: AppLocale.tr(
                'Копировать JSON-отчёт',
                'Copy JSON report',
              ),
              onPressed: () async {
                final text = controller.exportInspectorReportJson(report);
                await Clipboard.setData(ClipboardData(text: text));
                await controller.shareText(
                  text,
                  subject: 'Tachyon Strategy Inspector Report',
                );
                if (!context.mounted) return;
                ScaffoldMessenger.maybeOf(context)?.showSnackBar(
                  SnackBar(
                    content: Text(
                      AppLocale.tr(
                        'Отчёт инспектора скопирован в буфер',
                        'Inspector report copied to clipboard',
                      ),
                    ),
                  ),
                );
              },
              icon: const Icon(Icons.share_outlined),
            ),
        ],
      ),
      body: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(
              Space.lg,
              Space.sm,
              Space.lg,
              Space.sm,
            ),
            child: _buildTabStrip(context, controller, report, tokens),
          ),
          Expanded(
            child: switch (_tabIndex) {
              1 => _buildProtocolsTab(context, report, tokens),
              2 => _buildHistoryTab(context, controller, tokens),
              _ => _buildAuditTab(context, controller, report, running, tokens),
            },
          ),
        ],
      ),
    );
  }

  Widget _buildTabStrip(
    BuildContext context,
    AppController controller,
    StrategyInspectorReport? report,
    TachyonTokens tokens,
  ) {
    final protoCount = report?.protocolTop.length ?? 0;
    final historyCount = controller.inspectorHistory.length;
    final tabs = [
      (0, AppLocale.tr('Аудит и подбор', 'Audit & Picker')),
      (
        1,
        protoCount > 0
            ? '${AppLocale.tr('Протоколы', 'Protocols')} ($protoCount)'
            : AppLocale.tr('Протоколы', 'Protocols'),
      ),
      (
        2,
        historyCount > 0
            ? '${AppLocale.tr('История', 'History')} ($historyCount)'
            : AppLocale.tr('История', 'History'),
      ),
    ];

    return Container(
      padding: const EdgeInsets.all(3),
      decoration: BoxDecoration(
        color: tokens.raised,
        borderRadius: BorderRadius.circular(Radii.control),
        border: Border.all(color: tokens.line),
      ),
      child: Row(
        children: [
          for (final (idx, label) in tabs)
            Expanded(
              child: FocusableTap(
                borderRadius: BorderRadius.circular(Radii.tag),
                onTap: () => setState(() => _tabIndex = idx),
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: Space.sm,
                    vertical: 7,
                  ),
                  decoration: BoxDecoration(
                    color: _tabIndex == idx
                        ? tokens.accentSoft
                        : Colors.transparent,
                    borderRadius: BorderRadius.circular(Radii.tag),
                  ),
                  alignment: Alignment.center,
                  child: Text(
                    label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 12.5,
                      fontWeight:
                          _tabIndex == idx ? FontWeight.w600 : FontWeight.w500,
                      color: _tabIndex == idx ? tokens.accent : tokens.muted,
                    ),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildAuditTab(
    BuildContext context,
    AppController controller,
    StrategyInspectorReport? report,
    bool running,
    TachyonTokens tokens,
  ) {
    final progress = controller.strategyInspectorProgress;
    return ListView(
      padding: const EdgeInsets.fromLTRB(Space.lg, Space.xs, Space.lg, Space.xxl),
      children: [
        SectionLabel(AppLocale.tr('Параметры проверки', 'Probe Parameters')),
        HairlineCard(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                AppLocale.tr('Наборы целей', 'Target Suites'),
                style: Theme.of(context).textTheme.labelSmall,
              ),
              const SizedBox(height: Space.xs),
              Wrap(
                spacing: 6,
                runSpacing: 6,
                children: [
                  for (final suite in StrategySuites.catalog)
                    _buildChip(
                      label: AppLocale.tr(suite.titleRu, suite.titleEn),
                      selected: _selectedSuites.contains(suite.id),
                      tokens: tokens,
                      onTap: running
                          ? null
                          : () {
                              setState(() {
                                if (_selectedSuites.contains(suite.id)) {
                                  if (_selectedSuites.length > 1 ||
                                      _customTargetsCtrl.text.trim().isNotEmpty) {
                                    _selectedSuites.remove(suite.id);
                                  }
                                } else {
                                  _selectedSuites.add(suite.id);
                                }
                              });
                            },
                    ),
                ],
              ),
              const SizedBox(height: Space.md),
              TextField(
                controller: _customTargetsCtrl,
                enabled: !running,
                decoration: InputDecoration(
                  labelText: AppLocale.tr(
                    'Свои домены или IP (через запятую)',
                    'Custom domains or IPs (comma-separated)',
                  ),
                  hintText: 'example.com, cdn.example.org',
                  isDense: true,
                ),
              ),
              const SizedBox(height: Space.md),
              Text(
                AppLocale.tr('Режим', 'Mode'),
                style: Theme.of(context).textTheme.labelSmall,
              ),
              const SizedBox(height: Space.xs),
              Row(
                children: [
                  for (final (mode, title) in [
                    (
                      InspectorRunMode.inspectOnly,
                      AppLocale.tr('Только инспектор', 'Inspect only'),
                    ),
                    (
                      InspectorRunMode.smart,
                      AppLocale.tr('Умный подбор', 'Smart pick'),
                    ),
                    (
                      InspectorRunMode.deep,
                      AppLocale.tr('Глубокий', 'Deep'),
                    ),
                  ])
                    Expanded(
                      child: Padding(
                        padding: EdgeInsets.only(
                          right: mode == InspectorRunMode.deep ? 0 : 6,
                        ),
                        child: _buildChip(
                          label: title,
                          selected: _runMode == mode,
                          tokens: tokens,
                          center: true,
                          onTap: running
                              ? null
                              : () => setState(() => _runMode = mode),
                        ),
                      ),
                    ),
                ],
              ),
              const SizedBox(height: Space.sm),
              const Hairline(),
              SwitchRow(
                title: AppLocale.tr(
                  'Оценка пригодности 9 протоколов',
                  'Score 9 tunnel protocols',
                ),
                value: _probeProtocols,
                onChanged: (v) {
                  if (running) return;
                  setState(() => _probeProtocols = v);
                },
              ),
              if (_runMode != InspectorRunMode.inspectOnly) ...[
                SwitchRow(
                  title: AppLocale.tr(
                    'Потоковая проверка 192 КиБ',
                    'Extended 192 KiB stream verification',
                  ),
                  value: _stream192k,
                  onChanged: (v) {
                    if (running) return;
                    setState(() => _stream192k = v);
                  },
                ),
                SwitchRow(
                  title: AppLocale.tr(
                    'Применить лучшую стратегию сразу',
                    'Auto-apply best strategy',
                  ),
                  value: _autoApplyBest,
                  onChanged: (v) {
                    if (running) return;
                    setState(() => _autoApplyBest = v);
                  },
                ),
              ],
              const SizedBox(height: Space.sm),
              if (running)
                OutlinedButton.icon(
                  onPressed: controller.cancelStrategyInspector,
                  icon: const Icon(Icons.stop_rounded, size: 18),
                  label: Text(AppLocale.tr('Остановить', 'Stop')),
                )
              else
                FilledButton.icon(
                  onPressed: () {
                    unawaited(controller.runStrategyInspector(
                      suiteIds: _selectedSuites.toList(growable: false),
                      customTargets: _customTargetsCtrl.text,
                      mode: _runMode,
                      probeProtocols: _probeProtocols,
                      stream192k: _stream192k,
                      autoApplyBest: _autoApplyBest,
                    ));
                  },
                  icon: const Icon(Icons.radar_rounded, size: 18),
                  label: Text(
                    AppLocale.tr(
                      'Запустить диагностику и подбор',
                      'Run Inspector & Picker',
                    ),
                  ),
                ),
              if (running || progress.phase == InspectorPhase.cancelled) ...[
                const SizedBox(height: Space.sm),
                ClipRRect(
                  borderRadius: BorderRadius.circular(4),
                  child: LinearProgressIndicator(
                    value: running && progress.fraction <= 0.02
                        ? null
                        : progress.fraction,
                    minHeight: 6,
                    backgroundColor: tokens.line,
                    valueColor: AlwaysStoppedAnimation<Color>(tokens.accent),
                  ),
                ),
                if (progress.message.isNotEmpty) ...[
                  const SizedBox(height: Space.xs),
                  Text(
                    progress.message,
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
                ],
              ],
              if (controller.strategyInspectorError.isNotEmpty) ...[
                const SizedBox(height: Space.xs),
                Text(
                  controller.strategyInspectorError,
                  style: TextStyle(fontSize: 12, color: tokens.danger),
                ),
              ],
              if (report != null && report.notes.isNotEmpty) ...[
                const SizedBox(height: Space.sm),
                for (final note in report.notes)
                  Text(
                    note,
                    style: TextStyle(fontSize: 11.5, color: tokens.muted),
                  ),
              ],
            ],
          ),
        ),
        if (report != null) ...[
          const SizedBox(height: Space.xl),
          SectionLabel(AppLocale.tr('Вердикт', 'Verdict')),
          _buildVerdictCard(context, controller, report, running, tokens),
          const SizedBox(height: Space.xl),
          SectionLabel(
            AppLocale.tr('Домены', 'Targets'),
            trailing: Text(
              '${report.targets.length}',
              style: TextStyle(
                fontSize: 12,
                color: tokens.faint,
                fontFeatures: const [FontFeature.tabularFigures()],
              ),
            ),
          ),
          _buildTargetsCard(context, controller, report, tokens),
          if (report.strategies.isNotEmpty) ...[
            const SizedBox(height: Space.xl),
            SectionLabel(
              AppLocale.tr('Рейтинг стратегий', 'Strategy Ranking'),
              trailing: Text(
                '${report.strategies.length}',
                style: TextStyle(
                  fontSize: 12,
                  color: tokens.faint,
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              ),
            ),
            _buildStrategiesCard(context, controller, report, running, tokens),
          ],
        ],
      ],
    );
  }

  Widget _buildVerdictCard(
    BuildContext context,
    AppController controller,
    StrategyInspectorReport report,
    bool running,
    TachyonTokens tokens,
  ) {
    final (verdictLabel, verdictColor) = switch (report.verdict) {
      DesyncVerdict.notNeeded => (
          AppLocale.tr('Ограничений не выявлено', 'No filtering detected'),
          tokens.success,
        ),
      DesyncVerdict.confirmed => (
          AppLocale.tr('Десинхронизация подтверждена', 'Desync confirmed'),
          tokens.success,
        ),
      DesyncVerdict.partial => (
          AppLocale.tr('Решена часть целей', 'Partially solved'),
          tokens.warning,
        ),
      DesyncVerdict.unconfirmedNeedRoot => (
          AppLocale.tr(
            'Недостаточно прав или нужен туннель',
            'Insufficient privileges or tunnel required',
          ),
          tokens.warning,
        ),
      DesyncVerdict.impossibleUseTunnel => (
          AppLocale.tr(
            'Локальной сегментации недостаточно',
            'Tunnel protocol required',
          ),
          tokens.danger,
        ),
    };

    final engineLabel = switch (report.engineMode) {
      InspectorEngineMode.nativeApi => 'Core API',
      InspectorEngineMode.compatRestart =>
        AppLocale.tr('Совместимый перебор', 'Compat mode'),
      InspectorEngineMode.dartOnly => 'Direct Probe',
    };

    final pathLabel = switch (report.pathSource) {
      ProbePathSource.coreNative => AppLocale.tr('Ядро WAN', 'Core WAN'),
      ProbePathSource.viaTunnel => AppLocale.tr('Через туннель', 'Via tunnel'),
      ProbePathSource.directWan => AppLocale.tr('Прямой WAN', 'Direct WAN'),
    };

    return HairlineCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Pill(label: verdictLabel, color: verdictColor),
              const Spacer(),
              Text(
                '$engineLabel · $pathLabel · ${report.elapsedMs} мс',
                style: TextStyle(
                  fontSize: 11,
                  color: tokens.faint,
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              ),
            ],
          ),
          const SizedBox(height: Space.md),
          Row(
            children: [
              Expanded(
                child: StatTile(
                  label: AppLocale.tr('Прямо', 'Direct'),
                  value: '${report.okPlain}',
                  color: tokens.success,
                ),
              ),
              Expanded(
                child: StatTile(
                  label: 'Desync',
                  value: '${report.solvedByDesync}',
                  color: tokens.accent,
                ),
              ),
              Expanded(
                child: StatTile(
                  label: AppLocale.tr('Туннель', 'Tunnel'),
                  value: '${report.needsTunnel}',
                  color: report.needsTunnel > 0 ? tokens.warning : tokens.muted,
                ),
              ),
              Expanded(
                child: StatTile(
                  label: 'DNS',
                  value: '${report.skippedDns}',
                  color: report.skippedDns > 0 ? tokens.danger : tokens.muted,
                ),
              ),
            ],
          ),
          const SizedBox(height: Space.sm),
          const Hairline(),
          if (report.bestStrategy != null)
            DetailRow(
              label: AppLocale.tr('Лучшая стратегия', 'Primary strategy'),
              value:
                  '${report.bestStrategy!.label} (${report.bestStrategy!.passedCount}/${report.bestStrategy!.testedCount})',
              valueColor: tokens.success,
            ),
          if (report.secondaryStrategy != null)
            DetailRow(
              label: AppLocale.tr('Резерв для остатка', 'Secondary strategy'),
              value:
                  '${report.secondaryStrategy!.label} (+${report.secondaryStrategy!.passedCount})',
              valueColor: tokens.accent,
            ),
          if (report.ttlCalibration != null)
            DetailRow(
              label: 'AutoTTL',
              value:
                  'TTL ${report.ttlCalibration!.optimalTtl} (${report.ttlCalibration!.minWorkingTtl ?? "?"}..${report.ttlCalibration!.maxWorkingTtl ?? "?"})',
              monospace: true,
            ),
          DetailRow(
            label: 'QUIC (UDP 443)',
            value: report.quicAction == 'reject_quic_udp_443'
                ? AppLocale.tr(
                    'Рекомендуется переключить в TCP',
                    'Prefer TCP fallback',
                  )
                : AppLocale.tr('По умолчанию', 'Keep default'),
            valueColor: report.quicAction == 'reject_quic_udp_443'
                ? tokens.warning
                : tokens.muted,
          ),
          if (report.awaitingTunnelForSweep && !running) ...[
            const SizedBox(height: Space.sm),
            FilledButton.icon(
              onPressed: () {
                unawaited(controller.runStrategyPickerForCurrentReport(
                  mode: _runMode == InspectorRunMode.inspectOnly
                      ? InspectorRunMode.smart
                      : _runMode,
                  stream192k: _stream192k,
                  autoApplyBest: _autoApplyBest,
                ));
              },
              icon: const Icon(Icons.play_arrow_rounded, size: 18),
              label: Text(
                AppLocale.tr(
                  'Запустить туннель и подобрать стратегию',
                  'Start Tunnel & Pick Strategy',
                ),
              ),
            ),
          ],
          const SizedBox(height: Space.sm),
          Wrap(
            spacing: Space.sm,
            runSpacing: Space.xs,
            children: [
              if (report.bestStrategy != null)
                FilledButton.tonalIcon(
                  onPressed: running
                      ? null
                      : () async {
                          await controller.applyStrategyInspectorCandidate(
                            report.bestStrategy!,
                            pinDomains: report.coreSupportsDesyncApi,
                            ttlCalibration: report.ttlCalibration,
                          );
                          if (!context.mounted) return;
                          ScaffoldMessenger.maybeOf(context)?.showSnackBar(
                            SnackBar(
                              content: Text(
                                AppLocale.tr(
                                  'Применена стратегия: ${report.bestStrategy!.label}',
                                  'Applied strategy: ${report.bestStrategy!.label}',
                                ),
                              ),
                            ),
                          );
                        },
                  icon: const Icon(Icons.check_rounded, size: 16),
                  label: Text(
                    AppLocale.tr('Применить лучшую', 'Apply best'),
                  ),
                ),
              if (report.coreSupportsDesyncApi && report.solvedByDesync > 0)
                OutlinedButton.icon(
                  onPressed: running || !controller.tunnel.status.isActive
                      ? null
                      : () async {
                          final pinned =
                              await controller.pinStrategyInspectorDomains(
                            report,
                          );
                          if (!context.mounted) return;
                          ScaffoldMessenger.maybeOf(context)?.showSnackBar(
                            SnackBar(
                              content: Text(
                                AppLocale.tr(
                                  'Закреплено доменов в ядре: $pinned',
                                  'Pinned domains in core: $pinned',
                                ),
                              ),
                            ),
                          );
                        },
                  icon: const Icon(Icons.push_pin_outlined, size: 16),
                  label: Text(
                    AppLocale.tr('Закрепить по доменам', 'Pin per domain'),
                  ),
                ),
              if (report.quicAction == 'reject_quic_udp_443')
                OutlinedButton.icon(
                  onPressed: running
                      ? null
                      : () async {
                          await controller.applyStrategyInspectorQuicAction();
                          if (!context.mounted) return;
                          ScaffoldMessenger.maybeOf(context)?.showSnackBar(
                            SnackBar(
                              content: Text(
                                AppLocale.tr(
                                  'QUIC для маршрута desync переведён в reject',
                                  'QUIC set to reject on desync route',
                                ),
                              ),
                            ),
                          );
                        },
                  icon: const Icon(Icons.block_outlined, size: 16),
                  label: Text(
                    AppLocale.tr(
                      'Отключить QUIC (UDP 443)',
                      'Disable QUIC (UDP 443)',
                    ),
                  ),
                ),
              if (report.requiresTunnel.isNotEmpty)
                OutlinedButton.icon(
                  onPressed: running
                      ? null
                      : () async {
                          final added =
                              await controller.routeInspectorDomainsToProxy(
                            report.requiresTunnel,
                          );
                          if (!context.mounted) return;
                          ScaffoldMessenger.maybeOf(context)?.showSnackBar(
                            SnackBar(
                              content: Text(
                                added > 0
                                    ? AppLocale.tr(
                                        'Добавлено в правила proxy: $added',
                                        'Added to proxy rules: $added',
                                      )
                                    : AppLocale.tr(
                                        'Домены уже есть в правилах proxy',
                                        'Domains already routed to proxy',
                                      ),
                              ),
                            ),
                          );
                        },
                  icon: const Icon(Icons.alt_route_rounded, size: 16),
                  label: Text(
                    AppLocale.tr(
                      'Перенести нерешённые в прокси (${report.requiresTunnel.length})',
                      'Route unsolved to proxy (${report.requiresTunnel.length})',
                    ),
                  ),
                ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildTargetsCard(
    BuildContext context,
    AppController controller,
    StrategyInspectorReport report,
    TachyonTokens tokens,
  ) {
    return HairlineCard(
      padding: const EdgeInsets.symmetric(vertical: Space.xs),
      child: Column(
        children: [
          for (var i = 0; i < report.targets.length; i++) ...[
            if (i > 0) const Hairline(),
            _buildTargetRow(context, controller, report.targets[i], tokens),
          ],
        ],
      ),
    );
  }

  Widget _buildTargetRow(
    BuildContext context,
    AppController controller,
    TargetAuditResult target,
    TachyonTokens tokens,
  ) {
    final (badgeText, badgeColor) = switch (target.status) {
      TargetAuditStatus.okPlain => (
          AppLocale.tr('OK прямо', 'OK direct'),
          tokens.success,
        ),
      TargetAuditStatus.solvedByDesync => (
          'Desync',
          tokens.accent,
        ),
      TargetAuditStatus.needsTunnel => (
          AppLocale.tr('Туннель', 'Tunnel'),
          tokens.warning,
        ),
      TargetAuditStatus.skippedDns => (
          'DNS',
          tokens.danger,
        ),
    };

    final expanded = _expandedHosts.contains(target.host);
    final kbps = target.solvedKbps > 0 ? target.solvedKbps : target.baselineKbps;
    final ipText = target.ip == null || target.ip!.isEmpty
        ? ''
        : (controller.privacyMode
            ? PrivacyMask.maskIp(target.ip!)
            : target.ip!);

    return InkWell(
      onTap: () {
        setState(() {
          if (expanded) {
            _expandedHosts.remove(target.host);
          } else {
            _expandedHosts.add(target.host);
          }
        });
      },
      child: Padding(
        padding: const EdgeInsets.symmetric(
          horizontal: Space.md,
          vertical: Space.sm,
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        target.host,
                        style: const TextStyle(
                          fontSize: 13.5,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        target.solvedByLabel != null
                            ? '${target.cause} · ${target.solvedByLabel}'
                            : target.cause,
                        style: TextStyle(fontSize: 11.5, color: tokens.muted),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: Space.sm),
                Column(
                  crossAxisAlignment: CrossAxisAlignment.end,
                  children: [
                    Pill(label: badgeText, color: badgeColor),
                    const SizedBox(height: 3),
                    Text(
                      [
                        if (target.rttMs > 0) '${target.rttMs} мс',
                        if (kbps > 0) '$kbps КиБ/с',
                        'QUIC: ${target.quicStatus}',
                      ].join(' · '),
                      style: TextStyle(
                        fontSize: 10.5,
                        color: tokens.faint,
                        fontFeatures: const [FontFeature.tabularFigures()],
                      ),
                    ),
                  ],
                ),
              ],
            ),
            if (expanded) ...[
              const SizedBox(height: Space.sm),
              const Hairline(),
              if (ipText.isNotEmpty)
                DetailRow(label: 'IP', value: ipText, monospace: true),
              DetailRow(
                label: AppLocale.tr('Тип фильтрации', 'Filter class'),
                value: '${target.blockType} (${target.archetype})',
                monospace: true,
              ),
              if (target.directTls13Status.isNotEmpty)
                DetailRow(
                  label: 'TLS 1.3',
                  value: target.directTls13Status,
                  monospace: true,
                ),
              if (target.directTls12Status.isNotEmpty)
                DetailRow(
                  label: 'TLS 1.2',
                  value: target.directTls12Status,
                  monospace: true,
                ),
              if (target.dpiHops != null)
                DetailRow(
                  label: AppLocale.tr('Хопы фильтра', 'Filter hops'),
                  value: '${target.dpiHops}',
                  monospace: true,
                ),
              DetailRow(label: 'DNS', value: target.dnsStatus, monospace: true),
              if (target.recommendedRecipeIds.isNotEmpty)
                DetailRow(
                  label: AppLocale.tr('Рекомендованные ID', 'Suggested IDs'),
                  value: target.recommendedRecipeIds.map((e) => '#$e').join(', '),
                  monospace: true,
                ),
              if (target.detail != null && target.detail!.isNotEmpty)
                DetailRow(
                  label: AppLocale.tr('Детали', 'Detail'),
                  value: controller.privacyMode
                      ? PrivacyMask.redactLogLine(target.detail!)
                      : target.detail!,
                ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildStrategiesCard(
    BuildContext context,
    AppController controller,
    StrategyInspectorReport report,
    bool running,
    TachyonTokens tokens,
  ) {
    return HairlineCard(
      padding: const EdgeInsets.symmetric(vertical: Space.xs),
      child: Column(
        children: [
          for (var i = 0; i < report.strategies.length; i++) ...[
            if (i > 0) const Hairline(),
            _buildStrategyRow(
              context,
              controller,
              report,
              report.strategies[i],
              running,
              tokens,
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildStrategyRow(
    BuildContext context,
    AppController controller,
    StrategyInspectorReport report,
    StrategyCandidateResult s,
    bool running,
    TachyonTokens tokens,
  ) {
    final kbps = (s.avgGoodputBps * 8) ~/ 1000;
    final prefix = s.recipeId != null ? '#${s.recipeId}' : 'compat';
    return Padding(
      padding: const EdgeInsets.symmetric(
        horizontal: Space.md,
        vertical: Space.sm,
      ),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '$prefix · ${s.label}',
                  style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                    color: s.ok ? tokens.ink : tokens.muted,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  '${s.preset} / ${s.fooling}'
                  '${s.tlsrecFirst ? " · tlsrec_first" : ""}'
                  ' · ${s.passedCount}/${s.testedCount}'
                  '${s.avgRttMs > 0 ? " · ${s.avgRttMs} мс" : ""}'
                  '${kbps > 0 ? " · $kbps Кбит/с" : ""}',
                  style: TextStyle(
                    fontSize: 11.5,
                    fontFamily: 'monospace',
                    color: tokens.muted,
                    fontFeatures: const [FontFeature.tabularFigures()],
                  ),
                ),
                if (s.verified32kCount > 0 || s.verified192kCount > 0) ...[
                  const SizedBox(height: 4),
                  Wrap(
                    spacing: 6,
                    runSpacing: 4,
                    children: [
                      if (s.verified32kCount > 0)
                        Pill(label: '>32K (${s.verified32kCount})', color: tokens.success),
                      if (s.verified192kCount > 0)
                        Pill(label: '>192K (${s.verified192kCount})', color: tokens.accent),
                    ],
                  ),
                ],
              ],
            ),
          ),
          if (s.ok) ...[
            const SizedBox(width: Space.sm),
            OutlinedButton(
              onPressed: running
                  ? null
                  : () async {
                      await controller.applyStrategyInspectorCandidate(
                        s,
                        pinDomains: report.coreSupportsDesyncApi,
                        ttlCalibration: report.ttlCalibration,
                      );
                      if (!context.mounted) return;
                      ScaffoldMessenger.maybeOf(context)?.showSnackBar(
                        SnackBar(
                          content: Text(
                            AppLocale.tr(
                              'Применена стратегия: ${s.label}',
                              'Applied strategy: ${s.label}',
                            ),
                          ),
                        ),
                      );
                    },
              child: Text(AppLocale.tr('Применить', 'Apply')),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildProtocolsTab(
    BuildContext context,
    StrategyInspectorReport? report,
    TachyonTokens tokens,
  ) {
    final signals = report?.networkSignals;
    if (signals == null) {
      return EmptyState(
        icon: Icons.lan_outlined,
        title: AppLocale.tr(
          'Оценка протоколов ещё не выполнена',
          'Protocol scoring not run yet',
        ),
        description: AppLocale.tr(
          'Включите «Оценка пригодности 9 протоколов» и запустите проверку на первой вкладке.',
          'Enable protocol scoring and run a check on the first tab.',
        ),
      );
    }

    final pathText = switch (signals.pathSource) {
      ProbePathSource.coreNative => AppLocale.tr('Ядро WAN', 'Core WAN'),
      ProbePathSource.viaTunnel => AppLocale.tr('Через активный туннель', 'Via active tunnel'),
      ProbePathSource.directWan => AppLocale.tr('Прямой WAN', 'Direct WAN'),
    };

    return ListView(
      padding: const EdgeInsets.fromLTRB(Space.lg, Space.xs, Space.lg, Space.xxl),
      children: [
        SectionLabel(AppLocale.tr('Транспортные сигналы', 'Transport Signals')),
        HairlineCard(
          child: Column(
            children: [
              DetailRow(
                label: AppLocale.tr('Маршрут проб', 'Probe path'),
                value: pathText,
              ),
              DetailRow(
                label: 'TCP/443 (1.1.1.1)',
                value: signals.tcp443PrimaryOk
                    ? (signals.tcp443PrimaryCap16k
                        ? 'OK (cap 16K)'
                        : 'OK (${signals.tcp443PrimaryKbps} Кбит/с)')
                    : AppLocale.tr('Недоступен', 'Failed'),
                valueColor: signals.tcp443PrimaryOk
                    ? (signals.tcp443PrimaryCap16k
                        ? tokens.warning
                        : tokens.success)
                    : tokens.danger,
                monospace: true,
              ),
              DetailRow(
                label: 'TCP/443 (9.9.9.9)',
                value: signals.tcp443SecondaryOk
                    ? (signals.tcp443SecondaryCap16k ? 'OK (cap 16K)' : 'OK')
                    : AppLocale.tr('Недоступен', 'Failed'),
                valueColor: signals.tcp443SecondaryOk
                    ? (signals.tcp443SecondaryCap16k
                        ? tokens.warning
                        : tokens.success)
                    : tokens.danger,
                monospace: true,
              ),
              DetailRow(
                label: 'TCP alt (8443/2053)',
                value: signals.tcpAltPortOk ? 'OK' : 'Timeout',
                valueColor: signals.tcpAltPortOk ? tokens.success : tokens.warning,
                monospace: true,
              ),
              DetailRow(
                label: 'UDP/443 QUIC',
                value: signals.udp443QuicOk ? 'OK' : 'Timeout',
                valueColor: signals.udp443QuicOk ? tokens.success : tokens.warning,
                monospace: true,
              ),
              DetailRow(
                label: 'UDP STUN (3478)',
                value: signals.udpGenericOk ? 'OK' : 'Timeout',
                valueColor: signals.udpGenericOk ? tokens.success : tokens.danger,
                monospace: true,
              ),
              DetailRow(
                label: AppLocale.tr('Целостность DNS', 'DNS integrity'),
                value: signals.dnsClean
                    ? AppLocale.tr('Чистый', 'Clean')
                    : AppLocale.tr('Обнаружены аномалии', 'Anomaly detected'),
                valueColor: signals.dnsClean ? tokens.success : tokens.warning,
              ),
            ],
          ),
        ),
        const SizedBox(height: Space.xl),
        SectionLabel(AppLocale.tr('Рейтинг протоколов', 'Protocol Ranking')),
        HairlineCard(
          padding: const EdgeInsets.symmetric(vertical: Space.xs),
          child: Column(
            children: [
              for (var i = 0; i < report!.protocolTop.length; i++) ...[
                if (i > 0) const Hairline(),
                _buildProtocolRow(context, report.protocolTop[i], tokens),
              ],
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildProtocolRow(
    BuildContext context,
    ProtocolRecommendation rec,
    TachyonTokens tokens,
  ) {
    final tierColor = switch (rec.tier) {
      'top' => tokens.success,
      'good' => tokens.accent,
      'fallback' => tokens.warning,
      _ => tokens.danger,
    };

    return Padding(
      padding: const EdgeInsets.symmetric(
        horizontal: Space.md,
        vertical: Space.sm,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      rec.name,
                      style: const TextStyle(
                        fontSize: 13.5,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      rec.transport,
                      style: TextStyle(fontSize: 11, color: tokens.faint),
                    ),
                  ],
                ),
              ),
              Pill(label: rec.tier.toUpperCase(), color: tierColor),
              const SizedBox(width: Space.sm),
              Text(
                '${rec.probabilityPct}%',
                style: TextStyle(
                  fontSize: 15,
                  fontWeight: FontWeight.w700,
                  color: tierColor,
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              ),
            ],
          ),
          const SizedBox(height: Space.xs),
          ClipRRect(
            borderRadius: BorderRadius.circular(3),
            child: LinearProgressIndicator(
              value: rec.probabilityPct / 100.0,
              minHeight: 4,
              backgroundColor: tokens.line,
              valueColor: AlwaysStoppedAnimation<Color>(tierColor),
            ),
          ),
          const SizedBox(height: Space.xs),
          Text(
            AppLocale.tr(rec.reasonRu, rec.reasonEn),
            style: TextStyle(fontSize: 11.5, color: tokens.muted),
          ),
          const SizedBox(height: 2),
          Text(
            AppLocale.tr(rec.hintRu, rec.hintEn),
            style: TextStyle(fontSize: 11, color: tokens.faint),
          ),
        ],
      ),
    );
  }

  Widget _buildHistoryTab(
    BuildContext context,
    AppController controller,
    TachyonTokens tokens,
  ) {
    final history = controller.inspectorHistory;
    if (history.isEmpty) {
      return EmptyState(
        icon: Icons.history_rounded,
        title: AppLocale.tr('История запусков пуста', 'No saved runs yet'),
        description: AppLocale.tr(
          'После завершения диагностики или подбора отчёт появится здесь.',
          'Completed inspector and picker reports are saved here.',
        ),
      );
    }

    return ListView(
      padding: const EdgeInsets.fromLTRB(Space.lg, Space.xs, Space.lg, Space.xxl),
      children: [
        SectionLabel(
          AppLocale.tr('Сохранённые отчёты', 'Saved Reports'),
          trailing: TextButton(
            onPressed: controller.runningStrategyInspector
                ? null
                : controller.clearInspectorHistory,
            child: Text(AppLocale.tr('Очистить', 'Clear')),
          ),
        ),
        HairlineCard(
          padding: const EdgeInsets.symmetric(vertical: Space.xs),
          child: Column(
            children: [
              for (var i = 0; i < history.length; i++) ...[
                if (i > 0) const Hairline(),
                _buildHistoryRow(context, controller, history[i], tokens),
              ],
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildHistoryRow(
    BuildContext context,
    AppController controller,
    StrategyInspectorReport item,
    TachyonTokens tokens,
  ) {
    final dt = DateTime.fromMillisecondsSinceEpoch(item.timestampMs);
    final stamp =
        '${dt.day.toString().padLeft(2, '0')}.${dt.month.toString().padLeft(2, '0')} '
        '${dt.hour.toString().padLeft(2, '0')}:${dt.minute.toString().padLeft(2, '0')}';

    final color = switch (item.verdict) {
      DesyncVerdict.notNeeded || DesyncVerdict.confirmed => tokens.success,
      DesyncVerdict.partial || DesyncVerdict.unconfirmedNeedRoot => tokens.warning,
      DesyncVerdict.impossibleUseTunnel => tokens.danger,
    };

    return ListTile(
      dense: true,
      onTap: () {
        controller.selectInspectorHistoryReport(item);
        setState(() => _tabIndex = 0);
      },
      title: Text(
        '$stamp · ${item.networkType.isEmpty ? "network" : item.networkType}',
        style: const TextStyle(
          fontSize: 13,
          fontWeight: FontWeight.w600,
          fontFeatures: [FontFeature.tabularFigures()],
        ),
      ),
      subtitle: Text(
        '${item.okPlain}/${item.solvedByDesync}/${item.needsTunnel}'
        '${item.bestStrategy != null ? " · ${item.bestStrategy!.label}" : ""}',
        style: TextStyle(fontSize: 11.5, color: tokens.muted),
      ),
      trailing: Pill(label: item.verdict.wire, color: color),
    );
  }

  Widget _buildChip({
    required String label,
    required bool selected,
    required TachyonTokens tokens,
    required VoidCallback? onTap,
    bool center = false,
  }) {
    return FocusableTap(
      borderRadius: BorderRadius.circular(Radii.tag),
      focusBorderColor: tokens.accent,
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        alignment: center ? Alignment.center : null,
        decoration: BoxDecoration(
          color: selected ? tokens.accentSoft : tokens.surface,
          borderRadius: BorderRadius.circular(Radii.tag),
          border: Border.all(
            color: selected ? tokens.accent : tokens.line,
          ),
        ),
        child: Text(
          label,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(
            fontSize: 12,
            fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
            color: selected ? tokens.accent : tokens.muted,
          ),
        ),
      ),
    );
  }
}
