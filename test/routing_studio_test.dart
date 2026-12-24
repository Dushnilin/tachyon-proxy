import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tachyon_proxy/app/app.dart';
import 'package:tachyon_proxy/app/theme/app_theme.dart';
import 'package:tachyon_proxy/core/app_controller.dart';
import 'package:tachyon_proxy/core/models/runtime_config.dart';
import 'package:tachyon_proxy/core/services/core_bridge.dart';
import 'package:tachyon_proxy/core/services/lists_repository.dart';
import 'package:tachyon_proxy/core/services/settings_store.dart';
import 'package:tachyon_proxy/features/profiles/custom_balancer_sheet.dart';
import 'package:tachyon_proxy/features/rules/routing_sections_view.dart';

void main() {
  const sampleProfiles = <Profile>[
    Profile(
      id: 'p-de',
      name: 'DE Frankfurt',
      type: 'vless',
      server: 'de.example.com',
      port: 443,
      uuid: '11111111-1111-1111-1111-111111111111',
      subscriptionId: 'sub-a',
    ),
    Profile(
      id: 'p-ru',
      name: 'RU Moscow',
      type: 'vless',
      server: 'ru.example.com',
      port: 443,
      uuid: '22222222-2222-2222-2222-222222222222',
      subscriptionId: 'sub-a',
    ),
    Profile(
      id: 'p-manual',
      name: 'NL Manual',
      type: 'trojan',
      server: 'nl.example.com',
      port: 443,
      password: 'secret',
    ),
  ];

  const sampleSub = SubscriptionEntry(
    id: 'sub-a',
    url: 'https://sub.example.com/a',
    name: 'Sub A',
  );

  test('AppSettings & SettingsStore persist customBalancers and routingSections',
      () async {
    final dir = await Directory.systemTemp.createTemp('tachyon-studio-store-');
    addTearDown(() async {
      if (await dir.exists()) await dir.delete(recursive: true);
    });

    final store = SettingsStore(directory: dir.path);
    const settings = AppSettings(
      profiles: sampleProfiles,
      subscriptions: [sampleSub],
      selectedProfileId: 'bal:eu',
      customBalancers: [
        CustomBalancer(
          id: 'eu',
          name: 'EU Fast',
          subscriptionIds: ['sub-a'],
          profileIds: ['p-manual'],
          includeRegex: 'DE|NL',
          mode: 'throughput',
          probeUrl: 'https://www.youtube.com/generate_204',
          interval: '1m',
          pool: 2,
          fallbackTarget: 'direct',
        ),
      ],
      routingSections: [
        RoutingSection(
          id: 's1',
          name: 'Video',
          matchMode: 'all',
          conditions: [
            SectionCondition(
              id: 'c1',
              type: 'domain_suffix',
              value: 'youtube.com, googlevideo.com',
            ),
            SectionCondition(
              id: 'c2',
              type: 'network',
              value: 'udp',
            ),
          ],
          target: 'bal:eu',
        ),
      ],
    );

    await store.save(settings);
    final loaded = await store.load();
    expect(loaded.customBalancers, hasLength(1));
    expect(loaded.customBalancers.first.name, 'EU Fast');
    expect(loaded.customBalancers.first.mode, 'throughput');
    expect(loaded.customBalancers.first.fallbackTarget, 'direct');
    expect(loaded.routingSections, hasLength(1));
    expect(loaded.routingSections.first.matchMode, 'all');
    expect(loaded.routingSections.first.conditions, hasLength(2));
    expect(loaded.selectedProfile?.id, 'bal:eu');
    expect(loaded.selectedProfile?.name, 'EU Fast');
  });

  test('RuntimeConfig compiles custom balancer pool, sections and avoids fallback cycles',
      () {
    const balEu = CustomBalancer(
      id: 'eu',
      name: 'EU Pool',
      subscriptionIds: ['sub-a'],
      profileIds: ['p-manual'],
      includeRegex: 'DE|NL',
      mode: 'throughput',
      probeUrl: 'https://www.youtube.com/generate_204',
      interval: '1m',
      pool: 2,
    );
    const balA = CustomBalancer(
      id: 'a',
      name: 'Cycle A',
      mode: 'priority',
      fallbackTarget: 'bal:b',
    );
    const balB = CustomBalancer(
      id: 'b',
      name: 'Cycle B',
      mode: 'priority',
      fallbackTarget: 'bal:a',
    );

    final cfg = RuntimeConfig(
      profile: const Profile(
        id: 'bal:eu',
        name: 'EU Pool',
        type: 'urltest',
        server: 'balancer',
        port: 443,
      ),
      routingMode: RoutingMode.rules,
      dns: const DnsSettings(fakeIp: true),
      ruleSets: const [
        RuleSetEntry(
          id: 'media_yt',
          title: 'YouTube',
          path: '/tmp/media_yt.trs',
          enabled: true,
        ),
      ],
      subscriptions: const [],
      allSubscriptions: const [sampleSub],
      extraProfiles: sampleProfiles,
      customBalancers: const [balEu, balA, balB],
      routingSections: const [
        RoutingSection(
          id: 'sec-all',
          name: 'YT UDP',
          matchMode: 'all',
          conditions: [
            SectionCondition(
              id: 'c1',
              type: 'rule_set',
              value: 'media_yt',
            ),
            SectionCondition(
              id: 'c2',
              type: 'port',
              value: '443, 27000:27050',
            ),
            SectionCondition(
              id: 'c3',
              type: 'network',
              value: 'udp',
            ),
            SectionCondition(
              id: 'c4',
              type: 'package_name',
              value: 'com.google.android.youtube',
            ),
          ],
          target: 'bal:eu',
        ),
        RoutingSection(
          id: 'sec-desync',
          name: 'Custom Desync',
          matchMode: 'any',
          conditions: [
            SectionCondition(
              id: 'c5',
              type: 'domain_suffix',
              value: 'example.org',
            ),
            SectionCondition(
              id: 'c6',
              type: 'wifi_ssid',
              value: 'Office-5G',
            ),
          ],
          target: 'desync',
          desyncPreset: 'fake_disorder',
        ),
        RoutingSection(
          id: 'sec-cycle',
          name: 'Cycle test',
          matchMode: 'any',
          conditions: [
            SectionCondition(
              id: 'c7',
              type: 'domain',
              value: 'cycle.example',
            ),
          ],
          target: 'bal:a',
        ),
      ],
    );

    final encoded = jsonDecode(cfg.encode()) as Map<String, dynamic>;
    final outbounds =
        (encoded['outbounds'] as List).cast<Map<String, dynamic>>();
    final proxy = outbounds.firstWhere((o) => o['tag'] == 'proxy');
    expect(proxy['type'], 'urltest');
    expect(proxy['mode'], 'throughput');
    expect(proxy['url'], 'https://www.youtube.com/generate_204');
    expect(proxy['interval'], '1m');
    expect((proxy['outbounds'] as List).length, 2);

    final desyncSec = outbounds.firstWhere((o) => o['tag'] == 'desync-sec-sec-desync');
    expect(desyncSec['type'], 'desync');
    expect(desyncSec['preset'], 'fake_disorder');

    final rules =
        ((encoded['route'] as Map<String, dynamic>)['rules'] as List)
            .cast<Map<String, dynamic>>();
    final allRule = rules.firstWhere(
      (r) =>
          r['outbound'] == 'bal-eu' &&
          r['rule_set'] is List &&
          r['port'] is List,
    );
    expect(allRule['port'], equals([443]));
    expect(allRule['port_range'], equals(['27000:27050']));
    expect(allRule['network'], equals(['udp']));
    expect(allRule['package_name'], equals(['com.google.android.youtube']));

    expect(
      rules.any(
        (r) =>
            r['outbound'] == 'desync-sec-sec-desync' &&
            r['domain_suffix'] is List,
      ),
      isTrue,
    );
    expect(
      rules.any(
        (r) =>
            r['outbound'] == 'desync-sec-sec-desync' &&
            r['wifi_ssid'] is List,
      ),
      isTrue,
    );
  });

  test('AppController removeCustomBalancer cleans up all references', () async {
    final dir = await Directory.systemTemp.createTemp('tachyon-studio-ctl-');
    addTearDown(() async {
      if (await dir.exists()) await dir.delete(recursive: true);
    });
    final controller = AppController(
      store: SettingsStore(directory: dir.path),
      bridge: CoreBridge.instance,
      lists: ListsRepository(directory: dir.path),
    );
    addTearDown(controller.dispose);

    await controller.addProfile(sampleProfiles.first);
    final bal = await controller.saveCustomBalancer(
      const CustomBalancer(
        id: 'b1',
        name: 'Pool 1',
        profileIds: ['p-de'],
      ),
    );
    await controller.selectProfile('bal:${bal.id}');
    await controller.setServiceRoute('youtube', 'bal:${bal.id}');
    await controller.saveRoutingSection(
      RoutingSection(
        id: 'sec1',
        name: 'Sec',
        conditions: const [
          SectionCondition(id: 'c1', type: 'domain_suffix', value: 'x.com'),
        ],
        target: 'bal:${bal.id}',
      ),
    );

    await controller.removeCustomBalancer(bal.id);
    expect(controller.settings.customBalancers, isEmpty);
    expect(controller.settings.selectedProfileId, isNot('bal:${bal.id}'));
    expect(controller.settings.serviceRoutes.containsKey('youtube'), isFalse);
    expect(controller.settings.routingSections.first.target, 'proxy');
  });

  testWidgets('CustomBalancersSection and RoutingSectionsSection open editors',
      (tester) async {
    const channel = MethodChannel('app.tachyon.proxy/vpn');
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      channel,
      (call) async => null,
    );
    addTearDown(() {
      tester.binding.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null);
    });

    final dir = Directory.systemTemp.createTempSync('tachyon-studio-ui-');
    addTearDown(() {
      if (dir.existsSync()) dir.deleteSync(recursive: true);
    });

    final controller = AppController(
      store: SettingsStore(directory: dir.path),
      bridge: CoreBridge.instance,
      lists: ListsRepository(directory: dir.path),
    );
    addTearDown(controller.dispose);

    await tester.pumpWidget(
      AppScope(
        controller: controller,
        child: MaterialApp(
          theme: TachyonTheme.dark(),
          home: Scaffold(
            body: ListView(
              children: [
                CustomBalancersSection(controller: controller),
                RoutingSectionsSection(controller: controller),
              ],
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Балансировщики'), findsOneWidget);
    expect(find.text('Секции маршрутизации'), findsOneWidget);

    await tester.tap(find.text('Создать'));
    await tester.pumpAndSettle();
    expect(find.text('Новый балансировщик'), findsOneWidget);
    final sheetScrollable = find
        .descendant(
          of: find.byType(BottomSheet),
          matching: find.byType(Scrollable),
        )
        .first;
    await tester.scrollUntilVisible(
      find.text('Отмена'),
      300,
      scrollable: sheetScrollable,
    );
    await tester.tap(find.text('Отмена'));
    await tester.pumpAndSettle();

    await tester.tap(find.text('Создать секцию'));
    await tester.pumpAndSettle();
    expect(find.text('Новая секция'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
