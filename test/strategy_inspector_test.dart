import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:tachyon_proxy/core/models/runtime_config.dart';
import 'package:tachyon_proxy/core/models/strategy_inspector_models.dart';
import 'package:tachyon_proxy/core/services/cancellation_token.dart';
import 'package:tachyon_proxy/core/services/settings_store.dart';
import 'package:tachyon_proxy/core/services/strategy_inspector_service.dart';

void main() {
  group('DesyncSettings и RuntimeConfig', () {
    test('условная сериализация новых полей и round-trip JSON', () {
      const def = DesyncSettings();
      final defJson = def.toJson();
      expect(defJson.containsKey('tlsrecFirst'), isFalse);
      expect(defJson.containsKey('fakeTtl'), isFalse);
      expect(defJson.containsKey('quicMode'), isFalse);

      const custom = DesyncSettings(
        enabled: true,
        preset: 'faked_disorder',
        fooling: 'md5_badack',
        tlsrecFirst: true,
        fakeTtl: 7,
        quicMode: 'reject',
      );
      final customJson = custom.toJson();
      expect(customJson['tlsrecFirst'], isTrue);
      expect(customJson['fakeTtl'], 7);
      expect(customJson['quicMode'], 'reject');

      final restored = DesyncSettings.fromJson({
        ...customJson,
        'fakeTtl': 999,
        'quicMode': 'invalid_mode',
      });
      expect(restored.tlsrecFirst, isTrue);
      expect(restored.fakeTtl, 64);
      expect(restored.quicMode, 'auto');

      const stubProfile = Profile(
        id: 'p1',
        name: 'Test Server',
        type: 'vless',
        server: 'example.com',
        port: 443,
        uuid: '11111111-2222-3333-4444-555555555555',
      );
      final cfgDefault = RuntimeConfig(
        profile: stubProfile,
        routingMode: RoutingMode.desync,
        dns: const DnsSettings(),
        ruleSets: const [],
        desync: def,
      );
      final outDefault = ((jsonDecode(cfgDefault.encode()) as Map)['outbounds'] as List)
          .cast<Map<String, dynamic>>()
          .firstWhere((o) => o['tag'] == 'desync');
      expect(outDefault.containsKey('tlsrec_first'), isFalse);
      expect(outDefault.containsKey('fake_ttl'), isFalse);
      expect(outDefault.containsKey('quic_mode'), isFalse);

      final cfgCustom = RuntimeConfig(
        profile: stubProfile,
        routingMode: RoutingMode.desync,
        dns: const DnsSettings(),
        ruleSets: const [],
        desync: custom,
      );
      final outCustom = ((jsonDecode(cfgCustom.encode()) as Map)['outbounds'] as List)
          .cast<Map<String, dynamic>>()
          .firstWhere((o) => o['tag'] == 'desync');
      expect(outCustom['tlsrec_first'], isTrue);
      expect(outCustom['fake_ttl'], 7);
      expect(outCustom['quic_mode'], 'reject');
    });
  });

  group('StrategySuites и нормализация рецептов ядра', () {
    test('resolveTargets дедуплицирует, парсит URL и откатывается к youtube_suite', () {
      final targets = StrategySuites.resolveTargets(
        ['discord_suite', 'unknown_suite'],
        'https://Example.COM/path?x=1, discord.com, bad host!, 1.1.1.1:8443',
      );
      final hosts = targets.map((t) => '${t.host}:${t.port}').toList();
      expect(hosts, containsAll(['discord.com:443', 'gateway.discord.gg:443', 'example.com:443', '1.1.1.1:8443']));
      expect(hosts.where((h) => h == 'discord.com:443').length, 1);
      expect(hosts.any((h) => h.contains('bad')), isFalse);

      final fallback = StrategySuites.resolveTargets(const [], '   ');
      expect(fallback.first.host, 'www.youtube.com');
    });

    test('normalizeCoreDesyncPreset и normalizeCoreDesyncFooling покрывают все варианты ядра', () {
      const expectedPresets = {
        'FakeSplit': 'fake_split',
        'HostFakeSplit': 'fake_split',
        'FakeDisorder': 'fake_disorder',
        'MultiDisorder': 'multi_disorder',
        'MultiSplit': 'multi_split',
        'Split': 'split',
        'Disorder': 'disorder',
        'TlsRec': 'tlsrec',
        'Fake': 'fake',
        'Oob': 'oob',
        'Disoob': 'disoob',
        'FakedSplit': 'faked_split',
        'FakedDisorder': 'faked_disorder',
        'FirstByte': 'firstbyte',
        'None': 'none',
        'UnknownPreset': 'auto',
      };
      for (final entry in expectedPresets.entries) {
        expect(normalizeCoreDesyncPreset(entry.key), entry.value);
      }

      const expectedFoolings = {
        'Md5': 'md5',
        'Timestamp': 'timestamp',
        'BadSeq': 'badseq',
        'BadAck': 'badack',
        'BadSum': 'badsum',
        'AutoTtl': 'autottl',
        'HopByHop': 'hopbyhop',
        'Ip6DestOpt': 'ip6_destopt',
        'Ip6Ah': 'ip6_ah',
        'BadSeqBadAckBadSum': 'badseq_badack_badsum',
        'Md5BadAck': 'md5_badack',
        'DataNoAck': 'datanoack',
        'FinRst': 'finrst',
        'Ip6Routing': 'ip6_routing',
        'PastSeq': 'pastseq',
        'RandSeq': 'randseq',
        'TcbTeardown': 'tcb_teardown',
        'UnknownFooling': 'autottl',
      };
      for (final entry in expectedFoolings.entries) {
        expect(normalizeCoreDesyncFooling(entry.key), entry.value);
      }
    });

    test('parseRecommendedRecipeIds и buildPrioritizedRecipeQueue соблюдают порядок и лимиты', () {
      final ids = parseRecommendedRecipeIds([
        '#36 FakedDisorder/Md5BadAck',
        '#40 FakeDisorder/Md5BadAck',
        '#36 duplicate',
        '#99 out_of_range',
        18,
      ]);
      expect(ids, [36, 40, 18]);

      const targets = [
        TargetAuditResult(
          host: 'a.example',
          status: TargetAuditStatus.needsTunnel,
          blockType: 'sni_rst',
          recommendedRecipeIds: [36, 40],
        ),
        TargetAuditResult(
          host: 'b.example',
          status: TargetAuditStatus.needsTunnel,
          blockType: 'sni_cap_16k',
          recommendedRecipeIds: [40, 35],
        ),
      ];

      final smartQueue = buildPrioritizedRecipeQueue(targets, InspectorRunMode.smart);
      expect(smartQueue, hasLength(12));
      expect(smartQueue.take(4).toList(), [1, 37, 16, 6]);
      expect(smartQueue.indexOf(40), lessThan(smartQueue.indexOf(35)));
      expect(smartQueue.toSet().length, smartQueue.length);

      final deepRawFirst = buildPrioritizedRecipeQueue(
        targets,
        InspectorRunMode.deep,
        includeRawFirst: true,
      );
      expect(deepRawFirst, hasLength(24));
      expect(deepRawFirst.first, 40);
    });

    test('extractEtldPlusOne и isSyntheticOrLocalIp корректно определяют границы', () {
      expect(extractEtldPlusOne('redirector.googlevideo.com.'), 'googlevideo.com');
      expect(extractEtldPlusOne('site.co.uk'), 'site.co.uk');
      expect(extractEtldPlusOne('sub.site.co.uk'), 'site.co.uk');
      expect(extractEtldPlusOne('1.1.1.1'), '1.1.1.1');

      expect(isSyntheticOrLocalIp('198.18.0.12'), isTrue);
      expect(isSyntheticOrLocalIp('127.0.0.1'), isTrue);
      expect(isSyntheticOrLocalIp('10.20.30.40'), isTrue);
      expect(isSyntheticOrLocalIp('192.168.1.1'), isTrue);
      expect(isSyntheticOrLocalIp('fc00::1'), isTrue);
      expect(isSyntheticOrLocalIp('fe80::1'), isTrue);
      expect(isSyntheticOrLocalIp('1.1.1.1'), isFalse);
      expect(isSyntheticOrLocalIp('142.250.74.14'), isFalse);
      expect(isSyntheticOrLocalIp('2606:4700:4700::1111'), isFalse);
    });
  });

  group('DNS-кодек, классификация проб и вердикты', () {
    test('buildDnsAQuery и parseDnsAResponse поддерживают указатель сжатия 0xC0', () {
      final query = StrategyInspectorService.buildDnsAQuery('example.com', 0x4242);
      expect(query.length, greaterThan(12));
      expect(query[0], 0x42);
      expect(query[1], 0x42);

      // Конструируем ответ с указателем 0xC0 0x0C в AN-секции.
      final resp = BytesBuilder();
      resp.add([0x42, 0x42, 0x81, 0x80, 0x00, 0x01, 0x00, 0x01, 0x00, 0x00, 0x00, 0x00]);
      resp.add(query.sublist(12)); // Question section
      resp.add([0xc0, 0x0c]); // Pointer to question name
      resp.add([0x00, 0x01, 0x00, 0x01]); // TYPE A, CLASS IN
      resp.add([0x00, 0x00, 0x00, 0x3c]); // TTL 60
      resp.add([0x00, 0x04, 93, 184, 216, 34]); // RDLENGTH 4 + IP
      final packet = resp.toBytes();

      expect(
        StrategyInspectorService.parseDnsAResponse(packet, 0x4242),
        ['93.184.216.34'],
      );
      expect(StrategyInspectorService.parseDnsAResponse(packet, 0x1111), isEmpty);
      expect(
        StrategyInspectorService.parseDnsAResponse(
          Uint8List.sublistView(packet, 0, 8),
          0x4242,
        ),
        isEmpty,
      );
    });

    test('classifyDirectTlsProbe различает sni_cap_16k и ip_throttle_16k', () {
      final sniCap = classifyDirectTlsProbe(
        tcpOk: true,
        handshakeOk: true,
        rxBytes: 16384,
        timedOut: true,
        resetOrEof: false,
        tlsAlert: false,
        controlSniOk: true,
        controlCap16k: false,
      );
      expect(sniCap.blockType, 'sni_cap_16k');
      expect(sniCap.needsFallback, isFalse);

      final ipThrottle = classifyDirectTlsProbe(
        tcpOk: true,
        handshakeOk: true,
        rxBytes: 16384,
        timedOut: false,
        resetOrEof: true,
        tlsAlert: false,
        controlSniOk: false,
        controlCap16k: true,
      );
      expect(ipThrottle.blockType, 'ip_throttle_16k');
      expect(ipThrottle.needsFallback, isTrue);
    });

    test('pickBestAndSecondary выбирает дополняющую стратегию (set-cover)', () {
      const sBest = StrategyCandidateResult(
        key: 'r:1',
        recipeId: 1,
        preset: 'tlsrec',
        fooling: 'md5',
        label: 'TLSRec',
        passedHosts: ['a.example', 'b.example'],
        failedHosts: ['c.example'],
        verified32kCount: 2,
        avgRttMs: 90,
      );
      const sSameSubset = StrategyCandidateResult(
        key: 'r:2',
        recipeId: 2,
        preset: 'fake_split',
        fooling: 'timestamp',
        label: 'FakeSplit',
        passedHosts: ['a.example', 'b.example'],
        failedHosts: ['c.example'],
        verified32kCount: 2,
        avgRttMs: 120,
      );
      const sCoveringRest = StrategyCandidateResult(
        key: 'r:36',
        recipeId: 36,
        preset: 'faked_disorder',
        fooling: 'md5_badack',
        label: 'FakedDisorder',
        passedHosts: ['c.example'],
        failedHosts: ['a.example', 'b.example'],
        verified32kCount: 1,
        avgRttMs: 150,
      );

      final ranked = rankStrategyCandidates([sCoveringRest, sSameSubset, sBest]);
      expect(ranked.first.key, 'r:1');
      final (best, secondary) = pickBestAndSecondary(ranked);
      expect(best?.key, 'r:1');
      expect(secondary?.key, 'r:36');
    });

    test('computeDesyncVerdict покрывает все 5 исходов', () {
      expect(
        computeDesyncVerdict(
          targets: const [TargetAuditResult(host: 'a', status: TargetAuditStatus.okPlain)],
          rawAvailable: false,
        ),
        DesyncVerdict.notNeeded,
      );
      expect(
        computeDesyncVerdict(
          targets: const [
            TargetAuditResult(host: 'a', status: TargetAuditStatus.okPlain),
            TargetAuditResult(host: 'b', status: TargetAuditStatus.solvedByDesync),
          ],
          rawAvailable: false,
        ),
        DesyncVerdict.confirmed,
      );
      expect(
        computeDesyncVerdict(
          targets: const [
            TargetAuditResult(host: 'a', status: TargetAuditStatus.solvedByDesync),
            TargetAuditResult(host: 'b', status: TargetAuditStatus.needsTunnel),
          ],
          rawAvailable: false,
        ),
        DesyncVerdict.partial,
      );
      expect(
        computeDesyncVerdict(
          targets: const [TargetAuditResult(host: 'a', status: TargetAuditStatus.needsTunnel)],
          rawAvailable: false,
        ),
        DesyncVerdict.unconfirmedNeedRoot,
      );
      expect(
        computeDesyncVerdict(
          targets: const [TargetAuditResult(host: 'a', status: TargetAuditStatus.needsTunnel)],
          rawAvailable: true,
        ),
        DesyncVerdict.impossibleUseTunnel,
      );
    });
  });

  group('scoreProtocols — 5 эталонных сетевых профилей', () {
    int findPct(List<ProtocolRecommendation> recs, String prefix) =>
        recs.firstWhere((r) => r.name.startsWith(prefix)).probabilityPct;

    test('профиль 1: чистая сеть оценивает высоко TCP и UDP протоколы', () {
      final recs = scoreProtocols(const NetworkProbeSignals(
        tcp443PrimaryOk: true,
        tcp443SecondaryOk: true,
        tcpAltPortOk: true,
        udp443QuicOk: true,
        udpGenericOk: true,
        dnsClean: true,
      ));
      expect(recs, hasLength(9));
      expect(findPct(recs, 'VLESS + REALITY'), greaterThanOrEqualTo(90));
      expect(findPct(recs, 'Hysteria2'), greaterThanOrEqualTo(85));
      expect(findPct(recs, 'AmneziaWG 2.0'), greaterThanOrEqualTo(80));
      expect(findPct(recs, 'WireGuard (Plain)'), greaterThanOrEqualTo(70));
    });

    test('профиль 2: фильтр SNI и QUIC поднимает REALITY и Hysteria2, снижает TUIC и WG', () {
      final recs = scoreProtocols(const NetworkProbeSignals(
        tcp443PrimaryOk: true,
        tcp443SecondaryOk: true,
        tcpAltPortOk: true,
        udp443QuicOk: false,
        udpGenericOk: true,
        dnsClean: true,
        auditHadSniFilter: true,
        auditHadQuicBlock: true,
      ));
      expect(findPct(recs, 'VLESS + REALITY'), greaterThanOrEqualTo(90));
      expect(findPct(recs, 'VLESS + XHTTP'), greaterThanOrEqualTo(90));
      expect(findPct(recs, 'Hysteria2'), greaterThanOrEqualTo(78));
      expect(findPct(recs, 'TUIC v5'), lessThan(50));
      expect(findPct(recs, 'WireGuard (Plain)'), lessThan(40));
    });

    test('профиль 3: глобальный лимит 16 КиБ выводит XHTTP и Hysteria2 выше Vision', () {
      final recs = scoreProtocols(const NetworkProbeSignals(
        tcp443PrimaryOk: true,
        tcp443PrimaryCap16k: true,
        tcp443SecondaryOk: true,
        tcp443SecondaryCap16k: true,
        tcpAltPortOk: true,
        udp443QuicOk: false,
        udpGenericOk: true,
        dnsClean: true,
        auditHad16kCap: true,
      ));
      final xhttp = findPct(recs, 'VLESS + XHTTP');
      final reality = findPct(recs, 'VLESS + REALITY');
      final hy2 = findPct(recs, 'Hysteria2');
      expect(xhttp, greaterThan(reality));
      expect(hy2, greaterThanOrEqualTo(reality));
    });

    test('профиль 4: полный дроп UDP опускает все UDP-протоколы <= 15%', () {
      final recs = scoreProtocols(const NetworkProbeSignals(
        tcp443PrimaryOk: true,
        tcp443SecondaryOk: true,
        tcpAltPortOk: true,
        udp443QuicOk: false,
        udpGenericOk: false,
        dnsClean: true,
      ));
      expect(findPct(recs, 'VLESS + REALITY'), greaterThanOrEqualTo(90));
      expect(findPct(recs, 'Hysteria2'), lessThanOrEqualTo(15));
      expect(findPct(recs, 'AmneziaWG 2.0'), lessThanOrEqualTo(15));
      expect(findPct(recs, 'TUIC v5'), lessThanOrEqualTo(15));
      expect(findPct(recs, 'WireGuard (Plain)'), lessThanOrEqualTo(15));
    });

    test('профиль 5: жёсткий allowlist даёт <= 20% всем протоколам', () {
      final recs = scoreProtocols(const NetworkProbeSignals(
        tcp443PrimaryOk: false,
        tcp443SecondaryOk: false,
        tcpAltPortOk: false,
        udp443QuicOk: false,
        udpGenericOk: false,
        dnsClean: false,
        auditHadIpBlock: true,
      ));
      expect(recs.every((r) => r.probabilityPct <= 20), isTrue);
    });
  });

  group('Интеграция StrategyInspectorService + mock Clash API + SettingsStore', () {
    Future<(HttpServer, ClashRequestFn, List<int>)> startMockCoreServer({
      bool desyncSupported = true,
    }) async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() async => server.close(force: true));
      final batchSizes = <int>[];

      unawaited(() async {
        await for (final req in server) {
          final bodyText = await utf8.decoder.bind(req).join();
          final body = bodyText.trim().isNotEmpty
              ? jsonDecode(bodyText) as Map<String, dynamic>
              : <String, dynamic>{};

          void reply(int code, Map<String, dynamic> payload) {
            req.response.statusCode = code;
            req.response.headers.contentType = ContentType.json;
            req.response.write(jsonEncode(payload));
            unawaited(req.response.close());
          }

          if (req.uri.path == '/tachyon/desync/domains') {
            if (!desyncSupported) {
              reply(404, {'message': 'not found'});
            } else {
              reply(200, {
                'recipes': [
                  {
                    'id': 1,
                    'mode': 'TlsRec',
                    'fooling': 'Md5',
                    'split_pos': 'Sni',
                    'tlsrec_first': false,
                    'label': 'TLS Record Split',
                  },
                  {
                    'id': 36,
                    'mode': 'FakedDisorder',
                    'fooling': 'Md5BadAck',
                    'split_pos': 'MidSld',
                    'tlsrec_first': false,
                    'label': 'FakedDisorder MD5+BadACK',
                  },
                ],
                'domains': const [],
              });
            }
          } else if (req.uri.path == '/tachyon/dns-check') {
            reply(200, {
              'status': 'ok',
              'udp53': {
                'ok': true,
                'addresses': ['93.184.216.34'],
                'spoofed_or_bogon': false,
              },
            });
          } else if (req.uri.path == '/tachyon/desync/diagnose') {
            final host = body['host'] as String;
            if (host == 'ok.example') {
              reply(200, {
                'ok': true,
                'report': {
                  'domain': host,
                  'resolved_ip': '1.2.3.4',
                  'tcp_connect_ok': true,
                  'direct_tls13_status': 'Verified32k',
                  'direct_tls12_status': 'Verified32k',
                  'control_sni_ok': true,
                  'quic_ok': true,
                  'block_type': 'accessible',
                  'archetype': 'None',
                  'forged_rst': false,
                  'recommended_recipes': const [],
                  'needs_fallback': false,
                  'rtt_ms': 42,
                },
              });
            } else if (host == 'rst.example') {
              reply(200, {
                'ok': true,
                'report': {
                  'domain': host,
                  'resolved_ip': '5.6.7.8',
                  'tcp_connect_ok': true,
                  'direct_tls13_status': 'RstOrEof',
                  'direct_tls12_status': 'RstOrEof',
                  'control_sni_ok': true,
                  'quic_ok': false,
                  'block_type': 'sni_rst',
                  'archetype': 'DisorderL0',
                  'forged_rst': false,
                  'recommended_recipes': ['#36 FakedDisorder/Md5BadAck'],
                  'needs_fallback': false,
                  'rtt_ms': 110,
                },
              });
            } else {
              reply(200, {
                'ok': true,
                'report': {
                  'domain': host,
                  'resolved_ip': '9.9.9.1',
                  'tcp_connect_ok': false,
                  'direct_tls13_status': 'ConnectError',
                  'direct_tls12_status': 'ConnectError',
                  'control_sni_ok': false,
                  'quic_ok': false,
                  'block_type': 'ip_block',
                  'archetype': 'IpDrop',
                  'forged_rst': false,
                  'recommended_recipes': const [],
                  'needs_fallback': true,
                  'rtt_ms': 0,
                },
              });
            }
          } else if (req.uri.path == '/tachyon/desync/sweep') {
            final ids = (body['recipe_ids'] as List).cast<int>();
            batchSizes.add(ids.length);
            reply(200, {
              'ok': true,
              'results': [
                for (final id in ids)
                  {
                    'recipe_id': id,
                    'mode': id == 36 ? 'FakedDisorder' : 'TlsRec',
                    'fooling': id == 36 ? 'Md5BadAck' : 'Md5',
                    'ok': id == 36 || id == 1,
                    'verified_32k': id == 36,
                    'status': id == 36 ? 'Verified32k' : 'RstOrEof',
                    'rtt_ms': id == 36 ? 95 : 150,
                    'goodput_bps': id == 36 ? 500000 : 120000,
                    'detail': 'mock',
                  },
              ],
            });
          } else if (req.uri.path == '/tachyon/desync/probe') {
            final id = body['recipe_id'] as int;
            reply(200, {
              'ok': id == 36,
              'outcome': {
                'ok': id == 36,
                'verified_32k': id == 36,
                'rtt_ms': 100,
                'goodput_bps': 520000,
                'detail': 'stream probe',
              },
            });
          } else {
            reply(404, {'message': 'unknown'});
          }
        }
      }());

      Future<ClashApiResult> clashReq(
        String method,
        String path, {
        Map<String, dynamic>? body,
        Duration timeout = const Duration(seconds: 3),
        CancellationToken? token,
      }) async {
        token?.throwIfCancelled();
        final client = HttpClient();
        try {
          final uri = Uri.parse('http://127.0.0.1:${server.port}$path');
          final req = await client.openUrl(method, uri).timeout(timeout);
          if (body != null) {
            req.headers.contentType = ContentType.json;
            req.write(jsonEncode(body));
          }
          final resp = await req.close().timeout(timeout);
          final text = await utf8.decoder.bind(resp).join();
          return ClashApiResult(
            statusCode: resp.statusCode,
            json: jsonDecode(text) as Map<String, dynamic>,
          );
        } finally {
          client.close(force: true);
        }
      }

      return (server, clashReq, batchSizes);
    }

    test('полный прогон против mock Clash API 0.7.7 агрегирует батчи <= 4, вердикт и QUIC', () async {
      final (_, clashReq, batchSizes) = await startMockCoreServer(desyncSupported: true);
      final service = StrategyInspectorService(
        clashRequest: clashReq,
        networkType: 'wifi',
        coreVersion: '0.7.7',
        networkProbesOverride: ({required pathSource, required useCoreDnsCheck, token}) async =>
            NetworkProbeSignals(
              tcp443PrimaryOk: true,
              tcp443SecondaryOk: true,
              tcpAltPortOk: true,
              udp443QuicOk: false,
              udpGenericOk: true,
              dnsClean: true,
              pathSource: pathSource,
            ),
      );

      final report = await service.runFull(
        suiteIds: const [],
        customTargets: 'ok.example, rst.example, ip.example',
        runMode: InspectorRunMode.smart,
        probeProtocols: true,
        stream192k: false,
        tunnelActive: true,
      );

      expect(report.engineMode, InspectorEngineMode.nativeApi);
      expect(report.coreSupportsDesyncApi, isTrue);
      expect(batchSizes, isNotEmpty);
      expect(batchSizes.every((s) => s <= 4), isTrue);
      expect(report.okPlain, 1);
      expect(report.solvedByDesync, 1);
      expect(report.needsTunnel, 1);
      expect(report.verdict, DesyncVerdict.partial);
      expect(report.bestStrategy?.recipeId, 36);
      expect(report.bestStrategy?.preset, 'faked_disorder');
      expect(report.bestStrategy?.fooling, 'md5_badack');
      expect(report.requiresTunnel, ['ip.example']);
      expect(report.quicAction, 'reject_quic_udp_443');
      expect(report.protocolTop, hasLength(9));
    });

    test('fallback при 404 переходит в совместимый режим и вызывает compatProbe', () async {
      final (_, clashReq, _) = await startMockCoreServer(desyncSupported: false);
      var compatCalled = false;

      final service = StrategyInspectorService(
        clashRequest: clashReq,
        networkProbesOverride: ({required pathSource, required useCoreDnsCheck, token}) async =>
            NetworkProbeSignals(
              tcp443PrimaryOk: true,
              tcp443SecondaryOk: true,
              dnsClean: true,
              pathSource: pathSource,
            ),
        directTargetProbeOverride: (ep, {required useCoreDnsCheck, token}) async =>
            TargetAuditResult(
              host: ep.host,
              ip: '5.6.7.8',
              status: TargetAuditStatus.needsTunnel,
              blockType: 'sni_rst',
              archetype: 'DisorderL0',
              quicStatus: 'ok',
              recommendedRecipeIds: const [1, 3],
            ),
      );

      final report = await service.runFull(
        suiteIds: const [],
        customTargets: 'rst.example',
        runMode: InspectorRunMode.smart,
        probeProtocols: true,
        stream192k: false,
        tunnelActive: true,
        compatProbe: ({required targets, required candidates, required onProgress, required token}) async {
          compatCalled = true;
          return const [
            StrategyCandidateResult(
              key: 'c:tlsrec:md5',
              preset: 'tlsrec',
              fooling: 'md5',
              tlsrecFirst: true,
              label: 'TLSRec Compat',
              passedHosts: ['rst.example'],
              verified32kCount: 1,
              avgRttMs: 85,
            ),
          ];
        },
      );

      expect(compatCalled, isTrue);
      expect(report.engineMode, InspectorEngineMode.compatRestart);
      expect(report.verdict, DesyncVerdict.confirmed);
      expect(report.bestStrategy?.preset, 'tlsrec');
    });

    test('CancellationToken прерывает runFull без зависания', () async {
      final (_, clashReq, _) = await startMockCoreServer(desyncSupported: true);
      final token = CancellationToken();
      token.cancel();
      final service = StrategyInspectorService(clashRequest: clashReq);

      await expectLater(
        () => service.runFull(
          suiteIds: const ['youtube_suite'],
          runMode: InspectorRunMode.smart,
          probeProtocols: true,
          stream192k: false,
          tunnelActive: true,
          token: token,
        ),
        throwsA(isA<OperationCancelledException>()),
      );
    });

    test('SettingsStore сохраняет до 20 отчётов истории и очищает их', () async {
      final dir = await Directory.systemTemp.createTemp('tachyon_insp_hist_');
      try {
        final store = SettingsStore(directory: dir.path);
        final items = List.generate(
          25,
          (i) => StrategyInspectorReport(
            id: 'r_$i',
            timestampMs: 1700000000000 + i,
            verdict: DesyncVerdict.confirmed,
          ).toJson(),
        );
        await store.saveInspectorHistory(items);
        final loaded = await store.loadInspectorHistory();
        expect(loaded, hasLength(20));
        expect(loaded.first['id'], 'r_0');
        expect(loaded.last['id'], 'r_19');

        await store.clearInspectorHistory();
        expect(await store.loadInspectorHistory(), isEmpty);
      } finally {
        await dir.delete(recursive: true);
      }
    });
  });
}
