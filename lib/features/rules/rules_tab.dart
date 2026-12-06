import 'package:flutter/material.dart';

import '../../app/app.dart';
import '../../app/theme/tokens.dart';
import '../../app/widgets/morphe.dart';
import '../../core/app_controller.dart';
import '../../core/l10n/app_locale.dart';
import '../../core/models/runtime_config.dart';

/// Экран правил: режим маршрутизации, свои правила и списки из каталога.
class RulesTab extends StatefulWidget {
  const RulesTab({super.key});

  @override
  State<RulesTab> createState() => _RulesTabState();
}

enum _RulesSubPage {
  routes('Маршруты и сервисы', Icons.alt_route_rounded),
  desync('Десинхронизация', Icons.tune_rounded),
  catalog('Каталог списков', Icons.folder_copy_outlined);

  const _RulesSubPage(this.label, this.icon);
  final String label;
  final IconData icon;
}

class _RulesTabState extends State<RulesTab> {
  _RulesSubPage _page = _RulesSubPage.routes;
  String _listQuery = '';
  bool _onlyEnabledLists = false;
  String _selectedCategory = 'Все';
  final Set<String> _collapsedGroups = {'Прочее'};

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final controller = AppScope.read(context);
      if (controller.settings.ruleSets.isEmpty) {
        controller.refreshLists();
      }
    });
  }

  static String _groupOf(String id) {
    const names = <String, String>{
      'ai': 'ИИ-сервисы',
      'block': 'Блокировки',
      'direct': 'Напрямую',
      'gaming': 'Игры',
      'infra': 'Инфраструктура',
      'internal': 'Внутренние',
      'media': 'Медиа',
      'other': 'Прочее',
      'regional': 'Регион',
      'social': 'Соцсети',
      'tech': 'Технологии',
    };
    for (final entry in names.entries) {
      if (id.startsWith(entry.key)) return entry.value;
    }
    return 'Прочее';
  }

  @override
  Widget build(BuildContext context) {
    final controller = AppScope.of(context);
    final tokens = context.tokens;
    final sets = controller.settings.ruleSets;
    final customRules = controller.settings.customRules;

    return Scaffold(
      backgroundColor: tokens.surface,
      appBar: AppBar(
        title: const Text('Правила'),
        actions: [
          IconButton(
            tooltip: 'Добавить своё правило',
            onPressed: () => _showAddCustomRuleDialog(context, controller),
            icon: const Icon(Icons.add),
          ),
          IconButton(
            tooltip: 'Обновить каталог',
            onPressed: () => controller.refreshLists(),
            icon: const Icon(Icons.refresh),
          ),
        ],
      ),
      body: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(Space.lg, Space.xs, Space.lg, Space.sm),
            child: HairlineCard(
              padding: const EdgeInsets.all(4),
              child: Row(
                children: [
                  for (final subPage in _RulesSubPage.values)
                    Expanded(
                      child: FocusableTap(
                        borderRadius: BorderRadius.circular(Radii.control),
                        onTap: () => setState(() => _page = subPage),
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                            vertical: 8,
                            horizontal: 6,
                          ),
                          decoration: BoxDecoration(
                            color: _page == subPage
                                ? tokens.accentSoft
                                : Colors.transparent,
                            borderRadius: BorderRadius.circular(Radii.control),
                            border: Border.all(
                              color: _page == subPage
                                  ? tokens.accent
                                  : Colors.transparent,
                            ),
                          ),
                          child: Text(
                            subPage == _RulesSubPage.catalog && sets.isNotEmpty
                                ? 'Списки (${sets.where((s) => s.enabled).length}/${sets.length})'
                                : subPage.label,
                            textAlign: TextAlign.center,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 11.5,
                              fontWeight: _page == subPage
                                  ? FontWeight.w600
                                  : FontWeight.w400,
                              color: _page == subPage ? tokens.ink : tokens.muted,
                            ),
                          ),
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ),
          Expanded(
            child: switch (_page) {
              _RulesSubPage.routes => ListView(
                  padding: const EdgeInsets.fromLTRB(
                    Space.lg,
                    Space.xs,
                    Space.lg,
                    Space.xxl,
                  ),
                  children: [
                    const SectionLabel('Режим работы'),
                    _ModeSelector(controller: controller),
                    if (controller.settings.profiles.length > 1) ...[
                      const SizedBox(height: Space.md),
                      _DetourChainCard(controller: controller),
                    ],
                    const SizedBox(height: Space.xl),
                    SectionLabel(
                      'Пользовательские правила',
                      trailing: TextButton.icon(
                        style: TextButton.styleFrom(
                          visualDensity: VisualDensity.compact,
                          padding: const EdgeInsets.symmetric(horizontal: 8),
                        ),
                        onPressed: () =>
                            _showAddCustomRuleDialog(context, controller),
                        icon: const Icon(Icons.add, size: 16),
                        label: const Text('Добавить'),
                      ),
                    ),
                    _CustomRulesSection(
                      controller: controller,
                      rules: customRules,
                      onAdd: () => _showAddCustomRuleDialog(context, controller),
                    ),
                    const SizedBox(height: Space.xl),
                    SectionLabel(AppLocale.tr('Фильтрация рекламы', 'Ad Blocking')),
                    HairlineCard(
                      padding: const EdgeInsets.symmetric(
                        horizontal: Space.md,
                        vertical: Space.xs,
                      ),
                      child: SwitchRow(
                        title: AppLocale.tr(
                          'Блокировка рекламы (AdBlock)',
                          'Ad blocking (AdBlock)',
                        ),
                        subtitle: AppLocale.tr(
                          'Использует локальный rule-set ads_hagezi_pro и базовые фильтры',
                          'Uses local ads_hagezi_pro rule-set and fallback reject filters',
                        ),
                        value: controller.adBlockEnabled,
                        onChanged: controller.setAdBlockEnabled,
                      ),
                    ),
                    const SizedBox(height: Space.xl),
                    const SectionLabel('Точечно по сервисам'),
                    _ServiceRoutesSection(controller: controller),
                  ],
                ),
              _RulesSubPage.desync => ListView(
                  padding: const EdgeInsets.fromLTRB(
                    Space.lg,
                    Space.xs,
                    Space.lg,
                    Space.xxl,
                  ),
                  children: [
                    const SectionLabel('Настройка десинхронизации (Desync)'),
                    _DesyncModeCard(controller: controller),
                    const SizedBox(height: Space.md),
                    const SectionLabel('AdaptiveBrain (обучение по доменам)'),
                    _AdaptiveDesyncCard(controller: controller),
                  ],
                ),
              _RulesSubPage.catalog => _buildCatalogPage(
                  context,
                  controller,
                  sets,
                ),
            },
          ),
        ],
      ),
    );
  }

  Widget _buildCatalogPage(
    BuildContext context,
    AppController controller,
    List<RuleSetEntry> sets,
  ) {
    final tokens = context.tokens;
    if (sets.isEmpty) {
      return ListView(
        padding: const EdgeInsets.fromLTRB(Space.lg, Space.sm, Space.lg, Space.xxl),
        children: [
          HairlineCard(
            padding: const EdgeInsets.all(Space.md),
            child: Row(
              children: [
                Icon(Icons.rule_folder_outlined, size: 20, color: tokens.muted),
                const SizedBox(width: Space.md),
                Expanded(
                  child: Text(
                    'Дополнительные региональные и доменные списки (.trs)',
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
                ),
                const SizedBox(width: Space.sm),
                FilledButton(
                  onPressed: () => controller.refreshLists(),
                  child: const Text('Загрузить'),
                ),
              ],
            ),
          ),
        ],
      );
    }

    final categoryCounts = <String, int>{};
    for (final s in sets) {
      final cat = _groupOf(s.id);
      categoryCounts[cat] = (categoryCounts[cat] ?? 0) + 1;
    }
    final categories = ['Все', ...categoryCounts.keys];

    final q = _listQuery.trim().toLowerCase();
    final filteredSets = sets.where((s) {
      if (_onlyEnabledLists && !s.enabled) return false;
      if (_selectedCategory != 'Все' && _groupOf(s.id) != _selectedCategory) {
        return false;
      }
      if (q.isEmpty) return true;
      return s.title.toLowerCase().contains(q) || s.id.toLowerCase().contains(q);
    }).toList();

    final groups = <String, List<RuleSetEntry>>{};
    for (final s in filteredSets) {
      groups.putIfAbsent(_groupOf(s.id), () => []).add(s);
    }

    final flatItems = <Object>[];
    for (final entry in groups.entries) {
      final isCollapsed = _selectedCategory == 'Все' &&
          q.isEmpty &&
          !_onlyEnabledLists &&
          _collapsedGroups.contains(entry.key);
      flatItems.add(_CatalogGroupHeader(
        title: entry.key,
        count: entry.value.length,
        enabledCount: entry.value.where((e) => e.enabled).length,
        isCollapsed: isCollapsed,
      ));
      if (!isCollapsed) {
        flatItems.addAll(entry.value);
      }
    }

    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: Space.lg),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Expanded(
                    child: TextField(
                      onChanged: (v) => setState(() => _listQuery = v),
                      decoration: const InputDecoration(
                        hintText: 'Поиск по спискам...',
                        prefixIcon: Icon(Icons.search, size: 18),
                        isDense: true,
                      ),
                    ),
                  ),
                  const SizedBox(width: Space.sm),
                  FilterChip(
                    label: const Text('Активные'),
                    selected: _onlyEnabledLists,
                    onSelected: (v) => setState(() => _onlyEnabledLists = v),
                  ),
                ],
              ),
              const SizedBox(height: Space.sm),
              SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: Row(
                  children: [
                    for (final cat in categories) ...[
                      ChoiceChip(
                        visualDensity: VisualDensity.compact,
                        label: Text(
                          cat == 'Все'
                              ? 'Все (${sets.length})'
                              : '$cat (${categoryCounts[cat] ?? 0})',
                          style: const TextStyle(fontSize: 11.5),
                        ),
                        selected: _selectedCategory == cat,
                        onSelected: (_) =>
                            setState(() => _selectedCategory = cat),
                      ),
                      const SizedBox(width: 6),
                    ],
                  ],
                ),
              ),
              const SizedBox(height: Space.xs),
            ],
          ),
        ),
        Expanded(
          child: ListView.builder(
            padding: const EdgeInsets.fromLTRB(
              Space.lg,
              Space.xs,
              Space.lg,
              Space.xxl,
            ),
            itemCount: flatItems.length,
            itemBuilder: (ctx, idx) {
              final item = flatItems[idx];
              if (item is _CatalogGroupHeader) {
                return Padding(
                  padding: const EdgeInsets.only(top: Space.sm, bottom: Space.xs),
                  child: FocusableTap(
                    borderRadius: BorderRadius.circular(Radii.control),
                    onTap: () {
                      setState(() {
                        if (_collapsedGroups.contains(item.title)) {
                          _collapsedGroups.remove(item.title);
                        } else {
                          _collapsedGroups.add(item.title);
                        }
                      });
                    },
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: Space.md,
                        vertical: Space.sm,
                      ),
                      decoration: BoxDecoration(
                        color: tokens.raised,
                        borderRadius: BorderRadius.circular(Radii.control),
                        border: Border.all(color: tokens.line),
                      ),
                      child: Row(
                        children: [
                          Icon(
                            item.isCollapsed
                                ? Icons.chevron_right_rounded
                                : Icons.expand_more_rounded,
                            size: 18,
                            color: tokens.muted,
                          ),
                          const SizedBox(width: 6),
                          Expanded(
                            child: Text(
                              item.title,
                              style: Theme.of(ctx).textTheme.titleSmall?.copyWith(
                                    fontWeight: FontWeight.w600,
                                  ),
                            ),
                          ),
                          if (item.enabledCount > 0) ...[
                            Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 6,
                                vertical: 2,
                              ),
                              decoration: BoxDecoration(
                                color: tokens.accent.withValues(alpha: 0.14),
                                borderRadius: BorderRadius.circular(4),
                              ),
                              child: Text(
                                'вкл: ${item.enabledCount}',
                                style: TextStyle(
                                  fontSize: 10.5,
                                  fontWeight: FontWeight.w600,
                                  color: tokens.accent,
                                ),
                              ),
                            ),
                            const SizedBox(width: 8),
                          ],
                          Text(
                            '${item.count} списков',
                            style: TextStyle(
                              fontSize: 11,
                              fontFamily: 'monospace',
                              color: tokens.faint,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                );
              }
              final set = item as RuleSetEntry;
              return Padding(
                padding: const EdgeInsets.only(bottom: Space.sm),
                child: _RuleSetTile(controller: controller, set: set),
              );
            },
          ),
        ),
      ],
    );
  }

  Future<void> _showAddCustomRuleDialog(
    BuildContext context,
    AppController controller,
  ) async {
    var ruleType = 'domain_suffix';
    var action = 'proxy';
    final valueCtrl = TextEditingController();

    await showDialog<void>(
      context: context,
      builder: (dialogCtx) => StatefulBuilder(
        builder: (ctx, setStateLocal) => AlertDialog(
          title: const Text('Новое правило'),
          content: SizedBox(
            width: 420,
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  DropdownButtonFormField<String>(
                    isExpanded: true,
                    initialValue: ruleType,
                    decoration: const InputDecoration(labelText: 'Тип совпадения'),
                    items: const [
                      DropdownMenuItem(
                        value: 'domain_suffix',
                        child: Text(
                          'Домен и поддомены (domain_suffix)',
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      DropdownMenuItem(
                        value: 'domain',
                        child: Text(
                          'Точный домен (domain)',
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      DropdownMenuItem(
                        value: 'domain_keyword',
                        child: Text(
                          'Ключевое слово в домене (keyword)',
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      DropdownMenuItem(
                        value: 'ip_cidr',
                        child: Text(
                          'IP / Подсеть (CIDR)',
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      DropdownMenuItem(
                        value: 'package_name_regex',
                        child: Text(
                          'RegExp пакета Android (package_name_regex)',
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      DropdownMenuItem(
                        value: 'process_path_regex',
                        child: Text(
                          'RegExp пути процесса (process_path_regex)',
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      DropdownMenuItem(
                        value: 'wifi_ssid',
                        child: Text(
                          'Wi-Fi SSID (wifi_ssid)',
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      DropdownMenuItem(
                        value: 'wifi_bssid',
                        child: Text(
                          'Wi-Fi BSSID / MAC (wifi_bssid)',
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      DropdownMenuItem(
                        value: 'network_type',
                        child: Text(
                          'Тип сети (network_type)',
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      DropdownMenuItem(
                        value: 'network_is_expensive',
                        child: Text(
                          'Лимитная сеть (network_is_expensive)',
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      DropdownMenuItem(
                        value: 'network_is_constrained',
                        child: Text(
                          'Режим экономии трафика (network_is_constrained)',
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      DropdownMenuItem(
                        value: 'clash_mode',
                        child: Text(
                          'Режим Clash (clash_mode)',
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                    ],
                    onChanged: (v) {
                      setStateLocal(() {
                        ruleType = v ?? ruleType;
                        if ((ruleType == 'network_is_expensive' ||
                                ruleType == 'network_is_constrained') &&
                            valueCtrl.text.trim().isEmpty) {
                          valueCtrl.text = 'true';
                        } else if (ruleType == 'network_type' &&
                            valueCtrl.text.trim().isEmpty) {
                          valueCtrl.text = 'cellular';
                        }
                      });
                    },
                  ),
                  const SizedBox(height: Space.md),
                  TextField(
                    controller: valueCtrl,
                    autofocus: true,
                    decoration: InputDecoration(
                      labelText: switch (ruleType) {
                        'ip_cidr' => 'IP или CIDR',
                        'package_name_regex' => 'Регулярное выражение пакета',
                        'process_path_regex' => 'Регулярное выражение пути процесса',
                        'wifi_ssid' => 'Имя Wi-Fi сети (SSID)',
                        'wifi_bssid' => 'MAC точки доступа (BSSID)',
                        'network_type' => 'Тип сети',
                        'network_is_expensive' || 'network_is_constrained' => 'Флаг (true / false)',
                        'clash_mode' => 'Имя режима Clash (slug)',
                        _ => 'Домен / слово',
                      },
                      hintText: switch (ruleType) {
                        'ip_cidr' => '1.1.1.1/32',
                        'package_name_regex' => r'^com\.google\..*',
                        'process_path_regex' => r'.*/browser$',
                        'wifi_ssid' => 'Home_WiFi',
                        'wifi_bssid' => 'aa:bb:cc:dd:ee:ff',
                        'network_type' => 'wifi, cellular, ethernet',
                        'network_is_expensive' || 'network_is_constrained' => 'true',
                        'clash_mode' => 'work',
                        _ => 'example.com',
                      },
                    ),
                  ),
                  const SizedBox(height: Space.md),
                  DropdownButtonFormField<String>(
                    isExpanded: true,
                    initialValue: action,
                    decoration: const InputDecoration(labelText: 'Действие'),
                    items: [
                      const DropdownMenuItem(
                        value: 'proxy',
                        child: Text(
                          'Через прокси (VPN)',
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      const DropdownMenuItem(
                        value: 'desync',
                        child: Text(
                          'Десинхронизация (Desync)',
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      const DropdownMenuItem(
                        value: 'direct',
                        child: Text(
                          'Напрямую (в обход VPN)',
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      const DropdownMenuItem(
                        value: 'block',
                        child: Text('Блокировать'),
                      ),
                      for (final sub in controller.settings.subscriptions)
                        DropdownMenuItem(
                          value: 'sub:${sub.id}',
                          child: Text(
                            'Подписка: ${sub.name.isNotEmpty ? sub.name : sub.url}',
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                      for (final p in controller.sortProfiles(controller.settings.profiles))
                        DropdownMenuItem(
                          value: 'profile:${p.id}',
                          child: Text(
                            'Сервер: ${p.name}',
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                    ],
                    onChanged: (v) => setStateLocal(() => action = v ?? action),
                  ),
                ],
              ),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialogCtx),
              child: const Text('Отмена'),
            ),
            FilledButton(
              onPressed: () async {
                var val = valueCtrl.text.trim();
                if (val.isEmpty) return;
                if (ruleType == 'ip_cidr' && !val.contains('/')) {
                  val = '$val/32';
                }
                Navigator.pop(dialogCtx);
                await controller.addCustomRule(
                  CustomRule(
                    id: 'cr-${DateTime.now().millisecondsSinceEpoch.toRadixString(36)}',
                    type: ruleType,
                    value: val,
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
    valueCtrl.dispose();
  }
}

class _CustomRulesSection extends StatelessWidget {
  const _CustomRulesSection({
    required this.controller,
    required this.rules,
    required this.onAdd,
  });

  final AppController controller;
  final List<CustomRule> rules;
  final VoidCallback onAdd;

  static const _labels = {
    'proxy': 'Туннель',
    'direct': 'Напрямую',
    'desync': 'Desync',
    'block': 'Блок',
  };
  static const _typeLabels = {
    'domain_suffix': 'Суффикс домена',
    'domain': 'Точный домен',
    'domain_keyword': 'Ключевое слово',
    'ip_cidr': 'IP / Подсеть',
    'package_name_regex': 'RegExp пакета',
    'process_path_regex': 'RegExp процесса',
    'wifi_ssid': 'Wi-Fi SSID',
    'wifi_bssid': 'Wi-Fi BSSID',
    'network_type': 'Тип сети',
    'network_is_expensive': 'Лимитная сеть',
    'network_is_constrained': 'Экономия трафика',
    'clash_mode': 'Режим Clash',
  };

  @override
  Widget build(BuildContext context) {
    final tokens = context.tokens;
    final lanDirect = (controller.settings.serviceRoutes['lan'] ?? 'off') == 'direct';

    return Column(
      children: [
        HairlineCard(
          onTap: () => controller.setServiceRoute('lan', lanDirect ? 'off' : 'direct'),
          padding: const EdgeInsets.symmetric(horizontal: Space.md, vertical: Space.xs),
          child: Row(
            children: [
              Icon(
                Icons.router_outlined,
                size: 18,
                color: lanDirect ? tokens.success : tokens.muted,
              ),
              const SizedBox(width: Space.sm),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      'Локальная сеть (LAN / Роутер / NAS)',
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                        color: tokens.ink,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      '192.168.0.0/16, 10.0.0.0/8, 172.16.0.0/12, 100.64.0.0/10, .local, .lan',
                      style: TextStyle(fontSize: 11, color: tokens.faint),
                    ),
                  ],
                ),
              ),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                decoration: BoxDecoration(
                  color: tokens.success.withValues(alpha: 0.12),
                  borderRadius: BorderRadius.circular(Radii.tag),
                  border: Border.all(
                    color: tokens.success.withValues(alpha: 0.35),
                  ),
                ),
                child: Text(
                  'Напрямую',
                  style: TextStyle(
                    fontSize: 11,
                    fontWeight: FontWeight.w500,
                    color: tokens.success,
                  ),
                ),
              ),
              ExcludeFocus(
                child: Switch(
                  value: lanDirect,
                  onChanged: (v) =>
                      controller.setServiceRoute('lan', v ? 'direct' : 'off'),
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: Space.xs),
        if (rules.isEmpty)
          HairlineCard(
            onTap: onAdd,
            padding: const EdgeInsets.all(Space.md),
            child: Row(
              children: [
                Icon(Icons.add_circle_outline, size: 18, color: tokens.accent),
                const SizedBox(width: Space.md),
                Expanded(
                  child: Text(
                    'Добавьте свои домены или IP-адреса для точечной маршрутизации',
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
                ),
              ],
            ),
          ),
        for (final r in rules) ...[
          HairlineCard(
            onTap: () => controller.toggleCustomRule(r.id),
            padding: const EdgeInsets.symmetric(horizontal: Space.md, vertical: Space.xs),
            child: Row(
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        r.value,
                        style: TextStyle(
                          fontSize: 13.5,
                          fontWeight: FontWeight.w600,
                          fontFamily: 'monospace',
                          color: tokens.ink,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        _typeLabels[r.type] ?? r.type,
                        style: TextStyle(fontSize: 11, color: tokens.faint),
                      ),
                    ],
                  ),
                ),
                FocusableTap(
                  borderRadius: BorderRadius.circular(Radii.tag),
                  focusBorderColor: _colorFor(tokens, r.action),
                  onTap: () => _showRouteTargetPickerSheet(
                    context,
                    controller: controller,
                    title: r.value,
                    currentAction: r.action,
                    onSelected: (next) => controller.setCustomRuleAction(r.id, next),
                  ),
                  child: Container(
                    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                    decoration: BoxDecoration(
                      color: _colorFor(tokens, r.action).withValues(alpha: 0.12),
                      borderRadius: BorderRadius.circular(Radii.tag),
                      border: Border.all(
                        color: _colorFor(tokens, r.action).withValues(alpha: 0.35),
                      ),
                    ),
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 130),
                      child: Text(
                        _resolvePinnedTargetLabel(controller, r.action) ??
                            _labels[r.action] ??
                            'Туннель',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 11,
                          fontWeight: FontWeight.w500,
                          color: _colorFor(tokens, r.action),
                        ),
                      ),
                    ),
                  ),
                ),
                ExcludeFocus(
                  child: Switch(
                    value: r.enabled,
                    onChanged: (_) => controller.toggleCustomRule(r.id),
                  ),
                ),
                IconButton(
                  visualDensity: VisualDensity.compact,
                  tooltip: 'Удалить правило',
                  onPressed: () => controller.removeCustomRule(r.id),
                  icon: Icon(Icons.close, size: 18, color: tokens.faint),
                ),
              ],
            ),
          ),
          const SizedBox(height: Space.xs),
        ],
      ],
    );
  }

  Color _colorFor(TachyonTokens tokens, String action) => switch (action) {
        'direct' => tokens.success,
        'desync' => tokens.warning,
        'block' => tokens.danger,
        _ => tokens.accent,
      };
}

/// Точечный выбор маршрута для популярных сервисов (включая привязку к конкретному серверу).
class _ServiceRoutesSection extends StatelessWidget {
  const _ServiceRoutesSection({required this.controller});

  final AppController controller;

  static const _options = <(String, String)>[
    ('off', 'По умолч.'),
    ('desync', 'Desync'),
    ('proxy', 'Прокси'),
    ('direct', 'Напрямую'),
    ('block', 'Блок'),
  ];

  @override
  Widget build(BuildContext context) {
    final tokens = context.tokens;
    final routes = controller.settings.serviceRoutes;
    final hasTargets = controller.settings.profiles.isNotEmpty ||
        controller.settings.subscriptions.isNotEmpty;

    return Column(
      children: [
        for (final service in BuiltInService.catalog) ...[
          Builder(
            builder: (context) {
              final currentRoute = routes[service.id] ?? 'off';
              final pinnedLabel = _resolvePinnedTargetLabel(controller, currentRoute);
              final isCustomTarget = pinnedLabel != null;

              return HairlineCard(
                padding: const EdgeInsets.all(Space.md),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Expanded(
                          child: Text(
                            service.title,
                            style: Theme.of(context).textTheme.titleSmall?.copyWith(
                                  fontWeight: FontWeight.w600,
                                ),
                          ),
                        ),
                        if (hasTargets && service.id != 'ru' && service.id != 'lan')
                          FocusableTap(
                            borderRadius: BorderRadius.circular(6),
                            onTap: () => _showRouteTargetPickerSheet(
                              context,
                              controller: controller,
                              title: service.title,
                              currentAction: currentRoute,
                              onSelected: (next) =>
                                  controller.setServiceRoute(service.id, next),
                            ),
                            child: Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 8,
                                vertical: 4,
                              ),
                              decoration: BoxDecoration(
                                color: isCustomTarget
                                    ? tokens.accent.withValues(alpha: 0.16)
                                    : tokens.raised,
                                borderRadius: BorderRadius.circular(6),
                                border: Border.all(
                                  color: isCustomTarget ? tokens.accent : tokens.line,
                                ),
                              ),
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Icon(
                                    Icons.dns_outlined,
                                    size: 12,
                                    color: isCustomTarget ? tokens.accent : tokens.muted,
                                  ),
                                  const SizedBox(width: 4),
                                  ConstrainedBox(
                                    constraints: const BoxConstraints(maxWidth: 145),
                                    child: Text(
                                      pinnedLabel ?? 'Подписка / сервер...',
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        fontSize: 11,
                                        fontWeight: isCustomTarget
                                            ? FontWeight.w600
                                            : FontWeight.w400,
                                        color:
                                            isCustomTarget ? tokens.accent : tokens.muted,
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                      ],
                    ),
                    const SizedBox(height: 2),
                    Text(
                      service.subtitle,
                      style: Theme.of(context).textTheme.bodySmall?.copyWith(
                            fontSize: 11.5,
                            color: tokens.faint,
                          ),
                    ),
                    const SizedBox(height: Space.sm),
                    Wrap(
                      spacing: 6,
                      runSpacing: 6,
                      children: [
                        for (final (value, label) in _options)
                          _buildChip(
                            context,
                            label: label,
                            value: value,
                            selected: currentRoute == value,
                            onTap: () => controller.setServiceRoute(service.id, value),
                          ),
                      ],
                    ),
                  ],
                ),
              );
            },
          ),
          const SizedBox(height: Space.sm),
        ],
      ],
    );
  }

  Widget _buildChip(
    BuildContext context, {
    required String label,
    required String value,
    required bool selected,
    required VoidCallback onTap,
  }) {
    final tokens = context.tokens;
    final Color activeColor = switch (value) {
      'desync' => tokens.warning,
      'proxy' => tokens.accent,
      'direct' => tokens.success,
      'block' => tokens.danger,
      _ => tokens.muted,
    };

    return FocusableTap(
      borderRadius: BorderRadius.circular(6),
      focusBorderColor: activeColor == tokens.muted ? tokens.accent : activeColor,
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
        decoration: BoxDecoration(
          color: selected ? activeColor.withValues(alpha: 0.16) : tokens.raised,
          borderRadius: BorderRadius.circular(6),
          border: Border.all(
            color: selected ? activeColor : tokens.line,
          ),
        ),
        child: Text(
          label,
          style: TextStyle(
            fontSize: 11.5,
            fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
            color: selected ? activeColor : tokens.muted,
          ),
        ),
      ),
    );
  }
}

/// Переключатель режима маршрутизации.
class _ModeSelector extends StatelessWidget {
  const _ModeSelector({required this.controller});

  final AppController controller;

  @override
  Widget build(BuildContext context) {
    final tokens = context.tokens;
    final mode = controller.settings.routingMode;
    final customClashModes = controller.clashModeList
        .where((m) => m != 'rule' && m != 'global' && m != 'direct')
        .toList(growable: false);

    return HairlineCard(
      padding: const EdgeInsets.all(Space.sm),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              for (final option in RoutingMode.values)
                Expanded(
                  child: FocusableTap(
                    borderRadius: BorderRadius.circular(Radii.control),
                    onTap: () => controller.setRoutingMode(option),
                    child: AnimatedContainer(
                      duration: const Duration(milliseconds: 160),
                      padding: const EdgeInsets.symmetric(vertical: Space.md),
                      decoration: BoxDecoration(
                        color: mode == option ? tokens.accentSoft : Colors.transparent,
                        borderRadius: BorderRadius.circular(Radii.control),
                        border: Border.all(
                          color: mode == option ? tokens.accent : Colors.transparent,
                        ),
                      ),
                      child: Column(
                        children: [
                          Text(
                            option.label,
                            textAlign: TextAlign.center,
                            style: TextStyle(
                              fontSize: 12.5,
                              fontWeight: FontWeight.w600,
                              color: mode == option ? tokens.ink : tokens.muted,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
            ],
          ),
          if (customClashModes.isNotEmpty) ...[
            const SizedBox(height: Space.xs),
            Wrap(
              spacing: 6,
              runSpacing: 4,
              children: [
                for (final slug in customClashModes)
                  ChoiceChip(
                    visualDensity: VisualDensity.compact,
                    label: Text(slug, style: const TextStyle(fontSize: 11)),
                    selected: controller.clashMode == slug,
                    onSelected: (_) => controller.setClashMode(slug),
                  ),
              ],
            ),
          ],
        ],
      ),
    );
  }
}

class _CatalogGroupHeader {
  const _CatalogGroupHeader({
    required this.title,
    required this.count,
    required this.enabledCount,
    required this.isCollapsed,
  });

  final String title;
  final int count;
  final int enabledCount;
  final bool isCollapsed;
}

/// Плитка списка правил: название, размер и включение.
class _RuleSetTile extends StatelessWidget {
  const _RuleSetTile({required this.controller, required this.set});

  final AppController controller;
  final RuleSetEntry set;

  @override
  Widget build(BuildContext context) {
    final tokens = context.tokens;
    final downloaded = set.sizeBytes > 0;

    return HairlineCard(
      onTap: () => controller.toggleRuleSet(set.id),
      padding: const EdgeInsets.symmetric(
        horizontal: Space.md,
        vertical: Space.sm,
      ),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  _shortTitle(set.title),
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: Theme.of(context).textTheme.bodyLarge,
                ),
                const SizedBox(height: 3),
                Wrap(
                  spacing: Space.sm,
                  runSpacing: 4,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    _ActionPill(controller: controller, set: set),
                    if (controller.settings.subscriptions.isNotEmpty ||
                        controller.settings.profiles.isNotEmpty)
                      _RuleSetTargetChip(
                        controller: controller,
                        set: set,
                        shortTitle: _shortTitle(set.title),
                      ),
                    if (downloaded)
                      Text(
                        '${(set.sizeBytes / 1024).toStringAsFixed(0)} КБ',
                        style: Theme.of(context).textTheme.bodySmall,
                      )
                    else
                      Text(
                        'не скачан',
                        style: Theme.of(context).textTheme.bodySmall,
                      ),
                    if (downloaded && set.updatedAt > 0)
                      Text(
                        _updatedLabel(set.updatedAt),
                        style: Theme.of(context).textTheme.bodySmall,
                      ),
                  ],
                ),
              ],
            ),
          ),
          const SizedBox(width: Space.sm),
          if (!downloaded)
            IconButton(
              tooltip: 'Скачать',
              onPressed: () => controller.downloadList(set.id),
              icon: Icon(Icons.download_outlined, size: 20, color: tokens.muted),
            ),
          ExcludeFocus(
            child: Switch(
              value: set.enabled,
              onChanged: (_) => controller.toggleRuleSet(set.id),
            ),
          ),
        ],
      ),
    );
  }

  String _shortTitle(String title) {
    final index = title.indexOf(':');
    if (index > 0 && index < 60) return title.substring(0, index).trim();
    return title;
  }
}

String _updatedLabel(int updatedAt) {
  final moment = DateTime.fromMillisecondsSinceEpoch(updatedAt);
  final now = DateTime.now();
  final day = moment.day.toString().padLeft(2, '0');
  final month = moment.month.toString().padLeft(2, '0');

  if (moment.year == now.year && moment.month == now.month && moment.day == now.day) {
    final hour = moment.hour.toString().padLeft(2, '0');
    final minute = moment.minute.toString().padLeft(2, '0');
    return 'сегодня $hour:$minute';
  }
  return '$day.$month';
}

/// Карточка настроек пакетной десинхронизации на экране Правила.
class _DesyncModeCard extends StatelessWidget {
  const _DesyncModeCard({required this.controller});

  final AppController controller;

  static const _presets = <(String, String)>[
    ('auto', 'Авто'),
    ('fake_split', 'Fake + Split'),
    ('fake_disorder', 'Fake + Disorder'),
    ('tlsrec', 'TLS Record'),
    ('multi_split', 'Multi-Split'),
    ('multi_disorder', 'Multi-Disorder'),
    ('split', 'Split'),
    ('disorder', 'Disorder'),
    ('oob', 'OOB'),
  ];

  static const _foolings = <(String, String)>[
    ('autottl', 'AutoTTL'),
    ('md5', 'MD5Sig'),
    ('badack', 'BadACK'),
    ('md5_badack', 'MD5+BadACK'),
    ('timestamp', 'Timestamp'),
    ('badseq', 'BadSeq'),
    ('badsum', 'BadSum'),
    ('badseq_badack_badsum', 'Triple'),
    ('hopbyhop', 'IPv6 Hop'),
    ('datanoack', 'DataNoACK'),
  ];

  @override
  Widget build(BuildContext context) {
    final tokens = context.tokens;
    final desync = controller.settings.desync;
    final enabled = desync.enabled;

    return HairlineCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SwitchRow(
            title: 'Весь остальной трафик через Desync',
            subtitle: 'Рецепт: ${desync.preset} · Маркировка: ${desync.fooling}',
            value: enabled,
            onChanged: (v) => controller.setDesync(
              desync.copyWith(enabled: v),
            ),
          ),
          const Divider(height: 20),
          Text(
            'Рецепт десинхронизации (Preset)',
            style: Theme.of(context).textTheme.labelSmall,
          ),
          const SizedBox(height: Space.xs),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: [
              for (final (value, label) in _presets)
                FocusableTap(
                  borderRadius: BorderRadius.circular(6),
                  focusBorderColor: tokens.warning,
                  onTap: () => controller.setDesync(desync.copyWith(preset: value)),
                  child: Container(
                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                    decoration: BoxDecoration(
                      color: desync.preset == value
                          ? tokens.warning.withValues(alpha: 0.16)
                          : tokens.raised,
                      borderRadius: BorderRadius.circular(6),
                      border: Border.all(
                        color: desync.preset == value ? tokens.warning : tokens.line,
                      ),
                    ),
                    child: Text(
                      label,
                      style: TextStyle(
                        fontSize: 11.5,
                        fontWeight:
                            desync.preset == value ? FontWeight.w600 : FontWeight.w400,
                        color: desync.preset == value ? tokens.warning : tokens.muted,
                      ),
                    ),
                  ),
                ),
            ],
          ),
          const SizedBox(height: Space.md),
          Text(
            'Маркировка тестовых пакетов (Fooling)',
            style: Theme.of(context).textTheme.labelSmall,
          ),
          const SizedBox(height: Space.xs),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: [
              for (final (value, label) in _foolings)
                FocusableTap(
                  borderRadius: BorderRadius.circular(6),
                  onTap: () => controller.setDesync(desync.copyWith(fooling: value)),
                  child: Container(
                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                    decoration: BoxDecoration(
                      color: desync.fooling == value
                          ? tokens.accent.withValues(alpha: 0.16)
                          : tokens.raised,
                      borderRadius: BorderRadius.circular(6),
                      border: Border.all(
                        color: desync.fooling == value ? tokens.accent : tokens.line,
                      ),
                    ),
                    child: Text(
                      label,
                      style: TextStyle(
                        fontSize: 11.5,
                        fontWeight:
                            desync.fooling == value ? FontWeight.w600 : FontWeight.w400,
                        color: desync.fooling == value ? tokens.accent : tokens.muted,
                      ),
                    ),
                  ),
                ),
            ],
          ),
          const SizedBox(height: Space.sm),
          SwitchRow(
            title: 'Адаптивный автоподбор под провайдера',
            value: desync.autoTune,
            onChanged: (v) => controller.setDesync(desync.copyWith(autoTune: v)),
          ),
          SwitchRow(
            title: 'Десинхронизация QUIC (UDP 443)',
            value: desync.quicDesync,
            onChanged: (v) => controller.setDesync(desync.copyWith(quicDesync: v)),
          ),
          SwitchRow(
            title: 'Разные рецепты для Wi-Fi и Мобильной сети',
            subtitle: 'Wi-Fi: ${desync.wifiPreset} · LTE: ${desync.cellularPreset}',
            value: controller.settings.perNetworkDesync,
            onChanged: controller.setPerNetworkDesync,
          ),
          const SizedBox(height: Space.xs),
          Row(
            children: [
              Expanded(
                child: OutlinedButton.icon(
                  onPressed: controller.testingDesync
                      ? null
                      : () async {
                          final chosen = await controller.autoPickDesyncPreset();
                          if (!context.mounted) return;
                          ScaffoldMessenger.of(context).showSnackBar(
                            SnackBar(content: Text('Подобран рецепт десинхронизации: $chosen')),
                          );
                        },
                  icon: const Icon(Icons.bolt_outlined, size: 16),
                  label: const Text('Быстрый подбор'),
                ),
              ),
              const SizedBox(width: Space.sm),
              Expanded(
                child: FilledButton.tonalIcon(
                  onPressed: controller.testingDesync
                      ? null
                      : () async {
                          final winner = await controller.scanAllDesyncStrategies();
                          if (!context.mounted) return;
                          ScaffoldMessenger.of(context).showSnackBar(
                            SnackBar(
                              content: Text(
                                winner != null
                                    ? 'Снайпер выбрал: ${winner.label} (${winner.avgMs} мс)'
                                    : 'Сканирование завершено',
                              ),
                            ),
                          );
                        },
                  icon: controller.testingDesync
                      ? const SizedBox(
                          width: 14,
                          height: 14,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Icon(Icons.radar_rounded, size: 16),
                  label: const Text('Снайпер (7x)'),
                ),
              ),
            ],
          ),
          const SizedBox(height: Space.xs),
          Align(
            alignment: Alignment.centerLeft,
            child: OutlinedButton.icon(
              onPressed: controller.testingDesync
                  ? null
                  : () async {
                      final fooling = await controller.calibrateAutoTtl();
                      if (!context.mounted) return;
                      ScaffoldMessenger.of(context).showSnackBar(
                        SnackBar(
                          content: Text(
                            AppLocale.tr(
                              'Калибровка Auto-TTL: выбран режим $fooling',
                              'Auto-TTL calibration: applied $fooling',
                            ),
                          ),
                        ),
                      );
                    },
              icon: const Icon(Icons.tune_rounded, size: 16),
              label: Text(
                AppLocale.tr(
                  'Калибровка Auto-TTL',
                  'Calibrate Auto-TTL',
                ),
              ),
            ),
          ),
          if (controller.desyncTestStatus.isNotEmpty) ...[
            const SizedBox(height: Space.xs),
            Text(
              controller.desyncTestStatus,
              style: TextStyle(fontSize: 11.5, color: tokens.accent),
            ),
          ],
          if (controller.desyncScanResults.isNotEmpty) ...[
            const SizedBox(height: Space.sm),
            for (final item in controller.desyncScanResults)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 2),
                child: Row(
                  children: [
                    Icon(
                      item.ok ? Icons.check_circle_outline : Icons.cancel_outlined,
                      size: 14,
                      color: item.ok ? tokens.success : tokens.danger,
                    ),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text(
                        item.label,
                        style: const TextStyle(fontSize: 11.5),
                      ),
                    ),
                    Text(
                      item.ok
                          ? 'YT: ${item.youtubeMs >= 0 ? "${item.youtubeMs}мс" : "✗"} · DC: ${item.discordMs >= 0 ? "${item.discordMs}мс" : "✗"}'
                          : 'Таймаут',
                      style: TextStyle(
                        fontSize: 11,
                        fontFamily: 'monospace',
                        color: item.ok ? tokens.success : tokens.faint,
                      ),
                    ),
                  ],
                ),
              ),
          ],
        ],
      ),
    );
  }
}

/// Карточка инспекции и закрепления рецептов AdaptiveBrain через Clash API.
class _AdaptiveDesyncCard extends StatefulWidget {
  const _AdaptiveDesyncCard({required this.controller});

  final AppController controller;

  @override
  State<_AdaptiveDesyncCard> createState() => _AdaptiveDesyncCardState();
}

class _AdaptiveDesyncCardState extends State<_AdaptiveDesyncCard> {
  bool _loading = false;
  List<Map<String, dynamic>> _domains = const [];
  final TextEditingController _domainCtrl = TextEditingController();
  final TextEditingController _recipeCtrl = TextEditingController(text: '0');

  @override
  void dispose() {
    _domainCtrl.dispose();
    _recipeCtrl.dispose();
    super.dispose();
  }

  Future<void> _refresh() async {
    setState(() => _loading = true);
    final res = await widget.controller.fetchAdaptiveDesyncDomains();
    if (!mounted) return;
    final rawList = (res?['domains'] ?? res?['items']) is List
        ? ((res?['domains'] ?? res?['items']) as List)
        : const <dynamic>[];
    final parsed = <Map<String, dynamic>>[];
    for (final item in rawList) {
      if (item is Map) {
        parsed.add(Map<String, dynamic>.from(item));
      }
    }
    setState(() {
      _domains = parsed;
      _loading = false;
    });
  }

  @override
  Widget build(BuildContext context) {
    final tokens = context.tokens;
    final active = widget.controller.tunnel.status.isActive;
    return HairlineCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  active
                      ? 'Обученных доменов: ${_domains.length}'
                      : 'Запустите туннель для чтения таблицы AdaptiveBrain',
                  style: TextStyle(fontSize: 12.5, color: tokens.muted),
                ),
              ),
              IconButton(
                tooltip: 'Обновить домены',
                visualDensity: VisualDensity.compact,
                onPressed: active && !_loading ? _refresh : null,
                icon: _loading
                    ? const SizedBox(
                        width: 14,
                        height: 14,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Icon(Icons.refresh_rounded, size: 18),
              ),
              if (_domains.isNotEmpty)
                TextButton(
                  onPressed: active
                      ? () async {
                          await widget.controller.clearAdaptiveDesyncDomains();
                          await _refresh();
                        }
                      : null,
                  child: const Text('Сброс', style: TextStyle(fontSize: 12)),
                ),
            ],
          ),
          const SizedBox(height: Space.xs),
          Row(
            children: [
              Expanded(
                flex: 3,
                child: TextField(
                  controller: _domainCtrl,
                  decoration: const InputDecoration(
                    hintText: 'youtube.com',
                    isDense: true,
                  ),
                ),
              ),
              const SizedBox(width: Space.xs),
              Expanded(
                flex: 1,
                child: TextField(
                  controller: _recipeCtrl,
                  keyboardType: TextInputType.number,
                  decoration: const InputDecoration(
                    hintText: 'ID',
                    isDense: true,
                  ),
                ),
              ),
              const SizedBox(width: Space.xs),
              FilledButton.tonal(
                onPressed: !active
                    ? null
                    : () async {
                        final domain = _domainCtrl.text.trim();
                        final id = int.tryParse(_recipeCtrl.text.trim()) ?? 0;
                        if (domain.isEmpty) return;
                        await widget.controller.pinAdaptiveDesyncDomain(domain, id);
                        await _refresh();
                      },
                child: const Text('Pin', style: TextStyle(fontSize: 12)),
              ),
            ],
          ),
          if (_domains.isNotEmpty) ...[
            const SizedBox(height: Space.sm),
            for (final item in _domains.take(15))
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 2),
                child: Row(
                  children: [
                    Expanded(
                      child: Text(
                        (item['domain'] ?? item['host'] ?? '').toString(),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontSize: 11.5,
                          fontFamily: 'monospace',
                        ),
                      ),
                    ),
                    Text(
                      '#${item['recipe_id'] ?? item['recipe'] ?? '?'}',
                      style: TextStyle(
                        fontSize: 11.5,
                        fontFamily: 'monospace',
                        color: tokens.accent,
                      ),
                    ),
                  ],
                ),
              ),
          ],
        ],
      ),
    );
  }
}

/// Карточка выбора каскадного сервера (Proxy Chain / Detour).
class _DetourChainCard extends StatelessWidget {
  const _DetourChainCard({required this.controller});

  final AppController controller;

  @override
  Widget build(BuildContext context) {
    final tokens = context.tokens;
    final detour = controller.settings.detourProfile;
    final active = detour != null;

    return HairlineCard(
      onTap: () => _showPickDetourSheet(context),
      padding: const EdgeInsets.symmetric(horizontal: Space.md, vertical: Space.sm),
      child: Row(
        children: [
          Icon(
            Icons.route_outlined,
            size: 20,
            color: active ? tokens.accent : tokens.muted,
          ),
          const SizedBox(width: Space.md),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  'Каскад прокси (Proxy Chain / Detour)',
                  style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                        fontWeight: FontWeight.w600,
                      ),
                ),
                Text(
                  active
                      ? 'Через узел: ${detour.name} (${detour.server})'
                      : 'Отключено — прямое подключение к выбранному серверу',
                  style: Theme.of(context).textTheme.bodySmall?.copyWith(
                        fontSize: 11.5,
                        color: active ? tokens.accent : tokens.faint,
                      ),
                ),
              ],
            ),
          ),
          Icon(Icons.chevron_right, size: 18, color: tokens.faint),
        ],
      ),
    );
  }

  Future<void> _showPickDetourSheet(BuildContext context) async {
    final currentId = controller.settings.detourProfileId;
    final selectedMainId = controller.settings.selectedProfileId;
    final candidates = controller
        .sortProfiles(controller.settings.profiles)
        .where((p) => p.id != selectedMainId)
        .toList();

    await showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      builder: (ctx) => SafeArea(
        child: ListView(
          shrinkWrap: true,
          padding: const EdgeInsets.fromLTRB(Space.lg, 0, Space.lg, Space.lg),
          children: [
            Text(
              'Каскадирование (Proxy Chain)',
              style: Theme.of(ctx).textTheme.titleMedium,
            ),
            const SizedBox(height: Space.xs),
            Text(
              'Трафик сначала пойдёт на промежуточный сервер (например, российский VDS), '
              'а из него — на основной зарубежный узел.',
              style: Theme.of(ctx).textTheme.bodySmall,
            ),
            const SizedBox(height: Space.md),
            ListTile(
              dense: true,
              leading: const Icon(Icons.link_off_rounded),
              title: const Text('Без каскада (Напрямую к основному серверу)'),
              selected: currentId.isEmpty,
              onTap: () {
                Navigator.pop(ctx);
                controller.setDetourProfile('');
              },
            ),
            const Hairline(),
            for (final p in candidates)
              ListTile(
                dense: true,
                leading: Icon(
                  p.id == currentId
                      ? Icons.radio_button_checked
                      : Icons.radio_button_off,
                ),
                title: Text(p.name, maxLines: 1, overflow: TextOverflow.ellipsis),
                subtitle: Text('${p.fullTransportLabel} · ${p.server}:${p.port}'),
                selected: p.id == currentId,
                onTap: () {
                  Navigator.pop(ctx);
                  controller.setDetourProfile(p.id);
                },
              ),
          ],
        ),
      ),
    );
  }
}

/// Кнопка выбора конкретной подписки (группы) или сервера для списка `.trs`.
class _RuleSetTargetChip extends StatelessWidget {
  const _RuleSetTargetChip({
    required this.controller,
    required this.set,
    required this.shortTitle,
  });

  final AppController controller;
  final RuleSetEntry set;
  final String shortTitle;

  @override
  Widget build(BuildContext context) {
    final tokens = context.tokens;
    final current = set.action.isEmpty ? 'proxy' : set.action;
    final pinnedLabel = _resolvePinnedTargetLabel(controller, current);
    final isPinned = pinnedLabel != null;

    return FocusableTap(
      borderRadius: BorderRadius.circular(Radii.tag),
      focusBorderColor: isPinned ? tokens.accent : tokens.muted,
      onTap: () => _showRouteTargetPickerSheet(
        context,
        controller: controller,
        title: shortTitle,
        currentAction: current,
        onSelected: (next) => controller.setRuleSetAction(set.id, next),
      ),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
        decoration: BoxDecoration(
          color: isPinned
              ? tokens.accent.withValues(alpha: 0.14)
              : tokens.raised,
          borderRadius: BorderRadius.circular(Radii.tag),
          border: Border.all(
            color: isPinned ? tokens.accent : tokens.line,
          ),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              Icons.dns_outlined,
              size: 11,
              color: isPinned ? tokens.accent : tokens.muted,
            ),
            const SizedBox(width: 4),
            ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 135),
              child: Text(
                pinnedLabel ?? 'Подписка / сервер...',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 10.5,
                  fontWeight: isPinned ? FontWeight.w600 : FontWeight.w400,
                  color: isPinned ? tokens.accent : tokens.muted,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

String? _resolvePinnedTargetLabel(AppController controller, String action) {
  if (action.startsWith('sub:')) {
    final subId = action.substring('sub:'.length).trim();
    final sub = controller.settings.subscriptions
        .where((s) => s.id == subId)
        .firstOrNull;
    if (sub != null) {
      return sub.name.isNotEmpty ? sub.name : sub.url;
    }
    return 'Подписка';
  }
  if (action.startsWith('profile:')) {
    final profId = action.substring('profile:'.length).trim();
    final prof = controller.settings.profiles
        .where((p) => p.id == profId)
        .firstOrNull;
    if (prof != null) {
      return prof.name.isNotEmpty ? prof.name : '${prof.server}:${prof.port}';
    }
    return 'Сервер';
  }
  return null;
}

Future<void> _showRouteTargetPickerSheet(
  BuildContext context, {
  required AppController controller,
  required String title,
  required String currentAction,
  required ValueChanged<String> onSelected,
}) async {
  final subs = controller.settings.subscriptions;
  final profiles = controller.sortProfiles(controller.settings.profiles);
  final tokens = context.tokens;

  await showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    builder: (ctx) => SafeArea(
      child: ConstrainedBox(
        constraints: BoxConstraints(
          maxHeight: MediaQuery.sizeOf(ctx).height * 0.78,
        ),
        child: ListView(
          shrinkWrap: true,
          padding: const EdgeInsets.fromLTRB(Space.lg, 0, Space.lg, Space.lg),
          children: [
            Text(
              'Маршрут: $title',
              style: Theme.of(ctx).textTheme.titleMedium,
            ),
            const SizedBox(height: Space.xs),
            Text(
              'Выберите режим маршрутизации, подписку (автовыбор внутри группы) или конкретный сервер.',
              style: Theme.of(ctx).textTheme.bodySmall,
            ),
            const SizedBox(height: Space.md),
            ListTile(
              dense: true,
              leading: Icon(
                currentAction == 'proxy' || currentAction.isEmpty
                    ? Icons.radio_button_checked
                    : Icons.radio_button_off,
                color: tokens.accent,
              ),
              title: const Text('Через общий туннель (по умолчанию)'),
              selected: currentAction == 'proxy' || currentAction.isEmpty,
              onTap: () {
                Navigator.pop(ctx);
                onSelected('proxy');
              },
            ),
            ListTile(
              dense: true,
              leading: Icon(
                currentAction == 'direct'
                    ? Icons.radio_button_checked
                    : Icons.radio_button_off,
                color: tokens.success,
              ),
              title: const Text('Напрямую (мимо туннеля)'),
              selected: currentAction == 'direct',
              onTap: () {
                Navigator.pop(ctx);
                onSelected('direct');
              },
            ),
            ListTile(
              dense: true,
              leading: Icon(
                currentAction == 'desync'
                    ? Icons.radio_button_checked
                    : Icons.radio_button_off,
                color: tokens.warning,
              ),
              title: const Text('Пакетная десинхронизация (Desync)'),
              selected: currentAction == 'desync',
              onTap: () {
                Navigator.pop(ctx);
                onSelected('desync');
              },
            ),
            ListTile(
              dense: true,
              leading: Icon(
                currentAction == 'block'
                    ? Icons.radio_button_checked
                    : Icons.radio_button_off,
                color: tokens.danger,
              ),
              title: const Text('Блокировать'),
              selected: currentAction == 'block',
              onTap: () {
                Navigator.pop(ctx);
                onSelected('block');
              },
            ),
            if (subs.isNotEmpty) ...[
              const Hairline(),
              Padding(
                padding: const EdgeInsets.only(top: Space.sm, bottom: Space.xs),
                child: Text(
                  'Подписки и группы (автовыбор внутри подписки)',
                  style: TextStyle(
                    fontSize: 11.5,
                    fontWeight: FontWeight.w600,
                    color: tokens.muted,
                  ),
                ),
              ),
              for (final sub in subs)
                Builder(
                  builder: (_) {
                    final targetVal = 'sub:${sub.id}';
                    final count =
                        controller.settings.profilesForSubscription(sub.id).length;
                    return ListTile(
                      dense: true,
                      leading: Icon(
                        currentAction == targetVal
                            ? Icons.radio_button_checked
                            : Icons.radio_button_off,
                        color: currentAction == targetVal ? tokens.accent : null,
                      ),
                      title: Text(
                        sub.name.isNotEmpty ? sub.name : sub.url,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                      subtitle: Text('$count серверов · Автовыбор (URLTest)'),
                      selected: currentAction == targetVal,
                      onTap: () {
                        Navigator.pop(ctx);
                        onSelected(targetVal);
                      },
                    );
                  },
                ),
            ],
            if (profiles.isNotEmpty) ...[
              const Hairline(),
              Padding(
                padding: const EdgeInsets.only(top: Space.sm, bottom: Space.xs),
                child: Text(
                  'Отдельные серверы',
                  style: TextStyle(
                    fontSize: 11.5,
                    fontWeight: FontWeight.w600,
                    color: tokens.muted,
                  ),
                ),
              ),
              for (final p in profiles)
                ListTile(
                  dense: true,
                  leading: Icon(
                    currentAction == 'profile:${p.id}'
                        ? Icons.radio_button_checked
                        : Icons.radio_button_off,
                    color:
                        currentAction == 'profile:${p.id}' ? tokens.accent : null,
                  ),
                  title: Text(p.name, maxLines: 1, overflow: TextOverflow.ellipsis),
                  subtitle: Text('${p.fullTransportLabel} · ${p.server}:${p.port}'),
                  selected: currentAction == 'profile:${p.id}',
                  onTap: () {
                    Navigator.pop(ctx);
                    onSelected('profile:${p.id}');
                  },
                ),
            ],
          ],
        ),
      ),
    ),
  );
}

/// Циклический переключатель действия для списка правил: тап = следующий режим.
class _ActionPill extends StatelessWidget {
  const _ActionPill({required this.controller, required this.set});

  final AppController controller;
  final RuleSetEntry set;

  @override
  Widget build(BuildContext context) {
    final tokens = context.tokens;
    const actions = ['proxy', 'direct', 'desync', 'block'];
    const labels = {
      'proxy': 'Туннель',
      'direct': 'Напрямую',
      'desync': 'Desync',
      'block': 'Блок',
    };

    final current = set.action.isEmpty ? 'proxy' : set.action;

    final Color color;
    switch (current) {
      case 'direct':
        color = tokens.success;
      case 'desync':
        color = tokens.warning;
      case 'block':
        color = tokens.danger;
      default:
        color = tokens.accent;
    }

    return FocusableTap(
      borderRadius: BorderRadius.circular(Radii.tag),
      focusBorderColor: color,
      onTap: () {
        final idx = actions.indexOf(current);
        final next = actions[(idx + 1) % actions.length];
        controller.setRuleSetAction(set.id, next);
      },
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
        decoration: BoxDecoration(
          color: color.withValues(alpha: 0.12),
          borderRadius: BorderRadius.circular(Radii.tag),
          border: Border.all(color: color.withValues(alpha: 0.35)),
        ),
        child: Text(
          labels[current] ?? 'Туннель',
          style: TextStyle(
            fontSize: 11,
            fontWeight: FontWeight.w500,
            letterSpacing: 0,
            color: color,
          ),
        ),
      ),
    );
  }
}
