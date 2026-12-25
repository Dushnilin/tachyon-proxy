import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tachyon_proxy/app/app.dart';
import 'package:tachyon_proxy/app/theme/app_theme.dart';
import 'package:tachyon_proxy/core/app_controller.dart';
import 'package:tachyon_proxy/core/models/app_rules.dart';
import 'package:tachyon_proxy/core/models/runtime_config.dart';
import 'package:tachyon_proxy/core/services/core_bridge.dart';
import 'package:tachyon_proxy/core/services/lists_repository.dart';
import 'package:tachyon_proxy/core/services/settings_store.dart';
import 'package:tachyon_proxy/features/apps/apps_screen.dart';

class _InMemorySettingsStore extends SettingsStore {
  _InMemorySettingsStore({required super.directory});

  AppSettings _mem = const AppSettings();

  @override
  Future<AppSettings> load() async => _mem;

  @override
  Future<void> save(AppSettings settings) async {
    _mem = settings;
  }
}

void main() {
  testWidgets(
      'AppsScreen shows checkboxes in allow/deny modes, toggles appPackages, and renders bal:<id> target',
      (tester) async {
    const channel = MethodChannel('app.tachyon.proxy/vpn');
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      channel,
      (call) async {
        return switch (call.method) {
          'apps' => <Map<String, Object>>[
              {
                'package': 'com.android.chrome',
                'label': 'Chrome',
                'system': false,
              },
              {
                'package': 'org.telegram.messenger',
                'label': 'Telegram',
                'system': false,
              },
            ],
          'appIcon' => null,
          'coreVersion' => '0.7.8-beta.9',
          'wifiInfo' => <String, dynamic>{},
          'networkType' => 'wifi',
          'setNetworkState' => true,
          'setUidPackages' => 2,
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

    final dir = Directory.systemTemp.createTempSync('tachyon-apps-ui-');
    addTearDown(() {
      if (dir.existsSync()) dir.deleteSync(recursive: true);
    });

    final store = _InMemorySettingsStore(directory: dir.path);
    final controller = AppController(
      store: store,
      bridge: CoreBridge.instance,
      lists: ListsRepository(directory: dir.path),
    );
    addTearDown(controller.dispose);

    await tester.pumpWidget(
      AppScope(
        controller: controller,
        child: MaterialApp(
          theme: TachyonTheme.dark(),
          home: const AppsScreen(),
        ),
      ),
    );
    await tester.pumpAndSettle();

    // В режиме AppsMode.all чекбоксы скрыты.
    expect(find.byType(Checkbox), findsNothing);

    // Переключаемся в AppsMode.allow -> появляются чекбоксы и счётчик.
    await controller.setAppsMode(AppsMode.allow);
    await tester.pumpAndSettle();
    expect(find.byType(Checkbox), findsNWidgets(2));
    expect(
      find.textContaining('отмеченные приложения (0)'),
      findsOneWidget,
    );

    // Тап по первому чекбоксу добавляет приложение в appPackages.
    await tester.tap(find.byType(Checkbox).first);
    await tester.pumpAndSettle();
    expect(controller.settings.appPackages, contains('com.android.chrome'));
    expect(
      find.textContaining('отмеченные приложения (1)'),
      findsOneWidget,
    );

    // Переключаемся в AppsMode.deny -> чекбоксы остаются видны, текст меняется.
    await controller.setAppsMode(AppsMode.deny);
    await tester.pumpAndSettle();
    expect(find.byType(Checkbox), findsNWidgets(2));
    expect(find.text('Исключено из туннеля: 1'), findsOneWidget);

    // Проверяем отображение пользовательского балансировщика bal:<id> в _AppTile.
    const bal = CustomBalancer(
      id: 'eu-pool',
      name: 'EU Pool',
    );
    await controller.saveCustomBalancer(bal);
    await controller.setAppRoute('org.telegram.messenger', 'bal:eu-pool');
    await tester.pumpAndSettle();
    expect(find.byIcon(Icons.tune_rounded), findsOneWidget);
    expect(find.textContaining('EU Pool'), findsOneWidget);
  });

  test('AppController start passes allowedApps including non-direct appRoutes and excluding direct',
      () async {
    const channel = MethodChannel('app.tachyon.proxy/vpn');
    List<String>? capturedAllowed;
    List<String>? capturedDisallowed;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'start') {
        final args = (call.arguments as Map).cast<String, Object?>();
        capturedAllowed =
            (args['allowedApps'] as List?)?.cast<String>() ?? const [];
        capturedDisallowed =
            (args['disallowedApps'] as List?)?.cast<String>() ?? const [];
        return null;
      }
      return switch (call.method) {
        'coreVersion' => '0.7.8-beta.9',
        'wifiInfo' => <String, dynamic>{},
        'networkType' => 'wifi',
        'setNetworkState' => true,
        'setUidPackages' => 0,
        _ => null,
      };
    });
    addTearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null);
    });

    final dir = Directory.systemTemp.createTempSync('tachyon-apps-allow-');
    addTearDown(() {
      if (dir.existsSync()) dir.deleteSync(recursive: true);
    });

    final store = SettingsStore(directory: dir.path);
    const vless = Profile(
      id: 'p1',
      name: 'Test Node',
      type: 'vless',
      server: 'example.com',
      port: 443,
      uuid: '6259d517-551f-4902-ae1c-86073deb2a25',
      sni: 'example.com',
      extra: {'security': 'tls'},
    );
    await store.save(
      const AppSettings(
        profiles: [vless],
        selectedProfileId: 'p1',
        appsMode: AppsMode.allow,
        appPackages: ['com.android.chrome', 'ru.sberbankmobile'],
        appRoutes: {
          'org.telegram.messenger': 'desync',
          'ru.sberbankmobile': 'direct',
        },
      ),
    );

    final controller = AppController(
      store: store,
      bridge: CoreBridge.instance,
      lists: ListsRepository(directory: dir.path),
    );
    addTearDown(controller.dispose);
    await controller.bootstrap();
    await controller.toggleTunnel();

    expect(
      capturedAllowed,
      unorderedEquals(['com.android.chrome', 'org.telegram.messenger']),
    );
    expect(capturedDisallowed, isEmpty);
  });
}
