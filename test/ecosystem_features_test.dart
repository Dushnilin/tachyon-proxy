import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tachyon_proxy/core/app_controller.dart';
import 'package:tachyon_proxy/core/l10n/app_locale.dart';
import 'package:tachyon_proxy/core/models/runtime_config.dart';
import 'package:tachyon_proxy/core/services/core_bridge.dart';
import 'package:tachyon_proxy/core/services/link_parser.dart';
import 'package:tachyon_proxy/core/services/lists_repository.dart';
import 'package:tachyon_proxy/core/services/privacy_mask.dart';
import 'package:tachyon_proxy/core/services/settings_store.dart';
import 'package:tachyon_proxy/core/services/support_bundle.dart';
import 'package:tachyon_proxy/core/services/transfer_ticket.dart';

Profile _sampleProfile() => const Profile(
      id: 'p1',
      name: 'Node 1',
      type: 'vless',
      server: 'vpn.example.org',
      port: 443,
      uuid: '12345678-1234-1234-1234-1234567890ab',
    );

void main() {
  group('AppController.appVersion', () {
    test('matches version in pubspec.yaml', () {
      final pubspec = File('pubspec.yaml').readAsStringSync();
      final match = RegExp(r'^version:\s*([^\s+]+)', multiLine: true).firstMatch(pubspec);
      expect(match, isNotNull);
      expect(AppController.appVersion, match!.group(1));
    });
  });

  group('AppController.compareSemver', () {
    test('handles prerelease precedence alpha < beta < rc < stable', () {
      expect(AppController.compareSemver('0.2.0-alpha.1', '0.2.0-beta.1'), lessThan(0));
      expect(AppController.compareSemver('0.2.0-beta.1', '0.2.0-rc.1'), lessThan(0));
      expect(AppController.compareSemver('0.2.0-rc.1', '0.2.0'), lessThan(0));
      expect(AppController.compareSemver('v0.1.8', '0.1.9-beta.1'), lessThan(0));
      expect(AppController.compareSemver('v0.1.9-beta.2', '0.1.9-beta.1'), greaterThan(0));
      expect(AppController.compareSemver('v0.2.0', '0.2.0'), 0);
    });
  });

  group('PrivacyMask', () {
    test('masks user servers, IPs, URLs, SSIDs and secrets', () {
      expect(PrivacyMask.maskIp('203.0.113.42'), '203.***.***.42');
      expect(PrivacyMask.maskServer('secret-node.myvpn.com:443'), startsWith('se***'));
      expect(PrivacyMask.maskSsid('MyHomeRouter5G'), 'My***5G');
      expect(
        PrivacyMask.maskUrl('vless://12345678-aaaa@node.example.com:443?sni=a'),
        startsWith('vless://***@no***'),
      );

      final redactedLog = PrivacyMask.redactLogLine(
        'CONNECT 198.51.100.7:443 token=supersecret123 vless://abc@my.host:443',
      );
      expect(redactedLog, isNot(contains('198.51.100.7')));
      expect(redactedLog, isNot(contains('supersecret123')));
      expect(redactedLog, isNot(contains('my.host')));
    });

    test('never masks public test hosts and URLs', () {
      for (final target in const [
        'https://gstatic.com/generate_204',
        'https://cp.cloudflare.com/generate_204',
        'https://www.youtube.com/generate_204',
        '1.1.1.1',
        '8.8.8.8',
        '77.88.8.8',
        '9.9.9.9',
        '94.140.14.14',
        'ya.ru',
      ]) {
        expect(PrivacyMask.isPublicTestTarget(target), isTrue, reason: target);
        expect(PrivacyMask.maskUrl(target), target, reason: target);
      }
      final logLine = PrivacyMask.redactLogLine('DNS probe 1.1.1.1 and 8.8.8.8 ok');
      expect(logLine, contains('1.1.1.1'));
      expect(logLine, contains('8.8.8.8'));
    });
  });

  group('AppLocale', () {
    tearDown(() => AppLocale.setLocale('ru'));

    test('switches locale and notifies listeners', () {
      var notifications = 0;
      void listener() => notifications++;
      AppLocale.localeNotifier.addListener(listener);
      addTearDown(() => AppLocale.localeNotifier.removeListener(listener));

      AppLocale.setLocale('en');
      expect(AppLocale.current, 'en');
      expect(AppLocale.tr('Привет', 'Hello'), 'Hello');
      expect(notifications, 1);

      AppLocale.setLocale('ru');
      expect(AppLocale.current, 'ru');
      expect(AppLocale.tr('Привет', 'Hello'), 'Привет');
      expect(notifications, 2);
    });
  });

  group('RuntimeConfig ecosystem parity', () {
    test('always enables clash_api and supports suppressFakeIp + adBlockEnabled', () {
      final base = RuntimeConfig(
        profile: _sampleProfile(),
        routingMode: RoutingMode.rules,
        ruleSets: const [],
        dns: const DnsSettings(fakeIp: true),
      );

      final normalJson = base.toJson();
      final exp = normalJson['experimental'] as Map<String, dynamic>;
      expect(
        (exp['clash_api'] as Map<String, dynamic>)['external_controller'],
        '127.0.0.1:19090',
      );
      expect((exp['cache_file'] as Map<String, dynamic>)['store_fakeip'], isTrue);

      final suppressedJson = base.toJson(suppressFakeIp: true, adBlockEnabled: true);
      final suppressedExp = suppressedJson['experimental'] as Map<String, dynamic>;
      final cacheFile = suppressedExp['cache_file'] as Map<String, dynamic>;
      expect(cacheFile.containsKey('store_fakeip'), isFalse);
      final dnsServers = (suppressedJson['dns'] as Map<String, dynamic>)['servers'] as List;
      expect(dnsServers.any((s) => (s as Map)['tag'] == 'dns-fakeip'), isFalse);

      final rules = (suppressedJson['route'] as Map<String, dynamic>)['rules'] as List;
      expect(rules.any((r) => (r as Map)['action'] == 'reject'), isTrue);
    });

    test('BuiltInService.catalog contains expanded presets', () {
      final ids = BuiltInService.catalog.map((s) => s.id).toSet();
      expect(
        ids,
        containsAll(const [
          'twitch',
          'tiktok',
          'twitter',
          'reddit',
          'streaming_west',
          'games_all',
          'github',
          'claude',
          'whatsapp',
        ]),
      );
    });
  });

  group('AppSettings & SupportBundleBuilder', () {
    test('serializes new AppSettings fields cleanly', () {
      const settings = AppSettings(
        updateChannel: 'beta',
        privacyMode: true,
        language: 'en',
        adBlockEnabled: true,
        autoSuppressUpstreamFakeIp: false,
      );
      final roundTrip = AppSettings.fromJson(settings.toJson());
      expect(roundTrip.updateChannel, 'beta');
      expect(roundTrip.privacyMode, isTrue);
      expect(roundTrip.language, 'en');
      expect(roundTrip.adBlockEnabled, isTrue);
      expect(roundTrip.autoSuppressUpstreamFakeIp, isFalse);
    });

    test('SupportBundleBuilder redacts secrets and server addresses', () {
      final raw = SupportBundleBuilder.buildJson(
        appVersion: '0.1.8',
        coreVersion: '0.3.9',
        abi: 'arm64-v8a',
        settingsJson: {
          'profiles': [
            {
              'server': 'my-private-server.example.com',
              'uuid': '12345678-90ab-cdef-1234-567890abcdef',
              'password': 'very-secret-password',
            },
          ],
          'trustedWifiSsids': ['HomePrivateWifi'],
        },
        logs: const [
          '2026-01-01 CONNECT 203.0.113.55:443 token=abcdef987654',
          '2026-01-01 DNS probe 1.1.1.1 ok',
        ],
      );
      final parsed = jsonDecode(raw) as Map<String, dynamic>;
      expect(parsed['redacted'], isTrue);
      expect(raw, isNot(contains('my-private-server.example.com')));
      expect(raw, isNot(contains('very-secret-password')));
      expect(raw, isNot(contains('HomePrivateWifi')));
      expect(raw, isNot(contains('203.0.113.55')));
      expect(raw, isNot(contains('abcdef987654')));
      expect(raw, contains('1.1.1.1'));
    });

    test('LinkParser parses parity schemes, wrappers, Xray ss, endpoints, and multi-vpn containers', () {
      const parser = LinkParser();

      expect(parser.parse('trojan-go://pw@1.2.3.4:443#TG')?.type, 'trojan');
      expect(parser.parse('hy://1.2.3.4:443?auth=pw#HY1')?.type, 'hysteria');
      expect(parser.parse('tuic5://11111111-1111-1111-1111-111111111111:pw@1.2.3.4:443#T5')?.type, 'tuic');
      expect(parser.parse('stls://pw@1.2.3.4:443?sni=example.com#STLS')?.type, 'shadowtls');
      expect(parser.parse('socks4a://1.2.3.4:1080#S4A')?.type, 'socks');
      expect(parser.parse('openvpn://u:p@1.2.3.4:1194?proto=tcp#OVPN')?.type, 'openvpn-client');
      expect(parser.parse('ovpn://u:p@1.2.3.4:1194#OVPN2')?.type, 'openvpn-client');
      expect(parser.parse('https://user:pass@1.2.3.4:8443/tunnel?type=ws#HTTPSP')?.type, 'http');

      const wgIni = '[Interface]\nPrivateKey = AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=\nAddress = 10.0.0.2/32\n[Peer]\nPublicKey = BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB=\nEndpoint = 198.51.100.42:51820\nAllowedIPs = 0.0.0.0/0\n';
      final phobosUri = 'phobos://v1.${base64UrlEncode(utf8.encode(wgIni))}#MyPhobos';
      final phobos = parser.parse(phobosUri);
      expect(phobos?.type, 'wireguard');
      expect(phobos?.name, 'MyPhobos');

      const vless = 'vless://11111111-1111-1111-1111-111111111111@1.2.3.4:443#Wrap1';
      expect(parser.parse('happ://add/$vless')?.server, '1.2.3.4');
      expect(parser.parse('v2raytun://import/${Uri.encodeComponent(vless)}')?.server, '1.2.3.4');
      expect(parser.parseMany('sub://${base64UrlEncode(utf8.encode(vless))}\nclash://add?url=${Uri.encodeComponent(vless)}').length, 2);

      final xraySs = jsonEncode({
        'outbounds': [
          {
            'protocol': 'ss',
            'tag': 'XraySS',
            'settings': {
              'servers': [
                {
                  'address': '198.51.100.10',
                  'port': 8388,
                  'method': 'aes-256-gcm',
                  'password': 'secret',
                }
              ]
            }
          }
        ],
        'endpoints': [
          {
            'type': 'wireguard',
            'tag': 'WgEp',
            'address': ['10.8.0.2/32'],
            'private_key': 'priv',
            'peers': [
              {'address': '198.51.100.20', 'port': 51820, 'public_key': 'pub'}
            ]
          }
        ]
      });
      final jsonProfiles = parser.parseMany(xraySs);
      expect(jsonProfiles.any((p) => p.type == 'shadowsocks' && p.server == '198.51.100.10'), isTrue);
      expect(jsonProfiles.any((p) => p.type == 'wireguard' && p.server == '198.51.100.20'), isTrue);

      final multiVpnPayload = base64UrlEncode(utf8.encode(
        'vless://11111111-1111-1111-1111-111111111111@1.2.3.4:443#V1\nvless://22222222-2222-2222-2222-222222222222@5.6.7.8:443#V2',
      ));
      expect(parser.parseMany('vpn://$multiVpnPayload').length, 2);
    });

    test('ClientTransferTicket encodes and decodes tachyon://ticket roundtrip', () {
      const ticket = ClientTransferTicket(
        source: 'mobile',
        name: 'Pixel',
        subscriptions: [TransferTicketSubscription(name: 'Main', url: 'https://example.org/sub', intervalMin: 360)],
        nodes: ['vless://11111111-1111-1111-1111-111111111111@1.2.3.4:443#N1'],
        trsLists: ['youtube', 'discord'],
        customDomains: ['example.net'],
        bypassDomains: ['example.ru'],
        dns: TransferTicketDns(upstream: 'https://1.1.1.1/dns-query', fakeip: true),
        routerLan: TransferTicketRouterLan(ip: '192.168.1.1', port: 1680),
      );
      final uri = ticket.encode();
      expect(uri.startsWith('tachyon://ticket/'), isTrue);
      final decoded = ClientTransferTicket.decode(uri);
      expect(decoded.source, 'mobile');
      expect(decoded.subscriptions.single.url, 'https://example.org/sub');
      expect(decoded.nodes.single, 'vless://11111111-1111-1111-1111-111111111111@1.2.3.4:443#N1');
      expect(decoded.trsLists, ['youtube', 'discord']);
      expect(decoded.dns.fakeip, isTrue);
    });
  });

  group('Encrypted subscription links', () {
    test('recognizes happ://crypt*, v2raytun://crypt*, incy://crypt1*, and bare crypt*/ prefixes', () {
      for (final valid in const [
        'happ://crypt/abc123',
        'happ://crypt2/abc123',
        'happ://crypt3/abc123',
        'happ://crypt4/abc123XYZ',
        'HAPP://CRYPT5/abc123XYZ',
        'crypt4/abc123XYZ',
        'v2raytun://crypt/abc123',
        'incy://crypt1/abc123',
      ]) {
        expect(AppController.isEncryptedSubscriptionLink(valid), isTrue, reason: valid);
      }

      for (final invalid in const [
        '',
        'happ://add/https://example.com/sub',
        'vless://11111111-1111-1111-1111-111111111111@1.2.3.4:443#N1',
        'https://example.com/sub',
        'happ://crypt4/line1\nhapp://crypt4/line2',
      ]) {
        expect(AppController.isEncryptedSubscriptionLink(invalid), isFalse, reason: invalid);
      }
    });

    test('importProfiles and addSubscription route happ://crypt4/... directly to native fetchSubscription', () async {
      TestWidgetsFlutterBinding.ensureInitialized();
      final tmpDir = await Directory.systemTemp.createTemp('tachyon_crypt4_test_');
      addTearDown(() async {
        await Future<void>.delayed(const Duration(milliseconds: 50));
        try {
          if (await tmpDir.exists()) await tmpDir.delete(recursive: true);
        } catch (_) {}
      });

      final fetchedUrls = <String>[];
      const vpnChannel = MethodChannel('app.tachyon.proxy/vpn');
      const eventsChannel = MethodChannel('app.tachyon.proxy/events');
      final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(vpnChannel, (call) async {
        if (call.method == 'fetchSubscription') {
          final args = Map<Object?, Object?>.from(call.arguments as Map);
          fetchedUrls.add(args['url']?.toString() ?? '');
          return jsonEncode({
            'ok': true,
            'body': '',
            'profile_title': 'MyEncryptedSub',
            'support_url': 'https://example.org/support',
            'nodes': [
              {
                'type': 'vless',
                'tag': 'DE-Node-1',
                'server': '198.51.100.77',
                'server_port': 443,
                'uuid': '11111111-2222-3333-4444-555555555555',
              },
            ],
            'primary_tags': ['DE-Node-1'],
          });
        }
        return switch (call.method) {
          'status' => <String, dynamic>{'status': 'disconnected', 'error': '', 'server': ''},
          'filesDir' => tmpDir.path,
          'networkInfo' => 'wifi',
          'wifiInfo' => <String, dynamic>{'ssid': '', 'isWifi': false},
          'parseSubscription' => '{"ok":false,"error":"not inline"}',
          _ => null,
        };
      });
      messenger.setMockMethodCallHandler(eventsChannel, (_) async => null);
      addTearDown(() {
        messenger.setMockMethodCallHandler(vpnChannel, null);
        messenger.setMockMethodCallHandler(eventsChannel, null);
      });

      final store = SettingsStore(directory: tmpDir.path);
      final controller = AppController(
        store: store,
        bridge: CoreBridge.instance,
        lists: ListsRepository(directory: tmpDir.path),
      );
      addTearDown(controller.dispose);
      await controller.bootstrap();

      const crypt4Link = 'happ://crypt4/abcDEF1234567890';
      final directRes = await controller.importProfiles(crypt4Link);
      expect(directRes, -1);
      expect(controller.lastError, isEmpty);
      expect(fetchedUrls, [crypt4Link]);
      expect(controller.settings.subscriptions.any((s) => s.url == crypt4Link && s.name == 'MyEncryptedSub' && s.supportUrl == 'https://example.org/support'), isTrue);
      expect(controller.settings.profiles.any((p) => p.server == '198.51.100.77' && p.name == 'DE-Node-1'), isTrue);

      fetchedUrls.clear();
      const crypt4WrappedInMsg = 'Ваша подписка готова:\nhapp://crypt4/nextXYZ987654\nОткройте в приложении.';
      final msgRes = await controller.importProfiles(crypt4WrappedInMsg);
      expect(msgRes, -1);
      expect(controller.lastError, isEmpty);
      expect(fetchedUrls, ['happ://crypt4/nextXYZ987654']);

      fetchedUrls.clear();
      await controller.addSubscription('happ://crypt5/thirdABC000');
      expect(controller.lastError, isEmpty);
      expect(fetchedUrls, ['happ://crypt5/thirdABC000']);

      const targetSubUrl = 'https://sub.example.org/feed?x=1';
      final encSubUrl = Uri.encodeComponent(targetSubUrl);
      final subB64 = base64UrlEncode(utf8.encode(targetSubUrl));
      final allWrappers = <String>[
        'happ://add/$targetSubUrl',
        'happ://import/$targetSubUrl',
        'happ://sub/$encSubUrl',
        'v2raytun://import/$encSubUrl',
        'incy://add/$targetSubUrl',
        'hiddify://import/$targetSubUrl',
        'clash://install-config?url=$encSubUrl',
        'clash-verge://install-config?url=$encSubUrl',
        'sing-box://import-remote-profile?url=$encSubUrl',
        'v2rayng://install-sub?url=$encSubUrl',
        'shadowrocket://add/$encSubUrl',
        'streisand://import/$targetSubUrl',
        'nekobox://import/$targetSubUrl',
        'amnezia://import/$targetSubUrl',
        'ssconf://sub.example.org/feed?x=1',
        'sub://$subB64',
        'sub://$targetSubUrl',
      ];
      for (final wrapped in allWrappers) {
        fetchedUrls.clear();
        final res = await controller.importProfiles(wrapped);
        expect(res, -1, reason: 'importProfiles failed for $wrapped');
        expect(controller.lastError, isEmpty, reason: wrapped);
        expect(fetchedUrls, [targetSubUrl], reason: wrapped);
      }

      for (final encLink in const [
        'happ://crypt/v1pay',
        'happ://crypt2/v2pay',
        'happ://crypt3/v3pay',
        'happ://crypt4/v4pay',
        'happ://crypt5/v5pay',
        'crypt4/bare4pay',
        'crypt5/bare5pay',
        'v2raytun://crypt/v2tpay',
        'incy://crypt1/incypay',
      ]) {
        fetchedUrls.clear();
        final res = await controller.importProfiles(encLink);
        expect(res, -1, reason: 'importProfiles failed for $encLink');
        expect(controller.lastError, isEmpty, reason: encLink);
        expect(fetchedUrls, [encLink], reason: encLink);
      }

      // Offline structured formats routed through native parseSubscription -> AppController
      final ssdJson = jsonEncode({
        'airport': 'SSDAirport',
        'port': 8388,
        'encryption': 'aes-256-gcm',
        'password': 'pw',
        'servers': [
          {'server': '198.51.100.88', 'remarks': 'SSD-Server'},
        ],
      });
      final ssdPayload = 'ssd://${base64Encode(utf8.encode(ssdJson))}';
      final sip008Payload = jsonEncode({
        'version': 1,
        'servers': [
          {
            'id': 's1',
            'remarks': 'SIP-Server',
            'server': '198.51.100.89',
            'server_port': 8388,
            'method': 'aes-256-gcm',
            'password': 'pw',
          },
        ],
      });
      final clashPayload =
          'proxies:\n  - name: Clash-Node\n    type: ss\n    server: 198.51.100.90\n    port: 8388\n    cipher: aes-256-gcm\n    password: pw\n';
      final wgPayload =
          '[Interface]\nPrivateKey = AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=\nAddress = 10.0.0.2/32\n[Peer]\nPublicKey = BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB=\nEndpoint = 198.51.100.91:51820\nAllowedIPs = 0.0.0.0/0\n';

      messenger.setMockMethodCallHandler(vpnChannel, (call) async {
        if (call.method == 'parseSubscription') {
          final raw = (call.arguments as Map)['payload']?.toString() ?? '';
          if (raw.startsWith('ssd://')) {
            return jsonEncode({
              'ok': true,
              'nodes': [
                {
                  'type': 'shadowsocks',
                  'tag': 'SSD-Server',
                  'server': '198.51.100.88',
                  'server_port': 8388,
                  'method': 'aes-256-gcm',
                  'password': 'pw',
                },
              ],
              'primary_tags': ['SSD-Server'],
            });
          }
          return '{"ok":false,"error":"not inline"}';
        }
        return switch (call.method) {
          'status' => <String, dynamic>{'status': 'disconnected', 'error': '', 'server': ''},
          'filesDir' => tmpDir.path,
          'networkInfo' => 'wifi',
          'wifiInfo' => <String, dynamic>{'ssid': '', 'isWifi': false},
          _ => null,
        };
      });

      for (final offlinePayload in [ssdPayload, sip008Payload, clashPayload, wgPayload]) {
        final cnt = await controller.importProfiles(offlinePayload);
        expect(cnt, greaterThan(0), reason: 'offline format failed: $offlinePayload');
        expect(controller.lastError, isEmpty);
      }
    });
  });
}
