import 'dart:io' show Platform;
import 'dart:typed_data';

import 'package:flutter/material.dart';

import '../../app/app.dart';
import '../../app/theme/tokens.dart';
import '../../app/widgets/morphe.dart';
import '../../app/widgets/route_target_picker.dart';
import '../../core/app_controller.dart';
import '../../core/models/app_rules.dart';
import '../../core/models/runtime_config.dart';
import '../../core/services/core_bridge.dart';
import '../profiles/custom_balancer_sheet.dart' show showCustomBalancerDialog;
import '../profiles/profiles_tab.dart' show showCombinedGroupDialog;

/// Экран приложений: раздельное туннелирование по приложениям с иконками и шаблонами.
class AppsScreen extends StatefulWidget {
  const AppsScreen({super.key});

  @override
  State<AppsScreen> createState() => _AppsScreenState();
}

class _AppsScreenState extends State<AppsScreen> {
  List<InstalledApp> _allApps = const [];
  bool _loading = true;
  bool _showSystem = false;
  String _query = '';

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _load());
  }

  Future<void> _load() async {
    final controller = AppScope.read(context);
    final apps = await controller.installedApps();
    if (!mounted) return;
    setState(() {
      _allApps = apps;
      _loading = false;
    });
  }

  @override
  Widget build(BuildContext context) {
    final controller = AppScope.of(context);
    final tokens = context.tokens;
    final mode = controller.settings.appsMode;
    final selected = controller.settings.appPackages.toSet();
    final appRoutes = controller.settings.appRoutes;

    final filtered = _allApps.where((app) {
      final hasRule = appRoutes.containsKey(app.packageName) ||
          selected.contains(app.packageName);
      if (!_showSystem && app.system && !hasRule) return false;
      if (_query.isEmpty) return true;
      final q = _query.toLowerCase();
      return app.label.toLowerCase().contains(q) ||
          app.packageName.toLowerCase().contains(q);
    }).toList();

    // Закрепляем приложения с настроенными правилами (и отмеченные в глобальном фильтре) вверху списка
    filtered.sort((a, b) {
      final ra = appRoutes.containsKey(a.packageName)
          ? 0
          : (mode != AppsMode.all && selected.contains(a.packageName) ? 1 : 2);
      final rb = appRoutes.containsKey(b.packageName)
          ? 0
          : (mode != AppsMode.all && selected.contains(b.packageName) ? 1 : 2);
      if (ra != rb) return ra.compareTo(rb);
      return a.label.toLowerCase().compareTo(b.label.toLowerCase());
    });

    return Scaffold(
      backgroundColor: tokens.surface,
      appBar: AppBar(
        title: Row(
          children: [
            const Text('Приложения'),
            if (appRoutes.isNotEmpty) ...[
              const SizedBox(width: Space.sm),
              Pill(
                label: '${appRoutes.length}',
                color: tokens.accent,
                filled: true,
              ),
            ],
          ],
        ),
        actions: [
          FilterChip(
            label: const Text('Системные', style: TextStyle(fontSize: 11.5)),
            selected: _showSystem,
            onSelected: (v) => setState(() => _showSystem = v),
          ),
          const SizedBox(width: Space.md),
        ],
      ),
      body: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(Space.lg, Space.xs, Space.lg, 0),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                TextField(
                  onChanged: (value) => setState(() => _query = value.trim()),
                  style: const TextStyle(fontSize: 13),
                  decoration: const InputDecoration(
                    hintText: 'Поиск по названию или пакету...',
                    prefixIcon: Icon(Icons.search, size: 18),
                    isDense: true,
                  ),
                ),
                const SizedBox(height: Space.sm),
                SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  child: Row(
                    children: [
                      ActionChip(
                        avatar: Icon(Icons.account_balance_outlined,
                            size: 15, color: tokens.warning),
                        label: const Text('Банки и РФ → Напрямую',
                            style: TextStyle(fontSize: 11.5)),
                        onPressed: () async {
                          final n = await controller.applyAppPreset(
                            'ru_direct',
                            _allApps,
                          );
                          if (!context.mounted) return;
                          ScaffoldMessenger.of(context).showSnackBar(
                            SnackBar(
                              content: Text(
                                  'Направлено напрямую российских приложений: $n'),
                            ),
                          );
                        },
                      ),
                      const SizedBox(width: 6),
                      ActionChip(
                        avatar: Icon(Icons.pattern, size: 15, color: tokens.accent),
                        label: const Text('По RegExp пакета',
                            style: TextStyle(fontSize: 11.5)),
                        onPressed: () =>
                            _showAddPackageRegexDialog(context, controller),
                      ),
                      const SizedBox(width: 6),
                      ActionChip(
                        avatar: Icon(Icons.bolt_outlined,
                            size: 15, color: const Color(0xFFFF8C00)),
                        label: const Text('YouTube / Discord → Desync',
                            style: TextStyle(fontSize: 11.5)),
                        onPressed: () async {
                          final n = await controller.applyAppPreset(
                            'yt_discord_desync',
                            _allApps,
                          );
                          if (!context.mounted) return;
                          ScaffoldMessenger.of(context).showSnackBar(
                            SnackBar(
                              content: Text(
                                  'Переведено в режим десинхронизации приложений: $n'),
                            ),
                          );
                        },
                      ),
                      if (appRoutes.isNotEmpty) ...[
                        const SizedBox(width: 6),
                        ActionChip(
                          avatar: Icon(Icons.clear_all,
                              size: 15, color: tokens.danger),
                          label: const Text('Сбросить',
                              style: TextStyle(fontSize: 11.5)),
                          onPressed: () =>
                              controller.applyAppPreset('clear', _allApps),
                        ),
                      ],
                    ],
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: Space.sm),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: Space.lg),
            child: HairlineCard(
              padding: const EdgeInsets.symmetric(
                horizontal: Space.md,
                vertical: Space.xs,
              ),
              child: Row(
                children: [
                  Text('Глобальный фильтр:',
                      style: Theme.of(context).textTheme.bodySmall),
                  const SizedBox(width: Space.sm),
                  Expanded(
                    child: DropdownButtonHideUnderline(
                      child: DropdownButton<AppsMode>(
                        value: mode,
                        isDense: true,
                        isExpanded: true,
                        items: [
                          for (final option in AppsMode.values)
                            DropdownMenuItem(
                              value: option,
                              child: Text(option.label,
                                  style: const TextStyle(fontSize: 13)),
                            ),
                        ],
                        onChanged: (value) {
                          if (value != null) controller.setAppsMode(value);
                        },
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
          if (mode != AppsMode.all)
            Padding(
              padding: const EdgeInsets.fromLTRB(Space.lg, Space.xs, Space.lg, 0),
              child: Align(
                alignment: Alignment.centerLeft,
                child: Text(
                  mode == AppsMode.allow
                      ? 'Через туннель пойдут отмеченные приложения (${selected.length}) и приложения с точечными правилами'
                      : 'Исключено из туннеля: ${selected.length}',
                  style: TextStyle(fontSize: 11.5, color: tokens.muted),
                ),
              ),
            ),
          const SizedBox(height: Space.sm),
          Builder(
            builder: (context) {
              final pkgRegexRules = controller.settings.customRules
                  .where((r) => r.type == 'package_name_regex')
                  .toList(growable: false);
              if (pkgRegexRules.isEmpty) return const SizedBox.shrink();
              return Padding(
                padding: const EdgeInsets.fromLTRB(Space.lg, 0, Space.lg, Space.sm),
                child: Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  children: [
                    for (final rule in pkgRegexRules)
                      InputChip(
                        label: Text(
                          '${rule.value} -> ${routeActionShortLabel(controller, rule.action)}',
                          style: const TextStyle(
                            fontSize: 11.5,
                            fontFamily: 'monospace',
                          ),
                        ),
                        selected: rule.enabled,
                        onSelected: (_) => controller.toggleCustomRule(rule.id),
                        onDeleted: () => controller.removeCustomRule(rule.id),
                      ),
                  ],
                ),
              );
            },
          ),
          Expanded(
            child: _loading
                ? const Center(child: CircularProgressIndicator(strokeWidth: 2))
                : filtered.isEmpty
                    ? EmptyState(
                        icon: Icons.apps_outlined,
                        title: Platform.isIOS
                            ? 'Поприложенная маршрутизация недоступна в iOS'
                            : 'Приложения не найдены',
                        description: Platform.isIOS
                            ? 'Система iOS изолирует список установленных программ. Используйте вкладку «Правила» для точечной маршрутизации сервисов и доменов (.trs).'
                            : 'Попробуйте изменить поисковый запрос или включить показ системных пакетов.',
                      )
                    : ListView.builder(
                        padding: const EdgeInsets.fromLTRB(
                          Space.lg,
                          0,
                          Space.lg,
                          Space.xxl,
                        ),
                        itemCount: filtered.length,
                        itemBuilder: (context, index) {
                          final app = filtered[index];
                          return _AppTile(
                            app: app,
                            controller: controller,
                            bridge: controller.bridge,
                            mode: mode,
                            selected: selected.contains(app.packageName),
                            route: appRoutes[app.packageName],
                            onToggle: () => controller.toggleApp(app.packageName),
                            onRoute: (outbound) =>
                                controller.setAppRoute(app.packageName, outbound),
                          );
                        },
                      ),
          ),
        ],
      ),
    );
  }
}

/// Асинхронная иконка приложения с кэшем в памяти.
class _AppIcon extends StatefulWidget {
  const _AppIcon({
    required this.packageName,
    required this.label,
    required this.bridge,
    required this.tint,
  });

  final String packageName;
  final String label;
  final CoreBridge bridge;
  final Color tint;

  static final Map<String, Uint8List?> _cache = {};

  @override
  State<_AppIcon> createState() => _AppIconState();
}

class _AppIconState extends State<_AppIcon> {
  Uint8List? _bytes;

  @override
  void initState() {
    super.initState();
    _loadIcon();
  }

  @override
  void didUpdateWidget(covariant _AppIcon oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.packageName != widget.packageName) {
      _loadIcon();
    }
  }

  Future<void> _loadIcon() async {
    if (_AppIcon._cache.containsKey(widget.packageName)) {
      _bytes = _AppIcon._cache[widget.packageName];
      return;
    }
    final data = await widget.bridge.appIcon(widget.packageName);
    _AppIcon._cache[widget.packageName] = data;
    if (mounted) {
      setState(() => _bytes = data);
    }
  }

  @override
  Widget build(BuildContext context) {
    final tokens = context.tokens;
    if (_bytes != null && _bytes!.isNotEmpty) {
      return ClipRRect(
        borderRadius: BorderRadius.circular(8),
        child: Image.memory(
          _bytes!,
          width: 34,
          height: 34,
          fit: BoxFit.cover,
          gaplessPlayback: true,
        ),
      );
    }
    return Container(
      width: 34,
      height: 34,
      decoration: BoxDecoration(
        color: widget.tint.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: tokens.line),
      ),
      alignment: Alignment.center,
      child: Text(
        widget.label.isEmpty ? '?' : widget.label.characters.first.toUpperCase(),
        style: TextStyle(
          fontSize: 14,
          fontWeight: FontWeight.w600,
          color: widget.tint,
        ),
      ),
    );
  }
}

/// Плитка приложения с 4-сегментным роутером.
class _AppTile extends StatelessWidget {
  const _AppTile({
    required this.app,
    required this.controller,
    required this.bridge,
    required this.mode,
    required this.selected,
    required this.onToggle,
    required this.onRoute,
    this.route,
  });

  final InstalledApp app;
  final AppController controller;
  final CoreBridge bridge;
  final AppsMode mode;
  final bool selected;
  final String? route;
  final VoidCallback onToggle;
  final void Function(String outbound) onRoute;

  static const _routes = ['proxy', 'direct', 'desync', 'block'];
  static const _labels = {
    'proxy': 'Прокси',
    'direct': 'Напрямую',
    'desync': 'Desync',
    'block': 'Блок',
  };
  static const _icons = {
    'proxy': Icons.vpn_key_outlined,
    'direct': Icons.straighten,
    'desync': Icons.shield_outlined,
    'block': Icons.block,
  };

  @override
  Widget build(BuildContext context) {
    final tokens = context.tokens;
    final current = route;

    Color routeColor(String r) {
      if (r.startsWith('sub:') ||
          r.startsWith('profile:') ||
          r.startsWith('bal:')) {
        return tokens.accent;
      }
      return switch (r) {
        'proxy' => tokens.accent,
        'direct' => tokens.warning,
        'desync' => const Color(0xFFFF8C00),
        'block' => tokens.danger,
        _ => tokens.muted,
      };
    }

    final pinnedLabel =
        current != null ? resolveRouteTargetLabel(controller, current) : null;
    final hasTargets = controller.settings.visibleSubscriptions.isNotEmpty ||
        controller.settings.visibleProfiles.isNotEmpty ||
        controller.settings.customBalancers.isNotEmpty;

    return Padding(
      padding: const EdgeInsets.only(bottom: Space.sm),
      child: HairlineCard(
        padding: const EdgeInsets.fromLTRB(Space.md, Space.sm, Space.sm, Space.sm),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                if (mode != AppsMode.all)
                  Checkbox(
                    value: selected,
                    visualDensity: VisualDensity.compact,
                    materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    onChanged: (_) => onToggle(),
                  ),
                _AppIcon(
                  packageName: app.packageName,
                  label: app.label,
                  bridge: bridge,
                  tint: current != null ? routeColor(current) : tokens.muted,
                ),
                const SizedBox(width: Space.md),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        app.label,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                              fontWeight: FontWeight.w600,
                            ),
                      ),
                      Text(
                        app.packageName,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 10.5,
                          fontFamily: 'monospace',
                          color: tokens.faint,
                        ),
                      ),
                    ],
                  ),
                ),
                if (current != null)
                  IconButton(
                    icon: Icon(Icons.close, size: 16, color: tokens.faint),
                    tooltip: 'Убрать правило',
                    onPressed: () => onRoute(''),
                  ),
              ],
            ),
            const SizedBox(height: Space.sm),
            Row(
              children: [
                for (final r in _routes)
                  Expanded(
                    child: Padding(
                      padding: const EdgeInsets.only(right: 4),
                      child: _RouteChip(
                        label: _labels[r]!,
                        icon: _icons[r]!,
                        active: current == r,
                        color: routeColor(r),
                        onTap: () => onRoute(current == r ? '' : r),
                      ),
                    ),
                  ),
              ],
            ),
            if (hasTargets || pinnedLabel != null) ...[
              const SizedBox(height: 6),
              FocusableTap(
                borderRadius: BorderRadius.circular(6),
                focusBorderColor: tokens.accent,
                onTap: () => showRouteTargetPickerSheet(
                  context,
                  controller: controller,
                  title: app.label,
                  currentAction: current ?? '',
                  allowClear: true,
                  onCreateGroup: () => showCombinedGroupDialog(context, controller),
                  onCreateBalancer: () =>
                      showCustomBalancerDialog(context, controller),
                  onSelected: onRoute,
                ),
                child: Container(
                  width: double.infinity,
                  padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                  decoration: BoxDecoration(
                    color: pinnedLabel != null
                        ? tokens.accent.withValues(alpha: 0.14)
                        : Colors.transparent,
                    borderRadius: BorderRadius.circular(6),
                    border: Border.all(
                      color: pinnedLabel != null
                          ? tokens.accent.withValues(alpha: 0.5)
                          : tokens.line,
                    ),
                  ),
                  child: Row(
                    children: [
                      Icon(
                        current != null && current.startsWith('bal:')
                            ? Icons.tune_rounded
                            : (current != null && current.startsWith('sub:')
                                ? Icons.workspaces_outline
                                : Icons.dns_outlined),
                        size: 14,
                        color: pinnedLabel != null ? tokens.accent : tokens.faint,
                      ),
                      const SizedBox(width: 6),
                      Expanded(
                        child: Text(
                          pinnedLabel != null
                              ? 'Группа / сервер: $pinnedLabel'
                              : 'Выбрать группу (URLTest) или сервер...',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 11,
                            fontWeight: pinnedLabel != null
                                ? FontWeight.w600
                                : FontWeight.w400,
                            color: pinnedLabel != null ? tokens.accent : tokens.faint,
                          ),
                        ),
                      ),
                      Icon(
                        Icons.chevron_right_rounded,
                        size: 16,
                        color: pinnedLabel != null ? tokens.accent : tokens.faint,
                      ),
                    ],
                  ),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

/// Компактная кнопка-чип выбора маршрута.
class _RouteChip extends StatelessWidget {
  const _RouteChip({
    required this.label,
    required this.icon,
    required this.active,
    required this.color,
    required this.onTap,
  });

  final String label;
  final IconData icon;
  final bool active;
  final Color color;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return FocusableTap(
      borderRadius: BorderRadius.circular(6),
      focusBorderColor: color,
      onTap: onTap,
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 140),
        padding: const EdgeInsets.symmetric(vertical: 6),
        decoration: BoxDecoration(
          color: active ? color.withValues(alpha: 0.15) : Colors.transparent,
          borderRadius: BorderRadius.circular(6),
          border: Border.all(
            color: active ? color.withValues(alpha: 0.5) : context.tokens.line,
          ),
        ),
        child: Column(
          children: [
            Icon(
              icon,
              size: 14,
              color: active ? color : context.tokens.faint,
            ),
            const SizedBox(height: 2),
            Text(
              label,
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: 9.5,
                fontWeight: active ? FontWeight.w600 : FontWeight.w400,
                color: active ? color : context.tokens.faint,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

Future<void> _showAddPackageRegexDialog(
  BuildContext context,
  AppController controller,
) async {
  final patternCtrl = TextEditingController();
  var action = 'proxy';
  await showDialog<void>(
    context: context,
    builder: (ctx) => StatefulBuilder(
      builder: (ctx, setLocal) => AlertDialog(
        title: const Text('RegExp-правило для пакетов'),
        content: SizedBox(
          width: 380,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              TextField(
                controller: patternCtrl,
                autofocus: true,
                decoration: const InputDecoration(
                  labelText: 'Шаблон package_name_regex',
                  hintText: r'^com\.google\..*',
                ),
              ),
              const SizedBox(height: Space.md),
              DropdownButtonFormField<String>(
                isExpanded: true,
                initialValue: action,
                decoration: const InputDecoration(labelText: 'Маршрут'),
                items: [
                  const DropdownMenuItem(value: 'proxy', child: Text('Прокси')),
                  const DropdownMenuItem(value: 'direct', child: Text('Напрямую')),
                  const DropdownMenuItem(value: 'desync', child: Text('Desync')),
                  const DropdownMenuItem(value: 'block', child: Text('Блокировать')),
                  for (final sub in controller.settings.visibleSubscriptions)
                    DropdownMenuItem(
                      value: 'sub:${sub.id}',
                      child: Text(
                        '${sub.isCombinedGroup ? 'Группа' : 'Подписка'} (URLTest): '
                        '${sub.name.isNotEmpty ? sub.name : sub.url} '
                        '(${controller.effectiveProfilesForSubscription(sub, fallbackToAll: !sub.isCombinedGroup).length} серв.)',
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                  for (final p in controller.sortProfiles(controller.settings.visibleProfiles))
                    DropdownMenuItem(
                      value: 'profile:${p.id}',
                      child: Text(
                        'Сервер: ${p.displayName}',
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                ],
                onChanged: (v) => setLocal(() => action = v ?? action),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('Отмена'),
          ),
          FilledButton(
            onPressed: () async {
              final pattern = patternCtrl.text.trim();
              if (pattern.isEmpty) return;
              Navigator.pop(ctx);
              await controller.addCustomRule(
                CustomRule(
                  id: 'cr-${DateTime.now().millisecondsSinceEpoch.toRadixString(36)}',
                  type: 'package_name_regex',
                  value: pattern,
                  action: action,
                ),
              );
            },
            child: const Text('Добавить'),
          ),
        ],
      ),
    ),
  );
  patternCtrl.dispose();
}
