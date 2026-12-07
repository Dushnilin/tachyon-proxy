import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tachyon_proxy/core/app_controller.dart';
import 'package:tachyon_proxy/core/models/runtime_config.dart';
import 'package:tachyon_proxy/core/models/tunnel_state.dart';
import 'package:tachyon_proxy/core/services/core_bridge.dart';
import 'package:tachyon_proxy/core/services/link_parser.dart';
import 'package:tachyon_proxy/core/services/lists_repository.dart';
import 'package:tachyon_proxy/core/services/settings_store.dart';

Profile _sampleVless() => const Profile(
      id: 'vless-1',
      name: 'Node-1',
      type: 'vless',
      server: 'vpn.example.com',
      port: 443,
      uuid: '12345678-1234-1234-1234-1234567890ab',
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides? prevOverrides;
  setUpAll(() {
    prevOverrides = HttpOverrides.current;
    HttpOverrides.global = null;
  });
  tearDownAll(() {
    HttpOverrides.global = prevOverrides;
  });

  group('Инкрементальные дельты TDLT (ListsRepository)', () {
    test('применяет .trs.delta при совпадении SHA-256 локальной базы и не качает полный .trs', () async {
      final tmp = await Directory.systemTemp.createTemp('tachyon_delta_ok_');
      addTearDown(() => tmp.delete(recursive: true));

      final baseBytes = utf8.encode('TSRSbase_v1_payload');
      final patchBytes = utf8.encode('TDLTpatch_v1_to_v2');
      final newBytes = utf8.encode('TSRSnew_v2_payload');

      final baseSha = sha256.convert(baseBytes).toString();
      final patchSha = sha256.convert(patchBytes).toString();
      final newSha = sha256.convert(newBytes).toString();

      final listFile = File('${tmp.path}/lists/youtube.trs');
      await listFile.parent.create(recursive: true);
      await listFile.writeAsBytes(baseBytes);

      var requestedFullTrs = false;
      var requestedDelta = false;

      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((req) async {
        final path = req.uri.path;
        if (path == '/release/catalog.json') {
          req.response.statusCode = 200;
          req.response.write(jsonEncode({
            'generated_at': '2026-12-06T00:00:00Z',
            'repository': 'Dushnilin/tachyon-lists',
            'lists': [
              {
                'id': 'youtube',
                'group': 'media',
                'kind': 'domains',
                'title': 'YouTube',
                'description': 'YouTube',
                'recommended_action': 'proxy',
                'counts': {'domain': 1, 'domain_suffix': 1},
                'files': {
                  'trs': 'release/tachyon/youtube.trs',
                  'trs_delta': 'release/tachyon/youtube.trs.delta',
                },
                'sha256_trs': newSha,
                'size_trs': newBytes.length,
                'base_sha256_trs_delta': baseSha,
                'sha256_trs_delta': patchSha,
                'size_trs_delta': patchBytes.length,
              },
            ],
          }));
        } else if (path == '/release/tachyon/youtube.trs.delta') {
          requestedDelta = true;
          req.response.statusCode = 200;
          req.response.add(patchBytes);
        } else if (path == '/release/tachyon/youtube.trs') {
          requestedFullTrs = true;
          req.response.statusCode = 200;
          req.response.add(newBytes);
        } else {
          req.response.statusCode = 404;
        }
        await req.response.close();
      });

      final repo = ListsRepository(
        directory: tmp.path,
        baseUrl: 'http://127.0.0.1:${server.port}',
        client: HttpClient(),
        deltaApplier: (base, patch) async {
          expect(base, baseBytes);
          expect(patch, patchBytes);
          return Uint8List.fromList(newBytes);
        },
      );
      addTearDown(repo.close);

      await repo.refreshCatalog();
      final outPath = await repo.download('youtube');

      expect(outPath, listFile.path);
      expect(requestedDelta, isTrue);
      expect(requestedFullTrs, isFalse);
      expect(await listFile.readAsBytes(), newBytes);
    });

    test('откатывается на полный .trs при несовпадении базового SHA-256 или ошибке патча', () async {
      final tmp = await Directory.systemTemp.createTemp('tachyon_delta_fb_');
      addTearDown(() => tmp.delete(recursive: true));

      final staleLocalBytes = utf8.encode('TSRSstale_older_v0');
      final newBytes = utf8.encode('TSRSfull_v2_payload');
      final newSha = sha256.convert(newBytes).toString();
      final wrongBaseSha = sha256.convert(utf8.encode('TSRSother_v1')).toString();

      final listFile = File('${tmp.path}/lists/discord.trs');
      await listFile.parent.create(recursive: true);
      await listFile.writeAsBytes(staleLocalBytes);

      var requestedFullTrs = false;
      var requestedDelta = false;

      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((req) async {
        final path = req.uri.path;
        if (path == '/release/catalog.json') {
          req.response.statusCode = 200;
          req.response.write(jsonEncode({
            'generated_at': '2026-12-06T00:00:00Z',
            'repository': 'Dushnilin/tachyon-lists',
            'lists': [
              {
                'id': 'discord',
                'group': 'social',
                'kind': 'domains',
                'title': 'Discord',
                'description': 'Discord',
                'recommended_action': 'proxy',
                'counts': {'domain': 1, 'domain_suffix': 1},
                'files': {
                  'trs': 'release/tachyon/discord.trs',
                  'trs_delta': 'release/tachyon/discord.trs.delta',
                },
                'sha256_trs': newSha,
                'size_trs': newBytes.length,
                'base_sha256_trs_delta': wrongBaseSha,
                'sha256_trs_delta': '00' * 32,
                'size_trs_delta': 16,
              },
            ],
          }));
        } else if (path == '/release/tachyon/discord.trs.delta') {
          requestedDelta = true;
          req.response.statusCode = 404;
        } else if (path == '/release/tachyon/discord.trs') {
          requestedFullTrs = true;
          req.response.statusCode = 200;
          req.response.add(newBytes);
        } else {
          req.response.statusCode = 404;
        }
        await req.response.close();
      });

      final repo = ListsRepository(
        directory: tmp.path,
        baseUrl: 'http://127.0.0.1:${server.port}',
        client: HttpClient(),
        deltaApplier: (_, _) async => null,
      );
      addTearDown(repo.close);

      await repo.refreshCatalog();
      final outPath = await repo.download('discord');

      expect(outPath, listFile.path);
      expect(requestedDelta, isFalse);
      expect(requestedFullTrs, isTrue);
      expect(await listFile.readAsBytes(), newBytes);
    });
  });

  group('Генерация конфигурации (главы 1–3)', () {
    test('DNS optimistic, serve_stale, store_rdrc и match_response генерируются корректно', () {
      const dns = DnsSettings(
        servers: ['https://dns.google/dns-query'],
        routeMode: 'split_ru',
        optimistic: true,
        serveStale: true,
        storeRdrc: true,
        matchResponseFallback: true,
      );
      final cfg = RuntimeConfig(
        profile: _sampleVless(),
        routingMode: RoutingMode.rules,
        dns: dns,
        ruleSets: const [],
      ).toJson();

      final exp = cfg['experimental'] as Map<String, dynamic>;
      final cacheFile = exp['cache_file'] as Map<String, dynamic>;
      expect(cacheFile['store_rdrc'], isTrue);
      expect(cacheFile['rdrc_timeout'], '7d');
      expect((exp['clash_api'] as Map<String, dynamic>)['default_mode'], 'rule');

      final dnsObj = cfg['dns'] as Map<String, dynamic>;
      expect(dnsObj['optimistic'], isTrue);
      expect(dnsObj['serve_stale'], isTrue);
      expect(dnsObj.containsKey('disable_cache'), isFalse);

      final dnsRules = (dnsObj['rules'] as List).cast<Map<String, dynamic>>();
      expect(
        dnsRules.any((r) => r['action'] == 'evaluate' && r['server'] == 'dns-direct'),
        isTrue,
      );
      expect(
        dnsRules.any(
          (r) =>
              r['match_response'] == true &&
              r['response_rcode'] is List &&
              r['action'] == 'route' &&
              r['server'] == 'dns-dns-google',
        ),
        isTrue,
      );
      expect(
        dnsRules.any(
          (r) =>
              r['match_response'] == true &&
              r['response_answer'] is List &&
              r['action'] == 'route' &&
              r['server'] == 'dns-dns-google',
        ),
        isTrue,
      );
    });

    test('OpenConnect flavor globalprotect и split-DNS openvpn/openconnect работают корректно', () {
      final parser = LinkParser();
      final gp = parser
          .parseMany(
            'openconnect://alice:secret@gp.corp.example:443?flavor=globalprotect&dtls=1#CorpGP',
          )
          .single;
      expect(gp.type, 'openconnect');
      expect(gp.extra['flavor'], 'globalprotect');
      expect(gp.fullTransportLabel, 'OPENCONNECT · GLOBALPROTECT');
      expect(gp.toOutbound()['flavor'], 'globalprotect');

      final gpCfg = RuntimeConfig(
        profile: gp,
        routingMode: RoutingMode.rules,
        dns: const DnsSettings(
          servers: ['https://dns.google/dns-query'],
          corpDomains: ['corp.example', 'internal'],
        ),
        ruleSets: const [],
      ).toJson();

      final gpDnsServers =
          ((gpCfg['dns'] as Map)['servers'] as List).cast<Map<String, dynamic>>();
      expect(
        gpDnsServers.any(
          (s) =>
              s['type'] == 'openconnect' &&
              s['tag'] == 'dns-openconnect' &&
              s['endpoint'] == 'proxy',
        ),
        isTrue,
      );
      expect((gpCfg['dns'] as Map)['final'], 'dns-dns-google');

      final ovpn = const Profile(
        id: 'ovpn-1',
        name: 'CorpOVPN',
        type: 'openvpn-client',
        server: 'ovpn.corp.example',
        port: 1194,
      );
      final ovpnCfg = RuntimeConfig(
        profile: ovpn,
        routingMode: RoutingMode.rules,
        dns: const DnsSettings(corpDomains: ['corp.local']),
        ruleSets: const [],
      ).toJson();
      final ovpnDnsServers =
          ((ovpnCfg['dns'] as Map)['servers'] as List).cast<Map<String, dynamic>>();
      expect(
        ovpnDnsServers.any(
          (s) =>
              s['type'] == 'openvpn' &&
              s['tag'] == 'dns-openvpn' &&
              s['endpoint'] == 'proxy',
        ),
        isTrue,
      );
      expect((ovpnCfg['dns'] as Map)['final'], 'dns-bootstrap');
    });

    test('правила сети (wifi_ssid/wifi_bssid/expensive/constrained), package_name_regex и clash_mode попадают в route.rules', () {
      final cfg = RuntimeConfig(
        profile: _sampleVless(),
        routingMode: RoutingMode.rules,
        dns: const DnsSettings(),
        ruleSets: const [],
        trustedWifiSsids: const ['Office_5G'],
        trustedWifiBssids: const ['AA:BB:CC:DD:EE:FF'],
        trustedWifiDirectRule: true,
        directOnExpensive: true,
        directOnConstrained: true,
        customRules: const [
          CustomRule(
            id: 'r1',
            type: 'package_name_regex',
            value: r'^com\.google\..*',
            action: 'proxy',
          ),
          CustomRule(
            id: 'r2',
            type: 'process_path_regex',
            value: r'.*/curl$',
            action: 'direct',
          ),
          CustomRule(
            id: 'r3',
            type: 'network_type',
            value: 'cellular',
            action: 'direct',
          ),
          CustomRule(
            id: 'r4',
            type: 'clash_mode',
            value: 'work',
            action: 'proxy',
          ),
        ],
      ).toJson();

      final rules = ((cfg['route'] as Map)['rules'] as List).cast<Map<String, dynamic>>();
      expect(rules.any((r) => r['clash_mode'] == 'direct' && r['outbound'] == 'direct'), isTrue);
      expect(rules.any((r) => r['clash_mode'] == 'global' && r['outbound'] == 'proxy'), isTrue);
      expect(rules.any((r) => r['clash_mode'] == 'work' && r['outbound'] == 'proxy'), isTrue);
      expect(
        rules.any(
          (r) =>
              r['wifi_ssid'] is List &&
              (r['wifi_ssid'] as List).contains('Office_5G') &&
              r['outbound'] == 'direct',
        ),
        isTrue,
      );
      expect(
        rules.any(
          (r) =>
              r['wifi_bssid'] is List &&
              (r['wifi_bssid'] as List).contains('aa:bb:cc:dd:ee:ff') &&
              r['outbound'] == 'direct',
        ),
        isTrue,
      );
      expect(rules.any((r) => r['network_is_expensive'] == true && r['outbound'] == 'direct'), isTrue);
      expect(rules.any((r) => r['network_is_constrained'] == true && r['outbound'] == 'direct'), isTrue);
      expect(
        rules.any(
          (r) =>
              r['package_name_regex'] is List &&
              (r['package_name_regex'] as List).contains(r'^com\.google\..*') &&
              r['outbound'] == 'proxy',
        ),
        isTrue,
      );
      expect(
        rules.any(
          (r) =>
              r['process_path_regex'] is List &&
              (r['process_path_regex'] as List).contains(r'.*/curl$') &&
              r['outbound'] == 'direct',
        ),
        isTrue,
      );
      expect(
        rules.any(
          (r) =>
              r['network_type'] is List &&
              (r['network_type'] as List).contains('cellular') &&
              r['outbound'] == 'direct',
        ),
        isTrue,
      );
    });
  });

  group('AppController Clash API / WebSocket / NetworkState / Tailscale Ping', () {
    test('поддерживает PATCH /configs clash_mode, WS /traffic /connections /logs, network-state и Tailscale ping', () async {
      final tmp = await Directory.systemTemp.createTemp('tachyon_ctrl_ws_');
      addTearDown(() => tmp.delete(recursive: true));

      final methodCalls = <String>[];
      Map<String, dynamic>? lastNetStateApi;
      String activeMode = 'rule';
      int startCalls = 0;

      const vpnChannel = MethodChannel('app.tachyon.proxy/vpn');
      const eventsChannel = MethodChannel('app.tachyon.proxy/events');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(vpnChannel, (call) async {
        methodCalls.add(call.method);
        return switch (call.method) {
          'filesDir' => tmp.path,
          'status' => <String, dynamic>{'status': 'connected', 'error': '', 'server': 'TS'},
          'stats' => jsonEncode({'running': true, 'up': 100, 'down': 200, 'connections': 1}),
          'version' => '0.6.0',
          'appVersion' => '0.2.4',
          'networkInfo' => 'wifi',
          'wifiInfo' => <String, dynamic>{
            'ssid': 'LabWiFi',
            'bssid': 'aa:11:bb:22:cc:33',
            'networkType': 'wifi',
            'isExpensive': true,
            'isConstrained': false,
            'isWifi': true,
            'hasPermission': true,
            'locationEnabled': true,
            'nearbySsids': ['LabWiFi'],
            'pausedWifiSsid': '',
          },
          'setNetworkState' => true,
          'setUidPackages' => 42,
          'start' => () {
            startCalls++;
            return null;
          }(),
          'logs' => ['[INFO] boot complete'],
          _ => null,
        };
      });
      messenger.setMockMethodCallHandler(eventsChannel, (_) async => null);
      addTearDown(() {
        messenger.setMockMethodCallHandler(vpnChannel, null);
        messenger.setMockMethodCallHandler(eventsChannel, null);
      });

      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));

      server.listen((req) async {
        final path = req.uri.path;
        if (path == '/traffic' && WebSocketTransformer.isUpgradeRequest(req)) {
          final ws = await WebSocketTransformer.upgrade(req);
          ws.add(jsonEncode({'up': 512, 'down': 2048}));
          unawaited(ws.done.catchError((_) {}));
          return;
        }
        if (path == '/connections' && WebSocketTransformer.isUpgradeRequest(req)) {
          final ws = await WebSocketTransformer.upgrade(req);
          ws.add(jsonEncode({
            'uploadTotal': 1200,
            'downloadTotal': 9800,
            'connections': [
              {
                'id': '1',
                'start': '2026-12-06T12:00:00Z',
                'chains': ['proxy'],
                'rule': 'Match',
                'metadata': {
                  'network': 'tcp',
                  'host': 'api.github.com',
                  'destinationPort': '443',
                },
              },
            ],
          }));
          unawaited(ws.done.catchError((_) {}));
          return;
        }
        if (path == '/logs' && WebSocketTransformer.isUpgradeRequest(req)) {
          final ws = await WebSocketTransformer.upgrade(req);
          ws.add(jsonEncode({'type': 'info', 'payload': 'ws live line'}));
          unawaited(ws.done.catchError((_) {}));
          return;
        }
        if (path == '/configs' && req.method == 'GET') {
          req.response.statusCode = 200;
          req.response.write(jsonEncode({
            'mode': activeMode,
            'mode-list': ['rule', 'global', 'direct', 'work'],
          }));
        } else if (path == '/configs' && req.method == 'PATCH') {
          final body = await utf8.decoder.bind(req).join();
          final obj = jsonDecode(body) as Map<String, dynamic>;
          activeMode = obj['mode'].toString();
          req.response.statusCode = 204;
        } else if (path == '/tachyon/network-state' && req.method == 'PUT') {
          final body = await utf8.decoder.bind(req).join();
          lastNetStateApi = jsonDecode(body) as Map<String, dynamic>;
          req.response.statusCode = 200;
          req.response.write(body);
        } else if (path == '/tailscale') {
          req.response.statusCode = 200;
          req.response.write(jsonEncode({
            'endpoints': [
              {
                'tag': 'ts-main',
                'state': 'running',
                'self': {'tailscale_ips': ['100.64.0.1']},
                'peers': [
                  {
                    'host_name': 'exit-node',
                    'dns_name': 'exit-node.tail.ts.net.',
                    'tailscale_ips': ['100.64.0.2'],
                    'online': true,
                    'active': true,
                  },
                ],
              },
            ],
          }));
        } else if (path == '/tailscale/ts-main/ping') {
          expect(req.uri.queryParameters['address'], '100.64.0.2');
          req.response.statusCode = 200;
          req.response.write(jsonEncode({'latency': 18.5, 'direct': true}));
        } else {
          req.response.statusCode = 404;
        }
        await req.response.close();
      });

      final store = SettingsStore(directory: tmp.path);
      final controller = AppController(
        store: store,
        bridge: CoreBridge.instance,
        lists: ListsRepository(directory: tmp.path),
        clashApiBase: 'http://127.0.0.1:${server.port}',
      );
      addTearDown(controller.dispose);

      await controller.bootstrap();
      await controller.refreshWifiInfo();
      expect(controller.tunnel.status, VpnStatus.connected);
      expect(controller.currentWifiBssid, 'aa:11:bb:22:cc:33');
      expect(controller.isNetworkExpensive, isTrue);
      expect(methodCalls, contains('setNetworkState'));
      expect(methodCalls, contains('setUidPackages'));

      // Network state over HTTP when connected
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(lastNetStateApi?['wifi_bssid'], 'aa:11:bb:22:cc:33');
      expect(lastNetStateApi?['network_is_expensive'], isTrue);

      // Clash mode refresh & fast switch without tunnel restart
      await controller.refreshClashConfigs();
      expect(controller.clashModeList, ['rule', 'global', 'direct', 'work']);

      final startCallsBefore = startCalls;
      await controller.setRoutingMode(RoutingMode.global);
      expect(activeMode, 'global');
      expect(controller.clashMode, 'global');
      expect(startCalls, startCallsBefore);

      final customOk = await controller.setClashMode('work');
      expect(customOk, isTrue);
      expect(activeMode, 'work');

      // WS /traffic
      controller.startTrafficPolling();
      await Future<void>.delayed(const Duration(milliseconds: 120));
      expect(controller.upSpeed, 512);
      expect(controller.downSpeed, 2048);

      // WS /connections
      final conns = await controller.watchLiveConnections().first;
      expect(conns, hasLength(1));
      expect(conns.first.host, 'api.github.com');

      // WS /logs
      final logLine = await controller.watchLiveLogs().first;
      expect(logLine, '[INFO] ws live line');

      // Tailscale status & ping
      final eps = await controller.fetchTailscaleStatus();
      expect(eps, hasLength(1));
      expect(eps.first.peers.first.displayName, 'exit-node');
      final ping = await controller.pingTailscalePeer(
        'ts-main',
        '100.64.0.2',
        peerActive: true,
      );
      expect(ping?.latencyMs, 18.5);
      expect(ping?.isDirect, isTrue);
    });
  });
}
