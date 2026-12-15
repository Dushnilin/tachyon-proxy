import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tachyon_proxy/app/app.dart';
import 'package:tachyon_proxy/app/theme/app_theme.dart';
import 'package:tachyon_proxy/core/app_controller.dart';
import 'package:tachyon_proxy/core/services/core_bridge.dart';
import 'package:tachyon_proxy/core/services/lists_repository.dart';
import 'package:tachyon_proxy/core/services/settings_store.dart';
import 'package:tachyon_proxy/features/profiles/profiles_tab.dart';
import 'package:tachyon_proxy/features/vps/vps_ssh.dart';

class _VpsTestController extends AppController {
  _VpsTestController()
    : super(
        store: SettingsStore(directory: ''),
        bridge: CoreBridge.instance,
        lists: ListsRepository(directory: ''),
      );

  @override
  Future<int> fetchSubscription(String subId) async => 0;
}

void main() {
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
          theme: TachyonTheme.dark(),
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
