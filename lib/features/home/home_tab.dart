import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../app/app.dart';
import '../../app/theme/tokens.dart';
import '../../app/widgets/morphe.dart';
import '../../app/widgets/qr_code_view.dart';
import '../../core/app_controller.dart';
import '../../core/l10n/app_locale.dart';
import '../../core/models/runtime_config.dart';
import '../../core/models/tunnel_state.dart';
import '../../core/services/privacy_mask.dart';
import '../connections/connections_screen.dart';
import '../diagnostics/diagnostics_screen.dart';
import '../profiles/profiles_tab.dart'
    show MultiServiceBalancerCard, showBalancerSettingsSheet, showFptnTokenDialog;
import '../profiles/tv_receive_dialog.dart';

/// Главный экран: состояние туннеля и его включение.
class HomeTab extends StatefulWidget {
  const HomeTab({super.key});

  @override
  State<HomeTab> createState() => _HomeTabState();
}

class _HomeTabState extends State<HomeTab> {
  String _searchQuery = '';

  List<Profile> _filter(
    List<Profile> items,
    AppController controller, {
    SubscriptionEntry? contextSub,
  }) {
    final allowed = items
        .where((p) => controller.isProfileAllowedByFilters(p, contextSub: contextSub))
        .toList(growable: false);
    final base = allowed.isNotEmpty ? allowed : items;
    final q = _searchQuery.trim().toLowerCase();
    if (q.isEmpty) return base;
    return base
        .where((p) =>
            p.displayName.toLowerCase().contains(q) ||
            (p.detectedCountry?.$3.toLowerCase().contains(q) ?? false) ||
            p.server.toLowerCase().contains(q) ||
            p.type.toLowerCase().contains(q))
        .toList(growable: false);
  }

  @override
  Widget build(BuildContext context) {
    final controller = AppScope.of(context);
    final tokens = context.tokens;
    final tunnel = controller.tunnel;
    final isDesyncMode = controller.settings.routingMode == RoutingMode.desync;

    final isWideTv = MediaQuery.sizeOf(context).width >= 780;

    final dialAndModeColumn = Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        const SizedBox(height: Space.xs),
        ValueListenableBuilder<int>(
          valueListenable: controller.trafficRevision,
          builder: (context, _, _) => _PowerDial(
            status: tunnel.status,
            pausedWifiSsid: tunnel.pausedWifiSsid,
            downSpeed: controller.downSpeed,
            upSpeed: controller.upSpeed,
            pingMs: controller.urlTestPing,
            onPressed: (controller.canConnect ||
                    controller.settings.visibleSubscriptions.isNotEmpty ||
                    tunnel.isPausedByWifi)
                ? controller.toggleTunnel
                : null,
          ),
        ),
        const SizedBox(height: Space.md),
        _StatusLine(
          tunnel: tunnel,
          fallbackServerName: isDesyncMode
              ? 'Режим Десинхронизации (Desync)'
              : (controller.selectedProfile?.name ?? ''),
        ),
        if (tunnel.isPausedByWifi) ...[
          const SizedBox(height: Space.md),
          _HomeWifiPauseBanner(controller: controller),
        ],
        if (tunnel.error.isNotEmpty) ...[
          const SizedBox(height: Space.md),
          HairlineCard(
            padding: const EdgeInsets.all(Space.md),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Icon(
                  Icons.error_outline,
                  size: 16,
                  color: tokens.danger,
                ),
                const SizedBox(width: Space.sm),
                Expanded(
                  child: SelectableText(
                    tunnel.error,
                    style: TextStyle(
                      fontSize: 12.5,
                      height: 1.4,
                      color: tokens.danger,
                    ),
                  ),
                ),
                const SizedBox(width: Space.xs),
                IconButton(
                  tooltip: 'Скопировать ошибку',
                  constraints: const BoxConstraints(
                    minWidth: 28,
                    minHeight: 28,
                  ),
                  padding: EdgeInsets.zero,
                  visualDensity: VisualDensity.compact,
                  onPressed: () {
                    Clipboard.setData(ClipboardData(text: tunnel.error));
                    ScaffoldMessenger.maybeOf(context)?.showSnackBar(
                      const SnackBar(
                        content: Text('Текст ошибки скопирован'),
                      ),
                    );
                  },
                  icon: Icon(
                    Icons.copy_rounded,
                    size: 15,
                    color: tokens.danger,
                  ),
                ),
              ],
            ),
          ),
        ],
        const SizedBox(height: Space.lg),
        _QuickRoutingBar(controller: controller),
      ],
    );

    final detailsSlivers = _buildDetailsSlivers(
      context,
      controller,
      isWideTv: isWideTv,
    );

    return SafeArea(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(Space.lg, Space.lg, Space.lg, 0),
        child: Column(
          children: [
            Row(
              children: [
                const Expanded(
                  child: Wordmark(subtitle: 'Маршрутизация и туннелирование'),
                ),
                IconButton(
                  tooltip: AppLocale.tr(
                    'Режим приватности',
                    'Privacy Mode',
                  ),
                  onPressed: () =>
                      controller.setPrivacyMode(!controller.privacyMode),
                  icon: Icon(
                    controller.privacyMode
                        ? Icons.visibility_off_outlined
                        : Icons.visibility_outlined,
                    size: 20,
                    color: controller.privacyMode ? tokens.accent : null,
                  ),
                ),
                IconButton(
                  tooltip: 'Принять подписку с телефона по Wi-Fi (Android TV)',
                  onPressed: () => showTvReceiveDialog(context, controller),
                  icon: const Icon(Icons.tv_rounded, size: 20),
                ),
                IconButton(
                  tooltip: 'Сканировать QR-код подписки или сервера',
                  onPressed: () async {
                    final added = await controller.scanAndImportQr();
                    if (added == null || !context.mounted) return;
                    final msg = switch (added) {
                      -1 => 'Подписка по QR добавлена — серверы загружены',
                      0 => controller.lastError.isNotEmpty
                          ? controller.lastError
                          : 'QR-код не распознан',
                      _ => 'Импортировано серверов по QR: $added',
                    };
                    ScaffoldMessenger.maybeOf(context)?.showSnackBar(
                      SnackBar(content: Text(msg)),
                    );
                  },
                  icon: const Icon(Icons.qr_code_scanner_rounded, size: 20),
                ),
                IconButton(
                  tooltip: 'Диагностика и спидтест',
                  onPressed: () => Navigator.of(context).push(
                    MaterialPageRoute<void>(
                      builder: (_) => const DiagnosticsScreen(),
                    ),
                  ),
                  icon: const Icon(Icons.speed_rounded, size: 20),
                ),
              ],
            ),
            if (controller.hasAppUpdate || controller.hasCoreUpdate) ...[
              const SizedBox(height: Space.sm),
              HairlineCard(
                padding: const EdgeInsets.symmetric(
                  horizontal: Space.md,
                  vertical: Space.sm,
                ),
                child: Row(
                  children: [
                    Icon(
                      Icons.system_update_outlined,
                      size: 18,
                      color: tokens.accent,
                    ),
                    const SizedBox(width: Space.sm),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            controller.hasAppUpdate
                                ? '${AppLocale.tr("Доступно обновление приложения", "App update available")} v${controller.latestAppVersion} (${controller.updateChannel})'
                                : '${AppLocale.tr("Доступно обновление ядра", "Core update available")} v${controller.latestCoreVersion} (${controller.updateChannel})',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              fontSize: 12.5,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                          Text(
                            controller.hasAppUpdate
                                ? 'v${controller.installedAppVersion} -> v${controller.latestAppVersion}'
                                : 'v${controller.installedCoreVersion} -> v${controller.latestCoreVersion}',
                            style: TextStyle(
                              fontSize: 11,
                              fontFamily: 'monospace',
                              color: tokens.muted,
                            ),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(width: Space.sm),
                    FilledButton.tonal(
                      onPressed: controller.isAnyUpdateRunning
                          ? null
                          : () {
                              if (controller.hasAppUpdate) {
                                controller.updateAppOnly();
                              } else {
                                controller.updateEngineOnly();
                              }
                            },
                      child: Text(
                        controller.isAnyUpdateRunning
                            ? '${(controller.updateProgress * 100).round()}%'
                            : AppLocale.tr('Обновить', 'Update'),
                        style: const TextStyle(fontSize: 12),
                      ),
                    ),
                  ],
                ),
              ),
            ],
            const SizedBox(height: Space.xl),
            Expanded(
              child: isWideTv
                  ? Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        SizedBox(
                          width: 340,
                          child: SingleChildScrollView(
                            child: dialAndModeColumn,
                          ),
                        ),
                        const SizedBox(width: Space.xl),
                        Expanded(
                          child: CustomScrollView(
                            slivers: detailsSlivers,
                          ),
                        ),
                      ],
                    )
                  : CustomScrollView(
                      slivers: [
                        SliverToBoxAdapter(child: dialAndModeColumn),
                        ...detailsSlivers,
                      ],
                    ),
            ),
          ],
        ),
      ),
    );
  }

  List<Widget> _buildDetailsSlivers(
    BuildContext context,
    AppController controller, {
    required bool isWideTv,
  }) {
    final tokens = context.tokens;
    final tunnel = controller.tunnel;
    final visibleProfiles = controller.settings.visibleProfiles;
    final visibleSubs = controller.settings.visibleSubscriptions;
    final selectedId = controller.settings.selectedProfileId;

    final slivers = <Widget>[
      SliverToBoxAdapter(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (tunnel.status.isActive) ...[
              if (!isWideTv) const SizedBox(height: Space.lg),
              ValueListenableBuilder<int>(
                valueListenable: controller.trafficRevision,
                builder: (context, _, _) => _ExitNodeCard(controller: controller),
              ),
              const SizedBox(height: Space.lg),
            ] else if (!isWideTv) ...[
              const SizedBox(height: Space.lg),
            ],
            ValueListenableBuilder<int>(
              valueListenable: controller.trafficRevision,
              builder: (context, _, _) => _TrafficRow(controller: controller),
            ),
            const SizedBox(height: Space.lg),
            _StatsRow(controller: controller),
            const SizedBox(height: Space.lg),
            _ProfileCard(controller: controller),
            if (visibleProfiles.length >= 2 &&
                controller.settings.balancer.multiServiceEnabled) ...[
              const SizedBox(height: Space.md),
              MultiServiceBalancerCard(controller: controller),
            ],
            if (visibleProfiles.isNotEmpty) ...[
              const SizedBox(height: Space.lg),
              Row(
                children: [
                  Expanded(
                    child: TextField(
                      onChanged: (v) => setState(() => _searchQuery = v),
                      decoration: const InputDecoration(
                        hintText: 'Поиск сервера или страны...',
                        prefixIcon: Icon(Icons.search, size: 18),
                        isDense: true,
                      ),
                    ),
                  ),
                  const SizedBox(width: Space.sm),
                  FilledButton.tonalIcon(
                    onPressed: controller.pingingAll
                        ? null
                        : () async {
                            final best = await controller.autoSelectBestServer();
                            if (!context.mounted || best == null) return;
                            final ms = controller.pingOf(best.id);
                            ScaffoldMessenger.of(context).showSnackBar(
                              SnackBar(
                                content: Text(
                                  'Выбран лучший сервер: ${best.name} (${ms}ms)',
                                ),
                              ),
                            );
                          },
                    icon: controller.pingingAll
                        ? SizedBox(
                            width: 14,
                            height: 14,
                            child: CircularProgressIndicator(
                              strokeWidth: 2,
                              color: tokens.accent,
                            ),
                          )
                        : const Icon(Icons.network_check_rounded, size: 16),
                    label: const Text('Лучший'),
                  ),
                ],
              ),
              const SizedBox(height: Space.md),
            ],
          ],
        ),
      ),
    ];

    if (visibleProfiles.isNotEmpty) {
      if (visibleSubs.isNotEmpty) {
        final canReorderSubs =
            visibleSubs.length >= 2 && _searchQuery.trim().isEmpty;
        final allSubsCollapsed = canReorderSubs &&
            visibleSubs.every((s) => controller.isSubCollapsed(s.id));

        if (allSubsCollapsed) {
          slivers.add(
            SliverReorderableList(
              itemCount: visibleSubs.length,
              onReorderStart: (_) => HapticFeedback.mediumImpact(),
              onReorderItem: (oldIndex, newIndex) {
                HapticFeedback.selectionClick();
                unawaited(
                  controller.reorderSubscriptions(
                    oldIndex,
                    newIndex > oldIndex ? newIndex + 1 : newIndex,
                  ),
                );
              },
              proxyDecorator: (child, index, animation) {
                return Material(
                  color: Colors.transparent,
                  child: DecoratedBox(
                    position: DecorationPosition.foreground,
                    decoration: BoxDecoration(
                      borderRadius: BorderRadius.circular(Radii.card),
                      border: Border.all(color: tokens.accent, width: 1.5),
                    ),
                    child: child,
                  ),
                );
              },
              itemBuilder: (context, index) {
                final sub = visibleSubs[index];
                final rawSubProfiles =
                    controller.settings.profilesForSubscription(sub.id);
                return ReorderableDelayedDragStartListener(
                  key: ValueKey<String>('home-sub-reorder-${sub.id}'),
                  index: index,
                  child: Padding(
                    padding: const EdgeInsets.only(bottom: Space.md),
                    child: _buildSubscriptionHeaderCard(
                      context,
                      controller,
                      sub,
                      rawCount: controller.effectiveProfilesForSubscription(sub).length,
                      hasVisibleServers: rawSubProfiles.isNotEmpty,
                      isCollapsed: true,
                      dragHandle: ReorderableDragStartListener(
                        index: index,
                        child: Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 2,
                            vertical: 4,
                          ),
                          child: Icon(
                            Icons.drag_indicator_rounded,
                            size: 18,
                            color: tokens.faint,
                          ),
                        ),
                      ),
                    ),
                  ),
                );
              },
            ),
          );
        } else {
          for (final sub in visibleSubs) {
            final isCollapsed =
                controller.isSubCollapsed(sub.id) && _searchQuery.trim().isEmpty;
            final rawSubProfiles =
                controller.settings.profilesForSubscription(sub.id);
            final subProfiles = isCollapsed
                ? rawSubProfiles
                : _filter(
                    controller.sortProfiles(rawSubProfiles),
                    controller,
                    contextSub: sub,
                  );

            Widget headerCard;
            if (canReorderSubs) {
              headerCard = LayoutBuilder(
                builder: (context, constraints) {
                  Widget makeFeedbackCard() => Material(
                        color: Colors.transparent,
                        child: SizedBox(
                          width: constraints.maxWidth,
                          child: DecoratedBox(
                            position: DecorationPosition.foreground,
                            decoration: BoxDecoration(
                              borderRadius: BorderRadius.circular(Radii.card),
                              border: Border.all(
                                color: tokens.accent,
                                width: 1.5,
                              ),
                            ),
                            child: _buildSubscriptionHeaderCard(
                              context,
                              controller,
                              sub,
                              rawCount: controller.effectiveProfilesForSubscription(sub).length,
                              hasVisibleServers: subProfiles.isNotEmpty,
                              isCollapsed: true,
                            ),
                          ),
                        ),
                      );

                  final handleIcon = Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 2,
                      vertical: 4,
                    ),
                    child: Icon(
                      Icons.drag_indicator_rounded,
                      size: 18,
                      color: tokens.faint,
                    ),
                  );

                  final dragHandle = isCollapsed
                      ? Draggable<String>(
                          data: sub.id,
                          axis: Axis.vertical,
                          onDragStarted: () => HapticFeedback.mediumImpact(),
                          feedback: makeFeedbackCard(),
                          childWhenDragging:
                              Opacity(opacity: 0.35, child: handleIcon),
                          child: handleIcon,
                        )
                      : null;

                  final inner = _buildSubscriptionHeaderCard(
                    context,
                    controller,
                    sub,
                    rawCount: controller.effectiveProfilesForSubscription(sub).length,
                    hasVisibleServers: subProfiles.isNotEmpty,
                    isCollapsed: isCollapsed,
                    dragHandle: dragHandle,
                  );

                  final targetCard = DragTarget<String>(
                    onWillAcceptWithDetails: (d) => d.data != sub.id,
                    onAcceptWithDetails: (d) {
                      HapticFeedback.selectionClick();
                      unawaited(controller.moveSubscriptionTo(d.data, sub.id));
                    },
                    builder: (context, candidateData, rejectedData) {
                      if (candidateData.isEmpty) return inner;
                      return DecoratedBox(
                        position: DecorationPosition.foreground,
                        decoration: BoxDecoration(
                          borderRadius: BorderRadius.circular(Radii.card),
                          border: Border.all(color: tokens.accent, width: 1.5),
                        ),
                        child: inner,
                      );
                    },
                  );

                  if (!isCollapsed) return targetCard;
                  return LongPressDraggable<String>(
                    data: sub.id,
                    axis: Axis.vertical,
                    onDragStarted: () => HapticFeedback.mediumImpact(),
                    feedback: makeFeedbackCard(),
                    childWhenDragging: Opacity(opacity: 0.35, child: targetCard),
                    child: targetCard,
                  );
                },
              );
            } else {
              headerCard = _buildSubscriptionHeaderCard(
                context,
                controller,
                sub,
                rawCount: controller.effectiveProfilesForSubscription(sub).length,
                hasVisibleServers: subProfiles.isNotEmpty,
                isCollapsed: isCollapsed,
              );
            }

            slivers.add(
              SliverToBoxAdapter(
                child: Padding(
                  padding: EdgeInsets.only(
                    bottom:
                        (!isCollapsed && subProfiles.isNotEmpty) ? 4 : Space.md,
                  ),
                  child: headerCard,
                ),
              ),
            );

            if (!isCollapsed && subProfiles.isNotEmpty) {
              slivers.add(
                SliverList.builder(
                  itemCount: subProfiles.length,
                  itemBuilder: (context, index) {
                    final p = subProfiles[index];
                    return Padding(
                      key: ValueKey<String>('home-sub-${sub.id}-${p.id}'),
                      padding: EdgeInsets.only(
                        bottom: index == subProfiles.length - 1 ? Space.md : 4,
                      ),
                      child: _DashboardServerTile(
                        profile: p,
                        controller: controller,
                        selected: p.id == selectedId,
                        onSelect: () => controller.selectProfile(p.id),
                        onPing: () => controller.pingProfile(p.id),
                      ),
                    );
                  },
                ),
              );
            }
          }
        }

        final rawCustom = controller.settings.profilesForSubscription('');
        if (rawCustom.isNotEmpty) {
          final customProfiles = _filter(controller.sortProfiles(rawCustom), controller);
          slivers.add(
            SliverToBoxAdapter(
              child: SectionLabel(
                'Пользовательские серверы',
                trailing: Text(
                  '${rawCustom.length}',
                  style: Theme.of(context).textTheme.bodySmall,
                ),
              ),
            ),
          );
          slivers.add(
            SliverList.builder(
              itemCount: customProfiles.length,
              itemBuilder: (context, index) {
                final p = customProfiles[index];
                return Padding(
                  key: ValueKey<String>('home-custom-${p.id}'),
                  padding: const EdgeInsets.only(bottom: Space.sm),
                  child: _DashboardServerTile(
                    profile: p,
                    controller: controller,
                    selected: p.id == selectedId,
                    onSelect: () => controller.selectProfile(p.id),
                    onPing: () => controller.pingProfile(p.id),
                  ),
                );
              },
            ),
          );
        }
      } else {
        final sortedAll = _filter(controller.sortProfiles(visibleProfiles), controller);
        slivers.add(
          SliverToBoxAdapter(
            child: SectionLabel(
              'Серверы',
              trailing: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  IconButton(
                    tooltip: 'Сортировать по пингу',
                    icon: Icon(
                      Icons.sort_rounded,
                      size: 18,
                      color: controller.sortByPing ? tokens.accent : tokens.muted,
                    ),
                    onPressed: controller.toggleSortByPing,
                  ),
                  IconButton(
                    tooltip: 'Пропинговать все',
                    icon: controller.pingingAll
                        ? SizedBox(
                            width: 16,
                            height: 16,
                            child: CircularProgressIndicator(
                              strokeWidth: 2,
                              color: tokens.accent,
                            ),
                          )
                        : const Icon(Icons.network_ping, size: 18),
                    onPressed: controller.pingingAll
                        ? null
                        : () => controller.pingAllProfiles(),
                  ),
                ],
              ),
            ),
          ),
        );
        slivers.add(
          SliverList.builder(
            itemCount: sortedAll.length,
            itemBuilder: (context, index) {
              final p = sortedAll[index];
              return Padding(
                key: ValueKey<String>('home-srv-${p.id}'),
                padding: const EdgeInsets.only(bottom: Space.sm),
                child: _DashboardServerTile(
                  profile: p,
                  controller: controller,
                  selected: p.id == selectedId,
                  onSelect: () => controller.selectProfile(p.id),
                  onPing: () => controller.pingProfile(p.id),
                ),
              );
            },
          ),
        );
      }
    }

    slivers.add(const SliverToBoxAdapter(child: SizedBox(height: Space.lg)));
    return slivers;
  }

  Widget _buildSubscriptionHeaderCard(
    BuildContext context,
    AppController controller,
    SubscriptionEntry sub, {
    required int rawCount,
    required bool hasVisibleServers,
    required bool isCollapsed,
    Widget? dragHandle,
  }) {
    final tokens = context.tokens;
    final rawHost = Uri.tryParse(sub.url)?.host ?? sub.url;
    final title = sub.name.isNotEmpty
        ? sub.name
        : (controller.privacyMode ? PrivacyMask.maskServer(rawHost) : rawHost);

    return HairlineCard(
      padding: const EdgeInsets.all(Space.sm),
      child: Column(
        children: [
          FocusableTap(
            borderRadius: BorderRadius.circular(Radii.card),
            onTap: () => controller.toggleSubCollapsed(sub.id),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: Space.sm, vertical: Space.xs),
              child: Row(
                children: [
                  if (dragHandle != null) ...[
                    dragHandle,
                    const SizedBox(width: 2),
                  ],
                  Icon(
                    isCollapsed ? Icons.chevron_right : Icons.expand_more,
                    color: tokens.muted,
                    size: 20,
                  ),
                  const SizedBox(width: Space.xs),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            Flexible(
                              child: Text(
                                title,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: Theme.of(context).textTheme.titleSmall?.copyWith(
                                      fontWeight: FontWeight.w600,
                                    ),
                              ),
                            ),
                            if (sub.isFptnToken) ...[
                              const SizedBox(width: 6),
                              Container(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 5,
                                  vertical: 1,
                                ),
                                decoration: BoxDecoration(
                                  color: tokens.accent.withValues(alpha: 0.14),
                                  borderRadius: BorderRadius.circular(3),
                                  border: Border.all(
                                    color: tokens.accent.withValues(alpha: 0.4),
                                  ),
                                ),
                                child: Text(
                                  'FPTN · ${Profile.fptnObfuscationShortLabel(sub.fptnObfuscation)}',
                                  style: TextStyle(
                                    fontSize: 9,
                                    fontWeight: FontWeight.w700,
                                    fontFamily: 'monospace',
                                    color: tokens.accent,
                                  ),
                                ),
                              ),
                            ],
                          ],
                        ),
                        Text(
                          rawCount == 0
                              ? 'нет серверов'
                              : '$rawCount серверов · ${isCollapsed ? "развернуть" : "свернуть"}',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: Theme.of(context).textTheme.bodySmall?.copyWith(
                                fontSize: 11,
                                color: tokens.faint,
                              ),
                        ),
                      ],
                    ),
                  ),
                  IconButton(
                    visualDensity: VisualDensity.compact,
                    tooltip: 'Пропинговать все серверы',
                    icon: controller.pingingAll
                        ? SizedBox(
                            width: 16,
                            height: 16,
                            child: CircularProgressIndicator(
                              strokeWidth: 2,
                              color: tokens.accent,
                            ),
                          )
                        : const Icon(Icons.network_ping, size: 18),
                    onPressed: controller.pingingAll
                        ? null
                        : () => controller.pingAllProfiles(subscriptionId: sub.id),
                  ),
                  IconButton(
                    visualDensity: VisualDensity.compact,
                    tooltip: controller.sortByPing
                        ? 'Сортировка по пингу включена'
                        : 'Сортировать по пингу',
                    icon: Icon(
                      Icons.sort_rounded,
                      size: 18,
                      color: controller.sortByPing ? tokens.accent : tokens.muted,
                    ),
                    onPressed: controller.toggleSortByPing,
                  ),
                  IconButton(
                    visualDensity: VisualDensity.compact,
                    tooltip: sub.isFptnToken ? 'Настройки FPTN' : 'Обновить подписку',
                    icon: controller.loadingSubscription && !sub.isFptnToken
                        ? const SizedBox(
                            width: 14,
                            height: 14,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : Icon(sub.isFptnToken ? Icons.tune_rounded : Icons.sync, size: 18),
                    onPressed: controller.loadingSubscription
                        ? null
                        : () async {
                            if (sub.isFptnToken) {
                              await showFptnTokenDialog(
                                context,
                                controller,
                                sub.url,
                                existingSub: sub,
                              );
                              return;
                            }
                            final count = await controller.fetchSubscription(sub.id);
                            if (!context.mounted) return;
                            final msg = count > 0
                                ? 'Подписка обновлена (серверов: $count)'
                                : (controller.lastError.isNotEmpty
                                    ? controller.lastError
                                    : 'Не удалось обновить подписку');
                            ScaffoldMessenger.of(context).showSnackBar(
                              SnackBar(
                                content: Text(msg),
                                duration: const Duration(seconds: 2),
                              ),
                            );
                          },
                  ),
                ],
              ),
            ),
          ),
          if (!isCollapsed) ...[
            if (hasVisibleServers) ...[
              const Divider(height: Space.sm),
              HairlineCard(
                onTap: () => controller.selectProfile('auto:${sub.id}'),
                padding: const EdgeInsets.symmetric(
                  horizontal: Space.md,
                  vertical: Space.sm,
                ),
                child: Row(
                  children: [
                    Icon(
                      Icons.bolt_rounded,
                      size: 18,
                      color: controller.settings.selectedProfileId == 'auto:${sub.id}'
                          ? tokens.accent
                          : tokens.muted,
                    ),
                    const SizedBox(width: Space.sm),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            'Автовыбор (${controller.settings.balancer.modeOption.title})',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                                  fontWeight: FontWeight.w600,
                                  color: controller.settings.selectedProfileId == 'auto:${sub.id}'
                                      ? tokens.accent
                                      : tokens.ink,
                                ),
                          ),
                          const SizedBox(height: 2),
                          Text(
                            controller.settings.selectedProfileId == 'auto:${sub.id}' &&
                                    controller.activeBalancerWinner != null
                                ? 'Активен: ${controller.activeBalancerWinner!.name}'
                                : controller.settings.balancer.modeOption.subtitle,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: Theme.of(context).textTheme.bodySmall?.copyWith(
                                  fontSize: 11,
                                  color: controller.settings.selectedProfileId == 'auto:${sub.id}' &&
                                          controller.activeBalancerWinner != null
                                      ? tokens.success
                                      : tokens.faint,
                                ),
                          ),
                        ],
                      ),
                    ),
                    IconButton(
                      visualDensity: VisualDensity.compact,
                      padding: const EdgeInsets.all(4),
                      constraints: const BoxConstraints(minWidth: 30, minHeight: 30),
                      tooltip: 'Алгоритм балансировщика',
                      onPressed: () => showBalancerSettingsSheet(context, controller),
                      icon: Icon(
                        Icons.tune_rounded,
                        size: 17,
                        color: controller.settings.selectedProfileId == 'auto:${sub.id}'
                            ? tokens.accent
                            : tokens.muted,
                      ),
                    ),
                  ],
                ),
              ),
            ] else if (rawCount == 0) ...[
              const Divider(height: Space.sm),
              Padding(
                padding: const EdgeInsets.all(Space.md),
                child: Column(
                  children: [
                    if (controller.lastError.isNotEmpty) ...[
                      Row(
                        children: [
                          Icon(Icons.error_outline, size: 16, color: tokens.danger),
                          const SizedBox(width: Space.sm),
                          Expanded(
                            child: Text(
                              controller.lastError,
                              style: TextStyle(fontSize: 12, color: tokens.danger),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: Space.sm),
                    ],
                    FilledButton.icon(
                      onPressed: controller.loadingSubscription
                          ? null
                          : () => controller.fetchSubscription(sub.id),
                      icon: controller.loadingSubscription
                          ? const SizedBox(
                              width: 14,
                              height: 14,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            )
                          : const Icon(Icons.download, size: 16),
                      label: Text(
                        controller.loadingSubscription
                            ? 'Загрузка...'
                            : 'Загрузить серверы сейчас',
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ],
        ],
      ),
    );
  }
}

/// Многослойный тахионный реактор и спидометр подключения (вдохновлён OrbitDialView из MSN-GUARD,
/// адаптирован под Tachyon: 60 делений спидометра, 3-лепестковая электромагнитная волна,
/// ветвящиеся молнии, ударные волны, стеклянное 3D-ядро с бликом и пружинящим откликом).
class _PowerDial extends StatefulWidget {
  const _PowerDial({
    required this.status,
    required this.onPressed,
    this.pausedWifiSsid = '',
    this.downSpeed = 0,
    this.upSpeed = 0,
    this.pingMs,
  });

  final VpnStatus status;
  final VoidCallback? onPressed;
  final String pausedWifiSsid;
  final int downSpeed;
  final int upSpeed;
  final int? pingMs;

  @override
  State<_PowerDial> createState() => _PowerDialState();
}

class _PowerDialState extends State<_PowerDial> with TickerProviderStateMixin {
  late final AnimationController _loopController;
  late final AnimationController _revealController;
  late final CurvedAnimation _revealCurve;
  late final Listenable _dialRepaint;
  bool _pressed = false;
  bool _focused = false;

  @override
  void initState() {
    super.initState();
    _loopController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 3600),
    );
    if (widget.status.isActive || widget.status.isBusy) {
      _loopController.repeat();
    }
    _revealController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 650),
      value: widget.status == VpnStatus.connected ? 1.0 : 0.0,
    );
    _revealCurve = CurvedAnimation(
      parent: _revealController,
      curve: const Cubic(0.22, 1.0, 0.36, 1.0),
    );
    _dialRepaint = Listenable.merge([_loopController, _revealController]);
  }

  @override
  void didUpdateWidget(covariant _PowerDial oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.status != oldWidget.status) {
      if (widget.status.isActive || widget.status.isBusy) {
        if (!_loopController.isAnimating) {
          _loopController.repeat();
        }
      } else {
        _loopController.stop();
      }
      if (widget.status == VpnStatus.connected) {
        HapticFeedback.heavyImpact();
        _revealController.forward(from: 0.0);
      } else if (widget.status == VpnStatus.failed) {
        HapticFeedback.vibrate();
        _revealController.reverse();
      } else {
        _revealController.animateTo(
          0.0,
          duration: const Duration(milliseconds: 320),
          curve: const Cubic(0.22, 1.0, 0.36, 1.0),
        );
      }
    }
  }

  @override
  void dispose() {
    _revealCurve.dispose();
    _loopController.dispose();
    _revealController.dispose();
    super.dispose();
  }

  static String _shortSpeed(int bytesPerSec) {
    if (bytesPerSec <= 0) return '';
    if (bytesPerSec < 1024) return '$bytesPerSec Б/с';
    if (bytesPerSec < 1024 * 1024) {
      return '${(bytesPerSec / 1024).toStringAsFixed(0)} КБ/с';
    }
    return '${(bytesPerSec / (1024 * 1024)).toStringAsFixed(1)} МБ/с';
  }

  @override
  Widget build(BuildContext context) {
    final tokens = context.tokens;

    final Color primary;
    final Color secondary;
    final String label;
    switch (widget.status) {
      case VpnStatus.connected:
        primary = tokens.success;
        secondary = tokens.accent;
        label = 'Подключено';
      case VpnStatus.connecting:
        primary = tokens.accent;
        secondary = const Color(0xFF38BDF8);
        label = 'Разгон ядра';
      case VpnStatus.disconnecting:
        primary = tokens.warning;
        secondary = tokens.accent;
        label = 'Отключение';
      case VpnStatus.failed:
        primary = tokens.danger;
        secondary = tokens.warning;
        label = 'Сбой';
      case VpnStatus.disconnected:
        if (widget.pausedWifiSsid.isNotEmpty) {
          primary = tokens.accent;
          secondary = tokens.line;
          label = 'Авто-пауза Wi-Fi';
        } else {
          primary = tokens.muted;
          secondary = tokens.line;
          label = 'Запустить';
        }
    }

    final liveSpeed = widget.status == VpnStatus.connected
        ? _shortSpeed(widget.downSpeed + widget.upSpeed)
        : '';

    return RepaintBoundary(
      child: FocusableActionDetector(
        autofocus: true,
        enabled: widget.onPressed != null,
        onShowFocusHighlight: (f) {
          if (_focused != f) setState(() => _focused = f);
        },
        actions: <Type, Action<Intent>>{
          ActivateIntent: CallbackAction<ActivateIntent>(
            onInvoke: (_) {
              HapticFeedback.mediumImpact();
              widget.onPressed?.call();
              return null;
            },
          ),
        },
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTapDown: widget.onPressed == null
              ? null
              : (_) {
                  HapticFeedback.lightImpact();
                  setState(() => _pressed = true);
                },
          onTapCancel: () {
            if (_pressed) setState(() => _pressed = false);
          },
          onTapUp: widget.onPressed == null
              ? null
              : (_) {
                  setState(() => _pressed = false);
                  HapticFeedback.mediumImpact();
                  widget.onPressed?.call();
                },
          child: AnimatedScale(
            scale: _pressed ? 0.97 : (_focused ? 1.02 : 1.0),
            duration: Duration(milliseconds: _pressed ? 100 : 180),
            curve: const Cubic(0.22, 1.0, 0.36, 1.0),
            child: Container(
              width: 240,
              height: 240,
              decoration: _focused
                  ? BoxDecoration(
                      shape: BoxShape.circle,
                      border: Border.all(
                        color: tokens.accent.withValues(alpha: 0.85),
                        width: 2.0,
                      ),
                    )
                  : null,
              child: CustomPaint(
                painter: _TachyonDialPainter(
                  repaint: _dialRepaint,
                  status: widget.status,
                  phaseAnimation: _loopController,
                  revealAnimation: _revealCurve,
                  primaryColor: primary,
                  secondaryColor: secondary,
                  surfaceColor: tokens.raised,
                  lineColor: tokens.line,
                  inkColor: tokens.ink,
                  downSpeed: widget.downSpeed,
                ),
                child: Center(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      AnimatedSwitcher(
                        duration: const Duration(milliseconds: 220),
                        child: TachyonBoltIcon(
                          key: ValueKey<VpnStatus>(widget.status),
                          size: 46,
                          primaryColor: tokens.ink,
                          secondaryColor: widget.status == VpnStatus.disconnected
                              ? tokens.accent
                              : primary,
                        ),
                      ),
                      const SizedBox(height: 8),
                      Text(
                        label,
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w500,
                          letterSpacing: 0,
                          color: widget.status == VpnStatus.disconnected
                              ? tokens.muted
                              : primary,
                        ),
                      ),
                      if (liveSpeed.isNotEmpty) ...[
                        const SizedBox(height: 4),
                        Text(
                          liveSpeed,
                          style: TextStyle(
                            fontSize: 11.5,
                            fontWeight: FontWeight.w500,
                            fontFamily: 'monospace',
                            fontFeatures: const [FontFeature.tabularFigures()],
                            color: tokens.ink,
                          ),
                        ),
                      ] else if (widget.status == VpnStatus.connected &&
                          widget.pingMs != null &&
                          widget.pingMs! > 0) ...[
                        const SizedBox(height: 4),
                        Text(
                          '${widget.pingMs} мс',
                          style: TextStyle(
                            fontSize: 11.5,
                            fontWeight: FontWeight.w500,
                            fontFamily: 'monospace',
                            fontFeatures: const [FontFeature.tabularFigures()],
                            color: tokens.muted,
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _TachyonDialPainter extends CustomPainter {
  _TachyonDialPainter({
    required Listenable repaint,
    required this.status,
    required this.phaseAnimation,
    required this.revealAnimation,
    required this.primaryColor,
    required this.secondaryColor,
    required this.surfaceColor,
    required this.lineColor,
    required this.inkColor,
    required this.downSpeed,
  }) : super(repaint: repaint);

  final VpnStatus status;
  final Animation<double> phaseAnimation;
  final Animation<double> revealAnimation;
  final Color primaryColor;
  final Color secondaryColor;
  final Color surfaceColor;
  final Color lineColor;
  final Color inkColor;
  final int downSpeed;

  static const int _tickCount = 60;

  final Paint _outerRingPaint = Paint()
    ..style = PaintingStyle.stroke
    ..strokeWidth = 1.0;

  final Paint _tickPaint = Paint()..strokeCap = StrokeCap.round;

  final Paint _arcTrackPaint = Paint()
    ..style = PaintingStyle.stroke
    ..strokeWidth = 1.5;

  final Paint _arcActivePaint = Paint()
    ..style = PaintingStyle.stroke
    ..strokeWidth = 2.2
    ..strokeCap = StrokeCap.round;

  final Paint _coreFillPaint = Paint();

  final Paint _coreStrokePaint = Paint()
    ..style = PaintingStyle.stroke
    ..strokeWidth = 1.2;

  @override
  void paint(Canvas canvas, Size size) {
    final phase = phaseAnimation.value;
    final reveal = revealAnimation.value;
    final center = Offset(size.width / 2, size.height / 2);
    final maxR = math.min(size.width, size.height) / 2;
    final dialR = maxR * 0.84;
    final ringR = dialR * 0.94;
    final coreR = dialR * 0.72;

    final isConnected = status == VpnStatus.connected;
    final isConnecting =
        status == VpnStatus.connecting || status == VpnStatus.disconnecting;

    // 1. Внешнее инструментальное кольцо отсчёта (только тонкий контур без размытого свечения)
    _outerRingPaint.color =
        (isConnected || isConnecting ? primaryColor : lineColor)
            .withValues(alpha: isConnected || isConnecting ? 0.24 : 0.65);
    canvas.drawCircle(center, dialR, _outerRingPaint);

    // 2. 60 делений приборной шкалы (60 Gauge Ticks — полный круг 360°)
    final speedBoost = (math.log(downSpeed + 1) / math.log(10 * 1024 * 1024 + 1))
        .clamp(0.0, 1.0);
    final litTicks = (_tickCount * reveal).round();
    final runnerIdx = ((phase * _tickCount) % _tickCount).floor();

    for (var i = 0; i < _tickCount; i++) {
      final isMajor = i % 5 == 0;
      final angle = -math.pi / 2 + (i * 2 * math.pi / _tickCount);
      var len = isMajor ? 8.5 : 4.5;
      final strokeW = isMajor ? 1.8 : 1.2;
      Color tickColor;

      if (isConnecting) {
        final wave = math
            .pow(0.5 + 0.5 * math.sin(angle * 2 - phase * 2 * math.pi), 2.0)
            .toDouble();
        len += 2.5 * wave;
        tickColor = primaryColor.withValues(
          alpha: (0.25 + 0.70 * wave).clamp(0.0, 1.0),
        );
      } else if (isConnected) {
        if (i < litTicks) {
          final distToRunner = math.min(
            (i - runnerIdx).abs(),
            _tickCount - (i - runnerIdx).abs(),
          );
          final runnerGlow = (1.0 - (distToRunner / 4.0)).clamp(0.0, 1.0);
          len += (isMajor ? 1.5 : 0.8) * speedBoost + 2.0 * runnerGlow;
          tickColor = Color.lerp(primaryColor, inkColor, runnerGlow * 0.45)!
              .withValues(alpha: (0.82 + 0.18 * runnerGlow).clamp(0.0, 1.0));
        } else {
          tickColor = lineColor.withValues(alpha: isMajor ? 0.65 : 0.35);
        }
      } else {
        // В покое шкала полностью статична
        tickColor = lineColor.withValues(alpha: isMajor ? 0.85 : 0.45);
      }

      final rOuter = ringR;
      final rInner = ringR - len;
      final p1 = Offset(
        center.dx + rInner * math.cos(angle),
        center.dy + rInner * math.sin(angle),
      );
      final p2 = Offset(
        center.dx + rOuter * math.cos(angle),
        center.dy + rOuter * math.sin(angle),
      );
      _tickPaint
        ..color = tickColor
        ..strokeWidth = strokeW;
      canvas.drawLine(p1, p2, _tickPaint);
    }

    // 3. Внутренняя дуга состояния канала
    final arcR = coreR + (ringR - coreR) * 0.34;
    final arcRect = Rect.fromCircle(center: center, radius: arcR);
    _arcTrackPaint.color = lineColor.withValues(alpha: 0.45);
    canvas.drawCircle(center, arcR, _arcTrackPaint);

    if (isConnecting) {
      final startAngle = phase * 2 * math.pi - math.pi / 2;
      const sweep = math.pi * 0.65;
      _arcActivePaint.color = primaryColor;
      canvas.drawArc(arcRect, startAngle, sweep, false, _arcActivePaint);
    } else if (isConnected && reveal > 0.01) {
      final sweep = 2 * math.pi * reveal;
      const startAngle = -math.pi / 2;
      _arcActivePaint.color = primaryColor.withValues(alpha: 0.85);
      canvas.drawArc(arcRect, startAngle, sweep, false, _arcActivePaint);
    }

    // 4. Центральный приборный диск (без мыльных бликов и молний)
    _coreFillPaint.color = surfaceColor;
    canvas.drawCircle(center, coreR, _coreFillPaint);
    _coreStrokePaint.color = isConnected || isConnecting
        ? primaryColor.withValues(alpha: 0.45)
        : lineColor;
    canvas.drawCircle(center, coreR, _coreStrokePaint);
  }

  @override
  bool shouldRepaint(covariant _TachyonDialPainter old) {
    return old.status != status ||
        old.downSpeed != downSpeed ||
        old.primaryColor != primaryColor ||
        old.secondaryColor != secondaryColor ||
        old.surfaceColor != surfaceColor ||
        old.lineColor != lineColor ||
        old.inkColor != inkColor ||
        old.phaseAnimation != phaseAnimation ||
        old.revealAnimation != revealAnimation;
  }
}

/// Карточка выходного узла: ISO-код страны, внешний IP, провайдер и задержка.
class _ExitNodeCard extends StatelessWidget {
  const _ExitNodeCard({required this.controller});

  final AppController controller;

  @override
  Widget build(BuildContext context) {
    final tokens = context.tokens;
    final masked = controller.privacyMode;
    final rawIp = controller.exitIp;
    final ip = masked && rawIp.isNotEmpty ? PrivacyMask.maskIp(rawIp) : rawIp;
    final cc = masked && controller.exitFlag.trim().isNotEmpty
        ? '**'
        : controller.exitFlag.trim();
    final refreshing = controller.refreshingExitGeo || controller.testingUrlPing;
    final ping = controller.urlTestPing;
    final locationParts = masked
        ? <String>[
            if (controller.exitCountry.isNotEmpty ||
                controller.exitCity.isNotEmpty ||
                controller.exitIsp.isNotEmpty)
              AppLocale.tr('Скрыто (Приватность)', 'Hidden (Privacy Mode)'),
          ]
        : <String>[
            if (controller.exitCountry.isNotEmpty) controller.exitCountry,
            if (controller.exitCity.isNotEmpty) controller.exitCity,
            if (controller.exitIsp.isNotEmpty) controller.exitIsp,
          ];

    return HairlineCard(
      onTap: refreshing ? null : controller.refreshExitGeo,
      padding: const EdgeInsets.symmetric(horizontal: Space.md, vertical: 12),
      child: Row(
        children: [
          Container(
            width: 40,
            height: 40,
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: tokens.surface,
              borderRadius: BorderRadius.circular(Radii.control),
              border: Border.all(color: tokens.line),
            ),
            child: cc.isNotEmpty
                ? Text(
                    cc,
                    style: TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w600,
                      fontFamily: 'monospace',
                      color: tokens.accent,
                    ),
                  )
                : Icon(
                    Icons.public_outlined,
                    size: 18,
                    color: tokens.muted,
                  ),
          ),
          const SizedBox(width: Space.md),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Text(
                      'Выходной узел',
                      style: TextStyle(
                        fontSize: 11.5,
                        fontWeight: FontWeight.w500,
                        color: tokens.muted,
                      ),
                    ),
                    const SizedBox(width: 6),
                    if (refreshing)
                      SizedBox(
                        width: 10,
                        height: 10,
                        child: CircularProgressIndicator(
                          strokeWidth: 1.5,
                          color: tokens.accent,
                        ),
                      ),
                  ],
                ),
                const SizedBox(height: 2),
                Text(
                  ip.isNotEmpty
                      ? ip
                      : (refreshing ? 'Определение IP...' : 'Нажмите для проверки IP'),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 14,
                    fontWeight: FontWeight.w600,
                    fontFamily: 'monospace',
                    fontFeatures: const [FontFeature.tabularFigures()],
                    color: tokens.ink,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  locationParts.isNotEmpty
                      ? locationParts.join(' · ')
                      : (controller.settings.routingMode == RoutingMode.desync
                          ? 'Прямой маршрут с десинхронизацией (Desync)'
                          : 'Нажмите, чтобы обновить гео и задержку'),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 11.5,
                    color: tokens.muted,
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(width: Space.sm),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
            decoration: BoxDecoration(
              color: tokens.surface,
              borderRadius: BorderRadius.circular(Radii.tag),
              border: Border.all(color: tokens.line),
            ),
            child: Text(
              ping != null && ping > 0 ? '$ping мс' : '— мс',
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w500,
                fontFamily: 'monospace',
                fontFeatures: const [FontFeature.tabularFigures()],
                color: ping == null || ping < 0
                    ? tokens.muted
                    : (ping < 160
                        ? tokens.success
                        : (ping < 350 ? tokens.warning : tokens.danger)),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// Строка статуса: длительность сессии и адрес сервера.
class _StatusLine extends StatelessWidget {
  const _StatusLine({required this.tunnel, this.fallbackServerName = ''});

  final TunnelState tunnel;
  final String fallbackServerName;

  @override
  Widget build(BuildContext context) {
    final tokens = context.tokens;

    if (tunnel.isPausedByWifi) {
      return Column(
        children: [
          Text(
            'ДОМАШНИЙ WI-FI',
            style: TextStyle(
              fontSize: 22,
              fontWeight: FontWeight.w600,
              letterSpacing: 1.0,
              color: tokens.accent,
            ),
          ),
          const SizedBox(height: Space.xs),
          Text(
            '${AppScope.read(context).privacyMode ? PrivacyMask.maskSsid(tunnel.pausedWifiSsid) : tunnel.pausedWifiSsid} · маршрутизация на паузе',
            style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                  color: tokens.muted,
                ),
          ),
        ],
      );
    }

    final displayName = tunnel.serverName.isNotEmpty
        ? tunnel.serverName
        : (fallbackServerName.isNotEmpty ? fallbackServerName : 'сервер не выбран');

    return Column(
      children: [
        _SessionElapsedText(tunnel: tunnel),
        const SizedBox(height: Space.xs),
        Text(
          displayName,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          textAlign: TextAlign.center,
          style: Theme.of(context).textTheme.bodyMedium,
        ),
      ],
    );
  }
}

/// Отдельный виджет таймера сессии: обновляет только текстовую метку раз в секунду.
class _SessionElapsedText extends StatefulWidget {
  const _SessionElapsedText({required this.tunnel});

  final TunnelState tunnel;

  @override
  State<_SessionElapsedText> createState() => _SessionElapsedTextState();
}

class _SessionElapsedTextState extends State<_SessionElapsedText> {
  Timer? _timer;

  @override
  void initState() {
    super.initState();
    _syncTimer();
  }

  @override
  void didUpdateWidget(covariant _SessionElapsedText oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.tunnel.startedAt != widget.tunnel.startedAt ||
        oldWidget.tunnel.status != widget.tunnel.status) {
      _syncTimer();
    }
  }

  void _syncTimer() {
    final shouldTick = widget.tunnel.startedAt != null &&
        widget.tunnel.status == VpnStatus.connected;
    if (shouldTick) {
      _timer ??= Timer.periodic(const Duration(seconds: 1), (_) {
        if (mounted) setState(() {});
      });
    } else {
      _timer?.cancel();
      _timer = null;
    }
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final tokens = context.tokens;
    final duration = widget.tunnel.connectedFor;
    final elapsed = duration == Duration.zero
        ? '—'
        : '${duration.inHours.toString().padLeft(2, '0')}:'
            '${(duration.inMinutes % 60).toString().padLeft(2, '0')}:'
            '${(duration.inSeconds % 60).toString().padLeft(2, '0')}';

    return Text(
      elapsed,
      style: TextStyle(
        fontSize: 30,
        fontWeight: FontWeight.w600,
        letterSpacing: 1.2,
        color: tokens.ink,
        fontFeatures: const [FontFeature.tabularFigures()],
      ),
    );
  }
}

/// Баннер авто-паузы в домашней Wi-Fi сети с кнопками принудительного запуска и отключения.
class _HomeWifiPauseBanner extends StatelessWidget {
  const _HomeWifiPauseBanner({required this.controller});

  final AppController controller;

  @override
  Widget build(BuildContext context) {
    final tokens = context.tokens;
    final ssid = controller.tunnel.pausedWifiSsid;

    return HairlineCard(
      padding: const EdgeInsets.all(Space.md),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(Icons.home_rounded, size: 18, color: tokens.accent),
              const SizedBox(width: Space.sm),
              Expanded(
                child: Text(
                  'Домашний интернет · $ssid',
                  style: TextStyle(
                    fontSize: 13.5,
                    fontWeight: FontWeight.w600,
                    color: tokens.ink,
                  ),
                ),
              ),
              Pill(label: 'НА ПАУЗЕ', color: tokens.accent),
            ],
          ),
          const SizedBox(height: 6),
          Text(
            'Маршрутизация отключена, пока телефон подключён к этой Wi-Fi сети. Как только вы отключитесь от неё, туннель поднимется автоматически.',
            style: TextStyle(
              fontSize: 12,
              height: 1.35,
              color: tokens.muted,
            ),
          ),
          const SizedBox(height: Space.sm),
          Row(
            children: [
              Expanded(
                child: FilledButton.tonalIcon(
                  style: FilledButton.styleFrom(
                    minimumSize: const Size(0, 34),
                    padding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 6,
                    ),
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  ),
                  onPressed: controller.forceResumeFromHomeWifi,
                  icon: const Icon(Icons.bolt_rounded, size: 16),
                  label: const Text('Включить сейчас'),
                ),
              ),
              const SizedBox(width: Space.sm),
              OutlinedButton.icon(
                style: OutlinedButton.styleFrom(
                  minimumSize: const Size(0, 34),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 6,
                  ),
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                ),
                onPressed: controller.toggleTunnel,
                icon: const Icon(Icons.stop_rounded, size: 16),
                label: const Text('Выключить'),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

/// Моноширинная телеметрическая сводка маршрутизации (Signature-строка).
class _StatsRow extends StatelessWidget {
  const _StatsRow({required this.controller});

  final AppController controller;

  @override
  Widget build(BuildContext context) {
    final tokens = context.tokens;
    final settings = controller.settings;

    final enabled = settings.ruleSets.where((set) => set.enabled).length +
        settings.customRules.where((r) => r.enabled).length;
    final dnsCount = settings.dns.servers.isEmpty
        ? 'авто'
        : '${settings.dns.servers.length}';

    Widget item(String label, String val) {
      return Expanded(
        child: Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Text(
              '$label ',
              style: TextStyle(
                fontSize: 11.5,
                color: tokens.muted,
              ),
            ),
            Flexible(
              child: Text(
                val,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 11.5,
                  fontWeight: FontWeight.w600,
                  fontFamily: 'monospace',
                  fontFeatures: const [FontFeature.tabularFigures()],
                  color: tokens.ink,
                ),
              ),
            ),
          ],
        ),
      );
    }

    return HairlineCard(
      padding: const EdgeInsets.symmetric(horizontal: Space.md, vertical: 10),
      child: Row(
        children: [
          item('Режим:', settings.routingMode.label),
          Container(width: 1, height: 14, color: tokens.line),
          item('DNS:', dnsCount),
          Container(width: 1, height: 14, color: tokens.line),
          item('Правил:', '$enabled'),
        ],
      ),
    );
  }
}

/// Трафик: отправлено, получено, живая скорость, единый спарклайн и активные соединения.
class _TrafficRow extends StatelessWidget {
  const _TrafficRow({required this.controller});

  final AppController controller;

  static String _fmtRate(int bytesPerSec) {
    if (bytesPerSec <= 0) return '0 Б/с';
    if (bytesPerSec < 1024) return '$bytesPerSec Б/с';
    if (bytesPerSec < 1024 * 1024) {
      return '${(bytesPerSec / 1024).toStringAsFixed(1)} КБ/с';
    }
    return '${(bytesPerSec / (1024 * 1024)).toStringAsFixed(2)} МБ/с';
  }

  @override
  Widget build(BuildContext context) {
    final tokens = context.tokens;
    final stats = controller.traffic;

    return HairlineCard(
      onTap: () {
        Navigator.of(context).push(
          MaterialPageRoute<void>(builder: (_) => const ConnectionsScreen()),
        );
      },
      child: Column(
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    StatTile(
                      label: 'Получено',
                      value: stats?.downText ?? '—',
                    ),
                    const SizedBox(height: 2),
                    Text(
                      '↓ ${_fmtRate(controller.downSpeed)}',
                      style: TextStyle(
                        fontSize: 11,
                        fontFamily: 'monospace',
                        fontFeatures: const [FontFeature.tabularFigures()],
                        color: tokens.accent,
                      ),
                    ),
                  ],
                ),
              ),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    StatTile(
                      label: 'Отправлено',
                      value: stats?.upText ?? '—',
                    ),
                    const SizedBox(height: 2),
                    Text(
                      '↑ ${_fmtRate(controller.upSpeed)}',
                      style: TextStyle(
                        fontSize: 11,
                        fontFamily: 'monospace',
                        fontFeatures: const [FontFeature.tabularFigures()],
                        color: tokens.muted,
                      ),
                    ),
                  ],
                ),
              ),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    StatTile(
                      label: 'Соединения',
                      value: stats == null ? '—' : '${stats.connections}',
                    ),
                    const SizedBox(height: 2),
                    Text(
                      'Открыть →',
                      style: TextStyle(
                        fontSize: 11,
                        color: tokens.faint,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
          if (controller.downHistory.any((v) => v > 0) ||
              controller.upHistory.any((v) => v > 0)) ...[
            const SizedBox(height: Space.md),
            SizedBox(
              height: 28,
              width: double.infinity,
              child: CustomPaint(
                painter: _SparklinePainter(
                  downValues: controller.downHistory,
                  upValues: controller.upHistory,
                  downColor: tokens.accent,
                  upColor: tokens.muted.withValues(alpha: 0.65),
                  revision: controller.trafficRevision.value,
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }
}

class _SparklinePainter extends CustomPainter {
  _SparklinePainter({
    required this.downValues,
    required this.upValues,
    required this.downColor,
    required this.upColor,
    required this.revision,
  });

  final List<int> downValues;
  final List<int> upValues;
  final Color downColor;
  final Color upColor;
  final int revision;

  @override
  void paint(Canvas canvas, Size size) {
    var maxVal = 1024;
    for (final v in downValues) {
      if (v > maxVal) maxVal = v;
    }
    for (final v in upValues) {
      if (v > maxVal) maxVal = v;
    }

    void drawLine(List<int> pts, Color color, {bool fill = false}) {
      if (pts.length < 2) return;
      final path = Path();
      final stepX = size.width / (pts.length - 1);
      for (var i = 0; i < pts.length; i++) {
        final x = i * stepX;
        final ratio = (pts[i] / maxVal).clamp(0.0, 1.0);
        final y = size.height - ratio * (size.height - 4) - 2;
        if (i == 0) {
          path.moveTo(x, y);
        } else {
          path.lineTo(x, y);
        }
      }
      if (fill) {
        final fillPath = Path.from(path)
          ..lineTo(size.width, size.height)
          ..lineTo(0, size.height)
          ..close();
        canvas.drawPath(
          fillPath,
          Paint()
            ..color = color.withValues(alpha: 0.14)
            ..style = PaintingStyle.fill,
        );
      }
      canvas.drawPath(
        path,
        Paint()
          ..color = color
          ..strokeWidth = 1.6
          ..style = PaintingStyle.stroke,
      );
    }

    drawLine(upValues, upColor);
    drawLine(downValues, downColor, fill: true);
  }

  @override
  bool shouldRepaint(covariant _SparklinePainter oldDelegate) =>
      oldDelegate.revision != revision ||
      oldDelegate.downColor != downColor ||
      oldDelegate.upColor != upColor;
}

/// Карточка выбранного профиля.
class _ProfileCard extends StatelessWidget {
  const _ProfileCard({required this.controller});

  final AppController controller;

  @override
  Widget build(BuildContext context) {
    final tokens = context.tokens;
    final profile = controller.selectedProfile;
    final hasSubs = controller.settings.subscriptions.isNotEmpty;

    if (profile == null) {
      if (hasSubs) {
        final isLoading = controller.loadingSubscription;
        final hasError = controller.lastError.isNotEmpty;

        return HairlineCard(
          onTap: isLoading
              ? null
              : () async {
                  for (final sub in controller.settings.subscriptions) {
                    await controller.fetchSubscription(sub.id);
                  }
                },
          padding: const EdgeInsets.all(Space.md),
          child: Row(
            children: [
              if (isLoading)
                const SizedBox(
                  width: 20,
                  height: 20,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              else if (hasError)
                Icon(Icons.error_outline, size: 22, color: tokens.danger)
              else
                Icon(Icons.sync, size: 22, color: tokens.accent),
              const SizedBox(width: Space.md),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      isLoading
                          ? 'Загрузка серверов...'
                          : hasError
                              ? 'Ошибка загрузки подписки'
                              : 'Подписка добавлена',
                      style: Theme.of(context).textTheme.titleSmall?.copyWith(
                            color: hasError ? tokens.danger : tokens.accent,
                            fontWeight: FontWeight.w600,
                          ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      isLoading
                          ? 'Скачиваем и парсим серверы по ссылке...'
                          : hasError
                              ? controller.lastError
                              : 'Нажмите, чтобы загрузить серверы, или перейдите во вкладку Профили',
                      style: Theme.of(context).textTheme.bodySmall?.copyWith(
                            color: hasError
                                ? tokens.danger.withValues(alpha: 0.9)
                                : tokens.muted,
                          ),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: Space.sm),
              if (!isLoading)
                Icon(
                  hasError ? Icons.refresh : Icons.download_rounded,
                  size: 20,
                  color: hasError ? tokens.danger : tokens.accent,
                ),
            ],
          ),
        );
      }
      return HairlineCard(
        padding: const EdgeInsets.all(Space.md),
        child: Row(
          children: [
            Icon(Icons.link_off, size: 16, color: tokens.faint),
            const SizedBox(width: Space.md),
            Expanded(
              child: Text(
                'Добавьте профиль или подписку, чтобы включить туннель',
                style: Theme.of(context).textTheme.bodyMedium,
              ),
            ),
          ],
        ),
      );
    }

    final urlPing = controller.urlTestPing;
    final isAutoBalancer = profile.type == 'urltest';
    final balancerMode = controller.settings.balancer.modeOption;
    final winner = controller.activeBalancerWinner;

    return HairlineCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Pill(
                label: isAutoBalancer
                    ? 'BALANCER · ${balancerMode.shortBadge}'
                    : profile.type.toUpperCase(),
                color: tokens.accent,
              ),
              const Spacer(),
              Flexible(
                child: Text(
                  isAutoBalancer
                      ? (winner != null
                          ? 'Активен: ${winner.name}'
                          : (profile.isSubscriptionBalancer
                              ? 'Узлов: ${profile.subscriptionBalancerMembers.length}'
                              : 'Пул Top-${controller.settings.balancer.pool}'))
                      : (controller.privacyMode
                          ? '${PrivacyMask.maskServer(profile.server)}:${profile.port}'
                          : '${profile.server}:${profile.port}'),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 12,
                    color: isAutoBalancer && winner != null
                        ? tokens.success
                        : tokens.faint,
                    fontFamily: 'monospace',
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: Space.md),
          Text(profile.displayName, style: Theme.of(context).textTheme.titleMedium),
          const SizedBox(height: Space.xs),
          Row(
            children: [
              Expanded(
                child: Text(
                  isAutoBalancer
                      ? '${balancerMode.title} · ${balancerMode.subtitle}'
                      : profile.transportLabelFor(
                          subscription: controller.settings.subscriptions
                              .where((s) => s.id == profile.subscriptionId)
                              .firstOrNull,
                        ),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 12,
                    color: tokens.accent,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              FocusableTap(
                borderRadius: BorderRadius.circular(8),
                onTap: controller.testingUrlPing
                    ? null
                    : () => controller.testUrlPing(),
                child: Container(
                  padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                  decoration: BoxDecoration(
                    color: tokens.surface,
                    borderRadius: BorderRadius.circular(8),
                    border: Border.all(color: tokens.line),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      if (controller.testingUrlPing)
                        SizedBox(
                          width: 12,
                          height: 12,
                          child: CircularProgressIndicator(
                            strokeWidth: 1.5,
                            color: tokens.accent,
                          ),
                        )
                      else
                        Icon(
                          Icons.speed,
                          size: 14,
                          color: urlPing == null
                              ? tokens.muted
                              : (urlPing < 0 ? tokens.danger : tokens.success),
                        ),
                      const SizedBox(width: 5),
                      Text(
                        urlPing == null
                            ? 'HTTP-тест'
                            : (urlPing < 0 ? 'Таймаут' : '$urlPing мс'),
                        style: TextStyle(
                          fontSize: 11.5,
                          fontWeight: FontWeight.w600,
                          color: urlPing == null
                              ? tokens.muted
                              : (urlPing < 0 ? tokens.danger : tokens.success),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              const SizedBox(width: Space.xs),
              if (isAutoBalancer)
                IconButton(
                  visualDensity: VisualDensity.compact,
                  tooltip: 'Настроить алгоритм балансировщика',
                  onPressed: () => showBalancerSettingsSheet(context, controller),
                  icon: Icon(Icons.tune_rounded, size: 20, color: tokens.accent),
                )
              else
                IconButton(
                  visualDensity: VisualDensity.compact,
                  tooltip: 'QR-код и ссылка профиля',
                  onPressed: () => _showProfileQrSheet(context, controller, profile),
                  icon: Icon(Icons.qr_code_2, size: 20, color: tokens.muted),
                ),
            ],
          ),
        ],
      ),
    );
  }

  void _showProfileQrSheet(
    BuildContext context,
    AppController controller,
    Profile profile,
  ) {
    final uri = profile.toShareUri();
    final tokens = context.tokens;
    showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(
          profile.name,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
        ),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            QrCodeView(data: uri, size: 210),
            const SizedBox(height: Space.md),
            Text(
              uri,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 11,
                fontFamily: 'monospace',
                color: tokens.muted,
              ),
            ),
          ],
        ),
        actions: [
          TextButton.icon(
            onPressed: () {
              Clipboard.setData(ClipboardData(text: uri));
              Navigator.pop(ctx);
              ScaffoldMessenger.of(context).showSnackBar(
                const SnackBar(content: Text('Ссылка профиля скопирована')),
              );
            },
            icon: const Icon(Icons.copy, size: 16),
            label: const Text('Копировать'),
          ),
          FilledButton.icon(
            onPressed: () {
              Navigator.pop(ctx);
              controller.shareText(uri, subject: profile.name);
            },
            icon: const Icon(Icons.share, size: 16),
            label: const Text('Поделиться'),
          ),
        ],
      ),
    );
  }
}

/// Полоска быстрого переключения режима работы прямо на дашборде.
class _QuickRoutingBar extends StatelessWidget {
  const _QuickRoutingBar({required this.controller});

  final AppController controller;

  @override
  Widget build(BuildContext context) {
    final tokens = context.tokens;
    final current = controller.settings.routingMode;
    final customClashModes = controller.clashModeList
        .where((m) => m != 'rule' && m != 'global' && m != 'direct')
        .toList(growable: false);

    return HairlineCard(
      padding: const EdgeInsets.all(6),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              for (final mode in RoutingMode.values)
                Expanded(
                  child: FocusableTap(
                    borderRadius: BorderRadius.circular(8),
                    focusBorderColor:
                        mode == RoutingMode.desync ? tokens.warning : tokens.accent,
                    onTap: () => controller.setRoutingMode(mode),
                    child: Container(
                      padding: const EdgeInsets.symmetric(vertical: 8, horizontal: 4),
                      decoration: BoxDecoration(
                        color: current == mode
                            ? (mode == RoutingMode.desync
                                ? tokens.warning.withValues(alpha: 0.16)
                                : tokens.accent.withValues(alpha: 0.16))
                            : Colors.transparent,
                        borderRadius: BorderRadius.circular(8),
                        border: current == mode
                            ? Border.all(
                                color: mode == RoutingMode.desync
                                    ? tokens.warning.withValues(alpha: 0.5)
                                    : tokens.accent.withValues(alpha: 0.5),
                              )
                            : null,
                      ),
                      child: Text(
                        mode == RoutingMode.bypass ? 'Исключения' : mode.label,
                        textAlign: TextAlign.center,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 11.5,
                          fontWeight:
                              current == mode ? FontWeight.w600 : FontWeight.w400,
                          color: current == mode
                              ? (mode == RoutingMode.desync
                                  ? tokens.warning
                                  : tokens.accent)
                              : tokens.muted,
                        ),
                      ),
                    ),
                  ),
                ),
            ],
          ),
          if (customClashModes.isNotEmpty) ...[
            const SizedBox(height: 6),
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

/// Плитка сервера на главном экране (дашборде) с быстрым выбором и пингом.
class _DashboardServerTile extends StatelessWidget {
  const _DashboardServerTile({
    required this.profile,
    required this.controller,
    required this.selected,
    required this.onSelect,
    required this.onPing,
  });

  final Profile profile;
  final AppController controller;
  final bool selected;
  final VoidCallback onSelect;
  final VoidCallback onPing;

  @override
  Widget build(BuildContext context) {
    final tokens = context.tokens;

    return HairlineCard(
      onTap: onSelect,
      padding: const EdgeInsets.symmetric(
        horizontal: Space.md,
        vertical: Space.sm,
      ),
      child: Row(
        children: [
          Container(
            width: 10,
            height: 10,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              color: selected ? tokens.accent : tokens.line,
            ),
          ),
          const SizedBox(width: Space.md),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  profile.displayName,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                        fontWeight: selected ? FontWeight.w600 : FontWeight.normal,
                      ),
                ),
                const SizedBox(height: 2),
                Text(
                  profile.displayMetaLineFor(
                    subscription: controller.settings.subscriptions
                        .where((s) => s.id == profile.subscriptionId)
                        .firstOrNull,
                  ),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: Theme.of(context).textTheme.bodySmall?.copyWith(
                        fontSize: 11,
                        color: tokens.faint,
                      ),
                ),
              ],
            ),
          ),
          const SizedBox(width: Space.sm),
          ValueListenableBuilder<int>(
            valueListenable: controller.serverRevisionOf(profile.id),
            builder: (context, _, _) {
              final isPinging = controller.isPinging(profile.id);
              final ping = controller.pingOf(profile.id);
              return FocusableTap(
                borderRadius: BorderRadius.circular(6),
                onTap: onPing,
                child: Container(
                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                  decoration: BoxDecoration(
                    color: tokens.raised,
                    borderRadius: BorderRadius.circular(6),
                    border: Border.all(color: tokens.line),
                  ),
                  child: isPinging
                      ? SizedBox(
                          width: 14,
                          height: 14,
                          child: CircularProgressIndicator(
                            strokeWidth: 1.5,
                            color: tokens.accent,
                          ),
                        )
                      : ping == null
                          ? Icon(Icons.network_ping, size: 14, color: tokens.faint)
                          : Text(
                              ping < 0 ? '✗' : '${ping}ms',
                              style: TextStyle(
                                fontSize: 11,
                                fontWeight: FontWeight.w600,
                                fontFamily: 'monospace',
                                color: ping < 0
                                    ? tokens.danger
                                    : ping < 150
                                        ? tokens.success
                                        : ping < 400
                                            ? tokens.warning
                                            : tokens.danger,
                              ),
                            ),
                ),
              );
            },
          ),
        ],
      ),
    );
  }
}
