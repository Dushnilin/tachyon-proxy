import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../app/app.dart';
import '../../app/theme/tokens.dart';
import '../../app/widgets/morphe.dart';
import '../../core/app_controller.dart';
import '../../core/l10n/app_locale.dart';
import '../../core/services/privacy_mask.dart';
import 'strategy_inspector_screen.dart';

/// Экран комплексной диагностики сети, проверки доступности сервисов,
/// детектора IP/гео и встроенного спидтеста.
class DiagnosticsScreen extends StatefulWidget {
  const DiagnosticsScreen({super.key});

  @override
  State<DiagnosticsScreen> createState() => _DiagnosticsScreenState();
}

class _DiagnosticsScreenState extends State<DiagnosticsScreen> {
  bool _checkingIp = false;
  _IpInfo? _ipInfo;
  String _traceColo = '';
  String _traceTls = '';
  String _traceHttp = '';

  bool _checkingMatrix = false;
  final Map<String, _ProbeResult> _probes = {};

  bool _runningSpeedtest = false;
  double _speedMbps = 0.0;
  double _peakMbps = 0.0;
  double _speedProgress = 0.0;
  int _downloadedBytes = 0;
  String _speedStatus =
      'Нажмите «Запустить спидтест» для замера пропускной способности';

  final TextEditingController _routeHostCtrl = TextEditingController(text: 'youtube.com');
  bool _checkingRoute = false;
  Map<String, dynamic>? _routeExplain;
  bool _checkingLeak = false;
  Map<String, dynamic>? _leakAudit;
  bool _loadingFlight = false;
  Map<String, dynamic>? _flightLog;
  bool _loadingTailscale = false;
  List<TailscaleEndpointStatus> _tailscaleEndpoints = const [];
  final Map<String, TailscalePingResult> _tailscalePings = {};
  final Set<String> _pingingTailscalePeers = {};

  @override
  void dispose() {
    _routeHostCtrl.dispose();
    super.dispose();
  }

  static const List<_ProbeTarget> _targets = [
    _ProbeTarget(
      id: 'youtube',
      title: 'YouTube API',
      subtitle: 'www.youtube.com',
      url: 'https://www.youtube.com/generate_204',
      icon: Icons.play_circle_outline_rounded,
    ),
    _ProbeTarget(
      id: 'ggc',
      title: 'YouTube Video (GGC)',
      subtitle: 'redirector.googlevideo.com',
      url: 'https://redirector.googlevideo.com',
      icon: Icons.ondemand_video_rounded,
    ),
    _ProbeTarget(
      id: 'discord',
      title: 'Discord API',
      subtitle: 'discord.com',
      url: 'https://discord.com/api/v9/experiments',
      icon: Icons.headset_mic_outlined,
    ),
    _ProbeTarget(
      id: 'telegram',
      title: 'Telegram',
      subtitle: 'core.telegram.org',
      url: 'https://core.telegram.org',
      icon: Icons.send_rounded,
    ),
    _ProbeTarget(
      id: 'openai',
      title: 'ChatGPT / OpenAI',
      subtitle: 'chatgpt.com',
      url: 'https://chatgpt.com',
      icon: Icons.terminal_rounded,
    ),
    _ProbeTarget(
      id: 'cloudflare',
      title: 'Cloudflare Trace',
      subtitle: '1.1.1.1 / cdn-cgi',
      url: 'https://1.1.1.1/cdn-cgi/trace',
      icon: Icons.cloud_outlined,
    ),
    _ProbeTarget(
      id: 'ru_direct',
      title: 'Сайты РФ (Яндекс)',
      subtitle: 'ya.ru (проверка прямого обхода)',
      url: 'https://ya.ru',
      icon: Icons.language_rounded,
    ),
  ];

  @override
  void initState() {
    super.initState();
    unawaited(_runFullDiagnostics());
  }

  Future<void> _runFullDiagnostics() async {
    await Future.wait([
      _checkIpAndTrace(),
      _checkMatrix(),
    ]);
  }

  HttpClient _newHttpClient(Duration timeout) {
    final client = HttpClient()
      ..connectionTimeout = timeout
      ..badCertificateCallback = ((_, _, _) => true);
    if (mounted && AppScope.read(context).tunnel.status.isActive) {
      client.findProxy = (_) => 'PROXY 127.0.0.1:2080';
    }
    return client;
  }

  Future<void> _checkIpAndTrace() async {
    if (_checkingIp) return;
    setState(() => _checkingIp = true);
    final client = _newHttpClient(const Duration(seconds: 6));
    try {
      try {
        final req = await client.getUrl(
          Uri.parse(
            'http://ip-api.com/json/?fields=status,country,countryCode,city,isp,as,query',
          ),
        );
        req.headers.set('User-Agent', 'curl/8.5.0');
        final resp = await req.close().timeout(const Duration(seconds: 6));
        final raw = await resp.transform(utf8.decoder).join();
        final map = jsonDecode(raw) as Map<String, dynamic>;
        if (map['status'] == 'success') {
          _ipInfo = _IpInfo(
            ip: (map['query'] as String?) ?? '',
            country: (map['country'] as String?) ?? '',
            countryCode: (map['countryCode'] as String?) ?? '',
            city: (map['city'] as String?) ?? '',
            isp: (map['isp'] as String?) ?? '',
            asn: (map['as'] as String?) ?? '',
          );
        }
      } catch (_) {}

      if (_ipInfo == null) {
        try {
          final req = await client.getUrl(Uri.parse('https://ipwho.is/'));
          final resp = await req.close().timeout(const Duration(seconds: 6));
          final raw = await resp.transform(utf8.decoder).join();
          final map = jsonDecode(raw) as Map<String, dynamic>;
          if (map['success'] == true) {
            final conn = (map['connection'] as Map?) ?? const {};
            _ipInfo = _IpInfo(
              ip: (map['ip'] as String?) ?? '',
              country: (map['country'] as String?) ?? '',
              countryCode: (map['country_code'] as String?) ?? '',
              city: (map['city'] as String?) ?? '',
              isp: (conn['isp'] as String?) ?? '',
              asn: conn['asn'] != null ? 'AS${conn['asn']}' : '',
            );
          }
        } catch (_) {}
      }

      try {
        final req = await client.getUrl(Uri.parse('https://1.1.1.1/cdn-cgi/trace'));
        final resp = await req.close().timeout(const Duration(seconds: 5));
        final text = await resp.transform(utf8.decoder).join();
        for (final line in text.split('\n')) {
          final parts = line.split('=');
          if (parts.length == 2) {
            final k = parts[0].trim();
            final v = parts[1].trim();
            if (k == 'colo') _traceColo = v;
            if (k == 'tls') _traceTls = v;
            if (k == 'http') _traceHttp = v;
            if (k == 'ip' && (_ipInfo == null || _ipInfo!.ip.isEmpty)) {
              _ipInfo = _IpInfo(
                ip: v,
                country: '',
                countryCode: '',
                city: '',
                isp: '',
                asn: '',
              );
            }
          }
        }
      } catch (_) {}
    } finally {
      client.close(force: true);
      if (mounted) {
        setState(() => _checkingIp = false);
      }
    }
  }

  Future<void> _checkMatrix() async {
    if (_checkingMatrix) return;
    setState(() {
      _checkingMatrix = true;
      _probes.clear();
    });

    await Future.wait(_targets.map((target) async {
      final client = _newHttpClient(const Duration(seconds: 5));
      var ms = -1;
      var status = 0;
      try {
        final sw = Stopwatch()..start();
        final req = await client.getUrl(Uri.parse(target.url));
        req.headers.set('User-Agent', 'Mozilla/5.0 (Linux; Android 14) Chrome/124.0.0.0');
        req.followRedirects = false;
        final resp = await req.close().timeout(const Duration(seconds: 5));
        await resp.drain<void>();
        sw.stop();
        status = resp.statusCode;
        if (status > 0 && status < 500) {
          ms = sw.elapsedMilliseconds;
        }
      } catch (_) {
        ms = -1;
      } finally {
        client.close(force: true);
      }
      if (mounted) {
        setState(() {
          _probes[target.id] = _ProbeResult(ms: ms, statusCode: status);
        });
      }
    }));

    if (mounted) {
      setState(() => _checkingMatrix = false);
    }
  }

  Future<void> _runSpeedtest() async {
    if (_runningSpeedtest) return;
    setState(() {
      _runningSpeedtest = true;
      _speedMbps = 0.0;
      _peakMbps = 0.0;
      _speedProgress = 0.0;
      _downloadedBytes = 0;
      _speedStatus = 'Подключение к скоростному узлу (10 МБ)...';
    });

    const totalTargetBytes = 10 * 1024 * 1024;
    final isTunnelActive =
        mounted && AppScope.read(context).tunnel.status.isActive;

    // Несколько независимых зеркал по 10 МБ: если Cloudflare ECH ограничивается на маршруте,
    // на прямом соединении, тест мгновенно переключается на живое CDN-зеркало.
    const endpoints = <(String, String)>[
      ('Cloudflare Edge', 'https://speed.cloudflare.com/__down?bytes=10485760'),
      ('Selectel CDN (HTTPS)', 'https://speedtest.selectel.ru/10MB'),
      ('Selectel CDN (HTTP)', 'http://speedtest.selectel.ru/10MB'),
      ('OVH Cloud', 'https://proof.ovh.net/files/10Mb.dat'),
      ('CacheFly CDN', 'http://cachefly.cachefly.net/10mb.test'),
    ];

    final proxyModes = <bool>[
      if (isTunnelActive) true,
      false,
    ];

    Object? lastErr;
    var succeeded = false;

    try {
      outer:
      for (final (mirrorName, url) in endpoints) {
        for (final useProxy in proxyModes) {
          if (!mounted) break outer;
          final client = HttpClient()
            ..connectionTimeout = const Duration(seconds: 6)
            ..badCertificateCallback = (_, _, _) => true;
          if (useProxy) {
            client.findProxy = (_) => 'PROXY 127.0.0.1:2080';
          }

          try {
            if (mounted) {
              setState(() {
                _speedStatus =
                    'Замер через $mirrorName${useProxy ? " (туннель)" : ""}...';
              });
            }
            final req = await client
                .getUrl(Uri.parse(url))
                .timeout(const Duration(seconds: 6));
            req.headers.set(
              'User-Agent',
              'Mozilla/5.0 (Linux; Android 14) Chrome/124.0.0.0',
            );
            req.headers.set('Cache-Control', 'no-cache');
            final resp =
                await req.close().timeout(const Duration(seconds: 7));
            if (resp.statusCode != 200) {
              await resp.drain<void>();
              continue;
            }

            final sw = Stopwatch()..start();
            var received = 0;
            var lastUpdateMs = 0;

            await for (final chunk
                in resp.timeout(const Duration(seconds: 25))) {
              if (!mounted) break;
              received += chunk.length;
              final elapsedMs = sw.elapsedMilliseconds;
              if (elapsedMs - lastUpdateMs >= 140 ||
                  received >= totalTargetBytes) {
                lastUpdateMs = elapsedMs;
                final secs = (elapsedMs / 1000.0).clamp(0.1, 60.0);
                final mbps = (received * 8.0) / (secs * 1000000.0);
                setState(() {
                  _downloadedBytes = received;
                  _speedMbps = mbps;
                  if (mbps > _peakMbps) _peakMbps = mbps;
                  _speedProgress =
                      (received / totalTargetBytes).clamp(0.0, 1.0);
                  _speedStatus =
                      '$mirrorName: ${(received / (1024 * 1024)).toStringAsFixed(1)} МБ за ${secs.toStringAsFixed(1)} с';
                });
              }
              if (received >= totalTargetBytes) break;
            }
            sw.stop();

            if (received < 256 * 1024) {
              // Слишком мало данных (например, обрыв на 16 КБ) — пробуем следующее зеркало
              continue;
            }

            final totalSecs = (sw.elapsedMilliseconds / 1000.0).clamp(0.1, 60.0);
            final avgMbps = (received * 8.0) / (totalSecs * 1000000.0);
            if (mounted) {
              setState(() {
                _speedMbps = avgMbps;
                if (avgMbps > _peakMbps) _peakMbps = avgMbps;
                _speedProgress = 1.0;
                _speedStatus =
                    'Готово ($mirrorName): средняя ${avgMbps.toStringAsFixed(1)} Мбит/с (${(avgMbps / 8).toStringAsFixed(2)} МБ/с), пик ${_peakMbps.toStringAsFixed(1)} Мбит/с';
              });
            }
            succeeded = true;
            break outer;
          } catch (e) {
            lastErr = e;
          } finally {
            client.close(force: true);
          }
        }
      }

      if (!succeeded && mounted) {
        setState(() {
          _speedStatus =
              'Не удалось выполнить замер скорости: ${lastErr ?? "узлы недоступны"}';
        });
      }
    } finally {
      if (mounted) {
        setState(() => _runningSpeedtest = false);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final controller = AppScope.of(context);
    final tokens = context.tokens;
    final isConnected = controller.tunnel.status.isActive;

    return Scaffold(
      backgroundColor: tokens.surface,
      appBar: AppBar(
        title: const Text('Диагностика и спидтест'),
        actions: [
          IconButton(
            tooltip: 'Обновить всё',
            onPressed: (_checkingIp || _checkingMatrix) ? null : _runFullDiagnostics,
            icon: const Icon(Icons.refresh_rounded),
          ),
        ],
      ),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(Space.lg, Space.sm, Space.lg, Space.xxl),
        children: [
          SectionLabel(
            isConnected ? 'Выходной узел (Туннель активен)' : 'Текущая сеть (Без туннеля)',
          ),
          HairlineCard(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Container(
                      padding: const EdgeInsets.all(10),
                      decoration: BoxDecoration(
                        color: (isConnected ? tokens.success : tokens.accent)
                            .withValues(alpha: 0.14),
                        borderRadius: BorderRadius.circular(12),
                      ),
                      child: Icon(
                        isConnected ? Icons.shield_rounded : Icons.public_rounded,
                        color: isConnected ? tokens.success : tokens.accent,
                      ),
                    ),
                    const SizedBox(width: Space.md),
                    Expanded(
                      child: _checkingIp
                          ? const Text('Определение внешнего IP и геолокации...')
                          : Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  _ipInfo?.ip.isNotEmpty == true
                                      ? (controller.privacyMode
                                          ? PrivacyMask.maskIp(_ipInfo!.ip)
                                          : _ipInfo!.ip)
                                      : 'IP не определён',
                                  style: Theme.of(context).textTheme.titleMedium?.copyWith(
                                        fontWeight: FontWeight.w600,
                                        fontFamily: 'monospace',
                                        fontFeatures: const [FontFeature.tabularFigures()],
                                      ),
                                ),
                                const SizedBox(height: 2),
                                Text(
                                  _ipInfo != null
                                      ? (controller.privacyMode
                                          ? 'Скрыто (Режим приватности)'
                                          : [
                                              if (_ipInfo!.countryCode.isNotEmpty)
                                                '[${_ipInfo!.countryCode}]',
                                              if (_ipInfo!.country.isNotEmpty) _ipInfo!.country,
                                              if (_ipInfo!.city.isNotEmpty) _ipInfo!.city,
                                            ].join(' · '))
                                      : 'Нажмите обновить для повторной проверки',
                                  style: Theme.of(context).textTheme.bodySmall,
                                ),
                              ],
                            ),
                    ),
                  ],
                ),
                if (!controller.privacyMode &&
                    _ipInfo != null &&
                    (_ipInfo!.isp.isNotEmpty || _ipInfo!.asn.isNotEmpty)) ...[
                  const SizedBox(height: Space.md),
                  const Hairline(),
                  const SizedBox(height: Space.sm),
                  Row(
                    children: [
                      Icon(Icons.dns_outlined, size: 16, color: tokens.faint),
                      const SizedBox(width: 6),
                      Expanded(
                        child: Text(
                          '${_ipInfo!.isp} ${_ipInfo!.asn.isNotEmpty ? "(${_ipInfo!.asn})" : ""}',
                          style: Theme.of(context).textTheme.bodySmall,
                        ),
                      ),
                    ],
                  ),
                ],
                if (_traceColo.isNotEmpty || _traceTls.isNotEmpty) ...[
                  const SizedBox(height: Space.sm),
                  Wrap(
                    spacing: 8,
                    runSpacing: 6,
                    children: [
                      if (_traceColo.isNotEmpty)
                        Pill(label: 'CF: $_traceColo', color: tokens.accent),
                      if (_traceTls.isNotEmpty)
                        Pill(label: _traceTls, color: tokens.success),
                      if (_traceHttp.isNotEmpty)
                        Pill(label: _traceHttp, color: tokens.muted),
                    ],
                  ),
                ],
              ],
            ),
          ),
          const SizedBox(height: Space.xl),
          SectionLabel(
            AppLocale.tr(
              'Инспектор и подбор стратегий',
              'Path Inspector & Strategy Picker',
            ),
          ),
          HairlineCard(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    Icon(Icons.radar_rounded, size: 20, color: tokens.accent),
                    const SizedBox(width: Space.sm),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            AppLocale.tr(
                              'Диагностика маршрута и автоподбор Desync',
                              'Path audit and Desync strategy picker',
                            ),
                            style: Theme.of(context).textTheme.titleSmall?.copyWith(
                                  fontWeight: FontWeight.w600,
                                ),
                          ),
                          const SizedBox(height: 2),
                          Text(
                            controller.runningStrategyInspector
                                ? controller.strategyInspectorProgress.message
                                : AppLocale.tr(
                                    'Проверка DNS, TLS/SNI, порога 16 КиБ, QUIC, рейтинг 9 протоколов и подбор стратегий.',
                                    'DNS, TLS/SNI, 16 KiB limit and QUIC audit, 9-protocol ranking, and Desync sweep.',
                                  ),
                            style: Theme.of(context).textTheme.bodySmall,
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: Space.md),
                FilledButton.tonalIcon(
                  onPressed: () => Navigator.of(context).push(
                    MaterialPageRoute<void>(
                      builder: (_) => const StrategyInspectorScreen(),
                    ),
                  ),
                  icon: const Icon(Icons.open_in_new_rounded, size: 16),
                  label: Text(
                    AppLocale.tr(
                      'Открыть инспектор и подборщик',
                      'Open Inspector & Picker',
                    ),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: Space.xl),
          const SectionLabel('Тест скорости (Speedtest)'),
          HairlineCard(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  crossAxisAlignment: CrossAxisAlignment.end,
                  children: [
                    Text(
                      _speedMbps.toStringAsFixed(1),
                      style: Theme.of(context).textTheme.headlineLarge?.copyWith(
                            fontWeight: FontWeight.w600,
                            letterSpacing: -0.5,
                            color: tokens.ink,
                            fontFeatures: const [FontFeature.tabularFigures()],
                          ),
                    ),
                    const SizedBox(width: 6),
                    Padding(
                      padding: const EdgeInsets.only(bottom: 6),
                      child: Text(
                        'Мбит/с  (${(_speedMbps / 8).toStringAsFixed(2)} МБ/с)',
                        style: Theme.of(context).textTheme.bodySmall?.copyWith(
                              fontFeatures: const [FontFeature.tabularFigures()],
                            ),
                      ),
                    ),
                    const Spacer(),
                    if (_peakMbps > 0)
                      Padding(
                        padding: const EdgeInsets.only(bottom: 6),
                        child: Text(
                          'Пик: ${_peakMbps.toStringAsFixed(1)} Мбит/с',
                          style: TextStyle(
                            color: tokens.accent,
                            fontSize: 12,
                            fontFeatures: const [FontFeature.tabularFigures()],
                          ),
                        ),
                      ),
                  ],
                ),
                const SizedBox(height: Space.sm),
                ClipRRect(
                  borderRadius: BorderRadius.circular(6),
                  child: LinearProgressIndicator(
                    value: _runningSpeedtest
                        ? _speedProgress
                        : (_downloadedBytes > 0 ? 1.0 : 0.0),
                    minHeight: 8,
                    backgroundColor: tokens.line,
                    valueColor: AlwaysStoppedAnimation<Color>(tokens.accent),
                  ),
                ),
                const SizedBox(height: Space.sm),
                Text(
                  _speedStatus,
                  style: Theme.of(context).textTheme.bodySmall,
                ),
                const SizedBox(height: Space.md),
                SizedBox(
                  width: double.infinity,
                  child: FilledButton.icon(
                    onPressed: _runningSpeedtest ? null : _runSpeedtest,
                    icon: _runningSpeedtest
                        ? const SizedBox(
                            width: 16,
                            height: 16,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : const Icon(Icons.speed_rounded),
                    label: Text(
                      _runningSpeedtest
                          ? 'Идёт замер скорости...'
                          : 'Запустить спидтест (10 МБ)',
                    ),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: Space.xl),
          const SectionLabel('Автоподбор MTU (MtuAutoScan)'),
          HairlineCard(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Icon(Icons.tune_rounded, size: 20, color: tokens.accent),
                    const SizedBox(width: Space.sm),
                    Expanded(
                      child: Text(
                        'Текущий MTU: ${controller.settings.mtu} байт',
                        style: Theme.of(context).textTheme.titleSmall?.copyWith(
                              fontWeight: FontWeight.w600,
                            ),
                      ),
                    ),
                    Pill(
                      label: '${controller.settings.mtu} B',
                      color: tokens.accent,
                    ),
                  ],
                ),
                const SizedBox(height: Space.xs),
                Text(
                  controller.mtuScanStatus.isNotEmpty
                      ? controller.mtuScanStatus
                      : 'Автоматический поиск оптимального размера пакета (1280–1460 байт) без фрагментации',
                  style: Theme.of(context).textTheme.bodySmall,
                ),
                const SizedBox(height: Space.md),
                SizedBox(
                  width: double.infinity,
                  child: FilledButton.tonalIcon(
                    onPressed: controller.scanningMtu
                        ? null
                        : () => controller.scanOptimalMtu(),
                    icon: controller.scanningMtu
                        ? const SizedBox(
                            width: 16,
                            height: 16,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : const Icon(Icons.radar_rounded, size: 18),
                    label: Text(
                      controller.scanningMtu
                          ? 'Сканирование MTU...'
                          : 'Подобрать оптимальный MTU',
                    ),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: Space.xl),
          const SectionLabel('Матрица доступности сервисов и узлов'),
          HairlineCard(
            padding: const EdgeInsets.symmetric(vertical: 4),
            child: Column(
              children: [
                for (var i = 0; i < _targets.length; i++) ...[
                  if (i > 0) const Hairline(),
                  _buildProbeRow(context, _targets[i], tokens),
                ],
              ],
            ),
          ),
          const SizedBox(height: Space.xl),
          SectionLabel(AppLocale.tr('Проверка маршрута (Route Explain)', 'Route Explain')),
          HairlineCard(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    Expanded(
                      child: TextField(
                        controller: _routeHostCtrl,
                        decoration: const InputDecoration(
                          hintText: 'example.com',
                          isDense: true,
                        ),
                      ),
                    ),
                    const SizedBox(width: Space.sm),
                    FilledButton.tonal(
                      onPressed: (!isConnected || _checkingRoute)
                          ? null
                          : () async {
                              setState(() => _checkingRoute = true);
                              final res = await controller.routeExplain(_routeHostCtrl.text);
                              if (!mounted) return;
                              setState(() {
                                _routeExplain = res;
                                _checkingRoute = false;
                              });
                            },
                      child: Text(_checkingRoute ? '...' : 'Проверить'),
                    ),
                  ],
                ),
                if (_routeExplain != null) ...[
                  const SizedBox(height: Space.sm),
                  Text(
                    const JsonEncoder.withIndent('  ').convert(
                      controller.privacyMode
                          ? PrivacyMask.redactJsonValue(_routeExplain)
                          : _routeExplain,
                    ),
                    style: TextStyle(
                      fontSize: 11.5,
                      fontFamily: 'monospace',
                      color: tokens.muted,
                    ),
                  ),
                ],
              ],
            ),
          ),
          const SizedBox(height: Space.xl),
          SectionLabel(AppLocale.tr('Аудит утечек и журнал ядра', 'Leak Audit & Flight Log')),
          HairlineCard(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Wrap(
                  spacing: Space.sm,
                  runSpacing: Space.sm,
                  children: [
                    FilledButton.tonalIcon(
                      onPressed: (!isConnected || _checkingLeak)
                          ? null
                          : () async {
                              setState(() => _checkingLeak = true);
                              final res = await controller.runLeakAudit();
                              if (!mounted) return;
                              setState(() {
                                _leakAudit = res;
                                _checkingLeak = false;
                              });
                            },
                      icon: const Icon(Icons.verified_user_outlined, size: 16),
                      label: Text(_checkingLeak ? 'Проверка...' : 'Leak Audit'),
                    ),
                    FilledButton.tonalIcon(
                      onPressed: (!isConnected || _loadingFlight)
                          ? null
                          : () async {
                              setState(() => _loadingFlight = true);
                              final res = await controller.fetchFlightLog();
                              if (!mounted) return;
                              setState(() {
                                _flightLog = res;
                                _loadingFlight = false;
                              });
                            },
                      icon: const Icon(Icons.flight_takeoff_outlined, size: 16),
                      label: Text(_loadingFlight ? 'Загрузка...' : 'Flight Log'),
                    ),
                    if (_flightLog != null)
                      OutlinedButton(
                        onPressed: !isConnected
                            ? null
                            : () async {
                                await controller.clearFlightLog();
                                if (!mounted) return;
                                setState(() => _flightLog = null);
                              },
                        child: const Text('Очистить Flight'),
                      ),
                    OutlinedButton.icon(
                      onPressed: () async {
                        final flightItems = _flightLog?['items'] is List
                            ? _flightLog!['items'] as List
                            : (_flightLog?['entries'] is List
                                ? _flightLog!['entries'] as List
                                : null);
                        final crashReport = await controller.loadCrashReport();
                        final bundle = controller.buildSupportBundle(
                          leakAudit: _leakAudit,
                          flightEntries: flightItems,
                          crashReport: crashReport,
                        );
                        await Clipboard.setData(ClipboardData(text: bundle));
                        await controller.shareText(
                          bundle,
                          subject: 'Tachyon Support Bundle',
                        );
                        if (context.mounted) {
                          ScaffoldMessenger.maybeOf(context)?.showSnackBar(
                            const SnackBar(
                              content: Text('Обезличенный Support Bundle скопирован'),
                            ),
                          );
                        }
                      },
                      icon: const Icon(Icons.medical_information_outlined, size: 16),
                      label: const Text('Support Bundle'),
                    ),
                  ],
                ),
                if (_leakAudit != null) ...[
                  const SizedBox(height: Space.sm),
                  Text(
                    const JsonEncoder.withIndent('  ').convert(
                      controller.privacyMode
                          ? PrivacyMask.redactJsonValue(_leakAudit)
                          : _leakAudit,
                    ),
                    style: TextStyle(
                      fontSize: 11,
                      fontFamily: 'monospace',
                      color: tokens.muted,
                    ),
                  ),
                ],
                if (_flightLog != null) ...[
                  const SizedBox(height: Space.sm),
                  Text(
                    const JsonEncoder.withIndent('  ').convert(
                      controller.privacyMode
                          ? PrivacyMask.redactJsonValue(_flightLog)
                          : _flightLog,
                    ),
                    style: TextStyle(
                      fontSize: 11,
                      fontFamily: 'monospace',
                      color: tokens.muted,
                    ),
                  ),
                ],
              ],
            ),
          ),
          const SizedBox(height: Space.xl),
          const SectionLabel('Tailscale Mesh и Ping узлов'),
          HairlineCard(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(
                  'Проверка задержки до узлов Tailscale (`GET /tailscale/{name}/ping`) и режима канала (прямой UDP или DERP relay).',
                  style: Theme.of(context).textTheme.bodySmall,
                ),
                const SizedBox(height: Space.sm),
                OutlinedButton.icon(
                  onPressed: (!isConnected || _loadingTailscale)
                      ? null
                      : () async {
                          setState(() => _loadingTailscale = true);
                          final eps = await controller.fetchTailscaleStatus();
                          if (!mounted) return;
                          setState(() {
                            _tailscaleEndpoints = eps;
                            _loadingTailscale = false;
                          });
                        },
                  icon: const Icon(Icons.hub_outlined, size: 16),
                  label: Text(
                    _loadingTailscale
                        ? 'Запрос узлов...'
                        : 'Обновить узлы Tailscale',
                  ),
                ),
                if (_tailscaleEndpoints.isEmpty)
                  Padding(
                    padding: const EdgeInsets.only(top: Space.sm),
                    child: Text(
                      isConnected
                          ? 'Нажмите «Обновить узлы Tailscale», чтобы получить список пиров.'
                          : 'Подключите туннель с профилем Tailscale для опроса пиров.',
                      style: TextStyle(fontSize: 12, color: tokens.muted),
                    ),
                  )
                else
                  for (final ep in _tailscaleEndpoints) ...[
                    const SizedBox(height: Space.sm),
                    Text(
                      '${ep.tag} · ${ep.state.isEmpty ? "ready" : ep.state}'
                      '${ep.selfIps.isNotEmpty ? " (${ep.selfIps.first})" : ""}',
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                        color: tokens.ink,
                      ),
                    ),
                    const SizedBox(height: Space.xs),
                    for (final peer in ep.peers)
                      Builder(
                        builder: (context) {
                          final ip = peer.primaryIp;
                          final key = '${ep.tag}|$ip';
                          final pingRes = _tailscalePings[key];
                          final pinging = _pingingTailscalePeers.contains(key);
                          return ListTile(
                            dense: true,
                            contentPadding: EdgeInsets.zero,
                            leading: Icon(
                              peer.online ? Icons.circle : Icons.circle_outlined,
                              size: 12,
                              color: peer.online ? tokens.success : tokens.muted,
                            ),
                            title: Text(
                              peer.displayName,
                              style: const TextStyle(fontSize: 13),
                            ),
                            subtitle: Text(
                              [
                                if (ip.isNotEmpty) ip,
                                if (pingRes != null)
                                  '${pingRes.latencyMs.toStringAsFixed(1)} мс · '
                                      '${pingRes.isDirect ? "Прямой UDP" : (pingRes.isDerp ? (pingRes.relay.isNotEmpty ? "DERP (${pingRes.relay})" : "DERP relay") : "Определяется")}'
                                else
                                  peer.active ? 'Прямой UDP' : 'DERP / ожидание',
                              ].join(' · '),
                              style: TextStyle(
                                fontSize: 11.5,
                                color: pingRes != null && pingRes.isDirect
                                    ? tokens.success
                                    : tokens.muted,
                              ),
                            ),
                            trailing: ip.isEmpty
                                ? null
                                : OutlinedButton(
                                    onPressed: (!isConnected || pinging)
                                        ? null
                                        : () async {
                                            setState(() => _pingingTailscalePeers.add(key));
                                            final res = await controller.pingTailscalePeer(
                                              ep.tag,
                                              ip,
                                              peerActive: peer.active,
                                            );
                                            if (!mounted) return;
                                            setState(() {
                                              _pingingTailscalePeers.remove(key);
                                              if (res != null) {
                                                _tailscalePings[key] = res;
                                              }
                                            });
                                          },
                                    child: Text(
                                      pinging ? '...' : 'Ping',
                                      style: const TextStyle(fontSize: 11.5),
                                    ),
                                  ),
                          );
                        },
                      ),
                  ],
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildProbeRow(
    BuildContext context,
    _ProbeTarget target,
    TachyonTokens tokens,
  ) {
    final res = _probes[target.id];
    final loading = _checkingMatrix && res == null;
    final ok = res != null && res.ms >= 0;

    final Color badgeColor;
    final String badgeText;
    if (loading) {
      badgeColor = tokens.faint;
      badgeText = '...';
    } else if (ok) {
      badgeColor = res.ms < 350 ? tokens.success : tokens.warning;
      badgeText = '${res.ms} мс';
    } else {
      badgeColor = tokens.danger;
      badgeText = 'Блок / Таймаут';
    }

    return ListTile(
      dense: true,
      onTap: () {},
      leading: Icon(
        target.icon,
        color: ok ? tokens.accent : tokens.muted,
      ),
      title: Text(
        target.title,
        style: Theme.of(context).textTheme.bodyLarge,
      ),
      subtitle: Text(
        target.subtitle,
        style: Theme.of(context).textTheme.bodySmall,
      ),
      trailing: Pill(
        label: badgeText,
        color: badgeColor,
      ),
    );
  }
}

class _IpInfo {
  const _IpInfo({
    required this.ip,
    required this.country,
    required this.countryCode,
    required this.city,
    required this.isp,
    required this.asn,
  });

  final String ip;
  final String country;
  final String countryCode;
  final String city;
  final String isp;
  final String asn;
}

class _ProbeTarget {
  const _ProbeTarget({
    required this.id,
    required this.title,
    required this.subtitle,
    required this.url,
    required this.icon,
  });

  final String id;
  final String title;
  final String subtitle;
  final String url;
  final IconData icon;
}

class _ProbeResult {
  const _ProbeResult({required this.ms, required this.statusCode});

  final int ms;
  final int statusCode;
}
