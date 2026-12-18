import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:tachyon_proxy/core/app_controller.dart';
import 'package:tachyon_proxy/core/models/runtime_config.dart';
import 'package:tachyon_proxy/core/models/tunnel_state.dart';
import 'package:tachyon_proxy/core/services/cancellation_token.dart';
import 'package:tachyon_proxy/core/services/core_bridge.dart';
import 'package:tachyon_proxy/core/services/lists_repository.dart';
import 'package:tachyon_proxy/core/services/settings_store.dart';

Profile _testVlessProfile() => const Profile(
      id: 'p1',
      name: 'Test Server',
      type: 'vless',
      server: 'example.com',
      port: 443,
      uuid: '11111111-2222-3333-4444-555555555555',
    );

void main() {
  group('AppSettings и tachyon-automation.json', () {
    test('round-trip новых настроек и нормализация tunnelMode', () {
      const settings = AppSettings(
        broadcastControl: true,
        bypassLan: false,
        tunnelMode: 'ebpf',
        rootDnsHijack: false,
        rootUdpProxy: false,
        rootFallbackToVpn: false,
      );

      final json = settings.toJson();
      final decoded = AppSettings.fromJson(json);

      expect(decoded.broadcastControl, isTrue);
      expect(decoded.bypassLan, isFalse);
      expect(decoded.tunnelMode, 'ebpf');
      expect(decoded.rootDnsHijack, isFalse);
      expect(decoded.rootUdpProxy, isFalse);
      expect(decoded.rootFallbackToVpn, isFalse);

      final invalidMode = AppSettings.fromJson({
        ...json,
        'tunnelMode': 'unknown_mode',
      });
      expect(invalidMode.tunnelMode, 'vpn');
    });

    test('SettingsStore синхронизирует tachyon-automation.json', () async {
      final dir = await Directory.systemTemp.createTemp('tachyon_auto_test_');
      try {
        final store = SettingsStore(directory: dir.path);
        await store.save(const AppSettings(broadcastControl: true));

        final autoFile = File('${dir.path}/tachyon-automation.json');
        expect(autoFile.existsSync(), isTrue);
        final parsed = jsonDecode(await autoFile.readAsString()) as Map<String, dynamic>;
        expect(parsed['broadcastControl'], isTrue);

        await store.save(const AppSettings(broadcastControl: false));
        final parsed2 = jsonDecode(await autoFile.readAsString()) as Map<String, dynamic>;
        expect(parsed2['broadcastControl'], isFalse);
      } finally {
        await dir.delete(recursive: true);
      }
    });
  });

  group('RuntimeConfig с локальным dns-in для root-режима', () {
    test('IPv4-only: нет tun-in, есть dns-in и правило reject для не-DNS', () {
      final cfg = RuntimeConfig(
        profile: _testVlessProfile(),
        routingMode: RoutingMode.rules,
        dns: const DnsSettings(ipv6: false),
        ruleSets: const [],
        proxyOnly: true,
        enableLocalDns: true,
        localDnsPort: 1053,
      );

      final map = jsonDecode(cfg.encode()) as Map<String, dynamic>;
      final inbounds = (map['inbounds'] as List).cast<Map<String, dynamic>>();
      expect(inbounds.any((i) => i['type'] == 'tun'), isFalse);
      expect(
        inbounds.any((i) => i['type'] == 'mixed' && i['tag'] == 'lan-in'),
        isTrue,
      );
      final dnsIn = inbounds.where((i) => i['tag'] == 'dns-in').toList();
      expect(dnsIn, hasLength(1));
      expect(dnsIn.first['type'], 'direct');
      expect(dnsIn.first['listen'], '127.0.0.1');
      expect(dnsIn.first['listen_port'], 1053);
      expect(inbounds.any((i) => i['tag'] == 'dns-in6'), isFalse);

      final route = map['route'] as Map<String, dynamic>;
      final rules = (route['rules'] as List).cast<Map<String, dynamic>>();
      final hijackIdx = rules.indexWhere((r) => r['action'] == 'hijack-dns');
      final rejectIdx = rules.indexWhere(
        (r) =>
            r['action'] == 'reject' &&
            r['inbound'] is List &&
            (r['inbound'] as List).contains('dns-in'),
      );
      expect(hijackIdx, greaterThanOrEqualTo(0));
      expect(rejectIdx, greaterThan(hijackIdx));
    });

    test('IPv6: добавляет dns-in6 и включает оба тега в правило reject', () {
      final cfg = RuntimeConfig(
        profile: _testVlessProfile(),
        routingMode: RoutingMode.rules,
        dns: const DnsSettings(ipv6: true),
        ruleSets: const [],
        proxyOnly: true,
        enableLocalDns: true,
      );

      final map = jsonDecode(cfg.encode()) as Map<String, dynamic>;
      final inbounds = (map['inbounds'] as List).cast<Map<String, dynamic>>();
      final dnsIn6 = inbounds.where((i) => i['tag'] == 'dns-in6').toList();
      expect(dnsIn6, hasLength(1));
      expect(dnsIn6.first['listen'], '::1');
      expect(dnsIn6.first['listen_port'], 1053);

      final rules = ((map['route'] as Map<String, dynamic>)['rules'] as List)
          .cast<Map<String, dynamic>>();
      final rejectRule = rules.firstWhere(
        (r) => r['action'] == 'reject' && r['inbound'] is List,
      );
      expect(rejectRule['inbound'], equals(['dns-in', 'dns-in6']));
    });
  });

  group('CancellationToken и отмена загрузок ListsRepository', () {
    test('CancellationToken: throwIfCancelled, идемпотентность и onCancel', () {
      final token = CancellationToken();
      var calls = 0;
      token.onCancel(() => calls++);
      expect(token.isCancelled, isFalse);
      token.throwIfCancelled();

      token.cancel();
      token.cancel();
      expect(token.isCancelled, isTrue);
      expect(calls, 1);

      token.onCancel(() => calls++);
      expect(calls, 2);
      expect(() => token.throwIfCancelled(), throwsA(isA<OperationCancelledException>()));
    });

    test('ListsRepository отменяет download и сохраняет прежний .trs нетронутым', () async {
      final dir = await Directory.systemTemp.createTemp('tachyon_lists_cancel_');
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      try {
        server.listen((HttpRequest req) async {
          if (req.uri.path == '/release/catalog.json') {
            req.response.statusCode = 200;
            req.response.write(jsonEncode({
              'generated_at': '2026-12-18T00:00:00Z',
              'repository': 'test',
              'lists': [
                {
                  'id': 'sample',
                  'group': 'tech',
                  'kind': 'domains',
                  'title': 'Sample',
                  'description': 'Test',
                  'recommended_action': 'proxy',
                  'counts': {'domain': 1},
                  'files': {'trs': 'release/tachyon/sample.trs'},
                },
              ],
            }));
            await req.response.close();
            return;
          }
          if (req.uri.path == '/release/tachyon/sample.trs') {
            req.response.statusCode = 200;
            req.response.add(utf8.encode('TSRS'));
            await req.response.flush();
            await Future<void>.delayed(const Duration(seconds: 5));
            try {
              await req.response.close();
            } catch (_) {}
            return;
          }
          req.response.statusCode = 404;
          await req.response.close();
        });

        final listsDir = Directory('${dir.path}/lists')..createSync(recursive: true);
        final existing = File('${listsDir.path}/sample.trs');
        await existing.writeAsBytes(utf8.encode('TSRS_ORIGINAL'), flush: true);

        final repo = ListsRepository(
          directory: dir.path,
          baseUrl: 'http://127.0.0.1:${server.port}',
        );
        await repo.refreshCatalog();

        final token = CancellationToken();
        Timer(const Duration(milliseconds: 80), token.cancel);

        await expectLater(
          repo.download('sample', cancelToken: token),
          throwsA(isA<OperationCancelledException>()),
        );

        expect(await existing.readAsBytes(), equals(utf8.encode('TSRS_ORIGINAL')));
        expect(File('${existing.path}.part').existsSync(), isFalse);
      } finally {
        await server.close(force: true);
        await dir.delete(recursive: true);
      }
    });

    test('AppController.refreshAllResources корректно сбрасывает прогресс при отмене', () async {
      final dir = await Directory.systemTemp.createTemp('tachyon_ctrl_cancel_');
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      try {
        server.listen((HttpRequest req) async {
          if (req.uri.path == '/release/catalog.json') {
            req.response.statusCode = 200;
            req.response.write(jsonEncode({
              'generated_at': '2026-12-18T00:00:00Z',
              'repository': 'test',
              'lists': [
                {
                  'id': 'slow_list',
                  'group': 'tech',
                  'kind': 'domains',
                  'title': 'Slow List',
                  'description': 'Test',
                  'recommended_action': 'proxy',
                  'counts': {'domain': 1},
                  'files': {'trs': 'release/tachyon/slow_list.trs'},
                },
              ],
            }));
            await req.response.close();
            return;
          }
          if (req.uri.path == '/release/tachyon/slow_list.trs') {
            req.response.statusCode = 200;
            req.response.add(utf8.encode('TSRS'));
            await req.response.flush();
            await Future<void>.delayed(const Duration(seconds: 5));
            try {
              await req.response.close();
            } catch (_) {}
            return;
          }
          req.response.statusCode = 404;
          await req.response.close();
        });

        final listsDir = Directory('${dir.path}/lists')..createSync(recursive: true);
        await File('${listsDir.path}/slow_list.trs')
            .writeAsBytes(utf8.encode('TSRS_OLD'), flush: true);

        final ctrl = AppController(
          store: SettingsStore(directory: dir.path),
          bridge: CoreBridge.instance,
          lists: ListsRepository(
            directory: dir.path,
            baseUrl: 'http://127.0.0.1:${server.port}',
          ),
        );

        final fut = ctrl.refreshAllResources();
        await Future<void>.delayed(const Duration(milliseconds: 120));
        expect(ctrl.updatingResources, isTrue);
        ctrl.cancelResourcesUpdate();
        await fut;

        expect(ctrl.updatingResources, isFalse);
        expect(ctrl.lastError, isEmpty);
        ctrl.dispose();
      } finally {
        await server.close(force: true);
        await dir.delete(recursive: true);
      }
    });
  });

  group('TunnelState расширенные поля dataplane', () {
    test('copyWith сохраняет и обновляет activeDataplane, activeUdpMode и fallbackNotice', () {
      const s = TunnelState(
        status: VpnStatus.connected,
        activeDataplane: 'ebpf',
        activeUdpMode: 'tproxy',
        fallbackNotice: '',
      );
      final s2 = s.copyWith(fallbackNotice: 'eBPF недоступен, включён TPROXY');
      expect(s2.activeDataplane, 'ebpf');
      expect(s2.activeUdpMode, 'tproxy');
      expect(s2.fallbackNotice, 'eBPF недоступен, включён TPROXY');
    });
  });
}
