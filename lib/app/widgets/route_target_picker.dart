import 'package:flutter/material.dart';

import '../../core/app_controller.dart';
import '../../core/models/runtime_config.dart';
import '../theme/tokens.dart';
import 'morphe.dart';

/// Возвращает читаемое название выбранного балансировщика, группы, подписки
/// или конкретного сервера для значений `bal:<id>`, `sub:<id>` и `profile:<id>`.
/// Для базовых действий возвращает `null`.
String? resolveRouteTargetLabel(AppController controller, String action) {
  if (action.startsWith('bal:')) {
    final balId = action.substring('bal:'.length).trim();
    final bal = controller.settings.customBalancers
        .where((b) => b.id == balId)
        .firstOrNull;
    if (bal != null) {
      return bal.name.isNotEmpty ? bal.name : 'Балансировщик';
    }
    return 'Балансировщик';
  }
  if (action.startsWith('sub:')) {
    final subId = action.substring('sub:'.length).trim();
    final sub = controller.settings.subscriptions
        .where((s) => s.id == subId)
        .firstOrNull;
    if (sub != null) {
      return sub.name.isNotEmpty ? sub.name : sub.url;
    }
    return 'Группа / подписка';
  }
  if (action.startsWith('profile:')) {
    final profId = action.substring('profile:'.length).trim();
    final prof = controller.settings.profiles
        .where((p) => p.id == profId)
        .firstOrNull;
    if (prof != null) {
      return prof.displayName.isNotEmpty
          ? prof.displayName
          : '${prof.server}:${prof.port}';
    }
    return 'Сервер';
  }
  return null;
}

/// Возвращает короткую читаемую подпись для любого значения маршрута.
String routeActionShortLabel(AppController controller, String action) {
  final pinned = resolveRouteTargetLabel(controller, action);
  if (pinned != null) return pinned;
  return switch (action) {
    'direct' => 'Напрямую',
    'desync' => 'Desync',
    'block' => 'Блок',
    'proxy' || '' => 'Прокси',
    _ => action,
  };
}

/// Единая шторка выбора цели маршрутизации: базовые режимы, группы серверов (URLTest),
/// подписки и отдельные серверы.
Future<void> showRouteTargetPickerSheet(
  BuildContext context, {
  required AppController controller,
  required String title,
  required String currentAction,
  required ValueChanged<String> onSelected,
  bool allowClear = false,
  String? excludeBalancerId,
  Future<SubscriptionEntry?> Function()? onCreateGroup,
  Future<CustomBalancer?> Function()? onCreateBalancer,
}) async {
  var searchQuery = '';

  await showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    builder: (ctx) => StatefulBuilder(
      builder: (ctx, setStateSheet) {
        final tokens = ctx.tokens;
        final customBalancers = controller.settings.customBalancers
            .where((b) => b.enabled && b.id != excludeBalancerId)
            .toList(growable: false);
        final subs = controller.settings.visibleSubscriptions;
        final groups = subs.where((s) => s.isCombinedGroup).toList(growable: false);
        final regularSubs =
            subs.where((s) => !s.isCombinedGroup).toList(growable: false);
        final allProfiles =
            controller.sortProfiles(controller.settings.visibleProfiles);
        final q = searchQuery.trim().toLowerCase();
        final filteredProfiles = q.isEmpty
            ? allProfiles
            : allProfiles
                .where((p) =>
                    p.displayName.toLowerCase().contains(q) ||
                    (p.detectedCountry?.$3.toLowerCase().contains(q) ?? false) ||
                    p.server.toLowerCase().contains(q) ||
                    p.type.toLowerCase().contains(q))
                .toList(growable: false);

        return SafeArea(
          child: ConstrainedBox(
            constraints: BoxConstraints(
              maxHeight: MediaQuery.sizeOf(ctx).height * 0.82,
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
                  'Выберите режим маршрутизации, группу серверов (URLTest) или конкретный сервер.',
                  style: Theme.of(ctx).textTheme.bodySmall,
                ),
                const SizedBox(height: Space.md),
                if (allowClear && currentAction.isNotEmpty)
                  ListTile(
                    dense: true,
                    leading: Icon(Icons.restart_alt_rounded, color: tokens.muted),
                    title: const Text('Сбросить правило (по умолчанию)'),
                    onTap: () {
                      Navigator.pop(ctx);
                      onSelected('');
                    },
                  ),
                ListTile(
                  dense: true,
                  leading: Icon(
                    currentAction == 'proxy' || (!allowClear && currentAction.isEmpty)
                        ? Icons.radio_button_checked
                        : Icons.radio_button_off,
                    color: tokens.accent,
                  ),
                  title: const Text('Через общий туннель (по умолчанию)'),
                  selected: currentAction == 'proxy' ||
                      (!allowClear && currentAction.isEmpty),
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
                if (customBalancers.isNotEmpty || onCreateBalancer != null) ...[
                  const Hairline(),
                  Padding(
                    padding: const EdgeInsets.only(top: Space.sm, bottom: Space.xs),
                    child: Row(
                      children: [
                        Expanded(
                          child: Text(
                            'Балансировщики',
                            style: TextStyle(
                              fontSize: 11.5,
                              fontWeight: FontWeight.w600,
                              color: tokens.muted,
                            ),
                          ),
                        ),
                        if (onCreateBalancer != null)
                          TextButton.icon(
                            style: TextButton.styleFrom(
                              visualDensity: VisualDensity.compact,
                              padding: const EdgeInsets.symmetric(
                                horizontal: 8,
                                vertical: 4,
                              ),
                            ),
                            onPressed: () async {
                              final created = await onCreateBalancer();
                              if (created != null && ctx.mounted) {
                                Navigator.pop(ctx);
                                onSelected('bal:${created.id}');
                              } else if (ctx.mounted) {
                                setStateSheet(() {});
                              }
                            },
                            icon: const Icon(Icons.add_rounded, size: 16),
                            label: const Text(
                              'Создать',
                              style: TextStyle(fontSize: 11.5),
                            ),
                          ),
                      ],
                    ),
                  ),
                  for (final bal in customBalancers)
                    Builder(
                      builder: (_) {
                        final targetVal = 'bal:${bal.id}';
                        final count =
                            controller.effectiveProfilesForBalancer(bal).length;
                        final modeLabel =
                            BalancerSettings.optionFor(bal.mode).shortLabel;
                        return ListTile(
                          dense: true,
                          leading: Icon(
                            currentAction == targetVal
                                ? Icons.radio_button_checked
                                : Icons.radio_button_off,
                            color: currentAction == targetVal
                                ? tokens.accent
                                : null,
                          ),
                          title: Text(
                            bal.name.isNotEmpty ? bal.name : 'Балансировщик',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                          subtitle: Text('$count серв. · $modeLabel · ${bal.interval}'),
                          selected: currentAction == targetVal,
                          onTap: () {
                            Navigator.pop(ctx);
                            onSelected(targetVal);
                          },
                        );
                      },
                    ),
                ],
                if (groups.isNotEmpty || onCreateGroup != null) ...[
                  const Hairline(),
                  Padding(
                    padding: const EdgeInsets.only(top: Space.sm, bottom: Space.xs),
                    child: Row(
                      children: [
                        Expanded(
                          child: Text(
                            'Группы серверов (URLTest)',
                            style: TextStyle(
                              fontSize: 11.5,
                              fontWeight: FontWeight.w600,
                              color: tokens.muted,
                            ),
                          ),
                        ),
                        if (onCreateGroup != null)
                          TextButton.icon(
                            style: TextButton.styleFrom(
                              visualDensity: VisualDensity.compact,
                              padding: const EdgeInsets.symmetric(
                                horizontal: 8,
                                vertical: 4,
                              ),
                            ),
                            onPressed: () async {
                              final created = await onCreateGroup();
                              if (created != null && ctx.mounted) {
                                Navigator.pop(ctx);
                                onSelected('sub:${created.id}');
                              } else if (ctx.mounted) {
                                setStateSheet(() {});
                              }
                            },
                            icon: const Icon(Icons.add_rounded, size: 16),
                            label: const Text(
                              'Создать группу',
                              style: TextStyle(fontSize: 11.5),
                            ),
                          ),
                      ],
                    ),
                  ),
                  if (groups.isEmpty)
                    Padding(
                      padding: const EdgeInsets.only(bottom: Space.sm),
                      child: Text(
                        'Создайте группу с нужными серверами (по странам, тегам или галочками) — балансировщик URLTest автоматически выберет лучший узел внутри неё.',
                        style: TextStyle(fontSize: 11.5, color: tokens.faint),
                      ),
                    ),
                  for (final grp in groups)
                    Builder(
                      builder: (_) {
                        final targetVal = 'sub:${grp.id}';
                        final count = controller
                            .effectiveProfilesForSubscription(
                              grp,
                              fallbackToAll: false,
                            )
                            .length;
                        final modeLabel = grp.selectedProfileIds.isNotEmpty
                            ? ' · вручную'
                            : '';
                        return ListTile(
                          dense: true,
                          leading: Icon(
                            currentAction == targetVal
                                ? Icons.radio_button_checked
                                : Icons.radio_button_off,
                            color: currentAction == targetVal ? tokens.accent : null,
                          ),
                          title: Text(
                            grp.name.isNotEmpty ? grp.name : 'Группа серверов',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                          subtitle: Text(
                            '$count серверов · Автовыбор (URLTest)$modeLabel',
                          ),
                          selected: currentAction == targetVal,
                          onTap: () {
                            Navigator.pop(ctx);
                            onSelected(targetVal);
                          },
                        );
                      },
                    ),
                ],
                if (regularSubs.isNotEmpty) ...[
                  const Hairline(),
                  Padding(
                    padding: const EdgeInsets.only(top: Space.sm, bottom: Space.xs),
                    child: Text(
                      'Подписки (URLTest)',
                      style: TextStyle(
                        fontSize: 11.5,
                        fontWeight: FontWeight.w600,
                        color: tokens.muted,
                      ),
                    ),
                  ),
                  for (final sub in regularSubs)
                    Builder(
                      builder: (_) {
                        final targetVal = 'sub:${sub.id}';
                        final count = controller
                            .effectiveProfilesForSubscription(sub)
                            .length;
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
                if (allProfiles.isNotEmpty) ...[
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
                  if (allProfiles.length > 8)
                    Padding(
                      padding: const EdgeInsets.only(bottom: Space.xs),
                      child: TextField(
                        onChanged: (v) => setStateSheet(() => searchQuery = v),
                        style: const TextStyle(fontSize: 13),
                        decoration: const InputDecoration(
                          hintText: 'Поиск сервера...',
                          prefixIcon: Icon(Icons.search, size: 18),
                          isDense: true,
                        ),
                      ),
                    ),
                  for (final p in filteredProfiles)
                    ListTile(
                      dense: true,
                      leading: Icon(
                        currentAction == 'profile:${p.id}'
                            ? Icons.radio_button_checked
                            : Icons.radio_button_off,
                        color: currentAction == 'profile:${p.id}'
                            ? tokens.accent
                            : null,
                      ),
                      title: Text(p.displayName, maxLines: 1, overflow: TextOverflow.ellipsis),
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
        );
      },
    ),
  );
}
