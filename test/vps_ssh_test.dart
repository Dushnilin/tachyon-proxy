import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tachyon_proxy/app/app.dart';
import 'package:tachyon_proxy/app/theme/app_theme.dart';
import 'package:tachyon_proxy/core/app_controller.dart';
import 'package:tachyon_proxy/core/services/cancellation_token.dart';
import 'package:tachyon_proxy/core/services/core_bridge.dart';
import 'package:tachyon_proxy/core/services/lists_repository.dart';
import 'package:tachyon_proxy/core/services/settings_store.dart';
import 'package:tachyon_proxy/features/profiles/profiles_tab.dart';
import 'package:tachyon_proxy/features/vps/vps_inventory.dart';
import 'package:tachyon_proxy/features/vps/vps_ssh.dart';

class _VpsTestController extends AppController {
  _VpsTestController()
    : super(
        store: SettingsStore(directory: ''),
        bridge: CoreBridge.instance,
        lists: ListsRepository(directory: ''),
      );

  int fetchedNodes = 1;

  @override
  Future<int> fetchSubscription(
    String subId, {
    CancellationToken? cancelToken,
  }) async => fetchedNodes;
}

void main() {
  test('matches each VPS subscription URL to the reported HTTPS port', () {
    final token = 'a' * 48;
    final primary = 'https://8.8.4.4:8443/sub/$token';
    final reply = {
      'STATUS': 'subscriptions',
      'PORT': '8443',
      'PRIMARY': primary,
      'BACKUP': primary,
      'PREVIOUS': primary,
    };
    final result = VpsResult.fromReply(reply, '8.8.4.4', 'fingerprint');
    expect(result.publicPort, 8443);
    expect(result.primary, primary);
    expect(
      VpsResult.fromReply({'STATUS': 'ready'}, '8.8.4.4', '').publicPort,
      443,
    );
    for (final url in [
      'https://8.8.4.4/sub/$token',
      'https://8.8.4.4:9443/sub/$token',
      'https://8.8.8.8:8443/sub/$token',
    ]) {
      expect(
        () => VpsResult.fromReply({...reply, 'PRIMARY': url}, '8.8.4.4', ''),
        throwsA(isA<VpsFailure>()),
      );
    }
    expect(
      () => VpsResult.fromReply({...reply, 'PORT': '65536'}, '8.8.4.4', ''),
      throwsA(isA<VpsFailure>()),
    );
    expect(
      VpsAdminInfo.parse(VpsAdminAction.issue, '8.8.4.4', [
        'VPS_GUEST $primary',
      ], publicPort: 8443).guestUrl,
      primary,
    );
    expect(
      () => VpsAdminInfo.parse(VpsAdminAction.issue, '8.8.4.4', [
        'VPS_GUEST $primary',
      ]),
      throwsA(isA<VpsFailure>()),
    );
  });

  test('uses recognized server reasons only for preflight failures', () {
    expect(
      VpsFailure.fromReply('preflight', 'existing_tachyon').code,
      'existing_tachyon',
    );
    expect(
      VpsFailure.fromReply('preflight', 'tcp_ports_busy').code,
      'tcp_ports_busy',
    );
    expect(
      VpsFailure.fromReply('preflight', 'unexpected detail').code,
      'preflight',
    );
    expect(VpsFailure.fromReply('preflight', null).code, 'preflight');
    expect(
      VpsFailure.fromReply('services', 'existing_tachyon').code,
      'services',
    );
  });

  test(
    'admin operations use the bundled installer guard and validated names',
    () {
      final installer = File('assets/vps/deploy.sh').readAsStringSync();
      final admin = File('assets/vps/admin.sh').readAsStringSync();
      final script = VpsAdminAction.restore.script(
        installer,
        admin,
        'Alice,Bob-2',
      );
      const guard = r'    if [[ -n $app_action ]]; then recover_rotation; fi';
      expect(
        script,
        contains('$guard\n$admin\nadmin restore Alice,Bob-2\nexit 0'),
      );
      for (final bad in [
        'Alice,Alice',
        'Alice;id',
        ',Alice',
        'Alice, Bob',
        'x' * 32,
        'Alice\n',
      ]) {
        expect(
          () => VpsAdminAction.restore.script(installer, admin, bad),
          throwsA(isA<VpsFailure>()),
        );
      }
      expect(
        () => VpsAdminAction.update.script(installer, admin, 'v1'),
        throwsA(isA<VpsFailure>()),
      );
    },
  );

  test('admin replies require a roster, validate URLs and distinguish missing usage from zero', () {
    final list = VpsAdminInfo.parse(VpsAdminAction.list, '8.8.4.4', [
      'VPS_NAMES Alice,Bob',
      'VPS_CORE 0.7.6',
      'VPS_BYTES 18446744073709551615 22',
      'VPS_USAGE Alice 0 42',
      'VPS_USAGE Unknown 7 8',
    ]);
    expect(list.guests, ['Alice', 'Bob']);
    expect(list.usage['Alice']?.received, BigInt.zero);
    expect(list.usage['Alice']?.sent, BigInt.from(42));
    expect(list.usage['Bob'], isNull);
    expect(list.usage['Unknown'], isNull);
    expect(list.interfaceBytes?.received, BigInt.parse('18446744073709551615'));
    expect(
      () => VpsAdminInfo.parse(VpsAdminAction.list, '8.8.4.4', [
        'VPS_CORE 0.7.6',
      ]),
      throwsA(isA<VpsFailure>()),
    );
    final token = 'a' * 48;
    expect(
      VpsAdminInfo.parse(VpsAdminAction.issue, '8.8.4.4', [
        'VPS_GUEST https://8.8.4.4/sub/$token',
      ]).guestUrl,
      'https://8.8.4.4/sub/$token',
    );
    expect(
      () => VpsAdminInfo.parse(VpsAdminAction.issue, '8.8.4.4', [
        'VPS_GUEST https://1.1.1.1/sub/$token',
      ]),
      throwsA(isA<VpsFailure>()),
    );
    expect(
      VpsAdminInfo.parse(VpsAdminAction.update, '8.8.4.4', [
        'VPS_DONE current',
      ]).current,
      isTrue,
    );
    expect(
      () => VpsAdminInfo.parse(VpsAdminAction.revoke, '8.8.4.4', [
        'VPS_DONE current',
      ]),
      throwsA(isA<VpsFailure>()),
    );
  });

  test('server inventory stores SSH connection fields only and deduplicates entries', () async {
    final directory = await Directory.systemTemp.createTemp(
      'tachyon-vps-servers-',
    );
    addTearDown(() => directory.delete(recursive: true));
    final inventory = VpsInventory(directory.path);
    final first = VpsHost('8.8.4.4', 'root', '22');
    await inventory.remember(first);
    await inventory.remember(VpsHost('1.1.1.1', 'user', '2222'));
    await inventory.remember(first);
    final restored = await VpsInventory(directory.path).read();
    expect(restored.map((host) => host.endpoint), [
      '8.8.4.4:22',
      '1.1.1.1:2222',
    ]);
    final file = File('${directory.path}/vps-servers.json');
    expect(
      await file.readAsString(),
      '[{"address":"8.8.4.4","login":"root","port":22},{"address":"1.1.1.1","login":"user","port":2222}]',
    );
  });

  testWidgets('Profiles opens VPS setup and validates the address before SSH', (
    tester,
  ) async {
    final controller = AppController(
      store: SettingsStore(directory: ''),
      bridge: CoreBridge.instance,
      lists: ListsRepository(directory: ''),
    );
    addTearDown(controller.dispose);
    await tester.pumpWidget(
      AppScope(
        controller: controller,
        child: MaterialApp(
          theme: TachyonTheme.dark().copyWith(platform: TargetPlatform.iOS),
          home: const ProfilesTab(),
        ),
      ),
    );
    await tester.tap(find.byTooltip('Дополнительные действия'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Свой VPS'));
    await tester.pumpAndSettle();
    expect(find.text('SSH-пароль'), findsOneWidget);
    expect(
      tester.widget<TextField>(find.byType(TextField).last).obscureText,
      isTrue,
    );
    await tester.tap(find.text('Проверить VPS'));
    await tester.pumpAndSettle();
    expect(find.text('Введите IPv4-адрес VPS.'), findsOneWidget);
    expect(find.text('Установить Tachyon'), findsNothing);
  });

  test('accepts a canonical IPv4 and keeps the SSH port in the identity', () {
    final host = VpsHost(' 203.0.113.1 ', ' root ', '2222');
    expect(host.login, 'root');
    expect(host.endpoint, '203.0.113.1:2222');
    expect(host.isPublicAddress, isFalse);
    expect(VpsHost('10.100.1.1', 'root', '22').isPublicAddress, isFalse);
    expect(VpsHost('8.8.4.4', 'root', '22').isPublicAddress, isTrue);
    expect(
      () => VpsHost('203.0.113.1; id', 'root', '22'),
      throwsA(isA<VpsFailure>()),
    );
    expect(
      () => VpsHost('203.0.113.1', 'root', '65536'),
      throwsA(isA<VpsFailure>()),
    );
  });

  test(
    'recovers the existing profile when an earlier rotation response was lost',
    () async {
      final controller = _VpsTestController();
      addTearDown(controller.dispose);
      const binding = '203.0.113.1@SHA256:fixture/primary';
      const old = 'https://203.0.113.1/sub/old';
      const current = 'https://203.0.113.1/sub/current';
      await controller.importVpsSubscription(old, binding: binding);
      final original = controller.settings.subscriptions.single;
      await controller.editSubscription(
        original.id,
        name: 'Мой VPS',
        autoUpdateHours: 8,
      );
      await controller.importVpsSubscription(
        current,
        binding: binding,
        existingOnly: true,
      );
      await controller.importVpsSubscription(current, binding: binding);
      final imported = controller.settings.subscriptions.single;
      expect(imported.id, original.id);
      expect(imported.name, 'Мой VPS');
      expect(imported.autoUpdateHours, 8);
      expect(imported.url, current);
      expect(imported.vpsBinding, binding);
    },
  );

  test('keeps the previous VPS link when the new feed fails to load', () async {
    final controller = _VpsTestController();
    addTearDown(controller.dispose);
    const binding = '203.0.113.1@SHA256:fixture/primary';
    const old = 'https://203.0.113.1:8443/sub/old';
    const next = 'https://203.0.113.1:8443/sub/new';
    await controller.importVpsSubscription(old, binding: binding);
    final original = controller.settings.subscriptions.single;

    controller.fetchedNodes = 0;
    await controller.importVpsSubscription(
      next,
      binding: binding,
      existingOnly: true,
    );
    expect(controller.settings.subscriptions.single, same(original));

    controller.fetchedNodes = 1;
    await controller.importVpsSubscription(next, binding: binding);
    final recovered = controller.settings.subscriptions.single;
    expect(recovered.id, original.id);
    expect(recovered.url, next);
  });

  test(
    'keeps pins scoped by port and requires explicit key replacement',
    () async {
      final directory = await Directory.systemTemp.createTemp(
        'tachyon-vps-pins-',
      );
      addTearDown(() => directory.delete(recursive: true));
      final keys = VpsHostKeys(directory.path);
      await keys.save('203.0.113.1:22', 'SHA256:first');
      await keys.save('203.0.113.1:2222', 'SHA256:other');
      await expectLater(
        keys.save('203.0.113.1:22', 'SHA256:replacement'),
        throwsA(isA<VpsFailure>()),
      );
      await keys.save(
        '203.0.113.1:22',
        'SHA256:replacement',
        replacing: 'SHA256:first',
      );
      expect(await VpsHostKeys(directory.path).read(), {
        '203.0.113.1:22': 'SHA256:replacement',
        '203.0.113.1:2222': 'SHA256:other',
      });
    },
  );
}
