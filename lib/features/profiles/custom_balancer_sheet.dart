import 'package:flutter/material.dart';

import '../../app/theme/tokens.dart';
import '../../app/widgets/morphe.dart';
import '../../app/widgets/route_target_picker.dart';
import '../../core/app_controller.dart';
import '../../core/models/runtime_config.dart';

/// Компактный блок пользовательских балансировщиков на экране «Серверы».
class CustomBalancersSection extends StatelessWidget {
  const CustomBalancersSection({super.key, required this.controller});

  final AppController controller;

  @override
  Widget build(BuildContext context) {
    final tokens = context.tokens;
    final balancers = controller.settings.customBalancers;
    final selectedId = controller.settings.selectedProfileId;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Expanded(
              child: Text(
                'Балансировщики',
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                  color: tokens.muted,
                ),
              ),
            ),
            TextButton.icon(
              style: TextButton.styleFrom(
                visualDensity: VisualDensity.compact,
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              ),
              onPressed: () => showCustomBalancerDialog(context, controller),
              icon: const Icon(Icons.add_rounded, size: 16),
              label: const Text('Создать', style: TextStyle(fontSize: 12)),
            ),
          ],
        ),
        if (balancers.isEmpty)
          Padding(
            padding: const EdgeInsets.only(bottom: Space.xs),
            child: Text(
              'Объединяйте подписки и отдельные серверы с собственным режимом, URL проверки и резервным выходом.',
              style: TextStyle(fontSize: 11.5, color: tokens.faint),
            ),
          )
        else
          for (final bal in balancers) ...[
            Builder(
              builder: (_) {
                final targetId = 'bal:${bal.id}';
                final isSelected = selectedId == targetId;
                final count = controller.effectiveProfilesForBalancer(bal).length;
                final modeLabel =
                    BalancerSettings.optionFor(bal.mode).shortLabel;
                return Padding(
                  padding: const EdgeInsets.only(bottom: 6),
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      borderRadius: BorderRadius.circular(Radii.card),
                      border: isSelected
                          ? Border.all(color: tokens.accent, width: 1.2)
                          : null,
                    ),
                    child: HairlineCard(
                      padding: const EdgeInsets.fromLTRB(
                        Space.md,
                        8,
                        Space.xs,
                        8,
                      ),
                      onTap: bal.enabled
                          ? () => controller.selectProfile(targetId)
                          : null,
                      child: Row(
                      children: [
                        Icon(
                          isSelected
                              ? Icons.radio_button_checked
                              : Icons.radio_button_off,
                          size: 18,
                          color: !bal.enabled
                              ? tokens.faint
                              : (isSelected ? tokens.accent : tokens.muted),
                        ),
                        const SizedBox(width: Space.sm),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                bal.name.isNotEmpty ? bal.name : 'Балансировщик',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 13.5,
                                  fontWeight: FontWeight.w600,
                                  color: bal.enabled ? tokens.ink : tokens.muted,
                                ),
                              ),
                              const SizedBox(height: 1),
                              Text(
                                '$count серв. · $modeLabel · ${bal.interval}'
                                '${bal.fallbackTarget.isNotEmpty ? ' · резерв: ${routeActionShortLabel(controller, bal.fallbackTarget)}' : ''}',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 11.5,
                                  color: tokens.muted,
                                  fontFeatures: const [
                                    FontFeature.tabularFigures(),
                                  ],
                                ),
                              ),
                            ],
                          ),
                        ),
                        IconButton(
                          tooltip: 'Изменить',
                          visualDensity: VisualDensity.compact,
                          icon: Icon(
                            Icons.edit_outlined,
                            size: 17,
                            color: tokens.muted,
                          ),
                          onPressed: () => showCustomBalancerDialog(
                            context,
                            controller,
                            existing: bal,
                          ),
                        ),
                        IconButton(
                          tooltip: 'Удалить',
                          visualDensity: VisualDensity.compact,
                          icon: Icon(
                            Icons.delete_outline,
                            size: 17,
                            color: tokens.muted,
                          ),
                          onPressed: () =>
                              controller.removeCustomBalancer(bal.id),
                        ),
                      ],
                    ),
                    ),
                  ),
                );
              },
            ),
          ],
      ],
    );
  }
}

/// Модальный редактор пользовательского балансировщика.
Future<CustomBalancer?> showCustomBalancerDialog(
  BuildContext context,
  AppController controller, {
  CustomBalancer? existing,
}) async {
  final nameCtrl = TextEditingController(text: existing?.name ?? '');
  final urlCtrl = TextEditingController(text: existing?.probeUrl ?? '');
  final incCtrl = TextEditingController(text: existing?.includeRegex ?? '');
  final excCtrl = TextEditingController(text: existing?.excludeRegex ?? '');
  final tolCtrl =
      TextEditingController(text: '${existing?.tolerance ?? 50}');

  var selectedSubIds = <String>{...?existing?.subscriptionIds};
  var selectedProfileIds = <String>{...?existing?.profileIds};
  var excludedCountries = <String>{...?existing?.excludedCountries};
  var excludedProtocols = <String>{...?existing?.excludedProtocols};
  var mode = existing?.mode ?? 'stability';
  var interval = existing?.interval ?? '3m';
  var pool = existing?.pool ?? 4;
  var fallbackTarget = existing?.fallbackTarget ?? '';
  var profileSearch = '';

  const probePresets = <(String, String)>[
    ('gstatic', 'https://www.gstatic.com/generate_204'),
    ('YouTube', 'https://www.youtube.com/generate_204'),
    ('Telegram', 'https://core.telegram.org/favicon.ico'),
    ('Discord', 'https://discord.com/api/v9/experiments'),
    ('ChatGPT', 'https://chatgpt.com/cdn-cgi/trace'),
  ];
  const protocolOptions = <String>[
    'vless',
    'vmess',
    'trojan',
    'shadowsocks',
    'hysteria2',
    'tuic',
    'wireguard',
    'anytls',
  ];

  CustomBalancer? saved;
  await showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    builder: (sheetCtx) => StatefulBuilder(
      builder: (ctx, setStateSheet) {
        final tokens = ctx.tokens;
        final subs = controller.settings.visibleSubscriptions;
        final allProfiles =
            controller.sortProfiles(controller.settings.visibleProfiles);
        final hasStandalone = allProfiles.any((p) => p.subscriptionId.isEmpty);

        final draft = CustomBalancer(
          id: existing?.id ?? '',
          name: nameCtrl.text.trim(),
          profileIds: selectedProfileIds.toList(growable: false),
          subscriptionIds: selectedSubIds.toList(growable: false),
          includeRegex: incCtrl.text.trim(),
          excludeRegex: excCtrl.text.trim(),
          excludedCountries: excludedCountries.toList(growable: false),
          excludedProtocols: excludedProtocols.toList(growable: false),
          mode: mode,
          probeUrl: urlCtrl.text.trim(),
          interval: interval,
          tolerance: int.tryParse(tolCtrl.text.trim()) ?? 50,
          pool: pool,
          fallbackTarget: fallbackTarget,
        );
        final poolCount = controller.effectiveProfilesForBalancer(draft).length;

        final q = profileSearch.trim().toLowerCase();
        final filteredProfiles = q.isEmpty
            ? allProfiles
            : allProfiles
                .where((p) =>
                    p.displayName.toLowerCase().contains(q) ||
                    p.server.toLowerCase().contains(q) ||
                    p.type.toLowerCase().contains(q))
                .toList(growable: false);

        return SafeArea(
          child: Padding(
            padding: EdgeInsets.only(
              bottom: MediaQuery.viewInsetsOf(ctx).bottom,
            ),
            child: ConstrainedBox(
              constraints: BoxConstraints(
                maxHeight: MediaQuery.sizeOf(ctx).height * 0.9,
              ),
              child: ListView(
                padding: const EdgeInsets.fromLTRB(
                  Space.lg,
                  0,
                  Space.lg,
                  Space.lg,
                ),
                children: [
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          existing == null
                              ? 'Новый балансировщик'
                              : 'Редактировать балансировщик',
                          style: Theme.of(ctx).textTheme.titleMedium,
                        ),
                      ),
                      Pill(
                        label: 'В пуле: $poolCount',
                        color: poolCount > 0 ? tokens.accent : tokens.muted,
                        filled: poolCount > 0,
                      ),
                    ],
                  ),
                  const SizedBox(height: Space.md),
                  TextField(
                    controller: nameCtrl,
                    decoration: const InputDecoration(
                      labelText: 'Название',
                      hintText: 'Например: Европа быстрые, Игры, Резерв',
                    ),
                  ),
                  const SizedBox(height: Space.md),
                  const SectionLabel('Подписки и группы'),
                  Wrap(
                    spacing: 6,
                    runSpacing: 6,
                    children: [
                      for (final sub in subs)
                        FilterChip(
                          label: Text(
                            sub.name.isNotEmpty ? sub.name : sub.url,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                          selected: selectedSubIds.contains(sub.id),
                          onSelected: (sel) => setStateSheet(() {
                            if (sel) {
                              selectedSubIds.add(sub.id);
                            } else {
                              selectedSubIds.remove(sub.id);
                            }
                          }),
                        ),
                      if (hasStandalone)
                        FilterChip(
                          label: const Text('Ручные серверы'),
                          selected: selectedSubIds.contains('__standalone__'),
                          onSelected: (sel) => setStateSheet(() {
                            if (sel) {
                              selectedSubIds.add('__standalone__');
                            } else {
                              selectedSubIds.remove('__standalone__');
                            }
                          }),
                        ),
                    ],
                  ),
                  const SizedBox(height: Space.md),
                  ExpansionTile(
                    tilePadding: EdgeInsets.zero,
                    childrenPadding: const EdgeInsets.only(bottom: Space.sm),
                    title: Text(
                      'Отдельные серверы (${selectedProfileIds.length})',
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                        color: tokens.ink,
                      ),
                    ),
                    children: [
                      if (allProfiles.length > 6)
                        Padding(
                          padding: const EdgeInsets.only(bottom: Space.xs),
                          child: TextField(
                            onChanged: (v) =>
                                setStateSheet(() => profileSearch = v),
                            decoration: const InputDecoration(
                              hintText: 'Поиск сервера...',
                              prefixIcon: Icon(Icons.search, size: 18),
                              isDense: true,
                            ),
                          ),
                        ),
                      for (final p in filteredProfiles.take(60))
                        CheckboxListTile(
                          dense: true,
                          contentPadding: EdgeInsets.zero,
                          value: selectedProfileIds.contains(p.id),
                          title: Text(
                            p.displayName,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                          subtitle: Text('${p.fullTransportLabel} · ${p.server}'),
                          onChanged: (checked) => setStateSheet(() {
                            if (checked == true) {
                              selectedProfileIds.add(p.id);
                            } else {
                              selectedProfileIds.remove(p.id);
                            }
                          }),
                        ),
                    ],
                  ),
                  ExpansionTile(
                    tilePadding: EdgeInsets.zero,
                    childrenPadding: const EdgeInsets.only(bottom: Space.sm),
                    title: Text(
                      'Фильтры пула',
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                        color: tokens.ink,
                      ),
                    ),
                    children: [
                      TextField(
                        controller: incCtrl,
                        onChanged: (_) => setStateSheet(() {}),
                        decoration: const InputDecoration(
                          labelText: 'Оставить (regex / подстрока)',
                          hintText: 'DE|NL|FI',
                          isDense: true,
                        ),
                      ),
                      const SizedBox(height: Space.sm),
                      TextField(
                        controller: excCtrl,
                        onChanged: (_) => setStateSheet(() {}),
                        decoration: const InputDecoration(
                          labelText: 'Исключить (regex / подстрока)',
                          hintText: 'RU|BY|test',
                          isDense: true,
                        ),
                      ),
                      const SizedBox(height: Space.sm),
                      Align(
                        alignment: Alignment.centerLeft,
                        child: Text(
                          'Исключить страны',
                          style: TextStyle(fontSize: 11.5, color: tokens.muted),
                        ),
                      ),
                      const SizedBox(height: 4),
                      Wrap(
                        spacing: 6,
                        runSpacing: 4,
                        children: [
                          for (final c in BalancerSettings.commonCountryFilters)
                            FilterChip(
                              visualDensity: VisualDensity.compact,
                              label: Text('${c.$1} ${c.$3}'),
                              selected: excludedCountries.contains(c.$1),
                              onSelected: (sel) => setStateSheet(() {
                                if (sel) {
                                  excludedCountries.add(c.$1);
                                } else {
                                  excludedCountries.remove(c.$1);
                                }
                              }),
                            ),
                        ],
                      ),
                      const SizedBox(height: Space.sm),
                      Align(
                        alignment: Alignment.centerLeft,
                        child: Text(
                          'Исключить протоколы',
                          style: TextStyle(fontSize: 11.5, color: tokens.muted),
                        ),
                      ),
                      const SizedBox(height: 4),
                      Wrap(
                        spacing: 6,
                        runSpacing: 4,
                        children: [
                          for (final proto in protocolOptions)
                            FilterChip(
                              visualDensity: VisualDensity.compact,
                              label: Text(proto.toUpperCase()),
                              selected: excludedProtocols.contains(proto),
                              onSelected: (sel) => setStateSheet(() {
                                if (sel) {
                                  excludedProtocols.add(proto);
                                } else {
                                  excludedProtocols.remove(proto);
                                }
                              }),
                            ),
                        ],
                      ),
                    ],
                  ),
                  const SizedBox(height: Space.sm),
                  const SectionLabel('Политика балансировки'),
                  Wrap(
                    spacing: 6,
                    runSpacing: 6,
                    children: [
                      for (final opt in BalancerSettings.modes)
                        ChoiceChip(
                          visualDensity: VisualDensity.compact,
                          label: Text(opt.shortLabel),
                          selected: mode == opt.id,
                          onSelected: (_) => setStateSheet(() => mode = opt.id),
                        ),
                    ],
                  ),
                  const SizedBox(height: Space.sm),
                  TextField(
                    controller: urlCtrl,
                    decoration: const InputDecoration(
                      labelText: 'URL проверки (probeUrl)',
                      hintText: 'По умолчанию из общих настроек балансировщика',
                      isDense: true,
                    ),
                  ),
                  const SizedBox(height: 6),
                  Wrap(
                    spacing: 6,
                    runSpacing: 4,
                    children: [
                      for (final preset in probePresets)
                        ActionChip(
                          visualDensity: VisualDensity.compact,
                          label: Text(preset.$1),
                          onPressed: () =>
                              setStateSheet(() => urlCtrl.text = preset.$2),
                        ),
                    ],
                  ),
                  const SizedBox(height: Space.sm),
                  Row(
                    children: [
                      Text(
                        'Интервал',
                        style: TextStyle(fontSize: 12, color: tokens.muted),
                      ),
                      const SizedBox(width: Space.sm),
                      Expanded(
                        child: Wrap(
                          spacing: 6,
                          children: [
                            for (final iv in const ['1m', '3m', '5m', '10m'])
                              ChoiceChip(
                                visualDensity: VisualDensity.compact,
                                label: Text(iv),
                                selected: interval == iv,
                                onSelected: (_) =>
                                    setStateSheet(() => interval = iv),
                              ),
                          ],
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: Space.xs),
                  Row(
                    children: [
                      Text(
                        'Пул Top-N',
                        style: TextStyle(fontSize: 12, color: tokens.muted),
                      ),
                      const SizedBox(width: Space.sm),
                      Expanded(
                        child: Wrap(
                          spacing: 6,
                          children: [
                            for (final n in const [1, 2, 3, 4, 6, 8])
                              ChoiceChip(
                                visualDensity: VisualDensity.compact,
                                label: Text('$n'),
                                selected: pool == n,
                                onSelected: (_) =>
                                    setStateSheet(() => pool = n),
                              ),
                          ],
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: Space.sm),
                  TextField(
                    controller: tolCtrl,
                    keyboardType: TextInputType.number,
                    decoration: const InputDecoration(
                      labelText: 'Допуск переключения (мс)',
                      isDense: true,
                    ),
                  ),
                  const SizedBox(height: Space.sm),
                  HairlineCard(
                    padding: const EdgeInsets.symmetric(
                      horizontal: Space.md,
                      vertical: 10,
                    ),
                    onTap: () => showRouteTargetPickerSheet(
                      ctx,
                      controller: controller,
                      title: 'Резервный выход',
                      currentAction: fallbackTarget,
                      allowClear: true,
                      excludeBalancerId: existing?.id,
                      onSelected: (next) =>
                          setStateSheet(() => fallbackTarget = next),
                    ),
                    child: Row(
                      children: [
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              const Text(
                                'Резервный выход (fallback)',
                                style: TextStyle(
                                  fontSize: 13,
                                  fontWeight: FontWeight.w500,
                                ),
                              ),
                              Text(
                                fallbackTarget.isEmpty
                                    ? 'Не задан'
                                    : routeActionShortLabel(
                                        controller,
                                        fallbackTarget,
                                      ),
                                style: TextStyle(
                                  fontSize: 11.5,
                                  color: fallbackTarget.isEmpty
                                      ? tokens.muted
                                      : tokens.accent,
                                ),
                              ),
                            ],
                          ),
                        ),
                        Icon(
                          Icons.chevron_right_rounded,
                          size: 18,
                          color: tokens.faint,
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: Space.md),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.end,
                    children: [
                      TextButton(
                        onPressed: () => Navigator.pop(sheetCtx),
                        child: const Text('Отмена'),
                      ),
                      const SizedBox(width: Space.sm),
                      FilledButton(
                        onPressed: () async {
                          final toSave = CustomBalancer(
                            id: existing?.id ?? '',
                            name: nameCtrl.text.trim().isEmpty
                                ? 'Балансировщик'
                                : nameCtrl.text.trim(),
                            enabled: existing?.enabled ?? true,
                            profileIds:
                                selectedProfileIds.toList(growable: false),
                            subscriptionIds:
                                selectedSubIds.toList(growable: false),
                            includeRegex: incCtrl.text.trim(),
                            excludeRegex: excCtrl.text.trim(),
                            excludedCountries:
                                excludedCountries.toList(growable: false),
                            excludedProtocols:
                                excludedProtocols.toList(growable: false),
                            mode: mode,
                            probeUrl: urlCtrl.text.trim(),
                            interval: interval,
                            tolerance: (int.tryParse(tolCtrl.text.trim()) ?? 50)
                                .clamp(1, 5000),
                            pool: pool,
                            poolTolerance: existing?.poolTolerance ?? 80,
                            stickyHash: existing?.stickyHash ??
                                const ['domain', 'dest_ip'],
                            quotaMib: existing?.quotaMib ?? 0,
                            fallbackTarget: fallbackTarget,
                          );
                          saved = await controller.saveCustomBalancer(toSave);
                          if (sheetCtx.mounted) Navigator.pop(sheetCtx);
                        },
                        child: const Text('Сохранить'),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ),
        );
      },
    ),
  );

  nameCtrl.dispose();
  urlCtrl.dispose();
  incCtrl.dispose();
  excCtrl.dispose();
  tolCtrl.dispose();
  return saved;
}
