import 'package:flutter/material.dart';

import '../../app/theme/tokens.dart';
import '../../app/widgets/morphe.dart';
import '../../app/widgets/route_target_picker.dart';
import '../../core/app_controller.dart';
import '../../core/models/runtime_config.dart';
import '../profiles/custom_balancer_sheet.dart';
import '../profiles/profiles_tab.dart' show showCombinedGroupDialog;

/// Блок секций маршрутизации с составными условиями на вкладке «Правила».
class RoutingSectionsSection extends StatelessWidget {
  const RoutingSectionsSection({super.key, required this.controller});

  final AppController controller;

  @override
  Widget build(BuildContext context) {
    final tokens = context.tokens;
    final sections = controller.settings.routingSections;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SectionLabel(
          'Секции маршрутизации',
          trailing: TextButton.icon(
            style: TextButton.styleFrom(
              visualDensity: VisualDensity.compact,
              padding: const EdgeInsets.symmetric(horizontal: 8),
            ),
            onPressed: () => showRoutingSectionEditor(context, controller),
            icon: const Icon(Icons.add, size: 16),
            label: const Text('Секция'),
          ),
        ),
        if (sections.isEmpty)
          HairlineCard(
            padding: const EdgeInsets.all(Space.md),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  'Объединяйте списки .trs, домены, порты, приложения и условия сети в одну секцию и направляйте в свой балансировщик, сервер или Desync.',
                  style: TextStyle(fontSize: 12, color: tokens.muted),
                ),
                const SizedBox(height: Space.sm),
                OutlinedButton.icon(
                  style: OutlinedButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                  ),
                  onPressed: () =>
                      showRoutingSectionEditor(context, controller),
                  icon: const Icon(Icons.add_rounded, size: 16),
                  label: const Text('Создать секцию'),
                ),
              ],
            ),
          )
        else
          for (var i = 0; i < sections.length; i++) ...[
            Builder(
              builder: (_) {
                final sec = sections[i];
                final targetLabel =
                    routeActionShortLabel(controller, sec.target);
                final targetBadge = (sec.target == 'desync' &&
                        sec.desyncPreset.trim().isNotEmpty)
                    ? '$targetLabel (${sec.desyncPreset.trim()})'
                    : targetLabel;
                return Padding(
                  padding: const EdgeInsets.only(bottom: Space.sm),
                  child: HairlineCard(
                    padding: const EdgeInsets.fromLTRB(
                      Space.md,
                      8,
                      Space.xs,
                      10,
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            Expanded(
                              child: Text(
                                sec.name.isNotEmpty ? sec.name : 'Секция',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 13.5,
                                  fontWeight: FontWeight.w600,
                                  color: sec.enabled ? tokens.ink : tokens.muted,
                                ),
                              ),
                            ),
                            Switch.adaptive(
                              value: sec.enabled,
                              onChanged: (v) =>
                                  controller.toggleRoutingSection(sec.id, v),
                            ),
                          ],
                        ),
                        Wrap(
                          spacing: 6,
                          runSpacing: 4,
                          crossAxisAlignment: WrapCrossAlignment.center,
                          children: [
                            Pill(
                              label: sec.matchMode == 'all' ? 'ВСЕ (И)' : 'ЛЮБОЕ (ИЛИ)',
                              color: tokens.muted,
                            ),
                            for (final c in sec.conditions.take(4))
                              Pill(
                                label:
                                    '${c.invert ? "не " : ""}${c.typeLabel}: ${c.value}',
                                color: tokens.faint,
                              ),
                            if (sec.conditions.length > 4)
                              Pill(
                                label: '+${sec.conditions.length - 4}',
                                color: tokens.muted,
                              ),
                            Icon(
                              Icons.arrow_forward_rounded,
                              size: 14,
                              color: tokens.muted,
                            ),
                            Pill(
                              label: targetBadge,
                              color: tokens.accent,
                              filled: true,
                            ),
                          ],
                        ),
                        const SizedBox(height: 6),
                        Row(
                          children: [
                            if (i > 0)
                              IconButton(
                                tooltip: 'Выше (приоритет)',
                                visualDensity: VisualDensity.compact,
                                icon: const Icon(
                                  Icons.arrow_upward_rounded,
                                  size: 16,
                                ),
                                onPressed: () =>
                                    controller.reorderRoutingSection(i, i - 1),
                              ),
                            if (i < sections.length - 1)
                              IconButton(
                                tooltip: 'Ниже',
                                visualDensity: VisualDensity.compact,
                                icon: const Icon(
                                  Icons.arrow_downward_rounded,
                                  size: 16,
                                ),
                                onPressed: () =>
                                    controller.reorderRoutingSection(i, i + 1),
                              ),
                            const Spacer(),
                            TextButton.icon(
                              style: TextButton.styleFrom(
                                visualDensity: VisualDensity.compact,
                              ),
                              onPressed: () => showRoutingSectionEditor(
                                context,
                                controller,
                                existing: sec,
                              ),
                              icon: const Icon(Icons.edit_outlined, size: 15),
                              label: const Text('Изменить'),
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
                                  controller.removeRoutingSection(sec.id),
                            ),
                          ],
                        ),
                      ],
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

/// Модальный редактор секции маршрутизации.
Future<RoutingSection?> showRoutingSectionEditor(
  BuildContext context,
  AppController controller, {
  RoutingSection? existing,
}) async {
  final nameCtrl = TextEditingController(text: existing?.name ?? '');
  var matchMode = existing?.matchMode ?? 'any';
  var target = existing?.target ?? 'proxy';
  var desyncPreset = existing?.desyncPreset ?? '';
  var conditions = <SectionCondition>[...?existing?.conditions];

  const desyncPresets = <String>[
    '',
    'auto',
    'fake_split',
    'fake_disorder',
    'multi_split',
    'split',
    'disorder',
    'tlsrec',
    'fake',
    'oob',
    'disoob',
  ];

  RoutingSection? saved;
  await showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    builder: (sheetCtx) => StatefulBuilder(
      builder: (ctx, setStateSheet) {
        final tokens = ctx.tokens;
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
                  Text(
                    existing == null ? 'Новая секция' : 'Редактировать секцию',
                    style: Theme.of(ctx).textTheme.titleMedium,
                  ),
                  const SizedBox(height: Space.md),
                  TextField(
                    controller: nameCtrl,
                    decoration: const InputDecoration(
                      labelText: 'Название секции',
                      hintText: 'Например: Видео, Работа, Игры',
                    ),
                  ),
                  const SizedBox(height: Space.md),
                  const SectionLabel('Цель маршрута'),
                  HairlineCard(
                    padding: const EdgeInsets.symmetric(
                      horizontal: Space.md,
                      vertical: 10,
                    ),
                    onTap: () => showRouteTargetPickerSheet(
                      ctx,
                      controller: controller,
                      title: nameCtrl.text.trim().isNotEmpty
                          ? nameCtrl.text.trim()
                          : 'Секция',
                      currentAction: target,
                      onCreateGroup: () =>
                          showCombinedGroupDialog(ctx, controller),
                      onCreateBalancer: () =>
                          showCustomBalancerDialog(ctx, controller),
                      onSelected: (next) => setStateSheet(() {
                        target = next;
                        if (next != 'desync') desyncPreset = '';
                      }),
                    ),
                    child: Row(
                      children: [
                        Expanded(
                          child: Text(
                            routeActionShortLabel(controller, target),
                            style: TextStyle(
                              fontSize: 13.5,
                              fontWeight: FontWeight.w600,
                              color: tokens.accent,
                            ),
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
                  if (target == 'desync') ...[
                    const SizedBox(height: Space.sm),
                    const SectionLabel('Рецепт Desync (опционально)'),
                    Wrap(
                      spacing: 6,
                      runSpacing: 6,
                      children: [
                        for (final p in desyncPresets)
                          ChoiceChip(
                            visualDensity: VisualDensity.compact,
                            label: Text(p.isEmpty ? 'По умолч.' : p),
                            selected: desyncPreset == p,
                            onSelected: (_) =>
                                setStateSheet(() => desyncPreset = p),
                          ),
                      ],
                    ),
                  ],
                  const SizedBox(height: Space.md),
                  const SectionLabel('Логика условий'),
                  Wrap(
                    spacing: 8,
                    children: [
                      ChoiceChip(
                        label: const Text('Любое условие (ИЛИ)'),
                        selected: matchMode == 'any',
                        onSelected: (_) =>
                            setStateSheet(() => matchMode = 'any'),
                      ),
                      ChoiceChip(
                        label: const Text('Все условия (И)'),
                        selected: matchMode == 'all',
                        onSelected: (_) =>
                            setStateSheet(() => matchMode = 'all'),
                      ),
                    ],
                  ),
                  const SizedBox(height: Space.md),
                  Row(
                    children: [
                      const Expanded(child: SectionLabel('Условия секции')),
                      TextButton.icon(
                        style: TextButton.styleFrom(
                          visualDensity: VisualDensity.compact,
                        ),
                        onPressed: () async {
                          final added = await _showAddConditionDialog(
                            ctx,
                            controller,
                          );
                          if (added != null && ctx.mounted) {
                            setStateSheet(() => conditions.add(added));
                          }
                        },
                        icon: const Icon(Icons.add_rounded, size: 16),
                        label: const Text('Добавить условие'),
                      ),
                    ],
                  ),
                  if (conditions.isEmpty)
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: 8),
                      child: Text(
                        'Добавьте хотя бы одно условие (список .trs, домен, порт, приложение или параметр сети).',
                        style: TextStyle(fontSize: 12, color: tokens.muted),
                      ),
                    )
                  else
                    for (var i = 0; i < conditions.length; i++)
                      Padding(
                        padding: const EdgeInsets.only(bottom: 6),
                        child: HairlineCard(
                          padding: const EdgeInsets.fromLTRB(
                            Space.md,
                            6,
                            Space.xs,
                            6,
                          ),
                          child: Row(
                            children: [
                              Expanded(
                                child: Text(
                                  '${conditions[i].invert ? "НЕ " : ""}${conditions[i].typeLabel}: ${conditions[i].value}',
                                  style: const TextStyle(fontSize: 12.5),
                                ),
                              ),
                              IconButton(
                                tooltip: 'Удалить',
                                visualDensity: VisualDensity.compact,
                                icon: Icon(
                                  Icons.close_rounded,
                                  size: 16,
                                  color: tokens.muted,
                                ),
                                onPressed: () => setStateSheet(
                                  () => conditions.removeAt(i),
                                ),
                              ),
                            ],
                          ),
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
                          final sec = RoutingSection(
                            id: existing?.id ?? '',
                            name: nameCtrl.text.trim().isEmpty
                                ? 'Секция'
                                : nameCtrl.text.trim(),
                            enabled: existing?.enabled ?? true,
                            matchMode: matchMode,
                            conditions: conditions,
                            target: target,
                            desyncPreset:
                                target == 'desync' ? desyncPreset : '',
                          );
                          saved = await controller.saveRoutingSection(sec);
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
  return saved;
}

Future<SectionCondition?> _showAddConditionDialog(
  BuildContext context,
  AppController controller,
) async {
  var type = 'domain_suffix';
  var invert = false;
  final valCtrl = TextEditingController();
  final ruleSets = controller.settings.ruleSets;
  String? selectedRuleSet = ruleSets.isNotEmpty ? ruleSets.first.id : null;

  final result = await showDialog<SectionCondition>(
    context: context,
    builder: (dCtx) => StatefulBuilder(
      builder: (ctx, setStateDlg) {
        final spec = SectionCondition.conditionTypes.firstWhere(
          (e) => e.id == type,
          orElse: () => SectionCondition.conditionTypes.first,
        );
        return AlertDialog(
          title: const Text('Новое условие'),
          content: SizedBox(
            width: 380,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                DropdownButtonFormField<String>(
                  initialValue: type,
                  isExpanded: true,
                  decoration: const InputDecoration(
                    labelText: 'Тип условия',
                    isDense: true,
                  ),
                  items: [
                    for (final item in SectionCondition.conditionTypes)
                      DropdownMenuItem(
                        value: item.id,
                        child: Text(item.label, overflow: TextOverflow.ellipsis),
                      ),
                  ],
                  onChanged: (next) {
                    if (next == null) return;
                    setStateDlg(() {
                      type = next;
                      if (next == 'network_is_expensive' ||
                          next == 'network_is_constrained') {
                        valCtrl.text = 'true';
                      } else if (next == 'network') {
                        valCtrl.text = 'udp';
                      } else if (next == 'network_type') {
                        valCtrl.text = 'wifi';
                      } else if (next != 'rule_set') {
                        valCtrl.clear();
                      }
                    });
                  },
                ),
                const SizedBox(height: Space.md),
                if (type == 'rule_set' && ruleSets.isNotEmpty)
                  DropdownButtonFormField<String>(
                    initialValue: selectedRuleSet,
                    isExpanded: true,
                    decoration: const InputDecoration(
                      labelText: 'Список правил (.trs)',
                      isDense: true,
                    ),
                    items: [
                      for (final rs in ruleSets)
                        DropdownMenuItem(
                          value: rs.id,
                          child: Text(
                            '${rs.title} (${rs.id})',
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                    ],
                    onChanged: (next) =>
                        setStateDlg(() => selectedRuleSet = next),
                  )
                else
                  TextField(
                    controller: valCtrl,
                    decoration: InputDecoration(
                      labelText: 'Значение',
                      hintText: spec.hint,
                      isDense: true,
                    ),
                  ),
                const SizedBox(height: Space.sm),
                CheckboxListTile(
                  dense: true,
                  contentPadding: EdgeInsets.zero,
                  value: invert,
                  title: const Text('Инвертировать условие (НЕ)'),
                  onChanged: (v) => setStateDlg(() => invert = v == true),
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dCtx),
              child: const Text('Отмена'),
            ),
            FilledButton(
              onPressed: () {
                final val = (type == 'rule_set' && ruleSets.isNotEmpty)
                    ? (selectedRuleSet ?? '')
                    : valCtrl.text.trim();
                if (val.isEmpty) return;
                Navigator.pop(
                  dCtx,
                  SectionCondition(
                    id: 'c${DateTime.now().microsecondsSinceEpoch}',
                    type: type,
                    value: val,
                    invert: invert,
                  ),
                );
              },
              child: const Text('Добавить'),
            ),
          ],
        );
      },
    ),
  );

  valCtrl.dispose();
  return result;
}
