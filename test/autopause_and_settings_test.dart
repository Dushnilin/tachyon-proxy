import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tachyon_proxy/app/app.dart';
import 'package:tachyon_proxy/app/theme/app_theme.dart';
import 'package:tachyon_proxy/core/app_controller.dart';
import 'package:tachyon_proxy/core/services/core_bridge.dart';
import 'package:tachyon_proxy/core/services/lists_repository.dart';
import 'package:tachyon_proxy/core/services/settings_store.dart';
import 'package:tachyon_proxy/features/settings/settings_subscreens.dart';
import 'package:tachyon_proxy/features/settings/settings_tab.dart';

void main() {
  test('SettingsStore syncs homeWifiMode, SSIDs and BSSIDs to tachyon-wifi.json',
      () async {
    final dir = await Directory.systemTemp.createTemp('tachyon-wifi-test-');
    addTearDown(() async {
      if (await dir.exists()) await dir.delete(recursive: true);
    });

    final store = SettingsStore(directory: dir.path);
    const settings = AppSettings(
      homeWifiMode: true,
      trustedWifiSsids: ['Home-5G'],
      trustedWifiBssids: ['aa:bb:cc:dd:ee:ff'],
    );
    await store.save(settings);

    final wifiFile = File('${dir.path}/tachyon-wifi.json');
    expect(await wifiFile.exists(), isTrue);
    final decoded =
        jsonDecode(await wifiFile.readAsString()) as Map<String, dynamic>;
    expect(decoded['homeWifiMode'], isTrue);
    expect(decoded['trustedWifiSsids'], equals(['Home-5G']));
    expect(decoded['trustedWifiBssids'], equals(['aa:bb:cc:dd:ee:ff']));
  });

  testWidgets('SettingsTab renders 5 grouped sections and opens subscreens',
      (tester) async {
    const channel = MethodChannel('app.tachyon.proxy/vpn');
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      channel,
      (call) async {
        return switch (call.method) {
          'coreVersion' => '0.7.8-beta.3',
          'wifiInfo' => <String, dynamic>{},
          'networkType' => 'wifi',
          'setNetworkState' => true,
          _ => null,
        };
      },
    );
    addTearDown(() {
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        channel,
        null,
      );
    });

    final dir = Directory.systemTemp.createTempSync('tachyon-settings-ui-');
    addTearDown(() {
      if (dir.existsSync()) dir.deleteSync(recursive: true);
    });

    final controller = AppController(
      store: SettingsStore(directory: dir.path),
      bridge: CoreBridge.instance,
      lists: ListsRepository(directory: dir.path),
    );
    addTearDown(controller.dispose);

    Widget wrap(Widget child) => AppScope(
          controller: controller,
          child: MaterialApp(
            theme: TachyonTheme.dark(),
            home: child,
          ),
        );

    await tester.pumpWidget(wrap(const SettingsTab()));
    await tester.pumpAndSettle();

    expect(find.text('Подключение и маршрутизация'), findsOneWidget);
    expect(find.text('Сеть и автоматизация'), findsOneWidget);
    expect(find.text('Диагностика и журнал'), findsOneWidget);
    await tester.scrollUntilVisible(
      find.text('Обновления и резервная копия'),
      300,
    );
    expect(find.text('Обновления и резервная копия'), findsOneWidget);
    await tester.scrollUntilVisible(find.text('Приложение'), 300);
    expect(find.text('Приложение'), findsOneWidget);

    for (final screen in const <Widget>[
      TunnelNetworkSettingsScreen(),
      HomeWifiSettingsScreen(),
      TransportAutomationScreen(),
      UpdatesSettingsScreen(),
      MaintenanceSettingsScreen(),
    ]) {
      await tester.pumpWidget(wrap(screen));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    }
  });
}
