import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../core/app_controller.dart';
import '../core/l10n/app_locale.dart';
import '../features/home/home_tab.dart';
import '../features/profiles/profiles_tab.dart';
import '../features/rules/rules_tab.dart';
import '../features/settings/settings_tab.dart';
import 'theme/app_theme.dart';

/// Доступ к контроллеру состояния из любого места дерева виджетов.
class AppScope extends InheritedNotifier<AppController> {
  const AppScope({
    super.key,
    required AppController controller,
    required super.child,
  }) : super(notifier: controller);

  /// Контроллер; подписка на изменения происходит автоматически.
  static AppController of(BuildContext context) {
    final scope = context.dependOnInheritedWidgetOfExactType<AppScope>();
    assert(scope != null, 'AppScope не найден в дереве виджетов');
    return scope!.notifier!;
  }

  /// Контроллер без подписки: для действий и вызовов.
  static AppController read(BuildContext context) {
    final scope = context.getInheritedWidgetOfExactType<AppScope>();
    assert(scope != null, 'AppScope не найден в дереве виджетов');
    return scope!.notifier!;
  }
}

/// Корень приложения: тема, тема оформления и навигация.
class TachyonApp extends StatelessWidget {
  const TachyonApp({super.key, required this.controller});

  final AppController controller;

  @override
  Widget build(BuildContext context) {
    return AppScope(
      controller: controller,
      child: ValueListenableBuilder<String>(
        valueListenable: AppLocale.localeNotifier,
        builder: (context, _, _) => ValueListenableBuilder<String>(
          valueListenable: controller.themeModeNotifier,
          child: const RootShell(),
          builder: (context, themeMode, home) {
            final isDark = themeMode != 'light';
            return MaterialApp(
              title: 'Tachyon',
              debugShowCheckedModeBanner: false,
              theme: isDark ? TachyonTheme.dark() : TachyonTheme.light(),
            shortcuts: <ShortcutActivator, Intent>{
              ...WidgetsApp.defaultShortcuts,
              // Пульт Android TV / D-pad центральная клавиша OK (KEYCODE_DPAD_CENTER / BUTTON_A / ENTER)
              const SingleActivator(LogicalKeyboardKey.select):
                  const ActivateIntent(),
              const SingleActivator(LogicalKeyboardKey.gameButtonA):
                  const ActivateIntent(),
              const SingleActivator(LogicalKeyboardKey.numpadEnter):
                  const ActivateIntent(),
              const SingleActivator(LogicalKeyboardKey.enter):
                  const ActivateIntent(),
            },
            home: home,
          );
          },
        ),
      ),
    );
  }
}

/// Оболочка приложения: четыре раздела в нижней навигации.
class RootShell extends StatefulWidget {
  const RootShell({super.key});

  @override
  State<RootShell> createState() => _RootShellState();
}

class _RootShellState extends State<RootShell> with WidgetsBindingObserver {
  static const List<Widget> _pages = [
    HomeTab(),
    ProfilesTab(),
    RulesTab(),
    SettingsTab(),
  ];

  int _index = 0;
  String _lastCheckedClip = '';

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      AppScope.read(context).startTrafficPolling();
      _checkClipboard();
    });
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (!mounted) return;
    final controller = AppScope.read(context);
    if (state == AppLifecycleState.resumed) {
      controller.startTrafficPolling();
      unawaited(controller.onAppResumed());
      _checkClipboard();
    } else if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.detached) {
      controller.stopTrafficPolling();
    }
  }

  Future<void> _checkClipboard() async {
    try {
      final clip = await Clipboard.getData(Clipboard.kTextPlain);
      final raw = clip?.text?.trim() ?? '';
      if (raw.isEmpty || raw == _lastCheckedClip) return;
      _lastCheckedClip = raw;

      final lower = raw.toLowerCase();
      final isLink = lower.startsWith('http://') ||
          lower.startsWith('https://') ||
          lower.startsWith('happ://') ||
          lower.startsWith('v2raytun://') ||
          lower.startsWith('incy://') ||
          lower.startsWith('sub://') ||
          lower.startsWith('ssd://') ||
          lower.startsWith('ssconf://') ||
          lower.startsWith('shadowrocket://') ||
          lower.startsWith('nekobox://') ||
          lower.startsWith('amnezia://') ||
          lower.startsWith('clash-verge://') ||
          lower.startsWith('vless://') ||
          lower.startsWith('vmess://') ||
          lower.startsWith('trojan://') ||
          lower.startsWith('ss://') ||
          lower.startsWith('hy2://') ||
          lower.startsWith('hysteria2://') ||
          lower.startsWith('tuic://') ||
          lower.startsWith('anytls://');

      if (!isLink || !mounted) return;

      final controller = AppScope.read(context);
      final alreadySub = controller.settings.subscriptions.any((s) => s.url == raw);
      if (alreadySub) return;

      final preview = raw.length > 40 ? '${raw.substring(0, 40)}...' : raw;

      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          duration: const Duration(seconds: 8),
          behavior: SnackBarBehavior.floating,
          content: Text(
            'В буфере обнаружена ссылка:\n$preview',
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
          ),
          action: SnackBarAction(
            label: 'Импортировать',
            onPressed: () async {
              final added = await controller.importProfiles(raw);
              if (!mounted) return;
              final msg = switch (added) {
                -1 => 'Подписка добавлена — загрузка серверов...',
                0 => controller.lastError.isNotEmpty
                    ? controller.lastError
                    : 'Не удалось распознать ссылку',
                _ => 'Добавлено профилей: $added',
              };
              ScaffoldMessenger.of(context).showSnackBar(
                SnackBar(content: Text(msg)),
              );
            },
          ),
        ),
      );
    } catch (_) {}
  }

  @override
  Widget build(BuildContext context) {
    final controller = AppScope.of(context);
    final notice = controller.consumeImportNotice();
    if (notice != null && notice.isNotEmpty) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        ScaffoldMessenger.maybeOf(context)?.showSnackBar(
          SnackBar(content: Text(notice)),
        );
      });
    }

    return Scaffold(
      body: IndexedStack(index: _index, children: _pages),
      bottomNavigationBar: NavigationBar(
        selectedIndex: _index,
        onDestinationSelected: (index) => setState(() => _index = index),
        destinations: [
          NavigationDestination(
            icon: const Icon(Icons.bolt_outlined),
            selectedIcon: const Icon(Icons.bolt_rounded),
            label: AppLocale.tr('Туннель', 'Tunnel'),
          ),
          NavigationDestination(
            icon: const Icon(Icons.dns_outlined),
            selectedIcon: const Icon(Icons.dns),
            label: AppLocale.tr('Профили', 'Profiles'),
          ),
          NavigationDestination(
            icon: const Icon(Icons.rule_folder_outlined),
            selectedIcon: const Icon(Icons.rule_folder),
            label: AppLocale.tr('Правила', 'Rules'),
          ),
          NavigationDestination(
            icon: const Icon(Icons.tune_outlined),
            selectedIcon: const Icon(Icons.tune),
            label: AppLocale.tr('Настройки', 'Settings'),
          ),
        ],
      ),
    );
  }
}
