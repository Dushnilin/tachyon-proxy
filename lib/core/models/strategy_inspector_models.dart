/// Режим работы объединённого инспектора пути и подборщика стратегий.
enum InspectorRunMode {
  inspectOnly('inspect_only'),
  smart('smart'),
  deep('deep');

  const InspectorRunMode(this.wire);

  final String wire;

  static InspectorRunMode fromWire(String? raw) => switch (raw) {
        'inspect_only' => InspectorRunMode.inspectOnly,
        'deep' => InspectorRunMode.deep,
        _ => InspectorRunMode.smart,
      };
}

/// Источник маршрута активных проб.
enum ProbePathSource {
  directWan('direct_wan'),
  coreNative('core_native'),
  viaTunnel('via_tunnel');

  const ProbePathSource(this.wire);

  final String wire;

  static ProbePathSource fromWire(String? raw) => switch (raw) {
        'core_native' => ProbePathSource.coreNative,
        'via_tunnel' => ProbePathSource.viaTunnel,
        _ => ProbePathSource.directWan,
      };
}

/// Режим движка подбора стратегий.
enum InspectorEngineMode {
  nativeApi('native_api'),
  compatRestart('compat_restart'),
  dartOnly('dart_only');

  const InspectorEngineMode(this.wire);

  final String wire;

  static InspectorEngineMode fromWire(String? raw) => switch (raw) {
        'native_api' => InspectorEngineMode.nativeApi,
        'compat_restart' => InspectorEngineMode.compatRestart,
        _ => InspectorEngineMode.dartOnly,
      };
}

/// Итоговый вердикт применимости локальной пакетной десинхронизации.
enum DesyncVerdict {
  notNeeded('not_needed'),
  confirmed('confirmed_100'),
  partial('partial'),
  impossibleUseTunnel('impossible_use_tunnel'),
  unconfirmedNeedRoot('unconfirmed_need_root');

  const DesyncVerdict(this.wire);

  final String wire;

  static DesyncVerdict fromWire(String? raw) => switch (raw) {
        'confirmed_100' => DesyncVerdict.confirmed,
        'partial' => DesyncVerdict.partial,
        'impossible_use_tunnel' => DesyncVerdict.impossibleUseTunnel,
        'unconfirmed_need_root' => DesyncVerdict.unconfirmedNeedRoot,
        _ => DesyncVerdict.notNeeded,
      };
}

/// Статус отдельной проверяемой цели.
enum TargetAuditStatus {
  okPlain('ok_plain'),
  solvedByDesync('solved_by_desync'),
  needsTunnel('needs_tunnel'),
  skippedDns('skipped_dns');

  const TargetAuditStatus(this.wire);

  final String wire;

  static TargetAuditStatus fromWire(String? raw) => switch (raw) {
        'solved_by_desync' => TargetAuditStatus.solvedByDesync,
        'needs_tunnel' => TargetAuditStatus.needsTunnel,
        'skipped_dns' => TargetAuditStatus.skippedDns,
        _ => TargetAuditStatus.okPlain,
      };
}

/// Текущая фаза выполнения инспектора/подборщика.
enum InspectorPhase {
  idle('idle'),
  networkProbes('network_probes'),
  targetAudit('target_audit'),
  strategySweep('strategy_sweep'),
  crossVerify('cross_verify'),
  ttlCalibration('ttl_calibration'),
  done('done'),
  cancelled('cancelled'),
  failed('failed');

  const InspectorPhase(this.wire);

  final String wire;
}

/// Конечная точка проверки доступности и десинхронизации.
class StrategyTargetEndpoint {
  const StrategyTargetEndpoint({
    required this.host,
    this.port = 443,
    this.path = '/',
    this.label = '',
    this.isStreaming = false,
    this.checkQuic = true,
  });

  final String host;
  final int port;
  final String path;
  final String label;
  final bool isStreaming;
  final bool checkQuic;

  String get displayLabel => label.isNotEmpty ? label : host;

  Map<String, dynamic> toJson() => {
        'host': host,
        'port': port,
        'path': path,
        'label': label,
        'isStreaming': isStreaming,
        'checkQuic': checkQuic,
      };

  static StrategyTargetEndpoint fromJson(Map<String, dynamic> json) =>
      StrategyTargetEndpoint(
        host: (json['host'] as String?) ?? '',
        port: (json['port'] as num?)?.toInt() ?? 443,
        path: (json['path'] as String?) ?? '/',
        label: (json['label'] as String?) ?? '',
        isStreaming: json['isStreaming'] == true,
        checkQuic: json['checkQuic'] != false,
      );
}

/// Готовый тематический набор целей проверки.
class StrategySuite {
  const StrategySuite({
    required this.id,
    required this.titleRu,
    required this.titleEn,
    required this.endpoints,
  });

  final String id;
  final String titleRu;
  final String titleEn;
  final List<StrategyTargetEndpoint> endpoints;
}

/// Каталог встроенных наборов целей и нормализация пользовательских целей.
abstract final class StrategySuites {
  static const int maxTargets = 20;

  static const List<StrategySuite> catalog = [
    StrategySuite(
      id: 'youtube_suite',
      titleRu: 'YouTube',
      titleEn: 'YouTube',
      endpoints: [
        StrategyTargetEndpoint(
          host: 'www.youtube.com',
          path: '/generate_204',
          label: 'YouTube Web',
        ),
        StrategyTargetEndpoint(
          host: 'i.ytimg.com',
          path: '/vi/dQw4w9WgXcQ/hqdefault.jpg',
          label: 'YouTube Media',
        ),
        StrategyTargetEndpoint(
          host: 'youtubei.googleapis.com',
          path: '/generate_204',
          label: 'YouTube API',
        ),
        StrategyTargetEndpoint(
          host: 'redirector.googlevideo.com',
          path: '/',
          label: 'YouTube Video CDN',
          isStreaming: true,
        ),
      ],
    ),
    StrategySuite(
      id: 'discord_suite',
      titleRu: 'Discord',
      titleEn: 'Discord',
      endpoints: [
        StrategyTargetEndpoint(
          host: 'discord.com',
          path: '/api/v9/experiments',
          label: 'Discord API',
        ),
        StrategyTargetEndpoint(
          host: 'gateway.discord.gg',
          path: '/',
          label: 'Discord Gateway',
        ),
      ],
    ),
    StrategySuite(
      id: 'telegram_suite',
      titleRu: 'Telegram',
      titleEn: 'Telegram',
      endpoints: [
        StrategyTargetEndpoint(
          host: 'web.telegram.org',
          path: '/',
          label: 'Telegram Web',
        ),
        StrategyTargetEndpoint(
          host: 'api.telegram.org',
          path: '/',
          label: 'Telegram API',
        ),
      ],
    ),
    StrategySuite(
      id: 'chatgpt_suite',
      titleRu: 'ChatGPT / AI',
      titleEn: 'ChatGPT / AI',
      endpoints: [
        StrategyTargetEndpoint(
          host: 'chatgpt.com',
          path: '/',
          label: 'ChatGPT Web',
        ),
        StrategyTargetEndpoint(
          host: 'api.openai.com',
          path: '/v1/models',
          label: 'OpenAI API',
        ),
      ],
    ),
    StrategySuite(
      id: 'twitter_suite',
      titleRu: 'X / Twitter',
      titleEn: 'X / Twitter',
      endpoints: [
        StrategyTargetEndpoint(
          host: 'x.com',
          path: '/',
          label: 'X.com',
        ),
      ],
    ),
    StrategySuite(
      id: 'instagram_suite',
      titleRu: 'Instagram',
      titleEn: 'Instagram',
      endpoints: [
        StrategyTargetEndpoint(
          host: 'www.instagram.com',
          path: '/',
          label: 'Instagram',
        ),
      ],
    ),
    StrategySuite(
      id: 'twitch_suite',
      titleRu: 'Twitch',
      titleEn: 'Twitch',
      endpoints: [
        StrategyTargetEndpoint(
          host: 'www.twitch.tv',
          path: '/',
          label: 'Twitch',
        ),
      ],
    ),
    StrategySuite(
      id: 'rutracker_suite',
      titleRu: 'Rutracker',
      titleEn: 'Rutracker',
      endpoints: [
        StrategyTargetEndpoint(
          host: 'rutracker.org',
          path: '/',
          label: 'Rutracker',
        ),
      ],
    ),
    StrategySuite(
      id: 'gaming_suite',
      titleRu: 'Игры (FACEIT/Steam)',
      titleEn: 'Gaming (FACEIT/Steam)',
      endpoints: [
        StrategyTargetEndpoint(
          host: 'www.faceit.com',
          path: '/',
          label: 'FACEIT',
        ),
        StrategyTargetEndpoint(
          host: 'api.steampowered.com',
          path: '/ISteamWebAPIUtil/GetServerInfo/v1/',
          label: 'Steam Web API',
        ),
      ],
    ),
    StrategySuite(
      id: 'quic_http3',
      titleRu: 'QUIC / HTTP3',
      titleEn: 'QUIC / HTTP3',
      endpoints: [
        StrategyTargetEndpoint(
          host: 'www.youtube.com',
          path: '/generate_204',
          label: 'YouTube QUIC',
        ),
        StrategyTargetEndpoint(
          host: 'one.one.one.one',
          path: '/cdn-cgi/trace',
          label: 'Cloudflare QUIC',
        ),
      ],
    ),
  ];

  static final RegExp _validHostRe = RegExp(r'^[a-zA-Z0-9._:-]+$');

  static StrategySuite? byId(String id) {
    final norm = id.trim().toLowerCase();
    for (final s in catalog) {
      if (s.id == norm) return s;
    }
    return null;
  }

  /// Собирает дедуплицированный список целей из выбранных наборов и строки доменов.
  static List<StrategyTargetEndpoint> resolveTargets(
    Iterable<String> suiteIds,
    String customRaw,
  ) {
    final out = <StrategyTargetEndpoint>[];
    final seen = <String>{};

    void addEndpoint(StrategyTargetEndpoint ep) {
      if (out.length >= maxTargets) return;
      final host = ep.host.trim().toLowerCase();
      if (host.isEmpty) return;
      final key = '$host:${ep.port}';
      if (seen.add(key)) {
        out.add(StrategyTargetEndpoint(
          host: host,
          port: ep.port,
          path: ep.path.isEmpty ? '/' : ep.path,
          label: ep.label.isNotEmpty ? ep.label : host,
          isStreaming: ep.isStreaming,
          checkQuic: ep.checkQuic,
        ));
      }
    }

    for (final id in suiteIds) {
      final suite = byId(id);
      if (suite == null) continue;
      for (final ep in suite.endpoints) {
        addEndpoint(ep);
      }
    }

    if (customRaw.trim().isNotEmpty) {
      for (final token in customRaw.split(RegExp(r'[\s,;]+'))) {
        final parsed = _parseCustomTarget(token);
        if (parsed != null) {
          addEndpoint(parsed);
        }
      }
    }

    if (out.isEmpty) {
      for (final ep in catalog.first.endpoints) {
        addEndpoint(ep);
      }
    }
    return out;
  }

  static StrategyTargetEndpoint? _parseCustomTarget(String raw) {
    var s = raw.trim();
    if (s.isEmpty) return null;
    var path = '/';
    var port = 443;

    if (s.contains('://')) {
      final uri = Uri.tryParse(s);
      if (uri == null || uri.host.trim().isEmpty) return null;
      s = uri.host.trim();
      if (uri.hasPort && uri.port > 0 && uri.port <= 65535) {
        port = uri.port;
      }
      if (uri.path.isNotEmpty) {
        path = uri.hasQuery ? '${uri.path}?${uri.query}' : uri.path;
      }
    } else {
      final slashIdx = s.indexOf('/');
      if (slashIdx >= 0) {
        final p = s.substring(slashIdx);
        path = p.isEmpty ? '/' : p;
        s = s.substring(0, slashIdx);
      }
      if (s.startsWith('[') && s.contains(']')) {
        final closeIdx = s.indexOf(']');
        final inside = s.substring(1, closeIdx);
        final after = s.substring(closeIdx + 1);
        if (after.startsWith(':')) {
          final parsedPort = int.tryParse(after.substring(1));
          if (parsedPort == null || parsedPort < 1 || parsedPort > 65535) {
            return null;
          }
          port = parsedPort;
        }
        s = inside;
      } else if (':'.allMatches(s).length == 1) {
        final parts = s.split(':');
        final parsedPort = int.tryParse(parts[1]);
        if (parsedPort == null || parsedPort < 1 || parsedPort > 65535) {
          return null;
        }
        s = parts[0];
        port = parsedPort;
      }
    }

    s = s.trim().replaceAll(RegExp(r'\.+$'), '').toLowerCase();
    if (s.isEmpty || s.length > 253) return null;
    if (!_validHostRe.hasMatch(s)) return null;
    if (!s.contains('.') && !s.contains(':')) return null;
    if (s.contains('..') || s.startsWith('-') || s.endsWith('-')) return null;

    return StrategyTargetEndpoint(
      host: s,
      port: port,
      path: path,
      label: s,
    );
  }
}

/// Описание встроенного адаптивного рецепта `tachyon-core`.
class CoreRecipeInfo {
  const CoreRecipeInfo({
    required this.id,
    required this.mode,
    required this.fooling,
    this.splitPos = '',
    this.tlsrecFirst = false,
    this.seqovl = 0,
    this.syndata = false,
    this.label = '',
  });

  final int id;
  final String mode;
  final String fooling;
  final String splitPos;
  final bool tlsrecFirst;
  final int seqovl;
  final bool syndata;
  final String label;

  Map<String, dynamic> toJson() => {
        'id': id,
        'mode': mode,
        'fooling': fooling,
        'split_pos': splitPos,
        'tlsrec_first': tlsrecFirst,
        'seqovl': seqovl,
        'syndata': syndata,
        'label': label,
      };

  static CoreRecipeInfo fromJson(Map<String, dynamic> json) => CoreRecipeInfo(
        id: (json['id'] as num?)?.toInt() ?? 0,
        mode: (json['mode'] as String?) ?? '',
        fooling: (json['fooling'] as String?) ?? '',
        splitPos: (json['split_pos'] as String?) ?? '',
        tlsrecFirst: json['tlsrec_first'] == true,
        seqovl: (json['seqovl'] as num?)?.toInt() ?? 0,
        syndata: json['syndata'] == true,
        label: (json['label'] as String?) ?? '',
      );
}

/// Базовый справочник ключевых рецептов `ADAPTIVE_RECIPES` из `tachyon-core 0.7.7`.
const Map<int, CoreRecipeInfo> defaultCoreRecipesCatalog = {
  0: CoreRecipeInfo(
    id: 0,
    mode: 'FakeSplit',
    fooling: 'Md5',
    splitPos: 'MidSld',
    label: 'FakeSplit + MD5 (MidSld)',
  ),
  1: CoreRecipeInfo(
    id: 1,
    mode: 'TlsRec',
    fooling: 'Md5',
    splitPos: 'Sni',
    label: 'TLS Record Split (SNI)',
  ),
  2: CoreRecipeInfo(
    id: 2,
    mode: 'FakeSplit',
    fooling: 'Timestamp',
    splitPos: 'MidSld',
    tlsrecFirst: true,
    label: 'TLSRec + FakeSplit + PAWS Timestamp',
  ),
  3: CoreRecipeInfo(
    id: 3,
    mode: 'FakeDisorder',
    fooling: 'Md5',
    splitPos: 'MidSld',
    label: 'FakeDisorder + MD5',
  ),
  4: CoreRecipeInfo(
    id: 4,
    mode: 'FakeDisorder',
    fooling: 'BadSeq',
    splitPos: 'MidSld',
    tlsrecFirst: true,
    label: 'TLSRec + FakeDisorder + BadSeq',
  ),
  6: CoreRecipeInfo(
    id: 6,
    mode: 'MultiSplit',
    fooling: 'Md5',
    splitPos: 'MidSld',
    tlsrecFirst: true,
    label: 'TLSRec + MultiSplit',
  ),
  7: CoreRecipeInfo(
    id: 7,
    mode: 'FakeSplit',
    fooling: 'AutoTtl',
    splitPos: 'MidSld',
    label: 'FakeSplit + AutoTTL',
  ),
  8: CoreRecipeInfo(
    id: 8,
    mode: 'MultiDisorder',
    fooling: 'Md5',
    splitPos: 'MidSld',
    label: 'MultiDisorder + MD5',
  ),
  10: CoreRecipeInfo(
    id: 10,
    mode: 'MultiDisorder',
    fooling: 'Md5BadAck',
    splitPos: 'MidSld',
    label: '7-pt MultiDisorder + MD5+BadACK',
  ),
  11: CoreRecipeInfo(
    id: 11,
    mode: 'FakeSplit',
    fooling: 'Md5BadAck',
    splitPos: 'MidSld',
    label: 'HostFakeSplit + MD5+BadACK',
  ),
  13: CoreRecipeInfo(
    id: 13,
    mode: 'MultiDisorder',
    fooling: 'BadSeqBadAckBadSum',
    splitPos: 'MidSld',
    label: '7-pt MultiDisorder + Triple',
  ),
  14: CoreRecipeInfo(
    id: 14,
    mode: 'FakeDisorder',
    fooling: 'DataNoAck',
    splitPos: 'SniExtPlus1',
    seqovl: 12,
    label: 'FakeDisorder + DataNoACK',
  ),
  15: CoreRecipeInfo(
    id: 15,
    mode: 'FakeSplit',
    fooling: 'AutoTtl',
    splitPos: 'MidSld',
    label: 'HostFakeSplit + AutoTTL',
  ),
  16: CoreRecipeInfo(
    id: 16,
    mode: 'Oob',
    fooling: 'Md5',
    splitPos: 'MidSld',
    label: 'OOB URG Split (MidSld)',
  ),
  18: CoreRecipeInfo(
    id: 18,
    mode: 'MultiSplit',
    fooling: 'Md5',
    splitPos: 'MidSld',
    seqovl: 210,
    label: 'MultiSplit + seqovl=210',
  ),
  22: CoreRecipeInfo(
    id: 22,
    mode: 'FakeSplit',
    fooling: 'BadSum',
    splitPos: 'HostPlus1',
    tlsrecFirst: true,
    label: 'TLSRec + FakeSplit + BadSum + wsize=64',
  ),
  23: CoreRecipeInfo(
    id: 23,
    mode: 'MultiDisorder',
    fooling: 'AutoTtl',
    splitPos: 'MidSld',
    label: 'MultiDisorder + AutoTTL + wsize=1',
  ),
  24: CoreRecipeInfo(
    id: 24,
    mode: 'FakeDisorder',
    fooling: 'Md5BadAck',
    splitPos: 'MidSld',
    label: 'FakeDisorder + MD5+BadACK + ipfrag',
  ),
  28: CoreRecipeInfo(
    id: 28,
    mode: 'MultiDisorder',
    fooling: 'Md5',
    splitPos: 'MidSld',
    label: 'Pure MultiDisorder (без приманок)',
  ),
  29: CoreRecipeInfo(
    id: 29,
    mode: 'MultiDisorder',
    fooling: 'Md5',
    splitPos: 'MidSld',
    label: '7-pt MultiDisorder + data-phase',
  ),
  30: CoreRecipeInfo(
    id: 30,
    mode: 'MultiSplit',
    fooling: 'Md5',
    splitPos: 'MidSld',
    seqovl: 5,
    label: '7-pt MultiSplit + seqovl=5',
  ),
  31: CoreRecipeInfo(
    id: 31,
    mode: 'MultiDisorder',
    fooling: 'BadSum',
    splitPos: 'MidSld',
    label: '7-pt MultiDisorder + BadSum',
  ),
  33: CoreRecipeInfo(
    id: 33,
    mode: 'MultiDisorder',
    fooling: 'Md5',
    splitPos: 'MidSld',
    label: 'MultiDisorder + wsize=1/scale=6',
  ),
  35: CoreRecipeInfo(
    id: 35,
    mode: 'FakedSplit',
    fooling: 'Md5',
    splitPos: 'MidSld',
    tlsrecFirst: true,
    seqovl: 384,
    label: 'TLSRec + FakedSplit + seqovl=384',
  ),
  36: CoreRecipeInfo(
    id: 36,
    mode: 'FakedDisorder',
    fooling: 'Md5BadAck',
    splitPos: 'MidSld',
    seqovl: 512,
    label: 'FakedDisorder + MD5+BadACK + seqovl=512',
  ),
  37: CoreRecipeInfo(
    id: 37,
    mode: 'FirstByte',
    fooling: 'AutoTtl',
    splitPos: 'Sni',
    label: 'FirstByte 1B (userspace)',
  ),
  39: CoreRecipeInfo(
    id: 39,
    mode: 'FakeSplit',
    fooling: 'PastSeq',
    splitPos: 'Sni',
    label: 'FakeSplit + PastSeq',
  ),
  40: CoreRecipeInfo(
    id: 40,
    mode: 'FakeDisorder',
    fooling: 'Md5BadAck',
    splitPos: 'Sni',
    tlsrecFirst: true,
    seqovl: 64,
    label: 'TLSRec + FakeDisorder + wsize=1 + seqovl=64',
  ),
};

/// Сетевые сигналы независимых транспортных проб (TCP/443, alt port, QUIC, STUN, DNS).
class NetworkProbeSignals {
  const NetworkProbeSignals({
    this.tcp443PrimaryOk = false,
    this.tcp443PrimaryCap16k = false,
    this.tcp443PrimaryKbps = 0,
    this.tcp443SecondaryOk = false,
    this.tcp443SecondaryCap16k = false,
    this.tcpAltPortOk = false,
    this.udp443QuicOk = false,
    this.udpGenericOk = false,
    this.udpWgSigDropped,
    this.dnsClean = true,
    this.auditHad16kCap = false,
    this.auditHadSniFilter = false,
    this.auditHadQuicBlock = false,
    this.auditHadIpBlock = false,
    this.elapsedMs = 0,
    this.pathSource = ProbePathSource.directWan,
  });

  final bool tcp443PrimaryOk;
  final bool tcp443PrimaryCap16k;
  final int tcp443PrimaryKbps;
  final bool tcp443SecondaryOk;
  final bool tcp443SecondaryCap16k;
  final bool tcpAltPortOk;
  final bool udp443QuicOk;
  final bool udpGenericOk;
  final bool? udpWgSigDropped;
  final bool dnsClean;
  final bool auditHad16kCap;
  final bool auditHadSniFilter;
  final bool auditHadQuicBlock;
  final bool auditHadIpBlock;
  final int elapsedMs;
  final ProbePathSource pathSource;

  NetworkProbeSignals copyWith({
    bool? tcp443PrimaryOk,
    bool? tcp443PrimaryCap16k,
    int? tcp443PrimaryKbps,
    bool? tcp443SecondaryOk,
    bool? tcp443SecondaryCap16k,
    bool? tcpAltPortOk,
    bool? udp443QuicOk,
    bool? udpGenericOk,
    bool? udpWgSigDropped,
    bool clearUdpWgSigDropped = false,
    bool? dnsClean,
    bool? auditHad16kCap,
    bool? auditHadSniFilter,
    bool? auditHadQuicBlock,
    bool? auditHadIpBlock,
    int? elapsedMs,
    ProbePathSource? pathSource,
  }) =>
      NetworkProbeSignals(
        tcp443PrimaryOk: tcp443PrimaryOk ?? this.tcp443PrimaryOk,
        tcp443PrimaryCap16k: tcp443PrimaryCap16k ?? this.tcp443PrimaryCap16k,
        tcp443PrimaryKbps: tcp443PrimaryKbps ?? this.tcp443PrimaryKbps,
        tcp443SecondaryOk: tcp443SecondaryOk ?? this.tcp443SecondaryOk,
        tcp443SecondaryCap16k:
            tcp443SecondaryCap16k ?? this.tcp443SecondaryCap16k,
        tcpAltPortOk: tcpAltPortOk ?? this.tcpAltPortOk,
        udp443QuicOk: udp443QuicOk ?? this.udp443QuicOk,
        udpGenericOk: udpGenericOk ?? this.udpGenericOk,
        udpWgSigDropped: clearUdpWgSigDropped
            ? null
            : (udpWgSigDropped ?? this.udpWgSigDropped),
        dnsClean: dnsClean ?? this.dnsClean,
        auditHad16kCap: auditHad16kCap ?? this.auditHad16kCap,
        auditHadSniFilter: auditHadSniFilter ?? this.auditHadSniFilter,
        auditHadQuicBlock: auditHadQuicBlock ?? this.auditHadQuicBlock,
        auditHadIpBlock: auditHadIpBlock ?? this.auditHadIpBlock,
        elapsedMs: elapsedMs ?? this.elapsedMs,
        pathSource: pathSource ?? this.pathSource,
      );

  Map<String, dynamic> toJson() => {
        'tcp443PrimaryOk': tcp443PrimaryOk,
        'tcp443PrimaryCap16k': tcp443PrimaryCap16k,
        'tcp443PrimaryKbps': tcp443PrimaryKbps,
        'tcp443SecondaryOk': tcp443SecondaryOk,
        'tcp443SecondaryCap16k': tcp443SecondaryCap16k,
        'tcpAltPortOk': tcpAltPortOk,
        'udp443QuicOk': udp443QuicOk,
        'udpGenericOk': udpGenericOk,
        if (udpWgSigDropped != null) 'udpWgSigDropped': udpWgSigDropped,
        'dnsClean': dnsClean,
        'auditHad16kCap': auditHad16kCap,
        'auditHadSniFilter': auditHadSniFilter,
        'auditHadQuicBlock': auditHadQuicBlock,
        'auditHadIpBlock': auditHadIpBlock,
        'elapsedMs': elapsedMs,
        'pathSource': pathSource.wire,
      };

  static NetworkProbeSignals fromJson(Map<String, dynamic> json) =>
      NetworkProbeSignals(
        tcp443PrimaryOk: json['tcp443PrimaryOk'] == true,
        tcp443PrimaryCap16k: json['tcp443PrimaryCap16k'] == true,
        tcp443PrimaryKbps: (json['tcp443PrimaryKbps'] as num?)?.toInt() ?? 0,
        tcp443SecondaryOk: json['tcp443SecondaryOk'] == true,
        tcp443SecondaryCap16k: json['tcp443SecondaryCap16k'] == true,
        tcpAltPortOk: json['tcpAltPortOk'] == true,
        udp443QuicOk: json['udp443QuicOk'] == true,
        udpGenericOk: json['udpGenericOk'] == true,
        udpWgSigDropped: json['udpWgSigDropped'] as bool?,
        dnsClean: json['dnsClean'] != false,
        auditHad16kCap: json['auditHad16kCap'] == true,
        auditHadSniFilter: json['auditHadSniFilter'] == true,
        auditHadQuicBlock: json['auditHadQuicBlock'] == true,
        auditHadIpBlock: json['auditHadIpBlock'] == true,
        elapsedMs: (json['elapsedMs'] as num?)?.toInt() ?? 0,
        pathSource: ProbePathSource.fromWire(json['pathSource'] as String?),
      );
}

/// Оценка вероятности стабильной работы туннельного протокола в текущей сети.
class ProtocolRecommendation {
  const ProtocolRecommendation({
    required this.name,
    required this.transport,
    required this.probabilityPct,
    required this.tier,
    required this.reasonRu,
    required this.reasonEn,
    required this.hintRu,
    required this.hintEn,
  });

  final String name;
  final String transport;
  final int probabilityPct;
  final String tier;
  final String reasonRu;
  final String reasonEn;
  final String hintRu;
  final String hintEn;

  Map<String, dynamic> toJson() => {
        'name': name,
        'transport': transport,
        'probabilityPct': probabilityPct,
        'tier': tier,
        'reasonRu': reasonRu,
        'reasonEn': reasonEn,
        'hintRu': hintRu,
        'hintEn': hintEn,
      };

  static ProtocolRecommendation fromJson(Map<String, dynamic> json) =>
      ProtocolRecommendation(
        name: (json['name'] as String?) ?? '',
        transport: (json['transport'] as String?) ?? '',
        probabilityPct: (json['probabilityPct'] as num?)?.toInt() ?? 0,
        tier: (json['tier'] as String?) ?? 'low',
        reasonRu: (json['reasonRu'] as String?) ?? '',
        reasonEn: (json['reasonEn'] as String?) ?? '',
        hintRu: (json['hintRu'] as String?) ?? '',
        hintEn: (json['hintEn'] as String?) ?? '',
      );
}

/// Результат диагностики отдельного домена / IP.
class TargetAuditResult {
  const TargetAuditResult({
    required this.host,
    this.port = 443,
    this.ip,
    this.status = TargetAuditStatus.okPlain,
    this.stage = '',
    this.blockType = 'unknown',
    this.archetype = 'Unknown',
    this.cause = '',
    this.rttMs = 0,
    this.baselineKbps = 0,
    this.solvedKbps = 0,
    this.verified32k = false,
    this.tcpConnectOk = false,
    this.controlSniOk = false,
    this.noSniOk,
    this.quicStatus = 'skipped',
    this.directTls13Status = '',
    this.directTls12Status = '',
    this.dpiHops,
    this.forgedRst = false,
    this.needsFallback = false,
    this.dnsStatus = 'ok',
    this.recommendedRecipeIds = const [],
    this.solvedByRecipeId,
    this.solvedByLabel,
    this.detail,
    this.isStreaming = false,
  });

  final String host;
  final int port;
  final String? ip;
  final TargetAuditStatus status;
  final String stage;
  final String blockType;
  final String archetype;
  final String cause;
  final int rttMs;
  final int baselineKbps;
  final int solvedKbps;
  final bool verified32k;
  final bool tcpConnectOk;
  final bool controlSniOk;
  final bool? noSniOk;
  final String quicStatus;
  final String directTls13Status;
  final String directTls12Status;
  final int? dpiHops;
  final bool forgedRst;
  final bool needsFallback;
  final String dnsStatus;
  final List<int> recommendedRecipeIds;
  final int? solvedByRecipeId;
  final String? solvedByLabel;
  final String? detail;
  final bool isStreaming;

  TargetAuditResult copyWith({
    String? ip,
    TargetAuditStatus? status,
    String? stage,
    String? blockType,
    String? archetype,
    String? cause,
    int? rttMs,
    int? baselineKbps,
    int? solvedKbps,
    bool? verified32k,
    bool? tcpConnectOk,
    bool? controlSniOk,
    bool? noSniOk,
    String? quicStatus,
    String? directTls13Status,
    String? directTls12Status,
    int? dpiHops,
    bool? forgedRst,
    bool? needsFallback,
    String? dnsStatus,
    List<int>? recommendedRecipeIds,
    int? solvedByRecipeId,
    String? solvedByLabel,
    String? detail,
    bool? isStreaming,
  }) =>
      TargetAuditResult(
        host: host,
        port: port,
        ip: ip ?? this.ip,
        status: status ?? this.status,
        stage: stage ?? this.stage,
        blockType: blockType ?? this.blockType,
        archetype: archetype ?? this.archetype,
        cause: cause ?? this.cause,
        rttMs: rttMs ?? this.rttMs,
        baselineKbps: baselineKbps ?? this.baselineKbps,
        solvedKbps: solvedKbps ?? this.solvedKbps,
        verified32k: verified32k ?? this.verified32k,
        tcpConnectOk: tcpConnectOk ?? this.tcpConnectOk,
        controlSniOk: controlSniOk ?? this.controlSniOk,
        noSniOk: noSniOk ?? this.noSniOk,
        quicStatus: quicStatus ?? this.quicStatus,
        directTls13Status: directTls13Status ?? this.directTls13Status,
        directTls12Status: directTls12Status ?? this.directTls12Status,
        dpiHops: dpiHops ?? this.dpiHops,
        forgedRst: forgedRst ?? this.forgedRst,
        needsFallback: needsFallback ?? this.needsFallback,
        dnsStatus: dnsStatus ?? this.dnsStatus,
        recommendedRecipeIds: recommendedRecipeIds ?? this.recommendedRecipeIds,
        solvedByRecipeId: solvedByRecipeId ?? this.solvedByRecipeId,
        solvedByLabel: solvedByLabel ?? this.solvedByLabel,
        detail: detail ?? this.detail,
        isStreaming: isStreaming ?? this.isStreaming,
      );

  Map<String, dynamic> toJson() => {
        'host': host,
        'port': port,
        if (ip != null) 'ip': ip,
        'status': status.wire,
        'stage': stage,
        'blockType': blockType,
        'archetype': archetype,
        'cause': cause,
        'rttMs': rttMs,
        'baselineKbps': baselineKbps,
        'solvedKbps': solvedKbps,
        'verified32k': verified32k,
        'tcpConnectOk': tcpConnectOk,
        'controlSniOk': controlSniOk,
        if (noSniOk != null) 'noSniOk': noSniOk,
        'quicStatus': quicStatus,
        'directTls13Status': directTls13Status,
        'directTls12Status': directTls12Status,
        if (dpiHops != null) 'dpiHops': dpiHops,
        'forgedRst': forgedRst,
        'needsFallback': needsFallback,
        'dnsStatus': dnsStatus,
        'recommendedRecipeIds': recommendedRecipeIds,
        if (solvedByRecipeId != null) 'solvedByRecipeId': solvedByRecipeId,
        if (solvedByLabel != null) 'solvedByLabel': solvedByLabel,
        if (detail != null) 'detail': detail,
        'isStreaming': isStreaming,
      };

  static TargetAuditResult fromJson(Map<String, dynamic> json) =>
      TargetAuditResult(
        host: (json['host'] as String?) ?? '',
        port: (json['port'] as num?)?.toInt() ?? 443,
        ip: json['ip'] as String?,
        status: TargetAuditStatus.fromWire(json['status'] as String?),
        stage: (json['stage'] as String?) ?? '',
        blockType: (json['blockType'] as String?) ?? 'unknown',
        archetype: (json['archetype'] as String?) ?? 'Unknown',
        cause: (json['cause'] as String?) ?? '',
        rttMs: (json['rttMs'] as num?)?.toInt() ?? 0,
        baselineKbps: (json['baselineKbps'] as num?)?.toInt() ?? 0,
        solvedKbps: (json['solvedKbps'] as num?)?.toInt() ?? 0,
        verified32k: json['verified32k'] == true,
        tcpConnectOk: json['tcpConnectOk'] == true,
        controlSniOk: json['controlSniOk'] == true,
        noSniOk: json['noSniOk'] as bool?,
        quicStatus: (json['quicStatus'] as String?) ?? 'skipped',
        directTls13Status: (json['directTls13Status'] as String?) ?? '',
        directTls12Status: (json['directTls12Status'] as String?) ?? '',
        dpiHops: (json['dpiHops'] as num?)?.toInt(),
        forgedRst: json['forgedRst'] == true,
        needsFallback: json['needsFallback'] == true,
        dnsStatus: (json['dnsStatus'] as String?) ?? 'ok',
        recommendedRecipeIds: ((json['recommendedRecipeIds'] as List?) ?? const [])
            .whereType<num>()
            .map((e) => e.toInt())
            .toList(growable: false),
        solvedByRecipeId: (json['solvedByRecipeId'] as num?)?.toInt(),
        solvedByLabel: json['solvedByLabel'] as String?,
        detail: json['detail'] as String?,
        isStreaming: json['isStreaming'] == true,
      );
}

/// Результат проверки одной стратегии десинхронизации на наборе доменов.
class StrategyCandidateResult {
  const StrategyCandidateResult({
    required this.key,
    this.recipeId,
    required this.preset,
    required this.fooling,
    this.tlsrecFirst = false,
    this.splitPos = '',
    required this.label,
    this.rawMode = '',
    this.rawFooling = '',
    this.passedHosts = const [],
    this.failedHosts = const [],
    this.verified32kCount = 0,
    this.verified192kCount = 0,
    this.avgRttMs = 0,
    this.avgGoodputBps = 0,
    this.sampleDetail = '',
  });

  final String key;
  final int? recipeId;
  final String preset;
  final String fooling;
  final bool tlsrecFirst;
  final String splitPos;
  final String label;
  final String rawMode;
  final String rawFooling;
  final List<String> passedHosts;
  final List<String> failedHosts;
  final int verified32kCount;
  final int verified192kCount;
  final int avgRttMs;
  final int avgGoodputBps;
  final String sampleDetail;

  int get testedCount => passedHosts.length + failedHosts.length;
  int get passedCount => passedHosts.length;
  bool get ok => passedHosts.isNotEmpty;

  Map<String, dynamic> toJson() => {
        'key': key,
        if (recipeId != null) 'recipeId': recipeId,
        'preset': preset,
        'fooling': fooling,
        'tlsrecFirst': tlsrecFirst,
        'splitPos': splitPos,
        'label': label,
        'rawMode': rawMode,
        'rawFooling': rawFooling,
        'passedHosts': passedHosts,
        'failedHosts': failedHosts,
        'verified32kCount': verified32kCount,
        'verified192kCount': verified192kCount,
        'avgRttMs': avgRttMs,
        'avgGoodputBps': avgGoodputBps,
        'sampleDetail': sampleDetail,
      };

  static StrategyCandidateResult fromJson(Map<String, dynamic> json) =>
      StrategyCandidateResult(
        key: (json['key'] as String?) ?? '',
        recipeId: (json['recipeId'] as num?)?.toInt(),
        preset: (json['preset'] as String?) ?? 'auto',
        fooling: (json['fooling'] as String?) ?? 'autottl',
        tlsrecFirst: json['tlsrecFirst'] == true,
        splitPos: (json['splitPos'] as String?) ?? '',
        label: (json['label'] as String?) ?? '',
        rawMode: (json['rawMode'] as String?) ?? '',
        rawFooling: (json['rawFooling'] as String?) ?? '',
        passedHosts: ((json['passedHosts'] as List?) ?? const [])
            .map((e) => e.toString())
            .toList(growable: false),
        failedHosts: ((json['failedHosts'] as List?) ?? const [])
            .map((e) => e.toString())
            .toList(growable: false),
        verified32kCount: (json['verified32kCount'] as num?)?.toInt() ?? 0,
        verified192kCount: (json['verified192kCount'] as num?)?.toInt() ?? 0,
        avgRttMs: (json['avgRttMs'] as num?)?.toInt() ?? 0,
        avgGoodputBps: (json['avgGoodputBps'] as num?)?.toInt() ?? 0,
        sampleDetail: (json['sampleDetail'] as String?) ?? '',
      );
}

/// Результат калибровки TTL-границы.
class TtlCalibrationResult {
  const TtlCalibrationResult({
    required this.domain,
    this.resolvedIp = '',
    this.optimalTtl = 0,
    this.minWorkingTtl,
    this.maxWorkingTtl,
    this.summary = '',
  });

  final String domain;
  final String resolvedIp;
  final int optimalTtl;
  final int? minWorkingTtl;
  final int? maxWorkingTtl;
  final String summary;

  Map<String, dynamic> toJson() => {
        'domain': domain,
        'resolvedIp': resolvedIp,
        'optimalTtl': optimalTtl,
        if (minWorkingTtl != null) 'minWorkingTtl': minWorkingTtl,
        if (maxWorkingTtl != null) 'maxWorkingTtl': maxWorkingTtl,
        'summary': summary,
      };

  static TtlCalibrationResult fromJson(Map<String, dynamic> json) =>
      TtlCalibrationResult(
        domain: (json['domain'] as String?) ?? '',
        resolvedIp: (json['resolvedIp'] as String?) ?? '',
        optimalTtl: (json['optimalTtl'] as num?)?.toInt() ?? 0,
        minWorkingTtl: (json['minWorkingTtl'] as num?)?.toInt(),
        maxWorkingTtl: (json['maxWorkingTtl'] as num?)?.toInt(),
        summary: (json['summary'] as String?) ?? '',
      );
}

/// Событие прогресса для UI.
class StrategyInspectorProgress {
  const StrategyInspectorProgress({
    required this.phase,
    required this.step,
    required this.total,
    required this.message,
    required this.fraction,
  });

  const StrategyInspectorProgress.idle()
      : phase = InspectorPhase.idle,
        step = 0,
        total = 0,
        message = '',
        fraction = 0.0;

  final InspectorPhase phase;
  final int step;
  final int total;
  final String message;
  final double fraction;
}

/// Итоговый отчёт инспектора пути и подборщика стратегий.
class StrategyInspectorReport {
  const StrategyInspectorReport({
    required this.id,
    required this.timestampMs,
    this.networkType = '',
    this.coreVersion = '',
    this.runMode = InspectorRunMode.smart,
    this.engineMode = InspectorEngineMode.dartOnly,
    this.pathSource = ProbePathSource.directWan,
    this.rawSocketsLikelyAvailable = false,
    this.coreSupportsDesyncApi = false,
    this.awaitingTunnelForSweep = false,
    this.suites = const [],
    this.customTargets = '',
    this.stream192k = false,
    this.verdict = DesyncVerdict.notNeeded,
    this.totalTargets = 0,
    this.okPlain = 0,
    this.solvedByDesync = 0,
    this.needsTunnel = 0,
    this.skippedDns = 0,
    this.bestStrategy,
    this.secondaryStrategy,
    this.quicAction = 'keep_default',
    this.requiresTunnel = const [],
    this.dnsIssueHosts = const [],
    this.ttlCalibration,
    this.targets = const [],
    this.strategies = const [],
    this.networkSignals,
    this.protocolTop = const [],
    this.notes = const [],
    this.elapsedMs = 0,
  });

  final String id;
  final int timestampMs;
  final String networkType;
  final String coreVersion;
  final InspectorRunMode runMode;
  final InspectorEngineMode engineMode;
  final ProbePathSource pathSource;
  final bool rawSocketsLikelyAvailable;
  final bool coreSupportsDesyncApi;
  final bool awaitingTunnelForSweep;
  final List<String> suites;
  final String customTargets;
  final bool stream192k;
  final DesyncVerdict verdict;
  final int totalTargets;
  final int okPlain;
  final int solvedByDesync;
  final int needsTunnel;
  final int skippedDns;
  final StrategyCandidateResult? bestStrategy;
  final StrategyCandidateResult? secondaryStrategy;
  final String quicAction;
  final List<String> requiresTunnel;
  final List<String> dnsIssueHosts;
  final TtlCalibrationResult? ttlCalibration;
  final List<TargetAuditResult> targets;
  final List<StrategyCandidateResult> strategies;
  final NetworkProbeSignals? networkSignals;
  final List<ProtocolRecommendation> protocolTop;
  final List<String> notes;
  final int elapsedMs;

  Map<String, dynamic> toJson() => {
        'id': id,
        'timestampMs': timestampMs,
        'networkType': networkType,
        'coreVersion': coreVersion,
        'runMode': runMode.wire,
        'engineMode': engineMode.wire,
        'pathSource': pathSource.wire,
        'rawSocketsLikelyAvailable': rawSocketsLikelyAvailable,
        'coreSupportsDesyncApi': coreSupportsDesyncApi,
        'awaitingTunnelForSweep': awaitingTunnelForSweep,
        'suites': suites,
        'customTargets': customTargets,
        'stream192k': stream192k,
        'verdict': verdict.wire,
        'totalTargets': totalTargets,
        'okPlain': okPlain,
        'solvedByDesync': solvedByDesync,
        'needsTunnel': needsTunnel,
        'skippedDns': skippedDns,
        if (bestStrategy != null) 'bestStrategy': bestStrategy!.toJson(),
        if (secondaryStrategy != null)
          'secondaryStrategy': secondaryStrategy!.toJson(),
        'quicAction': quicAction,
        'requiresTunnel': requiresTunnel,
        'dnsIssueHosts': dnsIssueHosts,
        if (ttlCalibration != null) 'ttlCalibration': ttlCalibration!.toJson(),
        'targets': targets.map((t) => t.toJson()).toList(growable: false),
        'strategies': strategies.map((s) => s.toJson()).toList(growable: false),
        if (networkSignals != null) 'networkSignals': networkSignals!.toJson(),
        'protocolTop':
            protocolTop.map((p) => p.toJson()).toList(growable: false),
        'notes': notes,
        'elapsedMs': elapsedMs,
      };

  static StrategyInspectorReport fromJson(Map<String, dynamic> json) =>
      StrategyInspectorReport(
        id: (json['id'] as String?) ?? '',
        timestampMs: (json['timestampMs'] as num?)?.toInt() ?? 0,
        networkType: (json['networkType'] as String?) ?? '',
        coreVersion: (json['coreVersion'] as String?) ?? '',
        runMode: InspectorRunMode.fromWire(json['runMode'] as String?),
        engineMode: InspectorEngineMode.fromWire(json['engineMode'] as String?),
        pathSource: ProbePathSource.fromWire(json['pathSource'] as String?),
        rawSocketsLikelyAvailable: json['rawSocketsLikelyAvailable'] == true,
        coreSupportsDesyncApi: json['coreSupportsDesyncApi'] == true,
        awaitingTunnelForSweep: json['awaitingTunnelForSweep'] == true,
        suites: ((json['suites'] as List?) ?? const [])
            .map((e) => e.toString())
            .toList(growable: false),
        customTargets: (json['customTargets'] as String?) ?? '',
        stream192k: json['stream192k'] == true,
        verdict: DesyncVerdict.fromWire(json['verdict'] as String?),
        totalTargets: (json['totalTargets'] as num?)?.toInt() ?? 0,
        okPlain: (json['okPlain'] as num?)?.toInt() ?? 0,
        solvedByDesync: (json['solvedByDesync'] as num?)?.toInt() ?? 0,
        needsTunnel: (json['needsTunnel'] as num?)?.toInt() ?? 0,
        skippedDns: (json['skippedDns'] as num?)?.toInt() ?? 0,
        bestStrategy: json['bestStrategy'] is Map
            ? StrategyCandidateResult.fromJson(
                Map<String, dynamic>.from(json['bestStrategy'] as Map),
              )
            : null,
        secondaryStrategy: json['secondaryStrategy'] is Map
            ? StrategyCandidateResult.fromJson(
                Map<String, dynamic>.from(json['secondaryStrategy'] as Map),
              )
            : null,
        quicAction: (json['quicAction'] as String?) ?? 'keep_default',
        requiresTunnel: ((json['requiresTunnel'] as List?) ?? const [])
            .map((e) => e.toString())
            .toList(growable: false),
        dnsIssueHosts: ((json['dnsIssueHosts'] as List?) ?? const [])
            .map((e) => e.toString())
            .toList(growable: false),
        ttlCalibration: json['ttlCalibration'] is Map
            ? TtlCalibrationResult.fromJson(
                Map<String, dynamic>.from(json['ttlCalibration'] as Map),
              )
            : null,
        targets: ((json['targets'] as List?) ?? const [])
            .whereType<Map>()
            .map((e) => TargetAuditResult.fromJson(Map<String, dynamic>.from(e)))
            .toList(growable: false),
        strategies: ((json['strategies'] as List?) ?? const [])
            .whereType<Map>()
            .map(
              (e) =>
                  StrategyCandidateResult.fromJson(Map<String, dynamic>.from(e)),
            )
            .toList(growable: false),
        networkSignals: json['networkSignals'] is Map
            ? NetworkProbeSignals.fromJson(
                Map<String, dynamic>.from(json['networkSignals'] as Map),
              )
            : null,
        protocolTop: ((json['protocolTop'] as List?) ?? const [])
            .whereType<Map>()
            .map(
              (e) =>
                  ProtocolRecommendation.fromJson(Map<String, dynamic>.from(e)),
            )
            .toList(growable: false),
        notes: ((json['notes'] as List?) ?? const [])
            .map((e) => e.toString())
            .toList(growable: false),
        elapsedMs: (json['elapsedMs'] as num?)?.toInt() ?? 0,
      );

  /// Компактный отчёт для копирования/передачи (формат в духе `tachyon-inspect`).
  Map<String, dynamic> toCompactExportMap() => {
        'summary': {
          'id': id,
          'timestamp_ms': timestampMs,
          'network_type': networkType,
          'core_version': coreVersion,
          'run_mode': runMode.wire,
          'engine_mode': engineMode.wire,
          'path_source': pathSource.wire,
          'raw_sockets_likely': rawSocketsLikelyAvailable,
          'desync_verdict': verdict.wire,
          'total_targets': totalTargets,
          'ok_plain': okPlain,
          'solved_by_desync': solvedByDesync,
          'needs_tunnel': needsTunnel,
          'skipped_dns': skippedDns,
          'elapsed_ms': elapsedMs,
        },
        'recommendation': {
          'primary_strategy': bestStrategy?.toJson(),
          'secondary_strategy': secondaryStrategy?.toJson(),
          'quic_action': quicAction,
          'requires_tunnel': requiresTunnel,
          'dns_issue_hosts': dnsIssueHosts,
          if (ttlCalibration != null)
            'ttl_calibration': ttlCalibration!.toJson(),
        },
        'targets': targets.map((t) => t.toJson()).toList(growable: false),
        'strategies': strategies.map((s) => s.toJson()).toList(growable: false),
        if (networkSignals != null) 'network_probes': networkSignals!.toJson(),
        if (protocolTop.isNotEmpty)
          'protocol_top':
              protocolTop.map((p) => p.toJson()).toList(growable: false),
        if (notes.isNotEmpty) 'notes': notes,
      };
}

// ---------------------------------------------------------------------------
// Чистые функции маппинга, приоритизации и оценки протоколов
// ---------------------------------------------------------------------------

/// Приводит имя режима из `tachyon-core` к snake_case ключу `DesyncSettings.preset`.
String normalizeCoreDesyncPreset(String raw) {
  final key = raw.trim().toLowerCase().replaceAll(RegExp(r'[\s_-]+'), '');
  return switch (key) {
    'fakesplit' || 'hostfakesplit' => 'fake_split',
    'fakedisorder' => 'fake_disorder',
    'multidisorder' => 'multi_disorder',
    'multisplit' => 'multi_split',
    'split' => 'split',
    'disorder' => 'disorder',
    'tlsrec' => 'tlsrec',
    'fake' => 'fake',
    'oob' => 'oob',
    'disoob' || 'disorderoob' => 'disoob',
    'fakedsplit' => 'faked_split',
    'fakeddisorder' => 'faked_disorder',
    'firstbyte' => 'firstbyte',
    'none' || 'off' || 'disabled' => 'none',
    _ => 'auto',
  };
}

/// Приводит имя fooling из `tachyon-core` к snake_case ключу `DesyncSettings.fooling`.
String normalizeCoreDesyncFooling(String raw) {
  final key = raw.trim().toLowerCase().replaceAll(RegExp(r'[\s_-]+'), '');
  return switch (key) {
    'md5' || 'md5sig' || 'tcpmd5' => 'md5',
    'timestamp' || 'ts' || 'tcpts' => 'timestamp',
    'badseq' || 'seq' => 'badseq',
    'badack' || 'ack' => 'badack',
    'badsum' || 'sum' => 'badsum',
    'autottl' || 'ttl' || 'lowttl' => 'autottl',
    'hopbyhop' || 'ip6hopbyhop' || 'hopbyhop2' => 'hopbyhop',
    'ip6destopt' || 'destopt' || 'destopt2' => 'ip6_destopt',
    'ip6ah' || 'ah' => 'ip6_ah',
    'badseqbadackbadsum' || 'combo' => 'badseq_badack_badsum',
    'md5badack' => 'md5_badack',
    'datanoack' || 'noack' => 'datanoack',
    'finrst' => 'finrst',
    'ip6routing' || 'routing' => 'ip6_routing',
    'pastseq' => 'pastseq',
    'randseq' => 'randseq',
    'tcbteardown' || 'teardown' => 'tcb_teardown',
    _ => 'autottl',
  };
}

/// Извлекает ID рецептов (`0..41`) из массива рекомендаций `diagnose_target_blocking`.
List<int> parseRecommendedRecipeIds(List<dynamic>? raw) {
  if (raw == null || raw.isEmpty) return const [];
  final out = <int>[];
  final seen = <int>{};
  final idRe = RegExp(r'#(\d+)');
  for (final item in raw) {
    int? parsed;
    if (item is num) {
      parsed = item.toInt();
    } else if (item is String) {
      final m = idRe.firstMatch(item);
      if (m != null) {
        parsed = int.tryParse(m.group(1)!);
      } else {
        parsed = int.tryParse(item.trim());
      }
    }
    if (parsed != null && parsed >= 0 && parsed <= 41 && seen.add(parsed)) {
      out.add(parsed);
    }
  }
  return out;
}

/// Определяет, подходит ли цель для локальной десинхронизации.
bool isTargetEligibleForDesync(TargetAuditResult target) {
  if (target.status == TargetAuditStatus.okPlain ||
      target.status == TargetAuditStatus.skippedDns ||
      target.needsFallback) {
    return false;
  }
  const nonDesyncTypes = {
    'ip_block',
    'ip_throttle_16k',
    'dns_mismatch',
    'dns_bogon',
  };
  return !nonDesyncTypes.contains(target.blockType);
}

/// Строит приоритизированную очередь `recipe_id` по результатам диагностики доменов.
List<int> buildPrioritizedRecipeQueue(
  List<TargetAuditResult> targets,
  InspectorRunMode mode, {
  bool includeRawFirst = false,
  int maxRecipeId = 41,
}) {
  if (mode == InspectorRunMode.inspectOnly) return const [];
  const userspacePool = [1, 37, 16, 6];
  const basePool = [
    18,
    0,
    3,
    2,
    4,
    7,
    8,
    10,
    13,
    23,
    28,
    29,
    30,
    33,
    35,
    36,
    40,
    11,
    14,
    15,
    22,
    24,
    31,
    39,
  ];

  // Подсчитываем частоту рекомендованных ядром ID среди проблемных целей.
  final counts = <int, int>{};
  final firstOrder = <int>[];
  for (final t in targets) {
    if (!isTargetEligibleForDesync(t)) continue;
    for (final id in t.recommendedRecipeIds) {
      if (id < 0 || id > maxRecipeId) continue;
      if (!counts.containsKey(id)) {
        firstOrder.add(id);
      }
      counts[id] = (counts[id] ?? 0) + 1;
    }
  }
  firstOrder.sort((a, b) {
    final ca = counts[a] ?? 0;
    final cb = counts[b] ?? 0;
    if (cb != ca) return cb.compareTo(ca);
    return 0;
  });

  final out = <int>[];
  final seen = <int>{};
  void pushAll(Iterable<int> ids) {
    for (final id in ids) {
      if (id >= 0 && id <= maxRecipeId && seen.add(id)) {
        out.add(id);
      }
    }
  }

  if (includeRawFirst) {
    pushAll(firstOrder);
    pushAll(userspacePool);
  } else {
    pushAll(userspacePool);
    pushAll(firstOrder);
  }
  pushAll(basePool);

  final limit = mode == InspectorRunMode.deep ? 24 : 12;
  if (out.length > limit) {
    return out.sublist(0, limit);
  }
  return out;
}

/// Выделяет базовый домен уровня eTLD+1 для группировки в рекомендациях.
String extractEtldPlusOne(String rawHost) {
  final host = rawHost.trim().toLowerCase().replaceAll(RegExp(r'\.+$'), '');
  if (host.isEmpty) return '';
  if (host.contains(':') || RegExp(r'^\d{1,3}(\.\d{1,3}){3}$').hasMatch(host)) {
    return host;
  }
  final parts = host.split('.').where((p) => p.isNotEmpty).toList();
  if (parts.length <= 2) return parts.join('.');
  const twoLabelSuffixes = {
    'co.uk',
    'org.uk',
    'com.ru',
    'net.ru',
    'org.ru',
    'pp.ru',
    'com.ua',
    'com.tr',
    'com.br',
    'com.au',
  };
  final lastTwo = '${parts[parts.length - 2]}.${parts.last}';
  if (parts.length >= 3 && twoLabelSuffixes.contains(lastTwo)) {
    return parts.sublist(parts.length - 3).join('.');
  }
  return lastTwo;
}

/// Проверяет, относится ли IP к служебным, локальным, bogon или FakeIP-диапазонам.
bool isSyntheticOrLocalIp(String rawIp) {
  final ip = rawIp.trim().toLowerCase();
  if (ip.isEmpty) return true;
  if (ip.contains(':')) {
    if (ip == '::' || ip == '::1' || ip.startsWith('0:0:0:0:0:0:0:')) {
      return true;
    }
    final firstHextetStr = ip.split(':').firstWhere(
          (p) => p.isNotEmpty,
          orElse: () => '0',
        );
    final firstHextet = int.tryParse(firstHextetStr, radix: 16);
    if (firstHextet == null) return false;
    // fc00::/7 (ULA / FakeIPv6), fe80::/10 (link-local), ff00::/8 (multicast).
    if ((firstHextet & 0xfe00) == 0xfc00) return true;
    if ((firstHextet & 0xffc0) == 0xfe80) return true;
    if ((firstHextet & 0xff00) == 0xff00) return true;
    return false;
  }

  final octets = ip.split('.');
  if (octets.length != 4) return true;
  final a = int.tryParse(octets[0]);
  final b = int.tryParse(octets[1]);
  final c = int.tryParse(octets[2]);
  final d = int.tryParse(octets[3]);
  if (a == null ||
      b == null ||
      c == null ||
      d == null ||
      a < 0 ||
      a > 255 ||
      b < 0 ||
      b > 255 ||
      c < 0 ||
      c > 255 ||
      d < 0 ||
      d > 255) {
    return true;
  }
  if (a == 0 || a == 10 || a == 127) return true;
  if (a == 100 && b >= 64 && b <= 127) return true; // CGNAT 100.64.0.0/10
  if (a == 169 && b == 254) return true; // Link-local
  if (a == 172 && b >= 16 && b <= 31) return true; // RFC1918
  if (a == 192 && b == 168) return true; // RFC1918
  if (a == 192 && b == 0 && c == 2) return true; // TEST-NET-1
  if (a == 198 && (b == 18 || b == 19)) return true; // Benchmark / FakeIP 198.18/15
  if (a >= 224) return true; // Multicast & reserved
  return false;
}

/// Ранжирует кандидатов по покрытию, глубине проверки (192K/32K), скорости и RTT.
List<StrategyCandidateResult> rankStrategyCandidates(
  List<StrategyCandidateResult> input,
) {
  final copy = List<StrategyCandidateResult>.from(input);
  copy.sort((a, b) {
    final passCmp = b.passedCount.compareTo(a.passedCount);
    if (passCmp != 0) return passCmp;
    final v192Cmp = b.verified192kCount.compareTo(a.verified192kCount);
    if (v192Cmp != 0) return v192Cmp;
    final v32Cmp = b.verified32kCount.compareTo(a.verified32kCount);
    if (v32Cmp != 0) return v32Cmp;
    final bpsCmp = b.avgGoodputBps.compareTo(a.avgGoodputBps);
    if (bpsCmp != 0) return bpsCmp;
    final aRtt = a.avgRttMs > 0 ? a.avgRttMs : 1 << 29;
    final bRtt = b.avgRttMs > 0 ? b.avgRttMs : 1 << 29;
    final rttCmp = aRtt.compareTo(bRtt);
    if (rttCmp != 0) return rttCmp;
    return a.key.compareTo(b.key);
  });
  return copy;
}

/// Выбирает лучшую стратегию и дополнительную (покрывающую оставшиеся домены).
(StrategyCandidateResult?, StrategyCandidateResult?) pickBestAndSecondary(
  List<StrategyCandidateResult> ranked,
) {
  StrategyCandidateResult? best;
  for (final item in ranked) {
    if (item.passedCount > 0) {
      best = item;
      break;
    }
  }
  if (best == null) return (null, null);

  final coveredByBest = best.passedHosts.toSet();
  StrategyCandidateResult? secondary;
  var bestExtra = 0;

  for (final item in ranked) {
    if (item.key == best.key || item.passedCount == 0) continue;
    final extra = item.passedHosts.where((h) => !coveredByBest.contains(h)).length;
    if (extra > bestExtra) {
      bestExtra = extra;
      secondary = item;
    }
  }
  return (best, secondary);
}

/// Вычисляет итоговый вердикт по аналогии с `aggregate_audit_report` в `tachyon-inspect`.
DesyncVerdict computeDesyncVerdict({
  required List<TargetAuditResult> targets,
  required bool rawAvailable,
}) {
  final okPlain =
      targets.where((t) => t.status == TargetAuditStatus.okPlain).length;
  final solved =
      targets.where((t) => t.status == TargetAuditStatus.solvedByDesync).length;
  final needsTunnel =
      targets.where((t) => t.status == TargetAuditStatus.needsTunnel).length;
  final checked = okPlain + solved + needsTunnel;

  if ((checked > 0 && needsTunnel == 0 && solved == 0) ||
      (checked == 0 && targets.isNotEmpty)) {
    return DesyncVerdict.notNeeded;
  }
  if (needsTunnel == 0 && solved > 0) {
    return DesyncVerdict.confirmed;
  }
  if (solved > 0 && needsTunnel > 0) {
    return DesyncVerdict.partial;
  }
  if (needsTunnel > 0 && !rawAvailable) {
    return DesyncVerdict.unconfirmedNeedRoot;
  }
  return DesyncVerdict.impossibleUseTunnel;
}

/// Классифицирует результат прямой TLS-пробы с контрольным SNI.
({
  String blockType,
  String archetype,
  String cause,
  bool needsFallback,
  List<int> recommendedRecipeIds,
}) classifyDirectTlsProbe({
  required bool tcpOk,
  required bool handshakeOk,
  required int rxBytes,
  required bool timedOut,
  required bool resetOrEof,
  required bool tlsAlert,
  required bool? controlSniOk,
  required bool? controlCap16k,
}) {
  if (!tcpOk) {
    return (
      blockType: 'ip_block',
      archetype: 'IpDrop',
      cause: 'TCP-соединение до IP не установлено (фильтрация по IP)',
      needsFallback: true,
      recommendedRecipeIds: const [],
    );
  }
  if (handshakeOk && rxBytes >= 28672) {
    return (
      blockType: 'accessible',
      archetype: 'None',
      cause: 'Доступно напрямую без модификации пакетов',
      needsFallback: false,
      recommendedRecipeIds: const [],
    );
  }
  if (handshakeOk && rxBytes >= 1024 && rxBytes < 28672 && (timedOut || resetOrEof)) {
    if (controlCap16k == true) {
      return (
        blockType: 'ip_throttle_16k',
        archetype: 'IpDrop',
        cause: 'Ограничение потока на ~16 КиБ распространяется и на контрольный SNI',
        needsFallback: true,
        recommendedRecipeIds: const [],
      );
    }
    return (
      blockType: 'sni_cap_16k',
      archetype: 'AdaptiveShaper',
      cause: 'Сброс/зависание после ~16 КиБ при целевом SNI',
      needsFallback: false,
      recommendedRecipeIds: const [40, 36, 35, 1],
    );
  }
  if (controlSniOk == false) {
    return (
      blockType: 'sni_wildcard',
      archetype: 'DisorderL0',
      cause: 'Контрольный SNI на этом же IP также сбрасывается',
      needsFallback: false,
      recommendedRecipeIds: const [3, 1, 2, 37],
    );
  }
  if (tlsAlert) {
    return (
      blockType: 'tls_error',
      archetype: 'DeepReassemblyL2',
      cause: 'Получен TLS Alert на этапе рукопожатия',
      needsFallback: false,
      recommendedRecipeIds: const [1, 36, 37, 6],
    );
  }
  if (timedOut) {
    return (
      blockType: 'sni_silent_drop',
      archetype: 'DisorderL0',
      cause: 'Таймаут ответа после отправки ClientHello с целевым SNI',
      needsFallback: false,
      recommendedRecipeIds: const [1, 3, 2, 37],
    );
  }
  if (resetOrEof) {
    return (
      blockType: 'sni_rst',
      archetype: 'DisorderL0',
      cause: 'Принудительный сброс (RST/EOF) на этапе ClientHello SNI',
      needsFallback: false,
      recommendedRecipeIds: const [1, 3, 37, 16, 6],
    );
  }
  return (
    blockType: 'closed_short',
    archetype: 'PostHsFreeze',
    cause: 'Короткое закрытие потока после рукопожатия',
    needsFallback: false,
    recommendedRecipeIds: const [33, 40, 37, 1],
  );
}

String _tierForPct(int pct) {
  if (pct >= 85) return 'top';
  if (pct >= 65) return 'good';
  if (pct >= 35) return 'fallback';
  return 'low';
}

/// Детерминированный рейтинг 9 протоколов по `NetworkProbeSignals`
/// (логика и коэффициенты соответствуют `tachyon-inspect::proto_probe`).
List<ProtocolRecommendation> scoreProtocols(NetworkProbeSignals sig) {
  final anyTcp443 = sig.tcp443PrimaryOk || sig.tcp443SecondaryOk;
  final bothTcp443 = sig.tcp443PrimaryOk && sig.tcp443SecondaryOk;
  final cap16kSeen = sig.tcp443PrimaryCap16k ||
      sig.tcp443SecondaryCap16k ||
      sig.auditHad16kCap;
  final globalCap16k = sig.tcp443PrimaryCap16k && sig.tcp443SecondaryCap16k;
  final udpDead = !sig.udpGenericOk && !sig.udp443QuicOk;

  final recs = <ProtocolRecommendation>[];

  // 1. VLESS + REALITY + Vision
  var vlessReality = bothTcp443
      ? 95
      : (anyTcp443 ? 89 : (sig.tcpAltPortOk ? 28 : 10));
  if (globalCap16k) {
    vlessReality -= 14;
  } else if (cap16kSeen) {
    vlessReality -= 4;
  }
  if (sig.auditHadIpBlock && anyTcp443) {
    vlessReality -= 2;
  }
  final vlessRealityPct = vlessReality.clamp(5, 98);
  recs.add(ProtocolRecommendation(
    name: 'VLESS + REALITY + Vision',
    transport: 'TCP/443',
    probabilityPct: vlessRealityPct,
    tier: _tierForPct(vlessRealityPct),
    reasonRu: !anyTcp443
        ? 'TCP/443 недоступен в прямой пробе; нужен альтернативный порт или CDN'
        : (globalCap16k
            ? 'TCP/443 проходит TLS 1.3, но глобальный порог ~16 КиБ снижает стабильность длинных потоков'
            : (cap16kSeen
                ? 'TCP/443 чист на нейтральных узлах; используйте Vision и чистый SNI'
                : 'TLS 1.3 на TCP/443 проходит полностью без обрыва на независимых узлах')),
    reasonEn: !anyTcp443
        ? 'TCP/443 unreachable in direct probe; requires alternative entry or CDN'
        : (globalCap16k
            ? 'TCP/443 passes TLS 1.3 handshake, but global 16 KiB flow limit reduces long-stream stability'
            : (cap16kSeen
                ? 'TCP/443 clean on neutral hosts; keep Vision + clean ASN/SNI mask'
                : 'TCP/443 TLS 1.3 passes without truncation on independent hosts')),
    hintRu: 'Порт 443 + flow xtls-rprx-vision + uTLS chrome + близкий SNI',
    hintEn: 'port 443 + flow xtls-rprx-vision + uTLS chrome + nearby SNI',
  ));

  // 2. VLESS + XHTTP (REALITY / CDN)
  var vlessXhttp = bothTcp443
      ? 92
      : (anyTcp443 ? 86 : (sig.tcpAltPortOk ? 26 : 9));
  if (cap16kSeen && anyTcp443) {
    vlessXhttp += 3;
  }
  final vlessXhttpPct = vlessXhttp.clamp(5, 98);
  recs.add(ProtocolRecommendation(
    name: 'VLESS + XHTTP (REALITY / CDN)',
    transport: 'TCP/443 (HTTP/2+3)',
    probabilityPct: vlessXhttpPct,
    tier: _tierForPct(vlessXhttpPct),
    reasonRu: !anyTcp443
        ? 'TCP/443 не прошёл активную пробу'
        : (cap16kSeen
            ? 'Короткие HTTP-транзакции через CDN/XHTTP устойчивы к лимиту 16 КиБ на поток'
            : 'TCP/443 открыт; XHTTP стабильно работает напрямую и за CDN/XMUX'),
    reasonEn: !anyTcp443
        ? 'TCP/443 restricted in active probe'
        : (cap16kSeen
            ? 'Short HTTP request/response bursts via CDN/XHTTP resist 16 KiB per-flow limits'
            : 'TCP/443 open; XHTTP works cleanly both direct and behind CDN/XMUX'),
    hintRu: 'Режим packet-up или stream-one за CDN при лимите 16 КиБ на поток',
    hintEn: 'mode packet-up or stream-one behind CDN if 16 KiB flow cap occurs',
  ));

  // 3. AnyTLS
  var anytls = bothTcp443 ? 89 : (anyTcp443 ? 82 : 10);
  if (globalCap16k) {
    anytls -= 11;
  } else if (cap16kSeen) {
    anytls -= 4;
  }
  final anytlsPct = anytls.clamp(5, 95);
  recs.add(ProtocolRecommendation(
    name: 'AnyTLS',
    transport: 'TCP/443',
    probabilityPct: anytlsPct,
    tier: _tierForPct(anytlsPct),
    reasonRu: anyTcp443
        ? 'Адаптивный паддинг TLS сглаживает профиль длин пакетов на TCP/443'
        : 'Маршрут TCP/443 не прошёл контрольную пробу',
    reasonEn: anyTcp443
        ? 'Adaptive TLS padding mitigates length-based traffic profiles on TCP/443'
        : 'TCP/443 path failed in neutral probe',
    hintRu: 'TCP/443 со своим TLS-сертификатом и пулингом idle-сессий',
    hintEn: 'TCP/443 with custom TLS certificate and idle session pooling',
  ));

  // 4. ShadowTLS v3
  var shadowtls = bothTcp443 ? 86 : (anyTcp443 ? 79 : 9);
  if (globalCap16k) {
    shadowtls -= 12;
  } else if (cap16kSeen) {
    shadowtls -= 5;
  }
  final shadowtlsPct = shadowtls.clamp(5, 93);
  recs.add(ProtocolRecommendation(
    name: 'ShadowTLS v3',
    transport: 'TCP/443',
    probabilityPct: shadowtlsPct,
    tier: _tierForPct(shadowtlsPct),
    reasonRu: anyTcp443
        ? 'Выполняет подлинное рукопожатие TLS 1.3 к открытому домену перед туннелем'
        : 'Рукопожатие TCP/443 завершилось с ошибкой',
    reasonEn: anyTcp443
        ? 'Uses genuine TLS 1.3 handshake to an open domain before switching to tunnel'
        : 'TCP/443 handshake did not complete cleanly',
    hintRu: 'Совмещайте с доступным TLS 1.3 handshake-узлом и строгим v3',
    hintEn: 'pair with a clean TLS 1.3 handshake server and strict v3',
  ));

  // 5. Hysteria2 (Salamander + Port Hopping)
  var hy2 = udpDead
      ? 11
      : ((sig.udp443QuicOk && sig.udpGenericOk)
          ? 91
          : (sig.udpGenericOk ? 81 : 36));
  if (cap16kSeen && sig.udpGenericOk) {
    hy2 += 3;
  }
  final hy2Pct = hy2.clamp(5, 96);
  recs.add(ProtocolRecommendation(
    name: 'Hysteria2 (Salamander + Port Hopping)',
    transport: 'UDP/Multi-Port',
    probabilityPct: hy2Pct,
    tier: _tierForPct(hy2Pct),
    reasonRu: udpDead
        ? 'Таймаут UDP/443 и обычного UDP (STUN/DNS); сеть отбрасывает UDP-трафик'
        : (!sig.udp443QuicOk
            ? 'UDP/443 QUIC ограничен, но общий UDP проходит; Salamander и смена портов работают в обход порта 443'
            : 'Оба канала (QUIC/443 и общий UDP) проходят без потерь'),
    reasonEn: udpDead
        ? 'Both UDP/443 and non-443 UDP (STUN/DNS) timed out; network likely drops UDP'
        : (!sig.udp443QuicOk
            ? 'UDP/443 QUIC is filtered, but general UDP passes; Salamander + hopping avoids port 443'
            : 'Both QUIC/443 and general UDP pass cleanly with full obfuscation support'),
    hintRu: 'Включите обфускацию salamander и диапазон портов (например, 20000-50000)',
    hintEn: 'enable obfuscation: salamander and port hopping (e.g. 20000-50000), avoid bare 443',
  ));

  // 6. AmneziaWG 2.0
  var awg = udpDead
      ? 10
      : (sig.udpWgSigDropped == true
          ? (sig.udpGenericOk ? 76 : 15)
          : ((sig.udp443QuicOk && sig.udpGenericOk)
              ? 87
              : (sig.udpGenericOk ? 80 : 28)));
  if (cap16kSeen && sig.udpGenericOk) {
    awg += 2;
  }
  final awgPct = awg.clamp(5, 94);
  recs.add(ProtocolRecommendation(
    name: 'AmneziaWG 2.0',
    transport: 'UDP/Custom',
    probabilityPct: awgPct,
    tier: _tierForPct(awgPct),
    reasonRu: udpDead
        ? 'Общий UDP (STUN/DNS) недоступен; UDP-транспорт не пройдёт'
        : 'Настраиваемые заголовки, junk-пакеты и S1..S4 скрывают сигнатуру поверх UDP',
    reasonEn: udpDead
        ? 'General UDP (STUN/DNS) failed; UDP-only WireGuard extensions cannot pass'
        : 'Custom magic headers, junk packets and S1..S4 sizes hide protocol signature over UDP',
    hintRu: 'Используйте случайный порт не 51820 с ненулевыми Jc/Jmin/Jmax и S1-S4/H1-H4',
    hintEn: 'use random non-51820 port with nonzero Jc/Jmin/Jmax and S1-S4/H1-H4',
  ));

  // 7. TUIC v5
  var tuic = udpDead
      ? 9
      : ((sig.udp443QuicOk && sig.udpGenericOk)
          ? 84
          : (sig.udpGenericOk ? (sig.auditHadQuicBlock ? 39 : 52) : 20));
  if (sig.udp443QuicOk && cap16kSeen) {
    tuic += 2;
  }
  final tuicPct = tuic.clamp(5, 92);
  recs.add(ProtocolRecommendation(
    name: 'TUIC v5',
    transport: 'UDP/QUIC',
    probabilityPct: tuicPct,
    tier: _tierForPct(tuicPct),
    reasonRu: udpDead
        ? 'UDP-трафик отбрасывается в текущей сети'
        : (!sig.udp443QuicOk
            ? 'Стандартный QUIC Initial на UDP/443 не отвечает; немодифицированный QUIC подвержен потере пакетов'
            : 'QUIC/443 и общий UDP открыты с поддержкой BBR и 0-RTT'),
    reasonEn: udpDead
        ? 'UDP traffic dropped in active probe'
        : (!sig.udp443QuicOk
            ? 'Standard QUIC Initial on UDP/443 timed out; unobfuscated QUIC faces high drop risk'
            : 'QUIC/443 and general UDP both open with zero-RTT BBR support'),
    hintRu: 'Перенесите порт с UDP/443 на высокий UDP-порт, если 443 ограничен',
    hintEn: 'move away from UDP/443 onto high UDP port if QUIC/443 is throttled',
  ));

  // 8. Mieru (TCP/UDP Multi-Port)
  final mieru = (sig.tcpAltPortOk && sig.udpGenericOk)
      ? 77
      : ((sig.tcpAltPortOk && anyTcp443)
          ? 71
          : (anyTcp443 ? 58 : (sig.udpGenericOk ? 52 : 11)));
  final mieruPct = mieru.clamp(5, 88);
  recs.add(ProtocolRecommendation(
    name: 'Mieru (TCP/UDP Multi-Port)',
    transport: 'TCP+UDP Multi-Port',
    probabilityPct: mieruPct,
    tier: _tierForPct(mieruPct),
    reasonRu: sig.tcpAltPortOk
        ? 'Альтернативный TCP-порт доступен; мультипортовое мультиплексирование работает стабильно'
        : 'Альтернативный TCP-порт не ответил; ограничьте транспорт доступным протоколом',
    reasonEn: sig.tcpAltPortOk
        ? 'Non-443 TCP port reachable; encrypted multi-port multiplexing works cleanly'
        : 'Alternative TCP port timed out; restrict Mieru to working transport only',
    hintRu: 'Используйте TCP multi-port режим при нестабильном UDP',
    hintEn: 'use TCP multi-port mode if UDP is unstable or blocked',
  ));

  // 9. WireGuard (Plain)
  final wgPlain = udpDead
      ? 7
      : (sig.udpWgSigDropped == true
          ? 12
          : ((sig.udp443QuicOk &&
                  sig.udpGenericOk &&
                  !sig.auditHadSniFilter &&
                  !sig.auditHadQuicBlock)
              ? 73
              : (sig.udpGenericOk ? 32 : 14)));
  final wgPlainPct = wgPlain.clamp(5, 85);
  recs.add(ProtocolRecommendation(
    name: 'WireGuard (Plain)',
    transport: 'UDP/51820',
    probabilityPct: wgPlainPct,
    tier: _tierForPct(wgPlainPct),
    reasonRu: udpDead
        ? 'UDP-транспорт ограничен в этой сети'
        : (!sig.udp443QuicOk || sig.auditHadSniFilter || sig.auditHadQuicBlock
            ? 'Зафиксирована фильтрация L7-протоколов; открытое рукопожатие WireGuard часто отбрасывается'
            : 'Активной L7-фильтрации UDP в нейтральной пробе не выявлено'),
    reasonEn: udpDead
        ? 'UDP transport limited on this network'
        : (!sig.udp443QuicOk || sig.auditHadSniFilter || sig.auditHadQuicBlock
            ? 'Active L7 protocol filtering detected; unmasked WireGuard handshake is often dropped'
            : 'No active L7 UDP filtering observed in neutral probe'),
    hintRu: 'Предпочитайте AmneziaWG 2.0 или инкапсуляцию внутри TCP/443',
    hintEn: 'prefer AmneziaWG 2.0 or wrap WireGuard inside TCP/443 tunnel',
  ));

  recs.sort((a, b) {
    final pctCmp = b.probabilityPct.compareTo(a.probabilityPct);
    if (pctCmp != 0) return pctCmp;
    return a.name.compareTo(b.name);
  });
  return recs;
}
