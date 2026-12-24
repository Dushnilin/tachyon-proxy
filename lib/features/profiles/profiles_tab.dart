import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../app/app.dart';
import '../../app/theme/tokens.dart';
import '../../app/widgets/morphe.dart';
import '../../app/widgets/qr_code_view.dart';
import '../../core/app_controller.dart';
import '../../core/l10n/app_locale.dart';
import '../../core/models/runtime_config.dart';
import '../../core/services/core_bridge.dart';
import '../../core/services/device_enrollment_service.dart';
import '../../core/services/link_parser.dart';
import '../../core/services/privacy_mask.dart';
import '../vps/vps_screen.dart';
import 'tv_receive_dialog.dart';

/// Экран профилей: список серверов и импорт подписки.
class ProfilesTab extends StatefulWidget {
  const ProfilesTab({super.key});

  @override
  State<ProfilesTab> createState() => _ProfilesTabState();
}

class _ProfilesTabState extends State<ProfilesTab> {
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
        .toList();
  }

  @override
  Widget build(BuildContext context) {
    final controller = AppScope.of(context);
    final tokens = context.tokens;
    final profiles = controller.settings.visibleProfiles;
    final subs = controller.settings.visibleSubscriptions;
    final hasActiveFilters = controller.settings.balancer.excludedCountries.isNotEmpty ||
        controller.settings.balancer.excludedProtocols.isNotEmpty ||
        subs.any((s) => s.excludedCountries.isNotEmpty || s.excludedProtocols.isNotEmpty);

    return Scaffold(
      backgroundColor: tokens.surface,
      appBar: AppBar(
        title: const Text('Профили'),
        actions: [
          if (controller.pingingAll)
            const Padding(
              padding: EdgeInsets.symmetric(horizontal: Space.md),
              child: SizedBox(
                width: 18,
                height: 18,
                child: CircularProgressIndicator(strokeWidth: 2),
              ),
            )
          else
            IconButton(
              tooltip: 'Пропинговать все серверы',
              onPressed: profiles.isEmpty ? null : () => controller.pingAllProfiles(),
              icon: const Icon(Icons.network_ping),
            ),
          IconButton(
            tooltip: controller.sortByPing
                ? 'Сортировка по пингу включена'
                : 'Сортировать по пингу',
            onPressed: profiles.isEmpty ? null : controller.toggleSortByPing,
            icon: Icon(
              Icons.sort_rounded,
              color: controller.sortByPing ? tokens.accent : null,
            ),
          ),
          if (subs.isNotEmpty)
            if (controller.updatingSubscriptions)
              IconButton(
                tooltip: 'Отменить обновление подписок',
                onPressed: controller.subscriptionsUpdateCancelRequested
                    ? null
                    : controller.cancelSubscriptionsUpdate,
                icon: const Icon(Icons.close_rounded),
              )
            else
              IconButton(
                tooltip: 'Обновить все подписки',
                onPressed: () => controller.refreshAllSubscriptions(),
                icon: const Icon(Icons.sync_rounded),
              ),
          IconButton(
            tooltip: 'Импорт подписки или серверов',
            onPressed: () => _showImportDialog(context, controller),
            icon: const Icon(Icons.file_download_outlined),
          ),
          PopupMenuButton<String>(
            tooltip: 'Дополнительные действия',
            icon: Icon(
              Icons.more_vert_rounded,
              color: hasActiveFilters ? tokens.accent : null,
            ),
            onSelected: (action) async {
              switch (action) {
                case 'qr':
                  await _handleQrScan(context, controller, fromGallery: false);
                case 'add_manual':
                  if (context.mounted) {
                    _showManualDialog(context, controller);
                  }
                case 'balancer':
                  if (context.mounted) {
                    await showBalancerSettingsSheet(context, controller);
                  }
                case 'network_lists':
                  if (context.mounted) {
                    await showNetworkListsSheet(context, controller);
                  }
                case 'merge_subs':
                  if (context.mounted) {
                    await _openCreateGroupDialog(context, controller);
                  }
                case 'tv_receive':
                  if (context.mounted) {
                    await showTvReceiveDialog(context, controller);
                  }
                case 'telegram_device':
                  if (context.mounted) {
                    await _showTelegramDeviceSheet(context, controller);
                  }
                case 'transfer_ticket':
                  if (context.mounted) {
                    await _showTransferTicketDialog(context, controller);
                  }
                case 'discover_router':
                  final found = await controller.discoverLocalTachyonRouter();
                  if (!context.mounted) return;
                  ScaffoldMessenger.of(context).showSnackBar(
                    SnackBar(
                      content: Text(
                        found != null
                            ? AppLocale.tr(
                                'Найден роутер ${found['model'] ?? 'Tachyon'}: http://${found['lan_ip'] ?? '192.168.1.1'}:${found['panel_port'] ?? 1680}',
                                'Found router ${found['model'] ?? 'Tachyon'}: http://${found['lan_ip'] ?? '192.168.1.1'}:${found['panel_port'] ?? 1680}',
                              )
                            : AppLocale.tr(
                                'Роутер Tachyon в локальной сети (порт 1680) не найден',
                                'No Tachyon router found on LAN (port 1680)',
                              ),
                      ),
                    ),
                  );
                case 'vps_setup':
                  await Navigator.of(context).push<void>(
                    MaterialPageRoute(
                      builder: (_) => VpsScreen(controller: controller),
                    ),
                  );
                case 'warp_awg':
                case 'warp_masque':
                  final useMasque = action == 'warp_masque';
                  final created = await controller.provisionWarpProfile(
                    useMasque: useMasque,
                  );
                  if (context.mounted) {
                    ScaffoldMessenger.of(context).showSnackBar(
                      SnackBar(
                        content: Text(
                          created != null
                              ? 'Профиль создан: ${created.name}'
                              : (controller.lastError.isNotEmpty
                                  ? controller.lastError
                                  : 'Не удалось зарегистрировать WARP'),
                        ),
                      ),
                    );
                  }
                case 'clean_dead':
                  final removed = await controller.removeDeadProfiles();
                  if (context.mounted) {
                    ScaffoldMessenger.of(context).showSnackBar(
                      SnackBar(content: Text('Удалено недоступных серверов: $removed')),
                    );
                  }
              }
            },
            itemBuilder: (ctx) {
              final hasDead = controller.pings.values.any((ms) => ms < 0);
              return [
                const PopupMenuItem(
                  value: 'qr',
                  child: ListTile(
                    dense: true,
                    contentPadding: EdgeInsets.zero,
                    leading: Icon(Icons.qr_code_scanner_rounded, size: 20),
                    title: Text('Сканировать QR-код'),
                  ),
                ),
                const PopupMenuItem(
                  value: 'add_manual',
                  child: ListTile(
                    dense: true,
                    contentPadding: EdgeInsets.zero,
                    leading: Icon(Icons.add_rounded, size: 20),
                    title: Text('Добавить сервер вручную'),
                  ),
                ),
                PopupMenuItem(
                  value: 'balancer',
                  child: ListTile(
                    dense: true,
                    contentPadding: EdgeInsets.zero,
                    leading: Icon(
                      Icons.tune_rounded,
                      size: 20,
                      color: hasActiveFilters ? tokens.accent : null,
                    ),
                    title: const Text('Балансировщик и фильтры'),
                  ),
                ),
                if (profiles.isNotEmpty || subs.isNotEmpty)
                  const PopupMenuItem(
                    value: 'network_lists',
                    child: ListTile(
                      dense: true,
                      contentPadding: EdgeInsets.zero,
                      leading: Icon(Icons.swap_calls_rounded, size: 20),
                      title: Text('Списки для Wi-Fi и Мобильной сети'),
                    ),
                  ),
                if (subs.any((s) => !s.isCombinedGroup) ||
                    controller.settings.profilesForSubscription('').length >= 2)
                  const PopupMenuItem(
                    value: 'merge_subs',
                    child: ListTile(
                      dense: true,
                      contentPadding: EdgeInsets.zero,
                      leading: Icon(Icons.workspaces_outline, size: 20),
                      title: Text('Создать группу серверов (URLTest)'),
                    ),
                  ),
                const PopupMenuItem(
                  value: 'tv_receive',
                  child: ListTile(
                    dense: true,
                    contentPadding: EdgeInsets.zero,
                    leading: Icon(Icons.tv_rounded, size: 20),
                    title: Text('Принять на ТВ (Wi-Fi)'),
                  ),
                ),
                PopupMenuItem(
                  value: 'telegram_device',
                  child: ListTile(
                    dense: true,
                    contentPadding: EdgeInsets.zero,
                    leading: const Icon(Icons.send_rounded, size: 20),
                    title: Text(AppLocale.tr('Подключиться через Telegram', 'Connect via Telegram')),
                  ),
                ),
                PopupMenuItem(
                  value: 'transfer_ticket',
                  child: ListTile(
                    dense: true,
                    contentPadding: EdgeInsets.zero,
                    leading: const Icon(Icons.qr_code_2_rounded, size: 20),
                    title: Text(AppLocale.tr('Билет переноса (QR / URI)', 'Transfer Ticket (QR / URI)')),
                  ),
                ),
                if (Theme.of(context).platform == TargetPlatform.iOS)
                  PopupMenuItem(
                    value: 'vps_setup',
                    child: ListTile(
                      dense: true,
                      contentPadding: EdgeInsets.zero,
                      leading: const Icon(Icons.dns_outlined, size: 20),
                      title: Text(AppLocale.tr('Свой VPS', 'Self-hosted VPS')),
                    ),
                  ),
                PopupMenuItem(
                  value: 'discover_router',
                  child: ListTile(
                    dense: true,
                    contentPadding: EdgeInsets.zero,
                    leading: const Icon(Icons.router_rounded, size: 20),
                    title: Text(AppLocale.tr('Найти роутер в сети', 'Find Tachyon Router')),
                  ),
                ),
                const PopupMenuItem(
                  value: 'warp_awg',
                  child: ListTile(
                    dense: true,
                    contentPadding: EdgeInsets.zero,
                    leading: Icon(Icons.vpn_key_outlined, size: 20),
                    title: Text('Создать WARP (AmneziaWG)'),
                  ),
                ),
                const PopupMenuItem(
                  value: 'warp_masque',
                  child: ListTile(
                    dense: true,
                    contentPadding: EdgeInsets.zero,
                    leading: Icon(Icons.security_rounded, size: 20),
                    title: Text('Создать WARP (MASQUE)'),
                  ),
                ),
                if (hasDead)
                  PopupMenuItem(
                    value: 'clean_dead',
                    child: ListTile(
                      dense: true,
                      contentPadding: EdgeInsets.zero,
                      leading: Icon(
                        Icons.cleaning_services_outlined,
                        size: 20,
                        color: tokens.danger,
                      ),
                      title: Text(
                        'Удалить недоступные серверы',
                        style: TextStyle(color: tokens.danger),
                      ),
                    ),
                  ),
              ];
            },
          ),
        ],
      ),
      body: (profiles.isEmpty && subs.isEmpty)
          ? EmptyState(
              icon: Icons.dns_outlined,
              title: 'Профилей пока нет',
              description:
                  'Импортируйте подписку по ссылке или QR-коду, либо добавьте сервер вручную — '
                  'поддерживаются все протоколы tachyon-core: TewFai, WDTT / CSQTT / qWDTT, VLESS, VMess, Trojan, Shadowsocks-2022, '
                  'Hysteria 2, TUIC v5, WireGuard / AmneziaWG, AnyTLS, NaiveProxy, Snell, ShadowTLS, '
                  'FPTN, MASQUE, Mieru, TrustTunnel, OpenConnect, OpenVPN, Tailscale, SSH, MTProto, SOCKS5/HTTP, '
                  'а также подписки Sing-box, Xray, Clash/Mihomo YAML, .conf и .ovpn.',
              action: Wrap(
                spacing: 10,
                runSpacing: 8,
                alignment: WrapAlignment.center,
                children: [
                  FilledButton.icon(
                    onPressed: () => _showImportDialog(context, controller),
                    icon: const Icon(Icons.file_download_outlined, size: 18),
                    label: const Text('Импортировать'),
                  ),
                  OutlinedButton.icon(
                    onPressed: () => showTvReceiveDialog(context, controller),
                    icon: const Icon(Icons.tv_rounded, size: 18),
                    label: const Text('Принять на ТВ (Wi-Fi)'),
                  ),
                  OutlinedButton.icon(
                    onPressed: () => _showTelegramDeviceSheet(context, controller),
                    icon: const Icon(Icons.send_rounded, size: 18),
                    label: Text(AppLocale.tr('Подключиться через Telegram', 'Connect via Telegram')),
                  ),
                  OutlinedButton.icon(
                    onPressed: () => _handleQrScan(context, controller, fromGallery: false),
                    icon: const Icon(Icons.qr_code_scanner_rounded, size: 18),
                    label: const Text('Сканировать QR'),
                  ),
                ],
              ),
            )
          : ValueListenableBuilder<int>(
              valueListenable: controller.pingRevision,
              builder: (context, _, _) {
                final freshStandalone = _filter(
                  controller.sortProfiles(
                    controller.settings.profilesForSubscription(''),
                  ),
                  controller,
                );
                return CustomScrollView(
                  slivers: _buildProfileSlivers(
                    context,
                    controller,
                    profiles,
                    subs,
                    freshStandalone,
                  ),
                );
              },
            ),
    );
  }

  List<Widget> _buildProfileSlivers(
    BuildContext context,
    AppController controller,
    List<Profile> profiles,
    List<SubscriptionEntry> subs,
    List<Profile> standaloneProfiles,
  ) {
    final selectedId = controller.settings.selectedProfileId;
    final winnerId = controller.activeBalancerWinner?.id;
    final slivers = <Widget>[
      SliverPadding(
        padding: const EdgeInsets.fromLTRB(Space.lg, Space.sm, Space.lg, 0),
        sliver: SliverToBoxAdapter(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (profiles.length > 4) ...[
                TextField(
                  onChanged: (v) => setState(() => _searchQuery = v),
                  decoration: const InputDecoration(
                    hintText: 'Фильтр по названию, хосту или протоколу...',
                    prefixIcon: Icon(Icons.search, size: 18),
                    isDense: true,
                  ),
                ),
                const SizedBox(height: Space.md),
              ],
              if (profiles.length >= 2 && _searchQuery.trim().isEmpty) ...[
                _AutoBalancerTile(
                  title: 'Глобальный балансировщик (все серверы)',
                  selected: selectedId == 'auto:all',
                  controller: controller,
                  onSelect: () => controller.selectProfile('auto:all'),
                  onConfigure: () => showBalancerSettingsSheet(context, controller),
                ),
                if (controller.settings.balancer.multiServiceEnabled) ...[
                  const SizedBox(height: Space.sm),
                  MultiServiceBalancerCard(controller: controller),
                ],
                const SizedBox(height: Space.sm),
                _NetworkListsSummaryTile(
                  controller: controller,
                  onTap: () => showNetworkListsSheet(context, controller),
                ),
                if (subs.any((s) => !s.isCombinedGroup) ||
                    standaloneProfiles.length >= 2) ...[
                  const SizedBox(height: Space.xs),
                  SizedBox(
                    width: double.infinity,
                    child: OutlinedButton.icon(
                      style: OutlinedButton.styleFrom(
                        visualDensity: VisualDensity.compact,
                        padding: const EdgeInsets.symmetric(
                          horizontal: Space.md,
                          vertical: 8,
                        ),
                      ),
                      onPressed: () => _openCreateGroupDialog(context, controller),
                      icon: const Icon(Icons.workspaces_outline, size: 16),
                      label: const Text(
                        'Создать группу серверов (URLTest)',
                        style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600),
                      ),
                    ),
                  ),
                ],
                const SizedBox(height: Space.md),
              ],
            ],
          ),
        ),
      ),
    ];

    final canReorderSubs = subs.length >= 2 && _searchQuery.trim().isEmpty;
    final allSubsCollapsed =
        canReorderSubs && subs.every((s) => controller.isSubCollapsed(s.id));

    Widget buildSubCard(
      SubscriptionEntry sub,
      List<Profile> subProfiles,
      bool isCollapsed, {
      Widget? dragHandle,
    }) {
      return _CollapsibleSubCard(
        sub: sub,
        controller: controller,
        isCollapsed: isCollapsed,
        profiles: subProfiles,
        selectedId: selectedId,
        dragHandle: dragHandle,
        onToggleCollapse: () => controller.toggleSubCollapsed(sub.id),
        onToggleSub: () => controller.toggleSubscription(sub.id),
        onRemoveSub: () => controller.removeSubscription(sub.id),
        onRefreshSub: () async {
          if (sub.isFptnToken) {
            await showFptnTokenDialog(
              context,
              controller,
              sub.url,
              existingSub: sub,
            );
            return;
          }
          final count = await controller.refreshSubscription(sub.id);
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
        onPingAllSub: () =>
            controller.pingAllProfiles(subscriptionId: sub.id),
        onSelectProfile: (id) => controller.selectProfile(id),
        onEditSub: () => sub.isCombinedGroup
            ? showCombinedGroupDialog(
                context,
                controller,
                existingGroup: sub,
              )
            : (sub.isFptnToken
                ? showFptnTokenDialog(
                    context,
                    controller,
                    sub.url,
                    existingSub: sub,
                  )
                : _showEditSubDialog(context, controller, sub)),
        onCreateSubGroup: sub.isCombinedGroup
            ? null
            : () => _openCreateGroupDialog(
                  context,
                  controller,
                  preselectedSubId: sub.id,
                ),
      );
    }

    if (allSubsCollapsed) {
      final tokens = context.tokens;
      slivers.add(
        SliverPadding(
          padding: const EdgeInsets.symmetric(horizontal: Space.lg),
          sliver: SliverReorderableList(
            itemCount: subs.length,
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
              final sub = subs[index];
              final subProfiles = _filter(
                controller.sortProfiles(
                  controller.settings.profilesForSubscription(sub.id),
                ),
                controller,
                contextSub: sub,
              );
              return ReorderableDelayedDragStartListener(
                key: ValueKey<String>('prof-sub-reorder-${sub.id}'),
                index: index,
                child: Padding(
                  padding: const EdgeInsets.only(bottom: Space.md),
                  child: buildSubCard(
                    sub,
                    subProfiles,
                    true,
                    dragHandle: ReorderableDragStartListener(
                      index: index,
                      child: Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 2, vertical: 4),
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
        ),
      );
    } else {
      final tokens = context.tokens;
      for (final sub in subs) {
        final isCollapsed =
            controller.isSubCollapsed(sub.id) && _searchQuery.trim().isEmpty;
        final subProfiles = _filter(
          controller.sortProfiles(
            controller.settings.profilesForSubscription(sub.id),
          ),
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
                          border: Border.all(color: tokens.accent, width: 1.5),
                        ),
                        child: buildSubCard(sub, subProfiles, true),
                      ),
                    ),
                  );

              final handleIcon = Padding(
                padding: const EdgeInsets.symmetric(horizontal: 2, vertical: 4),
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
                      childWhenDragging: Opacity(opacity: 0.35, child: handleIcon),
                      child: handleIcon,
                    )
                  : null;

              final inner = buildSubCard(
                sub,
                subProfiles,
                isCollapsed,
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
          headerCard = buildSubCard(sub, subProfiles, isCollapsed);
        }

        slivers.add(
          SliverPadding(
            padding: const EdgeInsets.symmetric(horizontal: Space.lg),
            sliver: SliverToBoxAdapter(child: headerCard),
          ),
        );

        if (!isCollapsed && subProfiles.isNotEmpty) {
          slivers.add(
            SliverPadding(
              padding: const EdgeInsets.fromLTRB(Space.lg, 4, Space.lg, 0),
              sliver: SliverList.builder(
                itemCount: subProfiles.length,
                itemBuilder: (context, index) {
                  final p = subProfiles[index];
                  return Padding(
                    padding: const EdgeInsets.only(bottom: 4),
                    child: _ProfileTile(
                      controller: controller,
                      profile: p,
                      selected: p.id == selectedId,
                      ping: controller.pingOf(p.id),
                      isPinging: controller.isPinging(p.id),
                      telemetry: controller.balancerTelemetryOf(p.id),
                      isBalancerWinner: winnerId == p.id,
                      onSelect: () => controller.selectProfile(p.id),
                      onDelete: () => controller.removeProfile(p.id),
                      onEdit: () => _showManualDialog(context, controller, edit: p),
                      onShare: () => _showQrDialog(context, controller, p),
                      onPing: () => controller.pingProfile(p.id),
                      onChangeNetworkScope: (scope) =>
                          controller.setProfileNetworkScope(p.id, scope),
                    ),
                  );
                },
              ),
            ),
          );
        }

        slivers.add(
          const SliverToBoxAdapter(child: SizedBox(height: Space.md)),
        );
      }
    }

    if (subs.isNotEmpty) {
      slivers.add(
        const SliverToBoxAdapter(child: SizedBox(height: Space.md)),
      );
    }

    if (standaloneProfiles.isNotEmpty) {
      slivers.add(
        const SliverPadding(
          padding: EdgeInsets.symmetric(horizontal: Space.lg),
          sliver: SliverToBoxAdapter(
            child: SectionLabel('Пользовательские серверы'),
          ),
        ),
      );
      slivers.add(
        SliverPadding(
          padding: const EdgeInsets.symmetric(horizontal: Space.lg),
          sliver: SliverList.builder(
            itemCount: standaloneProfiles.length,
            itemBuilder: (context, index) {
              final profile = standaloneProfiles[index];
              return Padding(
                padding: const EdgeInsets.only(bottom: Space.sm),
                child: _ProfileTile(
                  controller: controller,
                  profile: profile,
                  selected: profile.id == selectedId,
                  onSelect: () => controller.selectProfile(profile.id),
                  onDelete: () => controller.removeProfile(profile.id),
                  onEdit: () =>
                      _showManualDialog(context, controller, edit: profile),
                  onShare: () => _showQrDialog(context, controller, profile),
                  onPing: () => controller.pingProfile(profile.id),
                  onChangeNetworkScope: (scope) =>
                      controller.setProfileNetworkScope(profile.id, scope),
                  ping: controller.pingOf(profile.id),
                  isPinging: controller.isPinging(profile.id),
                  telemetry: controller.balancerTelemetryOf(profile.id),
                  isBalancerWinner: winnerId == profile.id,
                ),
              );
            },
          ),
        ),
      );
    }

    slivers.add(
      const SliverToBoxAdapter(child: SizedBox(height: Space.xxl)),
    );
    return slivers;
  }

  void _showQrDialog(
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

  Future<void> _showTelegramDeviceSheet(
    BuildContext context,
    AppController controller,
  ) async {
    final inputCtrl = TextEditingController();
    final clip = await Clipboard.getData(Clipboard.kTextPlain);
    final clipText = clip?.text?.trim() ?? '';
    if (DeviceEnrollmentService.isDeviceEnrollmentUri(clipText) ||
        clipText.startsWith('https://') ||
        clipText.startsWith('http://')) {
      inputCtrl.text = clipText;
    }
    if (!context.mounted) {
      inputCtrl.dispose();
      return;
    }

    Timer? pollTimer;
    var pollInFlight = false;

    void startAutoPoll(void Function(void Function()) setLocalState) {
      pollTimer?.cancel();
      pollTimer = Timer.periodic(const Duration(seconds: 3), (_) async {
        final pending = controller.pendingEnrollment;
        if (pending == null || pending.mode != 'online' || pollInFlight) {
          if (pending == null) pollTimer?.cancel();
          return;
        }
        pollInFlight = true;
        try {
          final outcome = await controller.pollTelegramDeviceEnrollment();
          if (outcome?.status == 'completed') {
            pollTimer?.cancel();
          }
          setLocalState(() {});
        } finally {
          pollInFlight = false;
        }
      });
    }

    try {
      await showModalBottomSheet<void>(
        context: context,
        isScrollControlled: true,
        showDragHandle: true,
        builder: (sheetCtx) {
          return StatefulBuilder(
            builder: (ctx, setLocalState) {
              if (controller.pendingEnrollment?.mode == 'online' &&
                  (pollTimer == null || !pollTimer!.isActive)) {
                startAutoPoll(setLocalState);
              }

              return AnimatedBuilder(
                animation: controller,
                builder: (ctx, _) {
                  final tokens = ctx.tokens;
                  final session = controller.enrolledSession;
                  final pending = controller.pendingEnrollment;
                  final busy = controller.deviceEnrollBusy;
                  final notice = controller.deviceEnrollNotice;
                  final err = controller.deviceEnrollError;
                  final offReqUri = controller.lastOfflineReqUri;
                  final offReqJson = controller.lastOfflineReqJson;
                  final offAckUri = controller.lastOfflineAckUri;
                  final offAckJson = controller.lastOfflineAckJson;

                  return SafeArea(
                    child: Padding(
                      padding: EdgeInsets.fromLTRB(
                        Space.lg,
                        0,
                        Space.lg,
                        MediaQuery.of(ctx).viewInsets.bottom + Space.lg,
                      ),
                      child: SingleChildScrollView(
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            Text(
                              AppLocale.tr(
                                'Подключиться через Telegram',
                                'Connect via Telegram',
                              ),
                              style: Theme.of(ctx).textTheme.titleLarge,
                            ),
                            const SizedBox(height: Space.xs),
                            Text(
                              AppLocale.tr(
                                'Привязка устройства с локальными ключами P-256 и X25519 без постоянных ссылок подписки.',
                                'Key-bound device pairing using local P-256 and X25519 keys without static subscription URLs.',
                              ),
                              style: Theme.of(ctx).textTheme.bodySmall?.copyWith(color: tokens.muted),
                            ),
                            const SizedBox(height: Space.md),
                            if (notice.isNotEmpty) ...[
                              Container(
                                padding: const EdgeInsets.all(Space.sm),
                                decoration: BoxDecoration(
                                  color: tokens.accent.withValues(alpha: 0.12),
                                  borderRadius: BorderRadius.circular(8),
                                ),
                                child: Text(notice, style: TextStyle(color: tokens.accent)),
                              ),
                              const SizedBox(height: Space.sm),
                            ],
                            if (err.isNotEmpty) ...[
                              Container(
                                padding: const EdgeInsets.all(Space.sm),
                                decoration: BoxDecoration(
                                  color: tokens.danger.withValues(alpha: 0.12),
                                  borderRadius: BorderRadius.circular(8),
                                ),
                                child: Text(err, style: TextStyle(color: tokens.danger)),
                              ),
                              const SizedBox(height: Space.sm),
                            ],
                            if (session != null) ...[
                              Container(
                                padding: const EdgeInsets.all(Space.md),
                                decoration: BoxDecoration(
                                  border: Border.all(color: tokens.line),
                                  borderRadius: BorderRadius.circular(12),
                                ),
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Text(
                                      session.subRemark.isNotEmpty
                                          ? '${session.subRemark} (v${session.installedVersion})'
                                          : 'Устройство привязано (v${session.installedVersion})',
                                      style: Theme.of(ctx).textTheme.titleMedium,
                                    ),
                                    const SizedBox(height: Space.xs),
                                    Text(
                                      'ID: ${session.deviceId}\n'
                                      'Режим доставки: ${session.deliveryMode}\n'
                                      'Отпечаток панели: ${session.panelFp}',
                                      style: TextStyle(
                                        fontSize: 12,
                                        fontFamily: 'monospace',
                                        color: tokens.muted,
                                      ),
                                    ),
                                    const SizedBox(height: Space.md),
                                    Wrap(
                                      spacing: Space.sm,
                                      runSpacing: Space.sm,
                                      children: [
                                        if (session.canUseHttps)
                                          FilledButton.icon(
                                            onPressed: busy
                                                ? null
                                                : () => controller.syncEnrolledDeviceProfile(),
                                            icon: const Icon(Icons.sync_rounded, size: 16),
                                            label: const Text('Синхронизировать'),
                                          ),
                                        OutlinedButton.icon(
                                          onPressed: busy
                                              ? null
                                              : () async {
                                                  final picked =
                                                      await CoreBridge.instance.pickConfigFile();
                                                  if (picked == null) return;
                                                  final content = picked['content'] ?? '';
                                                  if (content.trim().isEmpty) return;
                                                  await controller
                                                      .importEncryptedDeviceBundle(content);
                                                },
                                          icon: const Icon(Icons.lock_open_rounded, size: 16),
                                          label: const Text('Импорт .tachyon-bundle'),
                                        ),
                                        OutlinedButton.icon(
                                          onPressed: busy
                                              ? null
                                              : () => controller.generateOfflineVersionAck(),
                                          icon: const Icon(Icons.receipt_long_rounded, size: 16),
                                          label: const Text('Квитанция .tachyon-ack'),
                                        ),
                                        TextButton.icon(
                                          onPressed: busy
                                              ? null
                                              : () => controller.unlinkEnrolledDevice(),
                                          icon: Icon(
                                            Icons.link_off_rounded,
                                            size: 16,
                                            color: tokens.danger,
                                          ),
                                          label: Text(
                                            'Отвязать',
                                            style: TextStyle(color: tokens.danger),
                                          ),
                                        ),
                                      ],
                                    ),
                                  ],
                                ),
                              ),
                              if (offAckUri.isNotEmpty) ...[
                                const SizedBox(height: Space.sm),
                                Row(
                                  children: [
                                    Expanded(
                                      child: OutlinedButton.icon(
                                        onPressed: () {
                                          Clipboard.setData(ClipboardData(text: offAckUri));
                                          ScaffoldMessenger.maybeOf(context)?.showSnackBar(
                                            const SnackBar(
                                              content: Text('Ссылка tachyon://ack/... скопирована'),
                                            ),
                                          );
                                        },
                                        icon: const Icon(Icons.copy, size: 16),
                                        label: const Text('Копировать tachyon://ack'),
                                      ),
                                    ),
                                    const SizedBox(width: Space.sm),
                                    Expanded(
                                      child: OutlinedButton.icon(
                                        onPressed: () => CoreBridge.instance.shareText(
                                          offAckJson,
                                          subject: 'device.tachyon-ack',
                                        ),
                                        icon: const Icon(Icons.share, size: 16),
                                        label: const Text('Отправить .tachyon-ack'),
                                      ),
                                    ),
                                  ],
                                ),
                              ],
                            ] else ...[
                              TextField(
                                controller: inputCtrl,
                                minLines: 1,
                                maxLines: 3,
                                style: const TextStyle(fontSize: 13, fontFamily: 'monospace'),
                                decoration: InputDecoration(
                                  labelText: 'Ссылка tachyon://invite/... или URL панели',
                                  hintText: 'tachyon://invite/... или https://panel.example.com',
                                  border: const OutlineInputBorder(),
                                  suffixIcon: IconButton(
                                    tooltip: 'Вставить',
                                    icon: const Icon(Icons.content_paste_rounded),
                                    onPressed: () async {
                                      final d = await Clipboard.getData(Clipboard.kTextPlain);
                                      if (d?.text != null) {
                                        inputCtrl.text = d!.text!.trim();
                                      }
                                    },
                                  ),
                                ),
                              ),
                              const SizedBox(height: Space.sm),
                              Wrap(
                                spacing: Space.sm,
                                runSpacing: Space.sm,
                                children: [
                                  FilledButton.icon(
                                    onPressed: busy
                                        ? null
                                        : () async {
                                            await controller.startTelegramDeviceEnrollment(
                                              inviteUriOrUrl: inputCtrl.text.trim(),
                                            );
                                            if (controller.pendingEnrollment?.mode == 'online') {
                                              startAutoPoll(setLocalState);
                                            }
                                          },
                                    icon: const Icon(Icons.link_rounded, size: 16),
                                    label: const Text('Подключиться онлайн'),
                                  ),
                                  OutlinedButton.icon(
                                    onPressed: busy
                                        ? null
                                        : () => controller.generateOfflineEnrollRequest(
                                              inviteUriOrUrl: inputCtrl.text.trim(),
                                            ),
                                    icon: const Icon(Icons.file_upload_outlined, size: 16),
                                    label: const Text('Офлайн-запрос (.tachyon-req)'),
                                  ),
                                  OutlinedButton.icon(
                                    onPressed: busy
                                        ? null
                                        : () async {
                                            final picked =
                                                await CoreBridge.instance.pickConfigFile();
                                            if (picked == null) return;
                                            final content = picked['content'] ?? '';
                                            if (content.trim().isEmpty) return;
                                            await controller.importEncryptedDeviceBundle(content);
                                          },
                                    icon: const Icon(Icons.lock_open_rounded, size: 16),
                                    label: const Text('Импорт .tachyon-bundle'),
                                  ),
                                ],
                              ),
                              if (pending != null) ...[
                                const SizedBox(height: Space.md),
                                Container(
                                  padding: const EdgeInsets.all(Space.md),
                                  decoration: BoxDecoration(
                                    border: Border.all(color: tokens.line),
                                    borderRadius: BorderRadius.circular(12),
                                  ),
                                  child: Column(
                                    crossAxisAlignment: CrossAxisAlignment.stretch,
                                    children: [
                                      Text(
                                        'Код подтверждения: ${pending.formattedCode}',
                                        textAlign: TextAlign.center,
                                        style: Theme.of(ctx).textTheme.headlineSmall?.copyWith(
                                              fontFamily: 'monospace',
                                              fontWeight: FontWeight.w700,
                                            ),
                                      ),
                                      const SizedBox(height: Space.xs),
                                      Text(
                                        'Запрос: ${pending.requestId}',
                                        textAlign: TextAlign.center,
                                        style: TextStyle(fontSize: 12, color: tokens.muted),
                                      ),
                                      const SizedBox(height: Space.sm),
                                      if (pending.mode == 'online')
                                        Wrap(
                                          spacing: Space.sm,
                                          runSpacing: Space.sm,
                                          alignment: WrapAlignment.center,
                                          children: [
                                            if (pending.tgDeepLink.isNotEmpty)
                                              FilledButton.icon(
                                                onPressed: () => CoreBridge.instance
                                                    .openUrl(pending.tgDeepLink),
                                                icon: const Icon(Icons.open_in_new, size: 16),
                                                label: const Text('Открыть Telegram-бота'),
                                              ),
                                            OutlinedButton.icon(
                                              onPressed: busy
                                                  ? null
                                                  : () => controller
                                                      .pollTelegramDeviceEnrollment(),
                                              icon: const Icon(Icons.refresh_rounded, size: 16),
                                              label: const Text('Проверить подтверждение'),
                                            ),
                                          ],
                                        )
                                      else if (offReqUri.isNotEmpty)
                                        Row(
                                          children: [
                                            Expanded(
                                              child: OutlinedButton.icon(
                                                onPressed: () {
                                                  Clipboard.setData(
                                                    ClipboardData(text: offReqUri),
                                                  );
                                                  ScaffoldMessenger.maybeOf(context)?.showSnackBar(
                                                    const SnackBar(
                                                      content: Text(
                                                        'URI tachyon://enroll-req/... скопирован',
                                                      ),
                                                    ),
                                                  );
                                                },
                                                icon: const Icon(Icons.copy, size: 16),
                                                label: const Text('Копировать URI'),
                                              ),
                                            ),
                                            const SizedBox(width: Space.sm),
                                            Expanded(
                                              child: OutlinedButton.icon(
                                                onPressed: () => CoreBridge.instance.shareText(
                                                  offReqJson,
                                                  subject: 'device.tachyon-req',
                                                ),
                                                icon: const Icon(Icons.share, size: 16),
                                                label: const Text('Отправить .tachyon-req'),
                                              ),
                                            ),
                                          ],
                                        ),
                                    ],
                                  ),
                                ),
                              ],
                            ],
                          ],
                        ),
                      ),
                    ),
                  );
                },
              );
            },
          );
        },
      );
    } finally {
      pollTimer?.cancel();
      inputCtrl.dispose();
    }
  }

  Future<void> _showTransferTicketDialog(
    BuildContext context,
    AppController controller,
  ) async {
    final ticketUri = controller.exportTransferTicket();
    final importCtrl = TextEditingController();
    try {
      await showDialog<void>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: Text(
            AppLocale.tr('Билет переноса (QR / tachyon://)', 'Transfer Ticket (QR / tachyon://)'),
          ),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (ticketUri.length <= 2200)
                  Center(child: QrCodeView(data: ticketUri, size: 196)),
                const SizedBox(height: Space.sm),
                SelectableText(
                  ticketUri,
                  maxLines: 3,
                  style: TextStyle(
                    fontSize: 10.5,
                    fontFamily: 'monospace',
                    color: ctx.tokens.muted,
                  ),
                ),
                const SizedBox(height: Space.md),
                TextField(
                  controller: importCtrl,
                  minLines: 2,
                  maxLines: 4,
                  decoration: InputDecoration(
                    labelText: AppLocale.tr(
                      'Импорт билета (tachyon://ticket/...)',
                      'Import ticket (tachyon://ticket/...)',
                    ),
                    hintText: 'tachyon://ticket/...',
                    border: const OutlineInputBorder(),
                  ),
                ),
              ],
            ),
          ),
          actions: [
            TextButton.icon(
              onPressed: () {
                Clipboard.setData(ClipboardData(text: ticketUri));
                ScaffoldMessenger.of(context).showSnackBar(
                  SnackBar(
                    content: Text(AppLocale.tr('Билет скопирован', 'Ticket copied')),
                  ),
                );
              },
              icon: const Icon(Icons.copy, size: 16),
              label: Text(AppLocale.tr('Копировать', 'Copy')),
            ),
            FilledButton.icon(
              onPressed: () async {
                final raw = importCtrl.text.trim();
                if (raw.isEmpty) return;
                try {
                  final added = await controller.importTransferTicket(raw);
                  if (!ctx.mounted) return;
                  Navigator.pop(ctx);
                  ScaffoldMessenger.of(context).showSnackBar(
                    SnackBar(
                      content: Text(
                        AppLocale.tr(
                          'Билет импортирован (добавлено элементов: $added)',
                          'Transfer ticket imported ($added items)',
                        ),
                      ),
                    ),
                  );
                } catch (e) {
                  if (!ctx.mounted) return;
                  ScaffoldMessenger.of(context).showSnackBar(
                    SnackBar(content: Text('$e')),
                  );
                }
              },
              icon: const Icon(Icons.download_rounded, size: 16),
              label: Text(AppLocale.tr('Импортировать', 'Import')),
            ),
          ],
        ),
      );
    } finally {
      importCtrl.dispose();
    }
  }

  Future<void> _handleQrScan(
    BuildContext context,
    AppController controller, {
    required bool fromGallery,
    BuildContext? closeDialog,
  }) async {
    if (closeDialog != null && closeDialog.mounted) {
      Navigator.of(closeDialog).pop();
    }
    final added = await controller.scanAndImportQr(fromGallery: fromGallery);
    if (added == null || !context.mounted) return;
    final msg = switch (added) {
      -1 => 'Подписка по QR добавлена — серверы загружены',
      0 => controller.lastError.isNotEmpty
          ? controller.lastError
          : 'QR-код не содержит поддерживаемых ссылок',
      _ => 'Импортировано серверов по QR: $added',
    };
    ScaffoldMessenger.maybeOf(context)?.showSnackBar(
      SnackBar(content: Text(msg)),
    );
  }

  /// Диалог импорта: ссылка, содержимое подписки или QR-код.
  Future<void> _showImportDialog(
    BuildContext context,
    AppController controller,
  ) async {
    final textController = TextEditingController();
    final rootContext = context;

    final clip = await Clipboard.getData(Clipboard.kTextPlain);
    final clipText = clip?.text?.trim() ?? '';
    final clipLower = clipText.toLowerCase();
    if (clipText.isNotEmpty &&
        (clipLower.startsWith('http') ||
            clipLower.startsWith('tachyon://invite/') ||
            clipLower.startsWith('tachyon://enroll/') ||
            clipLower.startsWith('happ://') ||
            clipLower.startsWith('v2raytun://') ||
            clipLower.startsWith('incy://') ||
            clipLower.startsWith('sub://') ||
            clipLower.startsWith('ssd://') ||
            clipLower.startsWith('ssconf://') ||
            clipLower.startsWith('shadowrocket://') ||
            clipLower.startsWith('nekobox://') ||
            clipLower.startsWith('amnezia://') ||
            clipLower.startsWith('clash-verge://') ||
            clipLower.startsWith('vless://') ||
            clipLower.startsWith('trojan://') ||
            clipLower.startsWith('ss://') ||
            clipLower.startsWith('shadowsocks://') ||
            clipLower.startsWith('vmess://') ||
            clipLower.startsWith('hysteria') ||
            clipLower.startsWith('hy2://') ||
            clipLower.startsWith('tuic://') ||
            clipLower.startsWith('anytls://') ||
            clipLower.startsWith('socks') ||
            clipLower.startsWith('wg://') ||
            clipLower.startsWith('wireguard://') ||
            clipLower.startsWith('amneziawg://') ||
            clipLower.startsWith('awg://') ||
            clipLower.startsWith('naive') ||
            clipLower.startsWith('snell://') ||
            clipLower.startsWith('shadowtls://') ||
            clipLower.startsWith('fptn') ||
            clipLower.startsWith('ssh://') ||
            clipLower.startsWith('mtproto://') ||
            clipLower.startsWith('tg://proxy') ||
            clipLower.startsWith('tewfai://') ||
            clipLower.startsWith('mieru://') ||
            clipLower.startsWith('mierus://') ||
            clipLower.startsWith('masque://') ||
            clipLower.startsWith('trusttunnel://') ||
            clipLower.startsWith('openconnect://') ||
            clipLower.startsWith('anyconnect://') ||
            clipLower.startsWith('wdtt://') ||
            clipLower.startsWith('qwdtt://') ||
            clipLower.startsWith('csqtt://') ||
            clipLower.startsWith('sudoku://') ||
            clipLower.startsWith('fptn:') ||
            clipLower.startsWith('fptnb:') ||
            clipText.contains('[Interface]') ||
            clipText.contains('remote ') ||
            clipText.contains('proxies:') ||
            clipText.startsWith('{'))) {
      textController.text = clipText;
    }

    if (!rootContext.mounted) return;

    await showDialog<void>(
      context: rootContext,
      builder: (dialogContext) {
        return StatefulBuilder(
          builder: (ctx, setStateLocal) {
            final currentText = textController.text.trim();
            final isFptn = LinkParser().isFptnPayload(currentText);

            return AlertDialog(
              title: const Text('Импорт подписки, файла или QR'),
              content: SizedBox(
                width: 420,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      'Отсканируйте QR-код, выберите файл (.conf AmneziaWG 2.0/3.0/3.1, .ovpn, .fptn, .json) '
                      'или вставьте ссылку подписки, токен FPTN или любой URI протокола.',
                      style: Theme.of(dialogContext).textTheme.bodyMedium,
                    ),
                    const SizedBox(height: Space.md),
                    Row(
                      children: [
                        Expanded(
                          child: OutlinedButton.icon(
                            onPressed: () => _handleQrScan(
                              rootContext,
                              controller,
                              fromGallery: false,
                              closeDialog: dialogContext,
                            ),
                            icon: const Icon(Icons.qr_code_scanner_rounded, size: 18),
                            label: const Text('Камера QR'),
                          ),
                        ),
                        const SizedBox(width: Space.sm),
                        Expanded(
                          child: OutlinedButton.icon(
                            onPressed: () => _handleQrScan(
                              rootContext,
                              controller,
                              fromGallery: true,
                              closeDialog: dialogContext,
                            ),
                            icon: const Icon(Icons.photo_library_outlined, size: 18),
                            label: const Text('Из галереи'),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: Space.sm),
                    SizedBox(
                      width: double.infinity,
                      child: OutlinedButton.icon(
                        onPressed: () async {
                          final picked = await CoreBridge.instance.pickConfigFile();
                          if (picked == null) return;
                          final fileName = picked['name'] ?? '';
                          final fileContent = picked['content'] ?? '';
                          if (fileContent.trim().isEmpty) return;
                          if (dialogContext.mounted) {
                            Navigator.of(dialogContext).pop();
                          }
                          if (!rootContext.mounted) return;
                          if (LinkParser().isFptnPayload(fileContent)) {
                            await showFptnTokenDialog(
                              rootContext,
                              controller,
                              fileContent,
                              initialName: fileName
                                  .replaceAll(
                                    RegExp(r'\.(fptn|json|txt)$', caseSensitive: false),
                                    '',
                                  )
                                  .trim(),
                            );
                            return;
                          }
                          final added = await controller.importProfiles(
                            fileContent,
                            fileName: fileName,
                          );
                          if (!rootContext.mounted) return;
                          final notice = controller.consumeImportNotice();
                          final dupId = controller.lastDuplicateSubscriptionId;
                          if (added == -1 && dupId != null) {
                            ScaffoldMessenger.maybeOf(rootContext)?.showSnackBar(
                              SnackBar(
                                content: const Text(
                                  'Подписка уже добавлена (список обновлён). Для разных фильтров создайте группу серверов.',
                                ),
                                action: SnackBarAction(
                                  label: 'Создать группу',
                                  onPressed: () {
                                    if (!rootContext.mounted) return;
                                    _openCreateGroupDialog(
                                      rootContext,
                                      controller,
                                      preselectedSubId: dupId,
                                    );
                                  },
                                ),
                              ),
                            );
                          } else {
                            final msg = switch (added) {
                              -1 => 'Подписка из файла добавлена, серверы загружены',
                              0 => controller.lastError.isNotEmpty
                                  ? controller.lastError
                                  : (notice ?? 'Не удалось распознать формат файла'),
                              _ => notice ?? 'Импортировано из файла "$fileName": $added',
                            };
                            ScaffoldMessenger.maybeOf(rootContext)?.showSnackBar(
                              SnackBar(content: Text(msg)),
                            );
                          }
                        },
                        icon: const Icon(Icons.folder_open_rounded, size: 18),
                        label: const Text('Выбрать файл (.conf / .fptn / .json)'),
                      ),
                    ),
                    const SizedBox(height: Space.sm),
                    SizedBox(
                      width: double.infinity,
                      child: OutlinedButton.icon(
                        onPressed: () {
                          Navigator.of(dialogContext).pop();
                          showTvReceiveDialog(rootContext, controller);
                        },
                        icon: const Icon(Icons.tv_rounded, size: 18),
                        label: const Text('Принять с телефона по Wi-Fi (Android TV)'),
                      ),
                    ),
                    const SizedBox(height: Space.md),
                    TextField(
                      controller: textController,
                      maxLines: 5,
                      minLines: 3,
                      autofocus: true,
                      onChanged: (_) => setStateLocal(() {}),
                      style: const TextStyle(fontSize: 13, fontFamily: 'monospace'),
                      decoration: InputDecoration(
                        hintText: 'https://..., vless://..., fptn:... или [Interface]',
                        suffixIcon: IconButton(
                          tooltip: 'Вставить из буфера',
                          icon: const Icon(Icons.content_paste_rounded),
                          onPressed: () async {
                            final d = await Clipboard.getData(Clipboard.kTextPlain);
                            if (d?.text != null) {
                              setStateLocal(() {
                                textController.text = d!.text!.trim();
                                textController.selection = TextSelection.collapsed(
                                  offset: textController.text.length,
                                );
                              });
                            }
                          },
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              actions: [
                TextButton(
                  onPressed: () => Navigator.of(dialogContext).pop(),
                  child: const Text('Отмена'),
                ),
                if (isFptn)
                  OutlinedButton.icon(
                    onPressed: () {
                      final value = textController.text.trim();
                      Navigator.of(dialogContext).pop();
                      showFptnTokenDialog(rootContext, controller, value);
                    },
                    icon: const Icon(Icons.checklist_rounded, size: 16),
                    label: const Text('Выбрать серверы…'),
                  ),
                FilledButton(
                  onPressed: () async {
                    final value = textController.text.trim();
                    if (value.isEmpty) return;
                    Navigator.of(dialogContext).pop();

                    final added = await controller.importProfiles(value);
                    if (!rootContext.mounted) return;
                    final notice = controller.consumeImportNotice();

                    final dupId = controller.lastDuplicateSubscriptionId;
                    if (added == -1 && dupId != null) {
                      ScaffoldMessenger.maybeOf(rootContext)?.showSnackBar(
                        SnackBar(
                          content: const Text(
                            'Подписка уже добавлена (список обновлён). Для разных фильтров создайте группу серверов.',
                          ),
                          action: SnackBarAction(
                            label: 'Создать группу',
                            onPressed: () {
                              if (!rootContext.mounted) return;
                              _openCreateGroupDialog(
                                rootContext,
                                controller,
                                preselectedSubId: dupId,
                              );
                            },
                          ),
                        ),
                      );
                    } else {
                      final msg = switch (added) {
                        -1 => 'Подписка добавлена, профили загружены',
                        0 => controller.lastError.isNotEmpty
                            ? controller.lastError
                            : (notice ?? 'Ничего не распознано'),
                        _ => notice ??
                            (isFptn
                                ? 'Группа FPTN обновлена: $added серверов'
                                : 'Добавлено профилей: $added'),
                      };
                      ScaffoldMessenger.maybeOf(rootContext)?.showSnackBar(
                        SnackBar(content: Text(msg)),
                      );
                    }
                  },
                  child: Text(isFptn ? 'Импортировать все' : 'Импортировать'),
                ),
              ],
            );
          },
        );
      },
    );
    textController.dispose();
  }

  /// Полноценный диалог добавления/редактирования сервера со всеми протоколами tachyon-core.
  Future<void> _showManualDialog(
    BuildContext context,
    AppController controller, {
    Profile? edit,
  }) async {
    final existingTls = edit?.extra['tls'] is Map
        ? Map<String, Object?>.from(edit!.extra['tls']! as Map)
        : <String, Object?>{};
    final existingReality = existingTls['reality'] is Map
        ? Map<String, Object?>.from(existingTls['reality']! as Map)
        : <String, Object?>{};
    final existingUtls = existingTls['utls'] is Map
        ? Map<String, Object?>.from(existingTls['utls']! as Map)
        : <String, Object?>{};
    final existingTransport = edit?.extra['transport'] is Map
        ? Map<String, Object?>.from(edit!.extra['transport']! as Map)
        : <String, Object?>{};
    final existingObfs = edit?.extra['obfs'] is Map
        ? Map<String, Object?>.from(edit!.extra['obfs']! as Map)
        : <String, Object?>{};

    var type = edit?.type ?? 'vless';
    const allowedTypes = [
      'vless',
      'tewfai',
      'wdtt',
      'vmess',
      'trojan',
      'shadowsocks',
      'hysteria2',
      'hysteria',
      'tuic',
      'wireguard',
      'anytls',
      'naive',
      'snell',
      'shadowtls',
      'fptn',
      'masque',
      'mieru',
      'trusttunnel',
      'openconnect',
      'openvpn-client',
      'tailscale',
      'mtproto',
      'ssh',
      'socks',
      'http',
      'sudoku',
    ];
    if (!allowedTypes.contains(type)) type = 'vless';

    var security = 'none';
    if (existingReality['enabled'] == true || (edit?.isReality ?? false)) {
      security = 'reality';
    } else if (existingTls['enabled'] == true ||
        (edit?.sni.isNotEmpty ?? false) ||
        edit?.extra['security'] == 'tls') {
      security = 'tls';
    } else if (edit == null && type == 'vless') {
      security = 'reality';
    } else if (edit == null &&
        const {'trojan', 'hysteria2', 'hysteria', 'tuic', 'anytls', 'naive', 'shadowtls'}
            .contains(type)) {
      security = 'tls';
    }

    var transport = (existingTransport['type'] as String?) ?? edit?.transport ?? 'tcp';
    const allowedTransports = ['tcp', 'xhttp', 'ws', 'grpc', 'httpupgrade', 'http', 'quic'];
    if (!allowedTransports.contains(transport)) transport = 'tcp';

    final name = TextEditingController(text: edit?.name ?? '');
    final address = TextEditingController(
      text: edit != null ? '${edit.server}:${edit.port}' : '',
    );
    final uuid = TextEditingController(text: edit?.uuid ?? '');
    final username = TextEditingController(
      text: (edit?.extra['username'] ?? edit?.extra['user'] ?? '').toString(),
    );
    final password = TextEditingController(
      text: edit?.password.isNotEmpty == true
          ? edit!.password
          : (edit?.extra['private_key'] ??
                  edit?.extra['psk'] ??
                  edit?.extra['secret'] ??
                  edit?.extra['static_key'] ??
                  edit?.extra['auth_key'] ??
                  '')
              .toString(),
    );
    final method = TextEditingController(
      text: (edit?.method.isNotEmpty ?? false) ? edit!.method : '2022-blake3-aes-128-gcm',
    );
    final vmessSecurity = TextEditingController(
      text: (edit?.extra['vmess_security'] ?? 'auto').toString(),
    );
    final flow = TextEditingController(text: edit?.flow ?? '');
    final sni = TextEditingController(
      text: (existingTls['server_name'] as String?) ?? edit?.sni ?? '',
    );
    final pbk = TextEditingController(
      text: (existingReality['public_key'] as String?) ??
          (edit?.extra['peer_public_key'] as String?) ??
          edit?.publicKey ??
          '',
    );
    final sid = TextEditingController(
      text: (existingReality['short_id'] as String?) ?? edit?.shortId ?? '',
    );
    final fp = TextEditingController(
      text: (existingUtls['fingerprint'] as String?) ??
          (edit?.extra['fp'] as String?) ??
          'chrome',
    );
    final path = TextEditingController(
      text: (existingTransport['path'] as String?) ??
          (existingTransport['service_name'] as String?) ??
          '',
    );
    final hostHeader = TextEditingController(
      text: (existingTransport['host'] is List &&
              (existingTransport['host'] as List).isNotEmpty)
          ? '${(existingTransport['host'] as List).first}'
          : ((existingTransport['host'] as String?) ?? ''),
    );
    final xhttpMode = TextEditingController(
      text: (existingTransport['mode'] as String?) ?? 'auto',
    );
    final hy2ObfsPw = TextEditingController(
      text: (existingObfs['password'] ?? edit?.extra['obfs-password'] ?? '').toString(),
    );
    final hy2Mport = TextEditingController(
      text: edit?.extra['server_ports'] is List
          ? (edit!.extra['server_ports'] as List).join(',')
          : '',
    );
    final tuicCc = TextEditingController(
      text: (edit?.extra['congestion_control'] ?? 'bbr').toString(),
    );
    final wgLocalIp = TextEditingController(
      text: edit?.extra['local_address'] is List &&
              (edit!.extra['local_address'] as List).isNotEmpty
          ? (edit.extra['local_address'] as List).join(',')
          : (edit?.extra['address'] is List &&
                  (edit!.extra['address'] as List).isNotEmpty
              ? (edit.extra['address'] as List).join(',')
              : (type == 'openvpn-client' ? '10.8.0.2/24' : '10.0.0.2/32')),
    );
    final wgMtu = TextEditingController(
      text: (edit?.extra['mtu'] ?? (type == 'openvpn-client' ? '1500' : '1420')).toString(),
    );
    final wgKeepalive = TextEditingController(
      text: (edit?.extra['persistent_keepalive_interval'] ?? '').toString(),
    );
    final rawEditReserved = normalizeWgReserved(edit?.extra['reserved']);
    final wgReserved = TextEditingController(
      text: rawEditReserved != null
          ? rawEditReserved.join(',')
          : (edit?.extra['reserved'] ?? '').toString(),
    );
    final awgJc = TextEditingController(text: (edit?.extra['jc'] ?? '').toString());
    final awgItime = TextEditingController(text: (edit?.extra['itime'] ?? '').toString());
    final awgJmin = TextEditingController(text: (edit?.extra['jmin'] ?? '').toString());
    final awgJmax = TextEditingController(text: (edit?.extra['jmax'] ?? '').toString());
    final awgS1 = TextEditingController(text: (edit?.extra['s1'] ?? '').toString());
    final awgS2 = TextEditingController(text: (edit?.extra['s2'] ?? '').toString());
    final awgS3 = TextEditingController(text: (edit?.extra['s3'] ?? '').toString());
    final awgS4 = TextEditingController(text: (edit?.extra['s4'] ?? '').toString());
    final awgH1 = TextEditingController(text: (edit?.extra['h1'] ?? '').toString());
    final awgH2 = TextEditingController(text: (edit?.extra['h2'] ?? '').toString());
    final awgH3 = TextEditingController(text: (edit?.extra['h3'] ?? '').toString());
    final awgH4 = TextEditingController(text: (edit?.extra['h4'] ?? '').toString());
    final awgI1 = TextEditingController(text: (edit?.extra['i1'] ?? '').toString());
    final awgI2 = TextEditingController(text: (edit?.extra['i2'] ?? '').toString());
    final awgI3 = TextEditingController(text: (edit?.extra['i3'] ?? '').toString());
    final awgI4 = TextEditingController(text: (edit?.extra['i4'] ?? '').toString());
    final awgI5 = TextEditingController(text: (edit?.extra['i5'] ?? '').toString());
    final awgHpk = TextEditingController(
      text: (edit?.extra['header_protection_key'] ?? '').toString(),
    );
    final awgCpa = TextEditingController(
      text: (edit?.extra['content_padding_addition'] ?? '').toString(),
    );
    final awgId = TextEditingController(text: (edit?.extra['id'] ?? '').toString());
    final awgIp = TextEditingController(text: (edit?.extra['ip'] ?? '').toString());
    final awgIb = TextEditingController(text: (edit?.extra['ib'] ?? '').toString());
    var awgRandomTrailers = edit?.extra['random_trailers'] == true;
    var awgDisableCookies = edit?.extra['disable_cookies'] == true;

    // WDTT / CSQTT / qWDTT
    final rawWdttMode = (edit?.extra['mode'] ?? '').toString().trim().toLowerCase();
    var wdttMode = const {'wg', 'raw', 'csqtt', 'csqtt_v1'}.contains(rawWdttMode)
        ? rawWdttMode
        : 'csqtt';
    final rawWdttObfs = (edit?.extra['obfs'] ?? 'audio').toString().trim().toLowerCase();
    var wdttObfs = const {'audio', 'video', 'unified'}.contains(rawWdttObfs)
        ? rawWdttObfs
        : 'audio';
    final rawWdttSrtp = (edit?.extra['srtp_mode'] ?? 'auto').toString().trim().toLowerCase();
    var wdttSrtpMode = const {'auto', 'dtls', 'wrap', 'dtls-srtp', 'wrap-srtp'}
            .contains(rawWdttSrtp)
        ? rawWdttSrtp
        : 'auto';
    final rawWdttTurn = (edit?.extra['turn_transport'] ?? 'auto').toString().trim().toLowerCase();
    var wdttTurnTransport = const {'auto', 'tcp', 'udp', 'tcp_tls', 'tls'}
            .contains(rawWdttTurn)
        ? (rawWdttTurn == 'tls' ? 'tcp_tls' : rawWdttTurn)
        : 'auto';
    final rawWdttVkAuth = (edit?.extra['vk_auth_mode'] ?? '').toString().trim().toLowerCase();
    var wdttVkAuthMode = const {'', 'auto', 'vkcalls', 'legacy', 'cookie', 'oneme', 'yandex'}
            .contains(rawWdttVkAuth)
        ? (rawWdttVkAuth == 'auto' ? '' : rawWdttVkAuth)
        : '';
    final wdttHashes = TextEditingController(
      text: edit?.extra['hashes'] is List
          ? (edit!.extra['hashes'] as List).join(', ')
          : (edit?.extra['hashes'] ?? '').toString(),
    );
    final wdttWorkers = TextEditingController(text: (edit?.extra['workers'] ?? '').toString());
    final wdttMtu = TextEditingController(text: (edit?.extra['mtu'] ?? '').toString());
    final wdttRawPort = TextEditingController(text: (edit?.extra['raw_port'] ?? '').toString());
    final wdttVkToken = TextEditingController(text: (edit?.extra['vk_token'] ?? '').toString());
    final wdttDeviceId = TextEditingController(text: (edit?.extra['device_id'] ?? '').toString());

    // OpenConnect
    final rawOcFlavor = (edit?.extra['flavor'] ?? 'anyconnect').toString().trim().toLowerCase();
    final normalizedOcFlavor = rawOcFlavor == 'gp' ? 'globalprotect' : rawOcFlavor;
    var ocFlavor = const {'anyconnect', 'globalprotect', 'nc', 'f5', 'fortinet', 'pulse'}
            .contains(normalizedOcFlavor)
        ? normalizedOcFlavor
        : 'anyconnect';
    final ocCookie = TextEditingController(text: (edit?.extra['cookie'] ?? '').toString());
    final ocUrlPath = TextEditingController(text: (edit?.extra['urlpath'] ?? '').toString());
    var ocIp = edit?.extra['ip'] == true;
    var ocDtls = edit?.extra['dtls'] == true;
    var ocEsp = edit?.extra['esp'] == true;

    // Mieru
    var mieruTransport = (edit?.extra['mieru_transport'] ?? 'TCP').toString().toUpperCase() == 'UDP'
        ? 'UDP'
        : 'TCP';
    final mieruPorts = TextEditingController(
      text: edit?.extra['server_ports'] is List
          ? (edit!.extra['server_ports'] as List).join(',')
          : '',
    );
    final mieruMultiplexing = TextEditingController(
      text: (edit?.extra['multiplexing'] ?? '').toString(),
    );
    final mieruMtu = TextEditingController(text: (edit?.extra['mtu'] ?? '').toString());

    // Tewfai
    final rawTewfaiTr = edit?.extra['tewfai_transport'];
    final tewfaiTransport = TextEditingController(
      text: rawTewfaiTr is List
          ? rawTewfaiTr.join(',')
          : (rawTewfaiTr ?? (edit?.transport ?? 'tcp')).toString(),
    );
    final tewfaiInnerCipher = TextEditingController(
      text: (edit?.extra['inner_cipher'] ?? '').toString(),
    );
    final tewfaiMorphProfile = TextEditingController(
      text: (edit?.extra['morph_profile'] ?? '').toString(),
    );
    var tewfaiPqc = edit?.extra['pqc'] == true;
    var tewfaiFec = edit?.extra['fec'] == true;
    var tewfaiDesync = edit?.extra['desync'] == true;

    // Snell / ShadowTLS / Naive
    final protoVersion = TextEditingController(
      text: (edit?.extra['version'] ?? (type == 'snell' ? '5' : '3')).toString(),
    );
    var naiveQuic = edit?.extra['quic'] == true || edit?.transport == 'quic';

    // OpenVPN static_key
    var ovpnNetwork = (edit?.extra['network'] ?? 'udp').toString().toLowerCase().contains('tcp')
        ? 'tcp'
        : 'udp';
    final ovpnCipher = TextEditingController(
      text: (edit?.extra['cipher'] ?? 'AES-256-CBC').toString(),
    );
    final ovpnAuth = TextEditingController(
      text: (edit?.extra['auth'] ?? 'SHA256').toString(),
    );
    var ovpnKeyDir = (edit?.extra['key_direction'] ?? '').toString().toLowerCase();
    if (!const {'', 'client', 'server'}.contains(ovpnKeyDir)) ovpnKeyDir = '';

    // Tailscale
    final tsControlUrl = TextEditingController(
      text: (edit?.extra['control_url'] ?? 'https://controlplane.tailscale.com').toString(),
    );
    final tsHostname = TextEditingController(text: (edit?.extra['hostname'] ?? '').toString());
    final tsExitNode = TextEditingController(text: (edit?.extra['exit_node'] ?? '').toString());
    final tsListenPort = TextEditingController(
      text: (edit?.extra['listen_port'] ?? '41641').toString(),
    );
    var tsAcceptRoutes = edit?.extra['accept_routes'] == true;
    var tsAdvertiseExitNode = edit?.extra['advertise_exit_node'] == true;
    var tsEphemeral = edit?.extra['ephemeral'] == true;

    // Sudoku
    final sudokuTableType = TextEditingController(
      text: (edit?.extra['table_type'] ?? 'prefer_ascii').toString(),
    );

    // FPTN
    final rawFptnObf = (edit?.extra['obfuscation'] ?? edit?.extra['bypass_method'] ?? '')
        .toString()
        .trim();
    var fptnObfuscation = Profile.fptnObfuscationOptions.any((o) => o.$1 == rawFptnObf)
        ? rawFptnObf
        : (rawFptnObf.isEmpty ? '' : 'tls');
    final fptnSniCtrl = TextEditingController(
      text: (edit?.extra['sni'] ?? edit?.sni ?? '').toString(),
    );
    final fptnMd5Ctrl = TextEditingController(
      text: (edit?.extra['md5_fingerprint'] ?? '').toString(),
    );
    final fptnMtuCtrl = TextEditingController(
      text: (edit?.extra['mtu'] ?? '').toString(),
    );
    var fptnNetwork = () {
      final raw = edit?.extra['network_list'];
      if (raw is String) {
        final v = raw.trim().toLowerCase();
        if (v == 'tcp' || v == 'udp') return v;
      } else if (raw is List) {
        final set = raw.map((e) => e.toString().trim().toLowerCase()).toSet();
        if (set.contains('tcp') && !set.contains('udp')) return 'tcp';
        if (set.contains('udp') && !set.contains('tcp')) return 'udp';
      }
      return '';
    }();

    await showDialog<void>(
      context: context,
      builder: (dialogContext) {
        return StatefulBuilder(
          builder: (context, setState) {
            final hasStreamTransport = const {'vless', 'vmess', 'trojan'}.contains(type);
            final hasTlsConfig = !const {
              'wireguard',
              'openvpn-client',
              'tailscale',
              'fptn',
              'wdtt',
              'shadowsocks',
              'socks',
              'ssh',
              'snell',
              'mtproto',
              'mieru',
              'sudoku',
            }.contains(type);
            final needsUsername = const {
              'naive',
              'socks',
              'http',
              'ssh',
              'fptn',
              'mieru',
              'trusttunnel',
              'openconnect',
            }.contains(type);

            return AlertDialog(
              title: Text(edit != null ? 'Редактировать сервер' : 'Новый сервер'),
              content: SizedBox(
                width: 440,
                child: SingleChildScrollView(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      DropdownButtonFormField<String>(
                        isExpanded: true,
                        initialValue: type,
                        decoration: const InputDecoration(labelText: 'Протокол'),
                        items: const [
                          DropdownMenuItem(value: 'vless', child: Text('VLESS (XTLS / Reality / XHTTP)')),
                          DropdownMenuItem(value: 'tewfai', child: Text('TewFai (QUIC + TCP / PQC)')),
                          DropdownMenuItem(value: 'wdtt', child: Text('WDTT / CSQTT / qWDTT (DTLS / SRTP / TURN)')),
                          DropdownMenuItem(value: 'vmess', child: Text('VMess (V2Ray / Xray)')),
                          DropdownMenuItem(value: 'trojan', child: Text('Trojan')),
                          DropdownMenuItem(value: 'shadowsocks', child: Text('Shadowsocks / SS-2022')),
                          DropdownMenuItem(value: 'hysteria2', child: Text('Hysteria 2 (QUIC)')),
                          DropdownMenuItem(value: 'hysteria', child: Text('Hysteria v1')),
                          DropdownMenuItem(value: 'tuic', child: Text('TUIC v5 (QUIC)')),
                          DropdownMenuItem(value: 'wireguard', child: Text('WireGuard / AmneziaWG')),
                          DropdownMenuItem(value: 'anytls', child: Text('AnyTLS')),
                          DropdownMenuItem(value: 'naive', child: Text('NaiveProxy (HTTPS / QUIC)')),
                          DropdownMenuItem(value: 'snell', child: Text('Snell v4/v5')),
                          DropdownMenuItem(value: 'shadowtls', child: Text('ShadowTLS v3')),
                          DropdownMenuItem(value: 'fptn', child: Text('FPTN')),
                          DropdownMenuItem(value: 'masque', child: Text('Cloudflare MASQUE (HTTP/3)')),
                          DropdownMenuItem(value: 'mieru', child: Text('Mieru')),
                          DropdownMenuItem(value: 'trusttunnel', child: Text('TrustTunnel')),
                          DropdownMenuItem(value: 'openconnect', child: Text('OpenConnect (AnyConnect / GP / Pulse)')),
                          DropdownMenuItem(value: 'openvpn-client', child: Text('OpenVPN (Static Key)')),
                          DropdownMenuItem(value: 'tailscale', child: Text('Tailscale (Userspace Mesh)')),
                          DropdownMenuItem(value: 'mtproto', child: Text('Telegram MTProto')),
                          DropdownMenuItem(value: 'ssh', child: Text('SSH Tunnel')),
                          DropdownMenuItem(value: 'socks', child: Text('SOCKS4 / SOCKS5')),
                          DropdownMenuItem(value: 'http', child: Text('HTTP / HTTPS Proxy')),
                          DropdownMenuItem(value: 'sudoku', child: Text('Sudoku (совместимость)')),
                        ],
                        onChanged: (value) => setState(() {
                          type = value ?? type;
                          if (const {
                                'hysteria2',
                                'hysteria',
                                'tuic',
                                'anytls',
                                'naive',
                                'shadowtls',
                                'tewfai',
                                'masque',
                                'trusttunnel',
                                'openconnect',
                                'fptn',
                              }.contains(type) &&
                              security == 'none') {
                            security = 'tls';
                          }
                          if (type == 'openvpn-client' && address.text.isEmpty && wgLocalIp.text == '10.0.0.2/32') {
                            wgLocalIp.text = '10.8.0.2/24';
                            wgMtu.text = '1500';
                          }
                        }),
                      ),
                      const SizedBox(height: Space.sm),
                      TextField(
                        controller: name,
                        decoration: const InputDecoration(labelText: 'Название'),
                      ),
                      const SizedBox(height: Space.sm),
                      TextField(
                        controller: address,
                        decoration: InputDecoration(
                          labelText: edit == null
                              ? 'Адрес:порт или ссылка подписки / узла'
                              : 'Адрес и порт',
                          hintText: switch (type) {
                            'wireguard' => 'engage.cloudflareclient.com:2408',
                            'wdtt' => 'example.com:46000 или csqtt://... / qwdtt://...',
                            'openvpn-client' => 'vpn.example.com:1194',
                            'tailscale' => 'controlplane.tailscale.com:443',
                            _ => 'https://... или example.com:443',
                          },
                        ),
                      ),
                      const SizedBox(height: Space.sm),
                      if (type == 'vless' ||
                          type == 'vmess' ||
                          type == 'tuic' ||
                          type == 'tewfai' ||
                          type == 'sudoku') ...[
                        TextField(
                          controller: uuid,
                          decoration: InputDecoration(
                            labelText: type == 'sudoku' ? 'Ключ / UUID Sudoku' : 'UUID',
                          ),
                        ),
                        const SizedBox(height: Space.sm),
                      ],
                      if (needsUsername) ...[
                        TextField(
                          controller: username,
                          decoration: const InputDecoration(labelText: 'Имя пользователя (Username)'),
                        ),
                        const SizedBox(height: Space.sm),
                      ],
                      if (type != 'vless' && type != 'vmess') ...[
                        TextField(
                          controller: password,
                          maxLines: type == 'openvpn-client' ? 3 : 1,
                          decoration: InputDecoration(
                            labelText: switch (type) {
                              'wireguard' || 'masque' => 'Приватный ключ клиента (Private Key)',
                              'openvpn-client' => 'Статический ключ (OpenVPN Static Key)',
                              'tailscale' => 'Auth Key (tskey-auth-...)',
                              'wdtt' => 'Пароль WDTT / CSQTT',
                              'snell' => 'Ключ PSK',
                              'mtproto' => 'Секрет MTProto (hex / dd...)',
                              _ => 'Пароль / ключ',
                            },
                          ),
                        ),
                        const SizedBox(height: Space.sm),
                      ],
                       if (type == 'wireguard' || type == 'masque') ...[
                        if (type == 'wireguard') ...[
                          SizedBox(
                            width: double.infinity,
                            child: OutlinedButton.icon(
                              onPressed: () async {
                                final picked = await CoreBridge.instance.pickConfigFile();
                                if (picked == null) return;
                                final fileName = (picked['name'] ?? '')
                                    .replaceAll(RegExp(r'\.(conf|txt)$', caseSensitive: false), '')
                                    .trim();
                                final content = picked['content'] ?? '';
                                final parsedList = LinkParser().parseWireGuardConfAll(
                                  content,
                                  nameOverride: fileName.isNotEmpty ? fileName : null,
                                );
                                if (parsedList.isEmpty) return;
                                final p = parsedList.first;
                                setState(() {
                                  if (name.text.trim().isEmpty || fileName.isNotEmpty) {
                                    name.text = p.name;
                                  }
                                  address.text = '${p.server}:${p.port}';
                                  password.text = (p.extra['private_key'] ?? p.password).toString();
                                  pbk.text = (p.extra['peer_public_key'] ?? p.publicKey).toString();
                                  if (p.extra['local_address'] is List &&
                                      (p.extra['local_address'] as List).isNotEmpty) {
                                    wgLocalIp.text = (p.extra['local_address'] as List).join(',');
                                  }
                                  wgMtu.text = (p.extra['mtu'] ?? '1280').toString();
                                  wgKeepalive.text =
                                      (p.extra['persistent_keepalive_interval'] ?? '').toString();
                                  final loadedRes = normalizeWgReserved(p.extra['reserved']);
                                  wgReserved.text = loadedRes != null
                                      ? loadedRes.join(',')
                                      : (p.extra['reserved'] ?? '').toString();
                                  awgJc.text = (p.extra['jc'] ?? '').toString();
                                  awgItime.text = (p.extra['itime'] ?? '').toString();
                                  awgJmin.text = (p.extra['jmin'] ?? '').toString();
                                  awgJmax.text = (p.extra['jmax'] ?? '').toString();
                                  awgS1.text = (p.extra['s1'] ?? '').toString();
                                  awgS2.text = (p.extra['s2'] ?? '').toString();
                                  awgS3.text = (p.extra['s3'] ?? '').toString();
                                  awgS4.text = (p.extra['s4'] ?? '').toString();
                                  awgH1.text = (p.extra['h1'] ?? '').toString();
                                  awgH2.text = (p.extra['h2'] ?? '').toString();
                                  awgH3.text = (p.extra['h3'] ?? '').toString();
                                  awgH4.text = (p.extra['h4'] ?? '').toString();
                                  awgI1.text = (p.extra['i1'] ?? '').toString();
                                  awgI2.text = (p.extra['i2'] ?? '').toString();
                                  awgI3.text = (p.extra['i3'] ?? '').toString();
                                  awgI4.text = (p.extra['i4'] ?? '').toString();
                                  awgI5.text = (p.extra['i5'] ?? '').toString();
                                  awgHpk.text =
                                      (p.extra['header_protection_key'] ?? '').toString();
                                  awgCpa.text =
                                      (p.extra['content_padding_addition'] ?? '').toString();
                                  awgId.text = (p.extra['id'] ?? '').toString();
                                  awgIp.text = (p.extra['ip'] ?? '').toString();
                                  awgIb.text = (p.extra['ib'] ?? '').toString();
                                  awgRandomTrailers = p.extra['random_trailers'] == true;
                                  awgDisableCookies = p.extra['disable_cookies'] == true;
                                });
                              },
                              icon: const Icon(Icons.folder_open_rounded, size: 17),
                              label: const Text(
                                'Загрузить из .conf файла (AmneziaWG 1.5 / 2.0 / 3.0 / 3.1)',
                                style: TextStyle(fontSize: 12),
                              ),
                            ),
                          ),
                          const SizedBox(height: Space.sm),
                        ],
                        TextField(
                          controller: pbk,
                          decoration: const InputDecoration(
                            labelText: 'Публичный ключ сервера (Peer Public Key)',
                          ),
                        ),
                        const SizedBox(height: Space.sm),
                        Row(
                          children: [
                            Expanded(
                              flex: 2,
                              child: TextField(
                                controller: wgLocalIp,
                                decoration: const InputDecoration(
                                  labelText: 'Локальный IP (CIDR)',
                                  hintText: '10.0.0.2/32',
                                ),
                              ),
                            ),
                            const SizedBox(width: Space.sm),
                            Expanded(
                              child: TextField(
                                controller: wgMtu,
                                keyboardType: TextInputType.number,
                                decoration: const InputDecoration(labelText: 'MTU'),
                              ),
                            ),
                            if (type == 'wireguard') ...[
                              const SizedBox(width: Space.sm),
                              Expanded(
                                child: TextField(
                                  controller: wgKeepalive,
                                  decoration: const InputDecoration(
                                    labelText: 'Keepalive',
                                    hintText: '25 / 15-30',
                                  ),
                                ),
                              ),
                            ],
                          ],
                        ),
                        if (type == 'wireguard') ...[
                          const SizedBox(height: Space.sm),
                          Row(
                            children: [
                              Expanded(
                                flex: 2,
                                child: TextField(
                                  controller: wgReserved,
                                  decoration: const InputDecoration(
                                    labelText: 'Reserved (WARP, 3 байта или Base64)',
                                    hintText: 'например 12,34,56 или WgID',
                                  ),
                                ),
                              ),
                              const SizedBox(width: Space.sm),
                              Expanded(
                                child: TextField(
                                  controller: awgItime,
                                  keyboardType: TextInputType.number,
                                  decoration: const InputDecoration(
                                    labelText: 'Itime',
                                    hintText: 'секунды',
                                  ),
                                ),
                              ),
                            ],
                          ),
                          const SizedBox(height: Space.sm),
                          ExpansionTile(
                            tilePadding: EdgeInsets.zero,
                            title: const Text(
                              'Параметры AmneziaWG 1.5 / 2.0 / 3.0 / 3.1',
                              style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
                            ),
                            children: [
                              Row(
                                children: [
                                  Expanded(
                                    child: TextField(
                                      controller: awgJc,
                                      keyboardType: TextInputType.number,
                                      decoration: const InputDecoration(labelText: 'Jc'),
                                    ),
                                  ),
                                  const SizedBox(width: Space.sm),
                                  Expanded(
                                    child: TextField(
                                      controller: awgJmin,
                                      keyboardType: TextInputType.number,
                                      decoration: const InputDecoration(labelText: 'Jmin'),
                                    ),
                                  ),
                                  const SizedBox(width: Space.sm),
                                  Expanded(
                                    child: TextField(
                                      controller: awgJmax,
                                      keyboardType: TextInputType.number,
                                      decoration: const InputDecoration(labelText: 'Jmax'),
                                    ),
                                  ),
                                ],
                              ),
                              const SizedBox(height: Space.sm),
                              Row(
                                children: [
                                  Expanded(
                                    child: TextField(
                                      controller: awgS1,
                                      keyboardType: TextInputType.number,
                                      decoration: const InputDecoration(labelText: 'S1'),
                                    ),
                                  ),
                                  const SizedBox(width: Space.sm),
                                  Expanded(
                                    child: TextField(
                                      controller: awgS2,
                                      keyboardType: TextInputType.number,
                                      decoration: const InputDecoration(labelText: 'S2'),
                                    ),
                                  ),
                                  const SizedBox(width: Space.sm),
                                  Expanded(
                                    child: TextField(
                                      controller: awgS3,
                                      keyboardType: TextInputType.number,
                                      decoration: const InputDecoration(labelText: 'S3 (v2.0+)'),
                                    ),
                                  ),
                                  const SizedBox(width: Space.sm),
                                  Expanded(
                                    child: TextField(
                                      controller: awgS4,
                                      keyboardType: TextInputType.number,
                                      decoration: const InputDecoration(labelText: 'S4 (v2.0+)'),
                                    ),
                                  ),
                                ],
                              ),
                              const SizedBox(height: Space.sm),
                              Row(
                                children: [
                                  Expanded(
                                    child: TextField(
                                      controller: awgH1,
                                      decoration: const InputDecoration(
                                        labelText: 'H1',
                                        hintText: 'число / min-max',
                                      ),
                                    ),
                                  ),
                                  const SizedBox(width: Space.sm),
                                  Expanded(
                                    child: TextField(
                                      controller: awgH2,
                                      decoration: const InputDecoration(
                                        labelText: 'H2',
                                        hintText: 'число / min-max',
                                      ),
                                    ),
                                  ),
                                  const SizedBox(width: Space.sm),
                                  Expanded(
                                    child: TextField(
                                      controller: awgH3,
                                      decoration: const InputDecoration(
                                        labelText: 'H3',
                                        hintText: 'число / min-max',
                                      ),
                                    ),
                                  ),
                                  const SizedBox(width: Space.sm),
                                  Expanded(
                                    child: TextField(
                                      controller: awgH4,
                                      decoration: const InputDecoration(
                                        labelText: 'H4',
                                        hintText: 'число / min-max',
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                              const SizedBox(height: Space.sm),
                              TextField(
                                controller: awgI1,
                                style: const TextStyle(fontSize: 12, fontFamily: 'monospace'),
                                decoration: const InputDecoration(
                                  labelText: 'I1 (CPS Signature Packet 1 — AWG 2.0)',
                                  hintText: '<b 0x...><r 16><t><c>',
                                ),
                              ),
                              const SizedBox(height: Space.xs),
                              Row(
                                children: [
                                  Expanded(
                                    child: TextField(
                                      controller: awgI2,
                                      style: const TextStyle(fontSize: 12, fontFamily: 'monospace'),
                                      decoration: const InputDecoration(labelText: 'I2'),
                                    ),
                                  ),
                                  const SizedBox(width: Space.sm),
                                  Expanded(
                                    child: TextField(
                                      controller: awgI3,
                                      style: const TextStyle(fontSize: 12, fontFamily: 'monospace'),
                                      decoration: const InputDecoration(labelText: 'I3'),
                                    ),
                                  ),
                                ],
                              ),
                              const SizedBox(height: Space.xs),
                              Row(
                                children: [
                                  Expanded(
                                    child: TextField(
                                      controller: awgI4,
                                      style: const TextStyle(fontSize: 12, fontFamily: 'monospace'),
                                      decoration: const InputDecoration(labelText: 'I4'),
                                    ),
                                  ),
                                  const SizedBox(width: Space.sm),
                                  Expanded(
                                    child: TextField(
                                      controller: awgI5,
                                      style: const TextStyle(fontSize: 12, fontFamily: 'monospace'),
                                      decoration: const InputDecoration(labelText: 'I5'),
                                    ),
                                  ),
                                ],
                              ),
                              const SizedBox(height: Space.sm),
                              Row(
                                children: [
                                  Expanded(
                                    flex: 2,
                                    child: TextField(
                                      controller: awgHpk,
                                      style: const TextStyle(fontSize: 12, fontFamily: 'monospace'),
                                      decoration: const InputDecoration(
                                        labelText: 'HeaderProtectionKey (AWG 3.0)',
                                        hintText: 'base64 (32 байта)',
                                      ),
                                    ),
                                  ),
                                  const SizedBox(width: Space.sm),
                                  Expanded(
                                    child: TextField(
                                      controller: awgCpa,
                                      keyboardType: TextInputType.number,
                                      decoration: const InputDecoration(
                                        labelText: 'Padding (AWG 3.0)',
                                        hintText: '0..1024',
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                              const SizedBox(height: Space.sm),
                              Row(
                                children: [
                                  Expanded(
                                    child: TextField(
                                      controller: awgIp,
                                      decoration: const InputDecoration(
                                        labelText: 'IP (AWG 3.0)',
                                        hintText: 'dns / stun / sip',
                                      ),
                                    ),
                                  ),
                                  const SizedBox(width: Space.sm),
                                  Expanded(
                                    child: TextField(
                                      controller: awgId,
                                      decoration: const InputDecoration(
                                        labelText: 'ID (DNS ID)',
                                        hintText: 'число / 0x...',
                                      ),
                                    ),
                                  ),
                                  const SizedBox(width: Space.sm),
                                  Expanded(
                                    flex: 2,
                                    child: TextField(
                                      controller: awgIb,
                                      style: const TextStyle(fontSize: 12, fontFamily: 'monospace'),
                                      decoration: const InputDecoration(
                                        labelText: 'IB (Payload)',
                                        hintText: 'base64 / hex',
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                              const SizedBox(height: Space.xs),
                              SwitchListTile(
                                contentPadding: EdgeInsets.zero,
                                dense: true,
                                title: const Text(
                                  'RandomTrailers (AWG 3.1)',
                                  style: TextStyle(fontSize: 12.5),
                                ),
                                subtitle: const Text(
                                  'Случайный хвост данных в пакетах рукопожатия',
                                  style: TextStyle(fontSize: 11),
                                ),
                                value: awgRandomTrailers,
                                onChanged: (v) => setState(() => awgRandomTrailers = v),
                              ),
                              SwitchListTile(
                                contentPadding: EdgeInsets.zero,
                                dense: true,
                                title: const Text(
                                  'DisableCookies (AWG 3.1)',
                                  style: TextStyle(fontSize: 12.5),
                                ),
                                subtitle: const Text(
                                  'Отключить обработку Cookie Reply',
                                  style: TextStyle(fontSize: 11),
                                ),
                                value: awgDisableCookies,
                                onChanged: (v) => setState(() => awgDisableCookies = v),
                              ),
                            ],
                          ),
                        ],
                      ],
                      if (type == 'shadowsocks') ...[
                        TextField(
                          controller: method,
                          decoration: const InputDecoration(
                            labelText: 'Метод шифрования',
                            hintText: '2022-blake3-aes-128-gcm / chacha20-ietf-poly1305 / aes-256-gcm',
                          ),
                        ),
                        const SizedBox(height: Space.sm),
                      ],
                      if (type == 'vmess') ...[
                        TextField(
                          controller: vmessSecurity,
                          decoration: const InputDecoration(
                            labelText: 'Шифрование VMess (auto / aes-128-gcm / chacha20-poly1305 / zero)',
                          ),
                        ),
                        const SizedBox(height: Space.sm),
                      ],
                      if (type == 'vless') ...[
                        TextField(
                          controller: flow,
                          decoration: const InputDecoration(
                            labelText: 'Flow (например xtls-rprx-vision)',
                          ),
                        ),
                        const SizedBox(height: Space.sm),
                      ],
                      if (type == 'hysteria2') ...[
                        TextField(
                          controller: hy2ObfsPw,
                          decoration: const InputDecoration(
                            labelText: 'Пароль обфускации Salamander (опционально)',
                          ),
                        ),
                        const SizedBox(height: Space.sm),
                        TextField(
                          controller: hy2Mport,
                          decoration: const InputDecoration(
                            labelText: 'Port Hopping (например 20000:30000)',
                          ),
                        ),
                        const SizedBox(height: Space.sm),
                      ],
                      if (type == 'tuic') ...[
                        TextField(
                          controller: tuicCc,
                          decoration: const InputDecoration(
                            labelText: 'Congestion Control (bbr / cubic / new_reno)',
                          ),
                        ),
                        const SizedBox(height: Space.sm),
                      ],
                      if (type == 'wdtt') ...[
                        DropdownButtonFormField<String>(
                          isExpanded: true,
                          initialValue: wdttMode,
                          decoration: const InputDecoration(labelText: 'Режим WDTT / CSQTT'),
                          items: const [
                            DropdownMenuItem(value: 'csqtt', child: Text('CSQTT v2 (TURN / SRTP / QUIC)')),
                            DropdownMenuItem(value: 'wg', child: Text('WDTT WG (WireGuard over DTLS/SRTP)')),
                            DropdownMenuItem(value: 'raw', child: Text('WDTT Raw (UDP без обёртки)')),
                            DropdownMenuItem(value: 'csqtt_v1', child: Text('CSQTT v1 (совместимость)')),
                          ],
                          onChanged: (v) => setState(() => wdttMode = v ?? wdttMode),
                        ),
                        const SizedBox(height: Space.sm),
                        TextField(
                          controller: wdttHashes,
                          maxLines: 2,
                          decoration: const InputDecoration(
                            labelText: 'Хэши / ссылки звонков (через запятую)',
                            hintText: 'hash1, hash2 или https://.../call/join/...',
                          ),
                        ),
                        const SizedBox(height: Space.sm),
                        Row(
                          children: [
                            Expanded(
                              child: DropdownButtonFormField<String>(
                                isExpanded: true,
                                initialValue: wdttObfs,
                                decoration: const InputDecoration(labelText: 'Обфускация'),
                                items: const [
                                  DropdownMenuItem(value: 'audio', child: Text('audio')),
                                  DropdownMenuItem(value: 'video', child: Text('video')),
                                  DropdownMenuItem(value: 'unified', child: Text('unified')),
                                ],
                                onChanged: (v) => setState(() => wdttObfs = v ?? wdttObfs),
                              ),
                            ),
                            const SizedBox(width: Space.sm),
                            Expanded(
                              child: DropdownButtonFormField<String>(
                                isExpanded: true,
                                initialValue: wdttSrtpMode,
                                decoration: const InputDecoration(labelText: 'SRTP'),
                                items: const [
                                  DropdownMenuItem(value: 'auto', child: Text('auto')),
                                  DropdownMenuItem(value: 'dtls', child: Text('dtls')),
                                  DropdownMenuItem(value: 'wrap', child: Text('wrap')),
                                  DropdownMenuItem(value: 'dtls-srtp', child: Text('dtls-srtp')),
                                  DropdownMenuItem(value: 'wrap-srtp', child: Text('wrap-srtp')),
                                ],
                                onChanged: (v) =>
                                    setState(() => wdttSrtpMode = v ?? wdttSrtpMode),
                              ),
                            ),
                            const SizedBox(width: Space.sm),
                            Expanded(
                              child: DropdownButtonFormField<String>(
                                isExpanded: true,
                                initialValue: wdttTurnTransport,
                                decoration: const InputDecoration(labelText: 'TURN'),
                                items: const [
                                  DropdownMenuItem(value: 'auto', child: Text('auto')),
                                  DropdownMenuItem(value: 'tcp', child: Text('tcp')),
                                  DropdownMenuItem(value: 'udp', child: Text('udp')),
                                  DropdownMenuItem(value: 'tcp_tls', child: Text('tcp_tls')),
                                ],
                                onChanged: (v) => setState(
                                    () => wdttTurnTransport = v ?? wdttTurnTransport),
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: Space.sm),
                        Row(
                          children: [
                            Expanded(
                              child: TextField(
                                controller: wdttWorkers,
                                keyboardType: TextInputType.number,
                                decoration: const InputDecoration(
                                  labelText: 'Потоки (1–126)',
                                  hintText: '4',
                                ),
                              ),
                            ),
                            const SizedBox(width: Space.sm),
                            Expanded(
                              child: TextField(
                                controller: wdttMtu,
                                keyboardType: TextInputType.number,
                                decoration: const InputDecoration(
                                  labelText: 'MTU (576–1500)',
                                  hintText: '1280',
                                ),
                              ),
                            ),
                            if (wdttMode == 'raw') ...[
                              const SizedBox(width: Space.sm),
                              Expanded(
                                child: TextField(
                                  controller: wdttRawPort,
                                  keyboardType: TextInputType.number,
                                  decoration: const InputDecoration(labelText: 'Raw порт'),
                                ),
                              ),
                            ],
                          ],
                        ),
                        const SizedBox(height: Space.sm),
                        ExpansionTile(
                          tilePadding: EdgeInsets.zero,
                          title: const Text(
                            'Дополнительные параметры WDTT / CSQTT',
                            style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
                          ),
                          children: [
                            DropdownButtonFormField<String>(
                              isExpanded: true,
                              initialValue: wdttVkAuthMode,
                              decoration: const InputDecoration(
                                labelText: 'Режим авторизации звонков (vk_auth_mode)',
                              ),
                              items: const [
                                DropdownMenuItem(value: '', child: Text('Авто (по умолчанию)')),
                                DropdownMenuItem(value: 'vkcalls', child: Text('VK Calls')),
                                DropdownMenuItem(value: 'legacy', child: Text('Legacy')),
                                DropdownMenuItem(value: 'cookie', child: Text('Cookie')),
                                DropdownMenuItem(value: 'oneme', child: Text('Oneme')),
                                DropdownMenuItem(value: 'yandex', child: Text('Yandex')),
                              ],
                              onChanged: (v) => setState(() => wdttVkAuthMode = v ?? ''),
                            ),
                            const SizedBox(height: Space.sm),
                            TextField(
                              controller: wdttVkToken,
                              decoration: const InputDecoration(
                                labelText: 'VK Токен (опционально)',
                              ),
                            ),
                            const SizedBox(height: Space.sm),
                            TextField(
                              controller: wdttDeviceId,
                              decoration: const InputDecoration(
                                labelText: 'Device ID (опционально)',
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: Space.sm),
                      ],
                      if (type == 'openconnect') ...[
                        DropdownButtonFormField<String>(
                          isExpanded: true,
                          initialValue: ocFlavor,
                          decoration: const InputDecoration(labelText: 'Профиль шлюза (Flavor)'),
                          items: const [
                            DropdownMenuItem(value: 'anyconnect', child: Text('Cisco AnyConnect')),
                            DropdownMenuItem(value: 'globalprotect', child: Text('GlobalProtect')),
                            DropdownMenuItem(value: 'pulse', child: Text('Pulse Secure / Ivanti')),
                            DropdownMenuItem(value: 'fortinet', child: Text('Fortinet SSL VPN')),
                            DropdownMenuItem(value: 'nc', child: Text('Juniper Network Connect')),
                            DropdownMenuItem(value: 'f5', child: Text('F5 BIG-IP')),
                          ],
                          onChanged: (v) => setState(() => ocFlavor = v ?? ocFlavor),
                        ),
                        const SizedBox(height: Space.sm),
                        TextField(
                          controller: ocCookie,
                          decoration: const InputDecoration(
                            labelText: 'Cookie сессии (опционально)',
                          ),
                        ),
                        const SizedBox(height: Space.sm),
                        TextField(
                          controller: ocUrlPath,
                          decoration: const InputDecoration(
                            labelText: 'URL Path (опционально)',
                          ),
                        ),
                        SwitchListTile.adaptive(
                          contentPadding: EdgeInsets.zero,
                          dense: true,
                          title: const Text('IP-туннель (userspace stack)', style: TextStyle(fontSize: 13)),
                          value: ocIp,
                          onChanged: (v) => setState(() => ocIp = v),
                        ),
                        if (ocIp)
                          SwitchListTile.adaptive(
                            contentPadding: EdgeInsets.zero,
                            dense: true,
                            title: const Text('ESP поверх UDP', style: TextStyle(fontSize: 13)),
                            value: ocEsp,
                            onChanged: (v) => setState(() => ocEsp = v),
                          ),
                        SwitchListTile.adaptive(
                          contentPadding: EdgeInsets.zero,
                          dense: true,
                          title: const Text('DTLS-транспорт', style: TextStyle(fontSize: 13)),
                          value: ocDtls,
                          onChanged: (v) => setState(() => ocDtls = v),
                        ),
                      ],
                      if (type == 'mieru') ...[
                        Row(
                          children: [
                            Expanded(
                              child: DropdownButtonFormField<String>(
                                isExpanded: true,
                                initialValue: mieruTransport,
                                decoration: const InputDecoration(labelText: 'Транспорт Mieru'),
                                items: const [
                                  DropdownMenuItem(value: 'TCP', child: Text('TCP')),
                                  DropdownMenuItem(value: 'UDP', child: Text('UDP')),
                                ],
                                onChanged: (v) =>
                                    setState(() => mieruTransport = v ?? mieruTransport),
                              ),
                            ),
                            const SizedBox(width: Space.sm),
                            Expanded(
                              child: TextField(
                                controller: mieruMtu,
                                keyboardType: TextInputType.number,
                                decoration: const InputDecoration(labelText: 'MTU (опционально)'),
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: Space.sm),
                        TextField(
                          controller: mieruPorts,
                          decoration: const InputDecoration(
                            labelText: 'Диапазоны портов (server_ports, опционально)',
                            hintText: '2000-2010,3000',
                          ),
                        ),
                        const SizedBox(height: Space.sm),
                        TextField(
                          controller: mieruMultiplexing,
                          decoration: const InputDecoration(
                            labelText: 'Мультиплексирование (опционально)',
                            hintText: 'MULTIPLEXING_LOW / MIDDLE / HIGH',
                          ),
                        ),
                        const SizedBox(height: Space.sm),
                      ],
                      if (type == 'tewfai') ...[
                        TextField(
                          controller: tewfaiTransport,
                          decoration: const InputDecoration(
                            labelText: 'Транспорты Tewfai (через запятую)',
                            hintText: 'tcp,quic',
                          ),
                        ),
                        const SizedBox(height: Space.sm),
                        Row(
                          children: [
                            Expanded(
                              child: TextField(
                                controller: tewfaiInnerCipher,
                                decoration: const InputDecoration(
                                  labelText: 'Inner Cipher (опционально)',
                                ),
                              ),
                            ),
                            const SizedBox(width: Space.sm),
                            Expanded(
                              child: TextField(
                                controller: tewfaiMorphProfile,
                                decoration: const InputDecoration(
                                  labelText: 'Morph Profile (опционально)',
                                ),
                              ),
                            ),
                          ],
                        ),
                        SwitchListTile.adaptive(
                          contentPadding: EdgeInsets.zero,
                          dense: true,
                          title: const Text('Постквантовый обмен ключами (PQC)', style: TextStyle(fontSize: 13)),
                          value: tewfaiPqc,
                          onChanged: (v) => setState(() => tewfaiPqc = v),
                        ),
                        SwitchListTile.adaptive(
                          contentPadding: EdgeInsets.zero,
                          dense: true,
                          title: const Text('Коррекция ошибок (FEC)', style: TextStyle(fontSize: 13)),
                          value: tewfaiFec,
                          onChanged: (v) => setState(() => tewfaiFec = v),
                        ),
                        SwitchListTile.adaptive(
                          contentPadding: EdgeInsets.zero,
                          dense: true,
                          title: const Text('Десинхронизация (Desync)', style: TextStyle(fontSize: 13)),
                          value: tewfaiDesync,
                          onChanged: (v) => setState(() => tewfaiDesync = v),
                        ),
                      ],
                      if (type == 'snell' || type == 'shadowtls') ...[
                        TextField(
                          controller: protoVersion,
                          keyboardType: TextInputType.number,
                          decoration: InputDecoration(
                            labelText: type == 'snell' ? 'Версия Snell (4 / 5 / 6)' : 'Версия ShadowTLS (1 / 2 / 3)',
                          ),
                        ),
                        const SizedBox(height: Space.sm),
                      ],
                      if (type == 'naive') ...[
                        SwitchListTile.adaptive(
                          contentPadding: EdgeInsets.zero,
                          dense: true,
                          title: const Text('Использовать QUIC / HTTP/3', style: TextStyle(fontSize: 13)),
                          value: naiveQuic,
                          onChanged: (v) => setState(() => naiveQuic = v),
                        ),
                      ],
                      if (type == 'openvpn-client') ...[
                        SizedBox(
                          width: double.infinity,
                          child: OutlinedButton.icon(
                            onPressed: () async {
                              final picked = await CoreBridge.instance.pickConfigFile();
                              if (picked == null) return;
                              final fileName = (picked['name'] ?? '')
                                  .replaceAll(RegExp(r'\.(ovpn|conf|txt)$', caseSensitive: false), '')
                                  .trim();
                              final content = picked['content'] ?? '';
                              final p = LinkParser().parseOpenVpnConf(
                                content,
                                nameOverride: fileName.isNotEmpty ? fileName : null,
                              );
                              if (p == null) return;
                              setState(() {
                                if (name.text.trim().isEmpty || fileName.isNotEmpty) {
                                  name.text = p.name;
                                }
                                address.text = '${p.server}:${p.port}';
                                password.text = (p.extra['static_key'] ?? p.password).toString();
                                if (p.extra['local_address'] is List &&
                                    (p.extra['local_address'] as List).isNotEmpty) {
                                  wgLocalIp.text = (p.extra['local_address'] as List).join(',');
                                }
                                wgMtu.text = (p.extra['mtu'] ?? '1500').toString();
                                ovpnNetwork = (p.extra['network'] ?? 'udp')
                                        .toString()
                                        .toLowerCase()
                                        .contains('tcp')
                                    ? 'tcp'
                                    : 'udp';
                                ovpnCipher.text = (p.extra['cipher'] ?? 'AES-256-CBC').toString();
                                ovpnAuth.text = (p.extra['auth'] ?? 'SHA256').toString();
                                ovpnKeyDir = (p.extra['key_direction'] ?? '').toString().toLowerCase();
                              });
                            },
                            icon: const Icon(Icons.folder_open_rounded, size: 17),
                            label: const Text(
                              'Загрузить из .ovpn (Static Key)',
                              style: TextStyle(fontSize: 12),
                            ),
                          ),
                        ),
                        const SizedBox(height: Space.sm),
                        Row(
                          children: [
                            Expanded(
                              child: DropdownButtonFormField<String>(
                                isExpanded: true,
                                initialValue: ovpnNetwork,
                                decoration: const InputDecoration(labelText: 'Транспорт'),
                                items: const [
                                  DropdownMenuItem(value: 'udp', child: Text('UDP')),
                                  DropdownMenuItem(value: 'tcp', child: Text('TCP')),
                                ],
                                onChanged: (v) => setState(() => ovpnNetwork = v ?? ovpnNetwork),
                              ),
                            ),
                            const SizedBox(width: Space.sm),
                            Expanded(
                              child: DropdownButtonFormField<String>(
                                isExpanded: true,
                                initialValue: ovpnKeyDir,
                                decoration: const InputDecoration(labelText: 'Key Direction'),
                                items: const [
                                  DropdownMenuItem(value: '', child: Text('Нет (по умолч.)')),
                                  DropdownMenuItem(value: 'client', child: Text('client (1)')),
                                  DropdownMenuItem(value: 'server', child: Text('server (0)')),
                                ],
                                onChanged: (v) => setState(() => ovpnKeyDir = v ?? ovpnKeyDir),
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: Space.sm),
                        Row(
                          children: [
                            Expanded(
                              flex: 2,
                              child: TextField(
                                controller: wgLocalIp,
                                decoration: const InputDecoration(
                                  labelText: 'Локальный IP (CIDR)',
                                  hintText: '10.8.0.2/24',
                                ),
                              ),
                            ),
                            const SizedBox(width: Space.sm),
                            Expanded(
                              child: TextField(
                                controller: wgMtu,
                                keyboardType: TextInputType.number,
                                decoration: const InputDecoration(labelText: 'MTU'),
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: Space.sm),
                        Row(
                          children: [
                            Expanded(
                              child: TextField(
                                controller: ovpnCipher,
                                decoration: const InputDecoration(labelText: 'Шифр (Cipher)'),
                              ),
                            ),
                            const SizedBox(width: Space.sm),
                            Expanded(
                              child: TextField(
                                controller: ovpnAuth,
                                decoration: const InputDecoration(labelText: 'HMAC (Auth)'),
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: Space.sm),
                      ],
                      if (type == 'tailscale') ...[
                        TextField(
                          controller: tsControlUrl,
                          decoration: const InputDecoration(
                            labelText: 'Control URL (Tailscale / Headscale)',
                          ),
                        ),
                        const SizedBox(height: Space.sm),
                        Row(
                          children: [
                            Expanded(
                              flex: 2,
                              child: TextField(
                                controller: tsHostname,
                                decoration: const InputDecoration(
                                  labelText: 'Hostname устройства (опционально)',
                                ),
                              ),
                            ),
                            const SizedBox(width: Space.sm),
                            Expanded(
                              child: TextField(
                                controller: tsListenPort,
                                keyboardType: TextInputType.number,
                                decoration: const InputDecoration(labelText: 'Listen Port'),
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: Space.sm),
                        TextField(
                          controller: tsExitNode,
                          decoration: const InputDecoration(
                            labelText: 'Exit Node (IP или MagicDNS имя, опционально)',
                          ),
                        ),
                        SwitchListTile.adaptive(
                          contentPadding: EdgeInsets.zero,
                          dense: true,
                          title: const Text('Принимать маршруты (accept_routes)', style: TextStyle(fontSize: 13)),
                          value: tsAcceptRoutes,
                          onChanged: (v) => setState(() => tsAcceptRoutes = v),
                        ),
                        SwitchListTile.adaptive(
                          contentPadding: EdgeInsets.zero,
                          dense: true,
                          title: const Text('Анонсировать Exit Node', style: TextStyle(fontSize: 13)),
                          value: tsAdvertiseExitNode,
                          onChanged: (v) => setState(() => tsAdvertiseExitNode = v),
                        ),
                        SwitchListTile.adaptive(
                          contentPadding: EdgeInsets.zero,
                          dense: true,
                          title: const Text('Эфемерный узел (ephemeral)', style: TextStyle(fontSize: 13)),
                          value: tsEphemeral,
                          onChanged: (v) => setState(() => tsEphemeral = v),
                        ),
                      ],
                      if (type == 'sudoku') ...[
                        TextField(
                          controller: sudokuTableType,
                          decoration: const InputDecoration(
                            labelText: 'Table Type (prefer_ascii / prefer_entropy)',
                          ),
                        ),
                        const SizedBox(height: Space.sm),
                      ],
                      if (type == 'fptn') ...[
                        DropdownButtonFormField<String>(
                          isExpanded: true,
                          initialValue: fptnObfuscation,
                          decoration: const InputDecoration(
                            labelText: 'Обфускация / Маскировка FPTN',
                          ),
                          items: [
                            const DropdownMenuItem(
                              value: '',
                              child: Text('Как в подписке (по умолчанию)'),
                            ),
                            for (final opt in Profile.fptnObfuscationOptions)
                              DropdownMenuItem(
                                value: opt.$1,
                                child: Text(opt.$2, overflow: TextOverflow.ellipsis),
                              ),
                          ],
                          onChanged: (v) {
                            setState(() {
                              fptnObfuscation = v ?? '';
                              if (Profile.isFptnRealityMode(fptnObfuscation) &&
                                  fptnSniCtrl.text.trim().length < 4) {
                                fptnSniCtrl.text = 'www.cloudflare.com';
                              }
                            });
                          },
                        ),
                        const SizedBox(height: Space.sm),
                        TextField(
                          controller: fptnSniCtrl,
                          decoration: const InputDecoration(
                            labelText: 'SNI (домен маскировки)',
                            hintText: 'Например: www.cloudflare.com или yandex.ru',
                          ),
                        ),
                        if (Profile.isFptnRealityMode(fptnObfuscation)) ...[
                          const SizedBox(height: 6),
                          Wrap(
                            spacing: 6,
                            runSpacing: 6,
                            children: [
                              for (final preset in Profile.fptnRealitySniPresets)
                                ActionChip(
                                  label: Text(preset, style: const TextStyle(fontSize: 11)),
                                  onPressed: () => setState(() => fptnSniCtrl.text = preset),
                                ),
                            ],
                          ),
                        ],
                        const SizedBox(height: Space.sm),
                        Row(
                          children: [
                            Expanded(
                              child: TextField(
                                controller: fptnMtuCtrl,
                                keyboardType: TextInputType.number,
                                decoration: const InputDecoration(
                                  labelText: 'MTU (опционально)',
                                  hintText: '1400',
                                ),
                              ),
                            ),
                            const SizedBox(width: Space.sm),
                            Expanded(
                              child: DropdownButtonFormField<String>(
                                isExpanded: true,
                                initialValue: fptnNetwork,
                                decoration: const InputDecoration(labelText: 'Протоколы'),
                                items: const [
                                  DropdownMenuItem(value: '', child: Text('TCP + UDP')),
                                  DropdownMenuItem(value: 'tcp', child: Text('Только TCP')),
                                  DropdownMenuItem(value: 'udp', child: Text('Только UDP')),
                                ],
                                onChanged: (v) => setState(() => fptnNetwork = v ?? ''),
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: Space.sm),
                        TextField(
                          controller: fptnMd5Ctrl,
                          style: const TextStyle(fontSize: 12, fontFamily: 'monospace'),
                          decoration: const InputDecoration(
                            labelText: 'MD5-отпечаток сертификата (32 hex, опц.)',
                          ),
                        ),
                        const SizedBox(height: Space.sm),
                      ],
                      if (hasStreamTransport || hasTlsConfig)
                        Row(
                          children: [
                            if (hasStreamTransport)
                              Expanded(
                                child: DropdownButtonFormField<String>(
                                  isExpanded: true,
                                  initialValue: transport,
                                  decoration: const InputDecoration(labelText: 'Транспорт'),
                                  items: const [
                                    DropdownMenuItem(value: 'tcp', child: Text('TCP / Raw')),
                                    DropdownMenuItem(value: 'xhttp', child: Text('XHTTP')),
                                    DropdownMenuItem(value: 'ws', child: Text('WebSocket')),
                                    DropdownMenuItem(value: 'grpc', child: Text('gRPC')),
                                    DropdownMenuItem(
                                      value: 'httpupgrade',
                                      child: Text('HTTPUpgrade'),
                                    ),
                                    DropdownMenuItem(value: 'http', child: Text('HTTP/2 (H2)')),
                                    DropdownMenuItem(value: 'quic', child: Text('QUIC')),
                                  ],
                                  onChanged: (v) =>
                                     setState(() => transport = v ?? transport),
                                ),
                              ),
                            if (hasStreamTransport && hasTlsConfig)
                              const SizedBox(width: Space.sm),
                            if (hasTlsConfig)
                              Expanded(
                                child: DropdownButtonFormField<String>(
                                  isExpanded: true,
                                  initialValue: security,
                                  decoration:
                                      const InputDecoration(labelText: 'Безопасность'),
                                  items: const [
                                    DropdownMenuItem(value: 'none', child: Text('Нет')),
                                    DropdownMenuItem(value: 'tls', child: Text('TLS')),
                                    DropdownMenuItem(
                                      value: 'reality',
                                      child: Text('REALITY'),
                                    ),
                                  ],
                                  onChanged: (v) =>
                                      setState(() => security = v ?? security),
                                ),
                              ),
                          ],
                        ),
                      if (hasStreamTransport && transport != 'tcp' && transport != 'quic') ...[
                        const SizedBox(height: Space.sm),
                        TextField(
                          controller: path,
                          decoration: InputDecoration(
                            labelText:
                                transport == 'grpc' ? 'Service Name' : 'Путь (Path)',
                            hintText: '/',
                          ),
                        ),
                        const SizedBox(height: Space.sm),
                        TextField(
                          controller: hostHeader,
                          decoration: const InputDecoration(
                            labelText: 'Host-заголовок (опционально)',
                          ),
                        ),
                        if (transport == 'xhttp') ...[
                          const SizedBox(height: Space.sm),
                          TextField(
                            controller: xhttpMode,
                            decoration: const InputDecoration(
                              labelText: 'Режим XHTTP (auto / packet-up / stream-one)',
                            ),
                          ),
                        ],
                      ],
                      if (hasTlsConfig && security != 'none') ...[
                        const SizedBox(height: Space.sm),
                        TextField(
                          controller: sni,
                          decoration: const InputDecoration(
                            labelText: 'SNI (Server Name)',
                          ),
                        ),
                        const SizedBox(height: Space.sm),
                        TextField(
                          controller: fp,
                          decoration: const InputDecoration(
                            labelText: 'uTLS Fingerprint (chrome / firefox / safari / qq)',
                          ),
                        ),
                      ],
                      if (hasTlsConfig && security == 'reality') ...[
                        const SizedBox(height: Space.sm),
                        TextField(
                          controller: pbk,
                          decoration: const InputDecoration(
                            labelText: 'REALITY Public Key (pbk)',
                          ),
                        ),
                        const SizedBox(height: Space.sm),
                        TextField(
                          controller: sid,
                          decoration: const InputDecoration(
                            labelText: 'REALITY Short ID (sid)',
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
              ),
              actions: [
                TextButton(
                  onPressed: () => Navigator.of(dialogContext).pop(),
                  child: const Text('Отмена'),
                ),
                FilledButton(
                  onPressed: () async {
                    final host = address.text.trim();
                    final hostLower = host.toLowerCase();
                    if (edit == null &&
                        (hostLower.startsWith('https://') ||
                            hostLower.startsWith('http://') ||
                            hostLower.startsWith('vless://') ||
                            hostLower.startsWith('vmess://') ||
                            hostLower.startsWith('trojan://') ||
                            hostLower.startsWith('trojan-go://') ||
                            hostLower.startsWith('ss://') ||
                            hostLower.startsWith('shadowsocks://') ||
                            hostLower.startsWith('hy2://') ||
                            hostLower.startsWith('hysteria2://') ||
                            hostLower.startsWith('hysteria://') ||
                            hostLower.startsWith('tuic://') ||
                            hostLower.startsWith('wg://') ||
                            hostLower.startsWith('awg://') ||
                            hostLower.startsWith('wireguard://') ||
                            hostLower.startsWith('amneziawg://') ||
                            hostLower.startsWith('tewfai://') ||
                            hostLower.startsWith('anytls://') ||
                            hostLower.startsWith('naive') ||
                            hostLower.startsWith('snell://') ||
                            hostLower.startsWith('shadowtls://') ||
                            hostLower.startsWith('fptn:') ||
                            hostLower.startsWith('fptnb:') ||
                            hostLower.startsWith('masque://') ||
                            hostLower.startsWith('trusttunnel://') ||
                            hostLower.startsWith('openconnect://') ||
                            hostLower.startsWith('anyconnect://') ||
                            hostLower.startsWith('socks') ||
                            hostLower.startsWith('ssh://') ||
                            hostLower.startsWith('mtproto://') ||
                            hostLower.startsWith('tg://proxy') ||
                            hostLower.startsWith('mieru://') ||
                            hostLower.startsWith('mierus://') ||
                            RegExp(r'^(wdtt|qwdtt|csqtt):+/').hasMatch(hostLower) ||
                            hostLower.startsWith('sudoku://'))) {
                      Navigator.of(dialogContext).pop();
                      final added = await controller.importProfiles(host);
                      if (!context.mounted) return;
                      final msg = switch (added) {
                        -1 => 'Подписка по ссылке добавлена — серверы загружены',
                        0 => controller.lastError.isNotEmpty
                            ? controller.lastError
                            : 'Не удалось загрузить серверы по ссылке',
                        _ => 'Добавлено серверов: $added',
                      };
                      ScaffoldMessenger.maybeOf(context)?.showSnackBar(
                        SnackBar(content: Text(msg)),
                      );
                      return;
                    }
                    final effectiveHost = (type == 'tailscale' && host.isEmpty)
                        ? (Uri.tryParse(tsControlUrl.text.trim())?.host.isNotEmpty == true
                            ? '${Uri.tryParse(tsControlUrl.text.trim())!.host}:443'
                            : 'controlplane.tailscale.com:443')
                        : host;
                    final separator = effectiveHost.lastIndexOf(':');
                    final server = separator > 0
                        ? effectiveHost.substring(0, separator)
                        : effectiveHost;
                    final defaultPort = switch (type) {
                      'wireguard' => 51820,
                      'openvpn-client' => 1194,
                      'wdtt' => (wdttMode == 'csqtt' || wdttMode == 'csqtt_v1') ? 46000 : 56000,
                      'shadowsocks' => 8388,
                      'socks' => 1080,
                      'http' => 8080,
                      'ssh' => 22,
                      _ => 443,
                    };
                    final port = separator > 0
                        ? int.tryParse(effectiveHost.substring(separator + 1)) ?? defaultPort
                        : defaultPort;

                    final nextExtra = Map<String, Object?>.from(edit?.extra ?? const {});
                    nextExtra['security'] = hasTlsConfig ? security : 'none';
                    if (fp.text.trim().isNotEmpty && hasTlsConfig && security != 'none') {
                      nextExtra['fp'] = fp.text.trim();
                    }

                    if (!hasStreamTransport || transport == 'tcp') {
                      nextExtra.remove('transport');
                    } else {
                      final tr = Map<String, Object?>.from(existingTransport);
                      tr['type'] = transport;
                      if (transport == 'grpc') {
                        if (path.text.trim().isNotEmpty) {
                          tr['service_name'] = path.text.trim();
                        }
                      } else {
                        if (path.text.trim().isNotEmpty) {
                          tr['path'] = path.text.trim();
                        }
                      }
                      if (hostHeader.text.trim().isNotEmpty) {
                        tr['host'] = hostHeader.text.trim();
                      }
                      if (transport == 'xhttp' && xhttpMode.text.trim().isNotEmpty) {
                        tr['mode'] = xhttpMode.text.trim();
                      }
                      nextExtra['transport'] = tr;
                    }

                    if (needsUsername && username.text.trim().isNotEmpty) {
                      final key = type == 'ssh' ? 'user' : 'username';
                      nextExtra[key] = username.text.trim();
                    }
                    if (type == 'wdtt') {
                      nextExtra['mode'] = wdttMode;
                      nextExtra['obfs'] = wdttObfs;
                      nextExtra['srtp_mode'] = wdttSrtpMode;
                      nextExtra['turn_transport'] = wdttTurnTransport;
                      final hashes = wdttHashes.text
                          .split(RegExp(r'[\s,;|\n\r]+'))
                          .map((s) => s.trim())
                          .where((s) => s.isNotEmpty)
                          .toList();
                      if (hashes.isNotEmpty) {
                        nextExtra['hashes'] = hashes;
                      } else {
                        nextExtra.remove('hashes');
                      }
                      final wVal = int.tryParse(wdttWorkers.text.trim());
                      if (wVal != null && wVal >= 1 && wVal <= 126) {
                        nextExtra['workers'] = wVal;
                      } else {
                        nextExtra.remove('workers');
                      }
                      final mVal = int.tryParse(wdttMtu.text.trim());
                      if (mVal != null && mVal >= 576 && mVal <= 1500) {
                        nextExtra['mtu'] = mVal;
                      } else {
                        nextExtra.remove('mtu');
                      }
                      final rpVal = int.tryParse(wdttRawPort.text.trim());
                      if (wdttMode == 'raw' && rpVal != null && rpVal > 0 && rpVal <= 65535) {
                        nextExtra['raw_port'] = rpVal;
                      } else {
                        nextExtra.remove('raw_port');
                      }
                      if (wdttVkToken.text.trim().isNotEmpty) {
                        nextExtra['vk_token'] = wdttVkToken.text.trim();
                      } else {
                        nextExtra.remove('vk_token');
                      }
                      if (wdttDeviceId.text.trim().isNotEmpty) {
                        nextExtra['device_id'] = wdttDeviceId.text.trim();
                      } else {
                        nextExtra.remove('device_id');
                      }
                      if (wdttVkAuthMode.isNotEmpty) {
                        nextExtra['vk_auth_mode'] = wdttVkAuthMode;
                      } else {
                        nextExtra.remove('vk_auth_mode');
                      }
                    }
                    if (type == 'openconnect') {
                      nextExtra.remove('user');
                      nextExtra['flavor'] = ocFlavor;
                      if (ocCookie.text.trim().isNotEmpty) {
                        nextExtra['cookie'] = ocCookie.text.trim();
                      } else {
                        nextExtra.remove('cookie');
                      }
                      if (ocUrlPath.text.trim().isNotEmpty) {
                        nextExtra['urlpath'] = ocUrlPath.text.trim();
                      } else {
                        nextExtra.remove('urlpath');
                      }
                      if (ocIp) {
                        nextExtra['ip'] = true;
                        if (ocEsp) {
                          nextExtra['esp'] = true;
                        } else {
                          nextExtra.remove('esp');
                        }
                      } else {
                        nextExtra.remove('ip');
                        nextExtra.remove('esp');
                      }
                      if (ocDtls) {
                        nextExtra['dtls'] = true;
                      } else {
                        nextExtra.remove('dtls');
                      }
                    }
                    if (type == 'mieru') {
                      nextExtra['mieru_transport'] = mieruTransport;
                      final mMtu = int.tryParse(mieruMtu.text.trim());
                      if (mMtu != null && mMtu >= 576 && mMtu <= 9000) {
                        nextExtra['mtu'] = mMtu;
                      } else {
                        nextExtra.remove('mtu');
                      }
                      final mPorts = mieruPorts.text
                          .split(',')
                          .map((s) => s.trim())
                          .where((s) => s.isNotEmpty)
                          .toList();
                      if (mPorts.isNotEmpty) {
                        nextExtra['server_ports'] = mPorts;
                      } else {
                        nextExtra.remove('server_ports');
                      }
                      if (mieruMultiplexing.text.trim().isNotEmpty) {
                        nextExtra['multiplexing'] = mieruMultiplexing.text.trim();
                      } else {
                        nextExtra.remove('multiplexing');
                      }
                    }
                    if (type == 'tewfai') {
                      final tList = tewfaiTransport.text
                          .split(',')
                          .map((s) => s.trim().toLowerCase())
                          .where((s) => s.isNotEmpty)
                          .toList();
                      if (tList.isNotEmpty) {
                        nextExtra['tewfai_transport'] = tList;
                      } else {
                        nextExtra.remove('tewfai_transport');
                      }
                      if (tewfaiInnerCipher.text.trim().isNotEmpty) {
                        nextExtra['inner_cipher'] = tewfaiInnerCipher.text.trim();
                      } else {
                        nextExtra.remove('inner_cipher');
                      }
                      if (tewfaiMorphProfile.text.trim().isNotEmpty) {
                        nextExtra['morph_profile'] = tewfaiMorphProfile.text.trim();
                      } else {
                        nextExtra.remove('morph_profile');
                      }
                      if (tewfaiPqc) {
                        nextExtra['pqc'] = true;
                      } else {
                        nextExtra.remove('pqc');
                      }
                      if (tewfaiFec) {
                        nextExtra['fec'] = true;
                      } else {
                        nextExtra.remove('fec');
                      }
                      if (tewfaiDesync) {
                        nextExtra['desync'] = true;
                      } else {
                        nextExtra.remove('desync');
                      }
                    }
                    if (type == 'snell' || type == 'shadowtls') {
                      final ver = int.tryParse(protoVersion.text.trim());
                      if (ver != null && ver > 0) {
                        nextExtra['version'] = ver;
                      }
                    }
                    if (type == 'naive') {
                      if (naiveQuic) {
                        nextExtra['quic'] = true;
                      } else {
                        nextExtra.remove('quic');
                      }
                    }
                    if (type == 'openvpn-client') {
                      nextExtra['mode'] = 'static_key';
                      nextExtra['network'] = ovpnNetwork;
                      nextExtra['static_key'] = password.text.trim();
                      nextExtra['cipher'] = ovpnCipher.text.trim().isEmpty
                          ? 'AES-256-CBC'
                          : ovpnCipher.text.trim().toUpperCase();
                      nextExtra['auth'] = ovpnAuth.text.trim().isEmpty
                          ? 'SHA256'
                          : ovpnAuth.text.trim().toUpperCase();
                      if (ovpnKeyDir.isNotEmpty) {
                        nextExtra['key_direction'] = ovpnKeyDir;
                      } else {
                        nextExtra.remove('key_direction');
                      }
                      final addrs = wgLocalIp.text
                          .split(',')
                          .map((s) => s.trim())
                          .where((s) => s.isNotEmpty)
                          .toList();
                      nextExtra['local_address'] = addrs.isEmpty ? ['10.8.0.2/24'] : addrs;
                      final mtuVal = int.tryParse(wgMtu.text.trim());
                      if (mtuVal != null && mtuVal >= 576 && mtuVal <= 65535) {
                        nextExtra['mtu'] = mtuVal;
                      } else {
                        nextExtra.remove('mtu');
                      }
                    }
                    if (type == 'tailscale') {
                      nextExtra['control_url'] = tsControlUrl.text.trim().isEmpty
                          ? 'https://controlplane.tailscale.com'
                          : tsControlUrl.text.trim();
                      nextExtra['auth_key'] = password.text.trim();
                      if (tsHostname.text.trim().isNotEmpty) {
                        nextExtra['hostname'] = tsHostname.text.trim();
                      } else {
                        nextExtra.remove('hostname');
                      }
                      if (tsExitNode.text.trim().isNotEmpty) {
                        nextExtra['exit_node'] = tsExitNode.text.trim();
                      } else {
                        nextExtra.remove('exit_node');
                      }
                      final lp = int.tryParse(tsListenPort.text.trim());
                      if (lp != null && lp > 0 && lp <= 65535) {
                        nextExtra['listen_port'] = lp;
                      } else {
                        nextExtra.remove('listen_port');
                      }
                      if (tsAcceptRoutes) {
                        nextExtra['accept_routes'] = true;
                      } else {
                        nextExtra.remove('accept_routes');
                      }
                      if (tsAdvertiseExitNode) {
                        nextExtra['advertise_exit_node'] = true;
                      } else {
                        nextExtra.remove('advertise_exit_node');
                      }
                      if (tsEphemeral) {
                        nextExtra['ephemeral'] = true;
                      } else {
                        nextExtra.remove('ephemeral');
                      }
                    }
                    if (type == 'sudoku' && sudokuTableType.text.trim().isNotEmpty) {
                      nextExtra['table_type'] = sudokuTableType.text.trim();
                    }
                    if (type == 'fptn') {
                      nextExtra
                        ..remove('security')
                        ..remove('fp')
                        ..remove('tls')
                        ..remove('transport')
                        ..remove('bypass_method');
                      if (fptnObfuscation.isNotEmpty) {
                        nextExtra['obfuscation'] = fptnObfuscation;
                      } else {
                        nextExtra.remove('obfuscation');
                      }
                      final cleanSni = fptnSniCtrl.text.trim();
                      if (cleanSni.isNotEmpty) {
                        nextExtra['sni'] = cleanSni;
                      } else {
                        nextExtra.remove('sni');
                      }
                      final cleanMd5 = fptnMd5Ctrl.text.trim().toLowerCase();
                      if (cleanMd5.isNotEmpty) {
                        nextExtra['md5_fingerprint'] = cleanMd5;
                      } else {
                        nextExtra.remove('md5_fingerprint');
                      }
                      final mtuVal = int.tryParse(fptnMtuCtrl.text.trim());
                      if (mtuVal != null && mtuVal >= 576 && mtuVal <= 1500) {
                        nextExtra['mtu'] = mtuVal;
                      } else {
                        nextExtra.remove('mtu');
                      }
                      if (fptnNetwork == 'tcp' || fptnNetwork == 'udp') {
                        nextExtra['network_list'] = [fptnNetwork];
                      } else {
                        nextExtra.remove('network_list');
                      }
                    }
                    if (type == 'vmess') {
                      nextExtra['vmess_security'] =
                          vmessSecurity.text.trim().isEmpty ? 'auto' : vmessSecurity.text.trim();
                    }
                    if (type == 'hysteria2') {
                      if (hy2ObfsPw.text.trim().isNotEmpty) {
                        nextExtra['obfs'] = {
                          'type': 'salamander',
                          'password': hy2ObfsPw.text.trim(),
                        };
                      } else {
                        nextExtra.remove('obfs');
                      }
                      if (hy2Mport.text.trim().isNotEmpty) {
                        nextExtra['server_ports'] = hy2Mport.text
                            .split(',')
                            .map((s) => s.trim().replaceAll('-', ':'))
                            .where((s) => s.isNotEmpty)
                            .toList();
                      }
                    }
                    if (type == 'tuic' && tuicCc.text.trim().isNotEmpty) {
                      nextExtra['congestion_control'] = tuicCc.text.trim();
                    }
                    if (type == 'wireguard' || type == 'masque') {
                      nextExtra['private_key'] = password.text.trim();
                      nextExtra['peer_public_key'] = pbk.text.trim();
                      final addrs = wgLocalIp.text
                          .split(',')
                          .map((s) => s.trim())
                          .where((s) => s.isNotEmpty)
                          .toList();
                      nextExtra['local_address'] =
                          addrs.isEmpty ? ['10.0.0.2/32'] : addrs;
                      final mtuVal = int.tryParse(wgMtu.text.trim());
                      if (mtuVal != null && mtuVal > 0) nextExtra['mtu'] = mtuVal;
                      if (type == 'wireguard') {
                        void setAwgInt(String k, String raw) {
                          final v = int.tryParse(raw.trim());
                          if (v != null) {
                            nextExtra[k] = v;
                          } else {
                            nextExtra.remove(k);
                          }
                        }

                        void setAwgHeader(String k, String raw) {
                          final s = raw.trim();
                          if (s.isEmpty) {
                            nextExtra.remove(k);
                          } else {
                            nextExtra[k] = int.tryParse(s) ?? s;
                          }
                        }

                        setAwgInt('jc', awgJc.text);
                        setAwgInt('jmin', awgJmin.text);
                        setAwgInt('jmax', awgJmax.text);
                        setAwgInt('s1', awgS1.text);
                        setAwgInt('s2', awgS2.text);
                        setAwgInt('s3', awgS3.text);
                        setAwgInt('s4', awgS4.text);
                        setAwgHeader('h1', awgH1.text);
                        setAwgHeader('h2', awgH2.text);
                        setAwgHeader('h3', awgH3.text);
                        setAwgHeader('h4', awgH4.text);
                        setAwgHeader('persistent_keepalive_interval', wgKeepalive.text);
                        setAwgHeader('itime', awgItime.text);
                        final resRaw = wgReserved.text.trim();
                        if (resRaw.isEmpty) {
                          nextExtra.remove('reserved');
                        } else {
                          final resBytes = normalizeWgReserved(resRaw);
                          if (resBytes != null) {
                            nextExtra['reserved'] = resBytes;
                          } else {
                            nextExtra.remove('reserved');
                          }
                        }

                        void setAwgStr(String k, String raw) {
                          final s = raw.trim();
                          if (s.isEmpty) {
                            nextExtra.remove(k);
                          } else {
                            nextExtra[k] = s;
                          }
                        }

                        void setAwgCps(String k, String raw) {
                          final s = normalizeAwgCpsChain(raw);
                          if (s.isEmpty) {
                            nextExtra.remove(k);
                          } else {
                            nextExtra[k] = s;
                          }
                        }

                        setAwgCps('i1', awgI1.text);
                        setAwgCps('i2', awgI2.text);
                        setAwgCps('i3', awgI3.text);
                        setAwgCps('i4', awgI4.text);
                        setAwgCps('i5', awgI5.text);
                        setAwgStr('header_protection_key', awgHpk.text);
                        setAwgInt('content_padding_addition', awgCpa.text);
                        setAwgHeader('id', awgId.text);
                        setAwgStr('ip', awgIp.text);
                        setAwgStr('ib', awgIb.text);
                        if (awgRandomTrailers) {
                          nextExtra['random_trailers'] = true;
                        } else {
                          nextExtra.remove('random_trailers');
                        }
                        if (awgDisableCookies) {
                          nextExtra['disable_cookies'] = true;
                        } else {
                          nextExtra.remove('disable_cookies');
                        }
                      }
                    }

                    Navigator.of(dialogContext).pop();
                    final resolvedTransport = switch (type) {
                      'wireguard' || 'wdtt' || 'tailscale' => 'udp',
                      'openvpn-client' => ovpnNetwork,
                      'hysteria2' || 'hysteria' || 'tuic' || 'masque' => 'quic',
                      'naive' => naiveQuic ? 'quic' : 'tcp',
                      'mieru' => mieruTransport.toLowerCase(),
                      _ => hasStreamTransport ? transport : 'tcp',
                    };
                    final profile = Profile(
                      id: edit?.id ??
                          '$type-$server-$port-${DateTime.now().millisecondsSinceEpoch}',
                      name: name.text.trim().isEmpty
                          ? '$server:$port'
                          : name.text.trim(),
                      type: type,
                      server: server,
                      port: port,
                      uuid: uuid.text.trim(),
                      password: password.text.trim(),
                      method: type == 'shadowsocks' ? method.text.trim() : '',
                      transport: resolvedTransport,
                      flow: flow.text.trim(),
                      sni: type == 'fptn' ? fptnSniCtrl.text.trim() : sni.text.trim(),
                      publicKey: pbk.text.trim(),
                      shortId: sid.text.trim(),
                      subscriptionId: edit?.subscriptionId ?? '',
                      extra: nextExtra,
                    );
                    await controller.addProfile(profile);
                  },
                  child: Text(edit != null ? 'Сохранить' : 'Добавить'),
                ),
              ],
            );
          },
        );
      },
    );

    for (final c in [
      name,
      address,
      uuid,
      username,
      password,
      method,
      vmessSecurity,
      flow,
      sni,
      pbk,
      sid,
      fp,
      path,
      hostHeader,
      xhttpMode,
      hy2ObfsPw,
      hy2Mport,
      tuicCc,
      wgLocalIp,
      wgMtu,
      wgKeepalive,
      wgReserved,
      awgJc,
      awgItime,
      awgJmin,
      awgJmax,
      awgS1,
      awgS2,
      awgS3,
      awgS4,
      awgH1,
      awgH2,
      awgH3,
      awgH4,
      awgI1,
      awgI2,
      awgI3,
      awgI4,
      awgI5,
      awgHpk,
      awgCpa,
      awgId,
      awgIp,
      awgIb,
      sudokuTableType,
      fptnSniCtrl,
      fptnMd5Ctrl,
      fptnMtuCtrl,
    ]) {
      c.dispose();
    }
  }
}

/// Плитка профиля: имя, адрес, тип, пинг, телеметрия балансировщика и компактное меню действий.
class _ProfileTile extends StatelessWidget {
  const _ProfileTile({
    this.controller,
    required this.profile,
    required this.selected,
    required this.onSelect,
    required this.onDelete,
    required this.onEdit,
    required this.onShare,
    this.onPing,
    this.onChangeNetworkScope,
    this.ping,
    this.isPinging = false,
    this.telemetry,
    this.isBalancerWinner = false,
  });

  final AppController? controller;
  final Profile profile;
  final bool selected;
  final VoidCallback onSelect;
  final VoidCallback onDelete;
  final VoidCallback onEdit;
  final VoidCallback onShare;
  final VoidCallback? onPing;
  final void Function(String scope)? onChangeNetworkScope;
  final int? ping;
  final bool isPinging;
  final BalancerNodeTelemetry? telemetry;
  final bool isBalancerWinner;

  @override
  Widget build(BuildContext context) {
    final tokens = context.tokens;
    final tel = telemetry;
    final scope = profile.networkScope;
    final telSuffix = tel == null
        ? ''
        : tel.quarantined
            ? ' · КАРАНТИН'
            : (tel.jitterMs > 0 || tel.activeConns > 0)
                ? ' · ±${tel.jitterMs}ms${tel.activeConns > 0 ? ' · ${tel.activeConns} сесс.' : ''}'
                : '';

    return HairlineCard(
      onTap: onSelect,
      padding: const EdgeInsets.symmetric(
        horizontal: Space.md,
        vertical: Space.sm,
      ),
      child: Row(
        children: [
          Container(
            width: 8,
            height: 8,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              color: selected
                  ? tokens.accent
                  : isBalancerWinner
                      ? tokens.success
                      : tokens.line,
            ),
          ),
          const SizedBox(width: Space.sm),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Flexible(
                      child: Text(
                        profile.displayName,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: Theme.of(context).textTheme.titleMedium?.copyWith(
                              color: selected
                                  ? tokens.accent
                                  : isBalancerWinner
                                      ? tokens.success
                                      : tokens.ink,
                            ),
                      ),
                    ),
                    if (scope != 'all') ...[
                      const SizedBox(width: 6),
                      Container(
                        padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
                        decoration: BoxDecoration(
                          color: tokens.accent.withValues(alpha: 0.12),
                          borderRadius: BorderRadius.circular(3),
                          border: Border.all(color: tokens.accent.withValues(alpha: 0.35)),
                        ),
                        child: Text(
                          scope == 'wifi' ? 'Wi-Fi' : 'LTE',
                          style: TextStyle(
                            fontSize: 9,
                            fontWeight: FontWeight.w700,
                            fontFamily: 'monospace',
                            color: tokens.accent,
                          ),
                        ),
                      ),
                    ],
                    if (isBalancerWinner && !selected) ...[
                      const SizedBox(width: 6),
                      Container(
                        padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
                        decoration: BoxDecoration(
                          color: tokens.success.withValues(alpha: 0.14),
                          borderRadius: BorderRadius.circular(3),
                          border: Border.all(color: tokens.success.withValues(alpha: 0.35)),
                        ),
                        child: Text(
                          'АКТИВЕН',
                          style: TextStyle(
                            fontSize: 9,
                            fontWeight: FontWeight.w700,
                            fontFamily: 'monospace',
                            color: tokens.success,
                          ),
                        ),
                      ),
                    ],
                  ],
                ),
                const SizedBox(height: 2),
                Text(
                  controller?.privacyMode == true
                      ? '${PrivacyMask.maskServer(profile.server)}:${profile.port}$telSuffix'
                      : '${profile.displayMetaLineFor(subscription: controller?.settings.subscriptions.where((s) => s.id == profile.subscriptionId).firstOrNull)}$telSuffix',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: Theme.of(context).textTheme.bodySmall?.copyWith(
                        fontSize: 11,
                        color: tel?.quarantined == true ? tokens.danger : tokens.faint,
                      ),
                ),
              ],
            ),
          ),
          const SizedBox(width: Space.xs),
          ValueListenableBuilder<int>(
            valueListenable:
                controller?.serverRevisionOf(profile.id) ?? ValueNotifier<int>(0),
            builder: (context, _, _) {
              final livePing = controller?.pingOf(profile.id) ?? ping;
              final livePinging = controller?.isPinging(profile.id) ?? isPinging;
              return FocusableTap(
                borderRadius: BorderRadius.circular(4),
                onTap: onPing,
                child: Container(
                  padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 3),
                  decoration: BoxDecoration(
                    color: tokens.raised,
                    borderRadius: BorderRadius.circular(4),
                    border: Border.all(color: tokens.line),
                  ),
                  child: livePinging
                      ? SizedBox(
                          width: 14,
                          height: 14,
                          child: CircularProgressIndicator(
                            strokeWidth: 1.5,
                            color: tokens.accent,
                          ),
                        )
                      : livePing == null
                          ? Icon(Icons.network_ping, size: 14, color: tokens.faint)
                          : Text(
                              livePing < 0 ? '✗' : '${livePing}ms',
                              style: TextStyle(
                                fontSize: 11,
                                fontWeight: FontWeight.w600,
                                fontFamily: 'monospace',
                                color: livePing < 0
                                    ? tokens.danger
                                    : livePing < 150
                                        ? tokens.success
                                        : livePing < 400
                                            ? tokens.warning
                                            : tokens.danger,
                              ),
                            ),
                ),
              );
            },
          ),
          const SizedBox(width: 2),
          PopupMenuButton<String>(
            tooltip: 'Действия с сервером',
            padding: EdgeInsets.zero,
            constraints: const BoxConstraints(minWidth: 196),
            icon: SizedBox(
              width: 28,
              height: 28,
              child: Icon(Icons.more_vert_rounded, size: 18, color: tokens.muted),
            ),
            onSelected: (action) {
              switch (action) {
                case 'ping':
                  onPing?.call();
                case 'share':
                  onShare();
                case 'edit':
                  onEdit();
                case 'scope:all':
                  onChangeNetworkScope?.call('all');
                case 'scope:wifi':
                  onChangeNetworkScope?.call('wifi');
                case 'scope:cellular':
                  onChangeNetworkScope?.call('cellular');
                case 'delete':
                  onDelete();
              }
            },
            itemBuilder: (ctx) => [
              if (onPing != null)
                const PopupMenuItem<String>(
                  value: 'ping',
                  child: Row(
                    children: [
                      Icon(Icons.network_ping, size: 17),
                      SizedBox(width: 10),
                      Text('Проверить задержку'),
                    ],
                  ),
                ),
              const PopupMenuItem<String>(
                value: 'share',
                child: Row(
                  children: [
                    Icon(Icons.qr_code_2, size: 17),
                    SizedBox(width: 10),
                    Text('QR-код / Поделиться'),
                  ],
                ),
              ),
              const PopupMenuItem<String>(
                value: 'edit',
                child: Row(
                  children: [
                    Icon(Icons.edit_outlined, size: 17),
                    SizedBox(width: 10),
                    Text('Редактировать'),
                  ],
                ),
              ),
              if (onChangeNetworkScope != null) ...[
                const PopupMenuDivider(),
                PopupMenuItem<String>(
                  value: 'scope:all',
                  child: Row(
                    children: [
                      Icon(
                        scope == 'all'
                            ? Icons.radio_button_checked
                            : Icons.radio_button_unchecked,
                        size: 16,
                        color: scope == 'all' ? tokens.accent : tokens.muted,
                      ),
                      const SizedBox(width: 10),
                      const Text('Сеть: Все сети'),
                    ],
                  ),
                ),
                PopupMenuItem<String>(
                  value: 'scope:wifi',
                  child: Row(
                    children: [
                      Icon(
                        scope == 'wifi'
                            ? Icons.radio_button_checked
                            : Icons.radio_button_unchecked,
                        size: 16,
                        color: scope == 'wifi' ? tokens.accent : tokens.muted,
                      ),
                      const SizedBox(width: 10),
                      const Text('Сеть: Только Wi-Fi'),
                    ],
                  ),
                ),
                PopupMenuItem<String>(
                  value: 'scope:cellular',
                  child: Row(
                    children: [
                      Icon(
                        scope == 'cellular'
                            ? Icons.radio_button_checked
                            : Icons.radio_button_unchecked,
                        size: 16,
                        color: scope == 'cellular' ? tokens.accent : tokens.muted,
                      ),
                      const SizedBox(width: 10),
                      const Text('Сеть: Мобильная (LTE)'),
                    ],
                  ),
                ),
                const PopupMenuDivider(),
              ],
              PopupMenuItem<String>(
                value: 'delete',
                child: Row(
                  children: [
                    Icon(Icons.delete_outline, size: 17, color: tokens.danger),
                    const SizedBox(width: 10),
                    Text('Удалить', style: TextStyle(color: tokens.danger)),
                  ],
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

/// Плитка интеллектуального балансировщика tachyon-core 0.3.9 (для подписки или всех серверов).
class _AutoBalancerTile extends StatelessWidget {
  const _AutoBalancerTile({
    required this.title,
    required this.selected,
    required this.controller,
    required this.onSelect,
    required this.onConfigure,
  });

  final String title;
  final bool selected;
  final AppController controller;
  final VoidCallback onSelect;
  final VoidCallback onConfigure;

  @override
  Widget build(BuildContext context) {
    final tokens = context.tokens;
    final balancer = controller.settings.balancer;
    final modeOpt = balancer.modeOption;
    final winner = selected ? controller.activeBalancerWinner : null;
    final winnerTel = winner != null ? controller.balancerTelemetryOf(winner.id) : null;
    final hasScoped = controller.settings.visibleSubscriptions.any((s) => s.networkScope != 'all') ||
        controller.settings.visibleProfiles.any((p) => p.networkScope != 'all');
    final netType = controller.activeNetworkType;
    final netLabel = netType == 'wifi'
        ? 'Wi-Fi'
        : (netType == 'cellular' ? 'LTE' : '');
    final activeCount = (selected && hasScoped && controller.selectedProfile != null)
        ? RuntimeConfig.resolveAutoCandidates(
            controller.selectedProfile!,
            controller.settings.visibleProfiles,
            activeNetworkType: netType,
            subscriptions: controller.settings.visibleSubscriptions,
            balancer: balancer,
          ).length
        : 0;
    final netSuffix = (selected && hasScoped && netLabel.isNotEmpty && activeCount > 0)
        ? ' · Сеть: $netLabel ($activeCount серв.)'
        : '';

    final subtitle = winner != null
        ? 'Активен: ${winner.name}${winnerTel != null && winnerTel.ewmaRttMs > 0 ? ' (${winnerTel.ewmaRttMs}ms ±${winnerTel.jitterMs}ms)' : ''}$netSuffix · ${modeOpt.title}'
        : '${modeOpt.title} · пул Top-${balancer.pool}$netSuffix · ${modeOpt.subtitle}';

    return HairlineCard(
      onTap: onSelect,
      padding: const EdgeInsets.symmetric(
        horizontal: Space.md,
        vertical: Space.sm,
      ),
      child: Row(
        children: [
          Icon(
            Icons.bolt_rounded,
            size: 18,
            color: selected ? tokens.accent : tokens.muted,
          ),
          const SizedBox(width: Space.sm),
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
                        style: Theme.of(context).textTheme.titleMedium?.copyWith(
                              color: selected ? tokens.accent : tokens.ink,
                            ),
                      ),
                    ),
                    const SizedBox(width: 6),
                    Container(
                      padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
                      decoration: BoxDecoration(
                        color: selected
                            ? tokens.accent.withValues(alpha: 0.14)
                            : tokens.raised,
                        borderRadius: BorderRadius.circular(3),
                        border: Border.all(
                          color: selected
                              ? tokens.accent.withValues(alpha: 0.4)
                              : tokens.line,
                        ),
                      ),
                      child: Text(
                        modeOpt.shortBadge,
                        style: TextStyle(
                          fontSize: 9.5,
                          fontWeight: FontWeight.w700,
                          fontFamily: 'monospace',
                          color: selected ? tokens.accent : tokens.muted,
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 2),
                Text(
                  subtitle,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: Theme.of(context).textTheme.bodySmall?.copyWith(
                        fontSize: 11,
                        color: winner != null ? tokens.success : tokens.faint,
                      ),
                ),
              ],
            ),
          ),
          const SizedBox(width: Space.xs),
          IconButton(
            visualDensity: VisualDensity.compact,
            padding: const EdgeInsets.all(4),
            constraints: const BoxConstraints(minWidth: 30, minHeight: 30),
            tooltip: 'Алгоритм и параметры балансировщика',
            onPressed: onConfigure,
            icon: Icon(
              Icons.tune_rounded,
              size: 17,
              color: selected ? tokens.accent : tokens.muted,
            ),
          ),
        ],
      ),
    );
  }
}

Future<void> _showEditSubDialog(
  BuildContext context,
  AppController controller,
  SubscriptionEntry sub,
) async {
  final nameCtrl = TextEditingController(text: sub.name);
  final urlCtrl = TextEditingController(text: sub.url);
  final hwidCtrl = TextEditingController(text: sub.customHwid);
  final countriesCtrl = TextEditingController(text: sub.excludedCountries.join(', '));
  final includeRegexCtrl = TextEditingController(text: sub.includeRegex);
  final excludeRegexCtrl = TextEditingController(text: sub.excludeRegex);
  final globalHwid = controller.effectiveHwid;
  var selectedScope = sub.networkScope;
  var selectedAutoHours = sub.autoUpdateHours;
  final selectedExProtos = <String>{...sub.excludedProtocols};

  await showDialog<void>(
    context: context,
    builder: (dialogCtx) => StatefulBuilder(
      builder: (ctx, setStateDialog) {
        final tokens = ctx.tokens;
        final shortGlobalHwid = globalHwid.length > 12
            ? '${globalHwid.substring(0, 12)}…'
            : globalHwid;

        return AlertDialog(
          title: const Text('Редактировать подписку'),
          content: SizedBox(
            width: 440,
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  TextField(
                    controller: nameCtrl,
                    decoration: const InputDecoration(
                      labelText: 'Название (опционально)',
                    ),
                  ),
                  const SizedBox(height: Space.md),
                  TextField(
                    controller: urlCtrl,
                    maxLines: 3,
                    minLines: 1,
                    decoration: const InputDecoration(
                      labelText: 'Ссылка на подписку',
                    ),
                  ),
                  const SizedBox(height: Space.md),
                  TextField(
                    controller: hwidCtrl,
                    style: const TextStyle(fontSize: 12.5, fontFamily: 'monospace'),
                    onChanged: (_) => setStateDialog(() {}),
                    decoration: InputDecoration(
                      labelText: 'HWID подписки (X-HWID)',
                      hintText: globalHwid,
                      helperText: hwidCtrl.text.trim().isEmpty
                          ? 'По умолчанию: общий HWID ($shortGlobalHwid)'
                          : 'Индивидуальный HWID для этой подписки',
                      helperMaxLines: 2,
                      suffixIcon: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          IconButton(
                            tooltip: 'Сгенерировать новый случайный HWID',
                            icon: const Icon(Icons.casino_outlined, size: 19),
                            onPressed: () {
                              setStateDialog(() {
                                hwidCtrl.text = AppController.generateRandomHwid();
                              });
                            },
                          ),
                          if (hwidCtrl.text.isNotEmpty)
                            IconButton(
                              tooltip: 'Сбросить на общий HWID устройства',
                              icon: const Icon(Icons.restore_rounded, size: 19),
                              onPressed: () {
                                setStateDialog(() {
                                  hwidCtrl.clear();
                                });
                              },
                            )
                          else
                            IconButton(
                              tooltip: 'Скопировать текущий HWID',
                              icon: const Icon(Icons.copy_rounded, size: 17),
                              onPressed: () {
                                Clipboard.setData(ClipboardData(text: globalHwid));
                                ScaffoldMessenger.maybeOf(context)?.showSnackBar(
                                  const SnackBar(content: Text('HWID скопирован в буфер')),
                                );
                              },
                            ),
                        ],
                      ),
                    ),
                  ),
                  const SizedBox(height: Space.md),
                  Text(
                    'Интервал автообновления',
                    style: Theme.of(ctx).textTheme.titleSmall,
                  ),
                  const SizedBox(height: Space.xs),
                  Wrap(
                    spacing: 6,
                    runSpacing: 6,
                    children: [
                      for (final item in const [
                        (0, 'По умолч.'),
                        (1, '1 ч'),
                        (3, '3 ч'),
                        (6, '6 ч'),
                        (12, '12 ч'),
                        (24, '24 ч'),
                      ])
                        ChoiceChip(
                          label: Text(item.$2),
                          selected: selectedAutoHours == item.$1,
                          onSelected: (_) =>
                              setStateDialog(() => selectedAutoHours = item.$1),
                        ),
                    ],
                  ),
                  const SizedBox(height: Space.md),
                  Text(
                    'Сеть для серверов подписки',
                    style: Theme.of(ctx).textTheme.titleSmall,
                  ),
                  const SizedBox(height: 4),
                  Text(
                    'Позволяет использовать разные подписки для Wi-Fi и мобильной сети при автовыборе.',
                    style: TextStyle(fontSize: 11, color: tokens.faint),
                  ),
                  const SizedBox(height: Space.xs),
                  Wrap(
                    spacing: 6,
                    runSpacing: 6,
                    children: [
                      for (final item in const [
                        ('all', 'Все сети', Icons.public_rounded),
                        ('wifi', 'Только Wi-Fi', Icons.wifi_rounded),
                        ('cellular', 'Мобильная сеть', Icons.signal_cellular_alt_rounded),
                      ])
                        ChoiceChip(
                          avatar: Icon(item.$3, size: 15),
                          label: Text(item.$2),
                          selected: selectedScope == item.$1,
                          onSelected: (_) =>
                              setStateDialog(() => selectedScope = item.$1),
                        ),
                    ],
                  ),
                  const SizedBox(height: Space.md),
                  Text(
                    'Исключить страны из подписки',
                    style: Theme.of(ctx).textTheme.titleSmall,
                  ),
                  const SizedBox(height: 4),
                  Wrap(
                    spacing: 6,
                    runSpacing: 6,
                    children: [
                      for (final c in BalancerSettings.commonCountryFilters)
                        Builder(
                          builder: (_) {
                            final currentTokens = countriesCtrl.text
                                .split(',')
                                .map((s) => s.trim())
                                .where((s) => s.isNotEmpty)
                                .toList();
                            final isSelected = currentTokens.any(
                              (x) => x.toUpperCase() == c.$1,
                            );
                            return FilterChip(
                              label: Text(
                                '${c.$2} ${c.$1}',
                                style: const TextStyle(fontSize: 11.5),
                              ),
                              tooltip: c.$3,
                              selected: isSelected,
                              onSelected: (on) {
                                final next = currentTokens
                                    .where((x) => x.toUpperCase() != c.$1)
                                    .toList();
                                if (on) next.add(c.$1);
                                setStateDialog(() {
                                  countriesCtrl.text = next.join(', ');
                                });
                              },
                            );
                          },
                        ),
                    ],
                  ),
                  const SizedBox(height: Space.xs),
                  TextField(
                    controller: countriesCtrl,
                    onChanged: (_) => setStateDialog(() {}),
                    decoration: const InputDecoration(
                      labelText: 'Коды стран или ключевые слова (через запятую)',
                      hintText: 'Например: RU, KZ, NL, реклама',
                      isDense: true,
                    ),
                  ),
                  const SizedBox(height: Space.sm),
                  Text(
                    'Исключить протоколы',
                    style: Theme.of(ctx).textTheme.titleSmall,
                  ),
                  const SizedBox(height: Space.xs),
                  Wrap(
                    spacing: 6,
                    runSpacing: 6,
                    children: [
                      for (final proto in BalancerSettings.commonProtocolFilters)
                        FilterChip(
                          label: Text(proto.$2, style: const TextStyle(fontSize: 11.5)),
                          selected: selectedExProtos.contains(proto.$1),
                          onSelected: (on) {
                            setStateDialog(() {
                              if (on) {
                                selectedExProtos.add(proto.$1);
                              } else {
                                selectedExProtos.remove(proto.$1);
                              }
                            });
                          },
                        ),
                    ],
                  ),
                  const SizedBox(height: Space.sm),
                  Text(
                    'Фильтр по регулярному выражению (RegExp)',
                    style: Theme.of(ctx).textTheme.titleSmall,
                  ),
                  const SizedBox(height: Space.xs),
                  TextField(
                    controller: includeRegexCtrl,
                    decoration: const InputDecoration(
                      labelText: 'Включить по регулярному выражению / слову',
                      hintText: 'Например: LTE|Whitelist|МТС',
                      isDense: true,
                    ),
                  ),
                  const SizedBox(height: Space.xs),
                  TextField(
                    controller: excludeRegexCtrl,
                    decoration: const InputDecoration(
                      labelText: 'Исключить по регулярному выражению',
                      hintText: 'Например: резерв|тест|expired',
                      isDense: true,
                    ),
                  ),
                ],
              ),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(dialogCtx).pop(),
              child: const Text('Отмена'),
            ),
            FilledButton(
              onPressed: () async {
                final newUrl = urlCtrl.text.trim();
                final newName = nameCtrl.text.trim();
                final newHwid = hwidCtrl.text.trim();
                final exCountries = countriesCtrl.text
                    .split(',')
                    .map((s) => s.trim())
                    .where((s) => s.isNotEmpty)
                    .toList(growable: false);
                final exProtos = selectedExProtos.toList(growable: false);
                final incRx = includeRegexCtrl.text.trim();
                final excRx = excludeRegexCtrl.text.trim();
                Navigator.of(dialogCtx).pop();
                if (newUrl.isNotEmpty) {
                  await controller.editSubscription(
                    sub.id,
                    url: newUrl,
                    name: newName,
                    customHwid: newHwid,
                    networkScope: selectedScope,
                    excludedCountries: exCountries,
                    excludedProtocols: exProtos,
                    autoUpdateHours: selectedAutoHours,
                    includeRegex: incRx,
                    excludeRegex: excRx,
                  );
                }
              },
              child: const Text('Сохранить и обновить'),
            ),
          ],
        );
      },
    ),
  );
  nameCtrl.dispose();
  urlCtrl.dispose();
  hwidCtrl.dispose();
  countriesCtrl.dispose();
  includeRegexCtrl.dispose();
  excludeRegexCtrl.dispose();
}

Future<void> _openCreateGroupDialog(
  BuildContext context,
  AppController controller, {
  String? preselectedSubId,
}) async {
  final saved = await showCombinedGroupDialog(
    context,
    controller,
    preselectedSubId: preselectedSubId,
  );
  if (saved == null || !context.mounted) return;
  final count = controller
      .effectiveProfilesForSubscription(saved, fallbackToAll: false)
      .length;
  ScaffoldMessenger.maybeOf(context)?.showSnackBar(
    SnackBar(
      content: Text('Группа «${saved.name}» создана ($count серв.)'),
      action: SnackBarAction(
        label: 'Выбрать',
        onPressed: () => controller.selectProfile('auto:${saved.id}'),
      ),
    ),
  );
}

/// Диалог создания или редактирования группы серверов (URLTest) с фильтрами или ручным выбором.
Future<SubscriptionEntry?> showCombinedGroupDialog(
  BuildContext context,
  AppController controller, {
  SubscriptionEntry? existingGroup,
  String? preselectedSubId,
}) async {
  final sourceSubs = controller.settings.visibleSubscriptions
      .where((s) => !s.isCombinedGroup)
      .toList(growable: false);
  final standaloneProfiles = controller.settings.profilesForSubscription('');
  final nameCtrl = TextEditingController(
    text: existingGroup?.name.isNotEmpty == true ? existingGroup!.name : 'Новая группа',
  );
  final countriesCtrl = TextEditingController(
    text: existingGroup?.excludedCountries.join(', ') ?? '',
  );
  final includeRegexCtrl = TextEditingController(
    text: existingGroup?.includeRegex ?? '',
  );
  final excludeRegexCtrl = TextEditingController(
    text: existingGroup?.excludeRegex ?? '',
  );
  final serverSearchCtrl = TextEditingController();
  var selectedScope = existingGroup?.networkScope ?? 'all';
  var manualMode = existingGroup != null && existingGroup.selectedProfileIds.isNotEmpty;
  var independentFilters = existingGroup?.independentFilters ?? true;
  final selectedExProtos = <String>{...?existingGroup?.excludedProtocols};
  final manualSelectedIds = <String>{...?existingGroup?.selectedProfileIds};

  final initialMembers = <String>{};
  if (existingGroup != null) {
    if (existingGroup.mergedSubscriptionIds.isNotEmpty) {
      initialMembers.addAll(existingGroup.mergedSubscriptionIds);
    } else if (existingGroup.selectedProfileIds.isNotEmpty) {
      final wanted = existingGroup.selectedProfileIds.toSet();
      for (final p in controller.settings.visibleProfiles) {
        if (wanted.contains(p.id)) {
          initialMembers.add(p.subscriptionId.isEmpty ? '__standalone__' : p.subscriptionId);
        }
      }
    }
  } else if (preselectedSubId != null && preselectedSubId.isNotEmpty) {
    initialMembers.add(preselectedSubId);
  }
  if (initialMembers.isEmpty) {
    for (final s in sourceSubs) {
      initialMembers.add(s.id);
    }
    if (standaloneProfiles.isNotEmpty) {
      initialMembers.add('__standalone__');
    }
  }
  final selectedMembers = initialMembers;

  List<Profile> buildSourcePool() {
    final seen = <String>{};
    final out = <Profile>[];
    for (final m in selectedMembers) {
      final key = m == '__standalone__' ? '' : m;
      for (final p in controller.settings.profilesForSubscription(key)) {
        if (p.server.isNotEmpty && p.type != 'urltest' && seen.add(p.id)) {
          out.add(p);
        }
      }
    }
    return controller.sortProfiles(out);
  }

  List<Profile> filterPool(List<Profile> pool) {
    final exCountries = countriesCtrl.text
        .split(',')
        .map((s) => s.trim())
        .where((s) => s.isNotEmpty)
        .toList(growable: false);
    final exProtos = selectedExProtos.toList(growable: false);
    final incRx = includeRegexCtrl.text.trim();
    final excRx = excludeRegexCtrl.text.trim();
    final balancer = controller.settings.balancer;
    final subById = {for (final s in sourceSubs) s.id: s};

    return pool.where((p) {
      final sub = subById[p.subscriptionId];
      final effCountries = independentFilters
          ? exCountries
          : <String>[
              ...balancer.excludedCountries,
              if (sub != null) ...sub.excludedCountries,
              ...exCountries,
            ];
      final effProtos = independentFilters
          ? exProtos
          : <String>[
              ...balancer.excludedProtocols,
              if (sub != null) ...sub.excludedProtocols,
              ...exProtos,
            ];
      final effInc = independentFilters
          ? <String>[if (incRx.isNotEmpty) incRx]
          : <String>[
              if (balancer.includeRegex.trim().isNotEmpty) balancer.includeRegex.trim(),
              if (sub != null && sub.includeRegex.trim().isNotEmpty) sub.includeRegex.trim(),
              if (incRx.isNotEmpty) incRx,
            ];
      final effExc = independentFilters
          ? <String>[if (excRx.isNotEmpty) excRx]
          : <String>[
              if (balancer.excludeRegex.trim().isNotEmpty) balancer.excludeRegex.trim(),
              if (sub != null && sub.excludeRegex.trim().isNotEmpty) sub.excludeRegex.trim(),
              if (excRx.isNotEmpty) excRx,
            ];
      if (effCountries.isEmpty &&
          effProtos.isEmpty &&
          effInc.isEmpty &&
          effExc.isEmpty) {
        return true;
      }
      return BalancerSettings.matchesFilter(
        p,
        excludedProtocols: effProtos,
        excludedCountries: effCountries,
        includeRegexes: effInc,
        excludeRegexes: effExc,
      );
    }).toList(growable: false);
  }

  final result = await showDialog<SubscriptionEntry>(
    context: context,
    builder: (dialogCtx) => StatefulBuilder(
      builder: (ctx, setStateDialog) {
        final tokens = ctx.tokens;
        final sourcePool = buildSourcePool();
        final filteredPreview = filterPool(sourcePool);
        final poolIds = {for (final p in sourcePool) p.id};
        final visibleManualIds = manualSelectedIds.intersection(poolIds);
        final searchQ = serverSearchCtrl.text.trim().toLowerCase();
        final visibleManualList = searchQ.isEmpty
            ? sourcePool
            : sourcePool
                .where((p) =>
                    p.displayName.toLowerCase().contains(searchQ) ||
                    (p.detectedCountry?.$3.toLowerCase().contains(searchQ) ?? false) ||
                    p.server.toLowerCase().contains(searchQ) ||
                    p.type.toLowerCase().contains(searchQ))
                .toList(growable: false);
        final canSave = manualMode
            ? visibleManualIds.isNotEmpty
            : selectedMembers.isNotEmpty;

        return AlertDialog(
          title: Text(
            existingGroup == null
                ? 'Создать группу серверов (URLTest)'
                : 'Настроить группу серверов',
          ),
          content: SizedBox(
            width: 460,
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    'Группа собирает подвыборку серверов со своим автовыбором (URLTest). '
                    'Её можно назначить на правила, приложения, Wi-Fi или мобильную сеть без дублирования подписки.',
                    style: Theme.of(ctx).textTheme.bodySmall?.copyWith(color: tokens.muted),
                  ),
                  const SizedBox(height: Space.md),
                  TextField(
                    controller: nameCtrl,
                    decoration: const InputDecoration(
                      labelText: 'Название группы',
                      hintText: 'Например: Нейросети или Только RU',
                    ),
                  ),
                  const SizedBox(height: Space.md),
                  Row(
                    children: [
                      Text(
                        'Источники (${selectedMembers.length})',
                        style: Theme.of(ctx).textTheme.titleSmall,
                      ),
                      const Spacer(),
                      TextButton(
                        onPressed: () {
                          setStateDialog(() {
                            final totalAvailable = sourceSubs.length +
                                (standaloneProfiles.isNotEmpty ? 1 : 0);
                            if (selectedMembers.length >= totalAvailable) {
                              selectedMembers.clear();
                            } else {
                              for (final s in sourceSubs) {
                                selectedMembers.add(s.id);
                              }
                              if (standaloneProfiles.isNotEmpty) {
                                selectedMembers.add('__standalone__');
                              }
                            }
                          });
                        },
                        child: const Text('Все / Сброс', style: TextStyle(fontSize: 12)),
                      ),
                    ],
                  ),
                  Container(
                    decoration: BoxDecoration(
                      color: tokens.surface,
                      borderRadius: BorderRadius.circular(8),
                      border: Border.all(color: tokens.line),
                    ),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        for (final s in sourceSubs)
                          Builder(
                            builder: (_) {
                              final count = controller.settings.profilesForSubscription(s.id).length;
                              final label = s.name.isNotEmpty
                                  ? s.name
                                  : (s.isFptnToken
                                      ? 'FPTN'
                                      : (Uri.tryParse(s.url)?.host ?? 'Подписка'));
                              return CheckboxListTile(
                                dense: true,
                                controlAffinity: ListTileControlAffinity.leading,
                                value: selectedMembers.contains(s.id),
                                onChanged: (on) {
                                  setStateDialog(() {
                                    if (on == true) {
                                      selectedMembers.add(s.id);
                                    } else {
                                      selectedMembers.remove(s.id);
                                    }
                                  });
                                },
                                title: Text(
                                  label,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
                                ),
                                subtitle: Text(
                                  '$count серв.',
                                  style: TextStyle(fontSize: 11, color: tokens.muted),
                                ),
                              );
                            },
                          ),
                        if (standaloneProfiles.isNotEmpty)
                          CheckboxListTile(
                            dense: true,
                            controlAffinity: ListTileControlAffinity.leading,
                            value: selectedMembers.contains('__standalone__'),
                            onChanged: (on) {
                              setStateDialog(() {
                                if (on == true) {
                                  selectedMembers.add('__standalone__');
                                } else {
                                  selectedMembers.remove('__standalone__');
                                }
                              });
                            },
                            title: const Text(
                              'Отдельные серверы (без подписки)',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
                            ),
                            subtitle: Text(
                              '${standaloneProfiles.length} серв.',
                              style: TextStyle(fontSize: 11, color: tokens.muted),
                            ),
                          ),
                      ],
                    ),
                  ),
                  const SizedBox(height: Space.md),
                  Text(
                    'Отбор серверов в группу',
                    style: Theme.of(ctx).textTheme.titleSmall,
                  ),
                  const SizedBox(height: Space.xs),
                  Wrap(
                    spacing: 6,
                    runSpacing: 6,
                    children: [
                      ChoiceChip(
                        avatar: const Icon(Icons.filter_alt_outlined, size: 15),
                        label: const Text('По фильтрам', style: TextStyle(fontSize: 12)),
                        selected: !manualMode,
                        onSelected: (_) => setStateDialog(() => manualMode = false),
                      ),
                      ChoiceChip(
                        avatar: const Icon(Icons.checklist_rounded, size: 15),
                        label: const Text('Вручную (галочками)', style: TextStyle(fontSize: 12)),
                        selected: manualMode,
                        onSelected: (_) => setStateDialog(() => manualMode = true),
                      ),
                    ],
                  ),
                  const SizedBox(height: Space.sm),
                  if (!manualMode) ...[
                    SwitchListTile(
                      dense: true,
                      contentPadding: EdgeInsets.zero,
                      value: independentFilters,
                      onChanged: (v) => setStateDialog(() => independentFilters = v),
                      title: const Text(
                        'Независимые фильтры группы',
                        style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
                      ),
                      subtitle: Text(
                        'Не наследовать глобальные исключения и фильтры подписки',
                        style: TextStyle(fontSize: 11, color: tokens.muted),
                      ),
                    ),
                    const SizedBox(height: Space.xs),
                    Text(
                      'Исключить страны в этой группе',
                      style: Theme.of(ctx).textTheme.titleSmall,
                    ),
                    const SizedBox(height: Space.xs),
                    Wrap(
                      spacing: 6,
                      runSpacing: 6,
                      children: [
                        for (final c in BalancerSettings.commonCountryFilters)
                          Builder(
                            builder: (_) {
                              final currentTokens = countriesCtrl.text
                                  .split(',')
                                  .map((s) => s.trim())
                                  .where((s) => s.isNotEmpty)
                                  .toList();
                              final isSelected = currentTokens.any(
                                (x) => x.toUpperCase() == c.$1,
                              );
                              return FilterChip(
                                label: Text(
                                  '${c.$2} ${c.$1}',
                                  style: const TextStyle(fontSize: 11.5),
                                ),
                                tooltip: c.$3,
                                selected: isSelected,
                                onSelected: (on) {
                                  final next = currentTokens
                                      .where((x) => x.toUpperCase() != c.$1)
                                      .toList();
                                  if (on) next.add(c.$1);
                                  setStateDialog(() {
                                    countriesCtrl.text = next.join(', ');
                                  });
                                },
                              );
                            },
                          ),
                      ],
                    ),
                    const SizedBox(height: Space.xs),
                    TextField(
                      controller: countriesCtrl,
                      onChanged: (_) => setStateDialog(() {}),
                      decoration: const InputDecoration(
                        labelText: 'Коды стран или ключевые слова (через запятую)',
                        hintText: 'Например: RU, KZ, NL',
                        isDense: true,
                      ),
                    ),
                    const SizedBox(height: Space.sm),
                    Text(
                      'Исключить протоколы',
                      style: Theme.of(ctx).textTheme.titleSmall,
                    ),
                    const SizedBox(height: Space.xs),
                    Wrap(
                      spacing: 6,
                      runSpacing: 6,
                      children: [
                        for (final proto in BalancerSettings.commonProtocolFilters)
                          FilterChip(
                            label: Text(proto.$2, style: const TextStyle(fontSize: 11.5)),
                            selected: selectedExProtos.contains(proto.$1),
                            onSelected: (on) {
                              setStateDialog(() {
                                if (on) {
                                  selectedExProtos.add(proto.$1);
                                } else {
                                  selectedExProtos.remove(proto.$1);
                                }
                              });
                            },
                          ),
                      ],
                    ),
                    const SizedBox(height: Space.sm),
                    Text(
                      'Фильтр по названию или RegExp',
                      style: Theme.of(ctx).textTheme.titleSmall,
                    ),
                    const SizedBox(height: Space.xs),
                    TextField(
                      controller: includeRegexCtrl,
                      onChanged: (_) => setStateDialog(() {}),
                      decoration: const InputDecoration(
                        labelText: 'Включить только совпадающие (RegExp / слово)',
                        hintText: 'Например: ⭐|LTE|RU',
                        isDense: true,
                      ),
                    ),
                    const SizedBox(height: Space.xs),
                    TextField(
                      controller: excludeRegexCtrl,
                      onChanged: (_) => setStateDialog(() {}),
                      decoration: const InputDecoration(
                        labelText: 'Исключить совпадающие (RegExp / слово)',
                        hintText: 'Например: RU|резерв|тест',
                        isDense: true,
                      ),
                    ),
                    const SizedBox(height: Space.sm),
                    Container(
                      width: double.infinity,
                      padding: const EdgeInsets.all(Space.sm),
                      decoration: BoxDecoration(
                        color: tokens.surface,
                        borderRadius: BorderRadius.circular(8),
                        border: Border.all(
                          color: filteredPreview.isEmpty && sourcePool.isNotEmpty
                              ? tokens.warning
                              : tokens.line,
                        ),
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            children: [
                              Expanded(
                                child: Text(
                                  'Подходит серверов: ${filteredPreview.length} из ${sourcePool.length}',
                                  style: TextStyle(
                                    fontSize: 12,
                                    fontWeight: FontWeight.w600,
                                    color: filteredPreview.isEmpty && sourcePool.isNotEmpty
                                        ? tokens.warning
                                        : tokens.ink,
                                  ),
                                ),
                              ),
                              if (filteredPreview.isNotEmpty)
                                TextButton(
                                  style: TextButton.styleFrom(
                                    visualDensity: VisualDensity.compact,
                                    padding: const EdgeInsets.symmetric(horizontal: 6),
                                  ),
                                  onPressed: () {
                                    setStateDialog(() {
                                      manualSelectedIds
                                        ..clear()
                                        ..addAll(filteredPreview.map((p) => p.id));
                                      manualMode = true;
                                    });
                                  },
                                  child: const Text(
                                    'Уточнить галочками',
                                    style: TextStyle(fontSize: 11.5),
                                  ),
                                ),
                            ],
                          ),
                          if (filteredPreview.isNotEmpty) ...[
                            const SizedBox(height: 4),
                            Text(
                              filteredPreview.take(6).map((p) => p.displayName).join(' · ') +
                                  (filteredPreview.length > 6
                                      ? ' · … ещё ${filteredPreview.length - 6}'
                                      : ''),
                              maxLines: 3,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(fontSize: 11, color: tokens.muted),
                            ),
                          ] else if (sourcePool.isNotEmpty) ...[
                            const SizedBox(height: 4),
                            Text(
                              'По текущим фильтрам не найдено ни одного сервера — при запуске балансировщик откатится на весь список.',
                              style: TextStyle(fontSize: 11, color: tokens.warning),
                            ),
                          ],
                        ],
                      ),
                    ),
                  ] else ...[
                    TextField(
                      controller: serverSearchCtrl,
                      onChanged: (_) => setStateDialog(() {}),
                      decoration: const InputDecoration(
                        labelText: 'Поиск серверов',
                        hintText: 'Название, страна, адрес...',
                        prefixIcon: Icon(Icons.search, size: 18),
                        isDense: true,
                      ),
                    ),
                    const SizedBox(height: Space.xs),
                    Row(
                      children: [
                        Text(
                          'Выбрано: ${visibleManualIds.length} из ${sourcePool.length}',
                          style: TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.w600,
                            color: visibleManualIds.isEmpty ? tokens.warning : tokens.muted,
                          ),
                        ),
                        const Spacer(),
                        TextButton(
                          style: TextButton.styleFrom(visualDensity: VisualDensity.compact),
                          onPressed: visibleManualList.isEmpty
                              ? null
                              : () {
                                  setStateDialog(() {
                                    for (final p in visibleManualList) {
                                      manualSelectedIds.add(p.id);
                                    }
                                  });
                                },
                          child: const Text('Выбрать видимые', style: TextStyle(fontSize: 11.5)),
                        ),
                        TextButton(
                          style: TextButton.styleFrom(visualDensity: VisualDensity.compact),
                          onPressed: visibleManualIds.isEmpty
                              ? null
                              : () => setStateDialog(() => manualSelectedIds.clear()),
                          child: const Text('Снять все', style: TextStyle(fontSize: 11.5)),
                        ),
                      ],
                    ),
                    Container(
                      constraints: const BoxConstraints(maxHeight: 240),
                      decoration: BoxDecoration(
                        color: tokens.surface,
                        borderRadius: BorderRadius.circular(8),
                        border: Border.all(color: tokens.line),
                      ),
                      child: visibleManualList.isEmpty
                          ? Padding(
                              padding: const EdgeInsets.all(Space.md),
                              child: Text(
                                sourcePool.isEmpty
                                    ? 'Выберите хотя бы один источник выше.'
                                    : 'Ничего не найдено по запросу.',
                                style: TextStyle(fontSize: 12, color: tokens.muted),
                              ),
                            )
                          : ListView.builder(
                              shrinkWrap: true,
                              itemCount: visibleManualList.length,
                              itemBuilder: (_, idx) {
                                final p = visibleManualList[idx];
                                final checked = manualSelectedIds.contains(p.id);
                                final ping = controller.pingOf(p.id);
                                final pingStr = ping != null && ping > 0 ? ' · $ping мс' : '';
                                return CheckboxListTile(
                                  dense: true,
                                  controlAffinity: ListTileControlAffinity.leading,
                                  value: checked,
                                  onChanged: (on) {
                                    setStateDialog(() {
                                      if (on == true) {
                                        manualSelectedIds.add(p.id);
                                      } else {
                                        manualSelectedIds.remove(p.id);
                                      }
                                    });
                                  },
                                  title: Text(
                                    p.displayName,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: const TextStyle(fontSize: 12.5, fontWeight: FontWeight.w500),
                                  ),
                                  subtitle: Text(
                                    '${p.fullTransportLabel} · ${p.server}:${p.port}$pingStr',
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(fontSize: 10.5, color: tokens.muted),
                                  ),
                                );
                              },
                            ),
                    ),
                  ],
                  const SizedBox(height: Space.md),
                  Text(
                    'Сеть для этой группы',
                    style: Theme.of(ctx).textTheme.titleSmall,
                  ),
                  const SizedBox(height: Space.xs),
                  Wrap(
                    spacing: 6,
                    runSpacing: 6,
                    children: [
                      for (final opt in const [
                        ('all', 'Все сети', Icons.public_rounded),
                        ('wifi', 'Только Wi-Fi', Icons.wifi_rounded),
                        ('cellular', 'Мобильная (LTE/5G)', Icons.signal_cellular_alt_rounded),
                      ])
                        ChoiceChip(
                          avatar: Icon(opt.$3, size: 15),
                          label: Text(opt.$2, style: const TextStyle(fontSize: 12)),
                          selected: selectedScope == opt.$1,
                          onSelected: (_) => setStateDialog(() => selectedScope = opt.$1),
                        ),
                    ],
                  ),
                ],
              ),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(dialogCtx).pop(),
              child: const Text('Отмена'),
            ),
            FilledButton(
              onPressed: !canSave
                  ? null
                  : () async {
                      final groupName = nameCtrl.text.trim();
                      final members = selectedMembers.toList(growable: false);
                      if (manualMode) {
                        final chosenIds = sourcePool
                            .where((p) => visibleManualIds.contains(p.id))
                            .map((p) => p.id)
                            .toList(growable: false);
                        final saved = await controller.saveCombinedSubscriptionGroup(
                          existingId: existingGroup?.id,
                          name: groupName,
                          memberIds: members,
                          selectedProfileIds: chosenIds,
                          networkScope: selectedScope,
                          excludedCountries: const [],
                          excludedProtocols: const [],
                          includeRegex: '',
                          excludeRegex: '',
                          independentFilters: true,
                          selectAfterCreate: false,
                        );
                        if (dialogCtx.mounted) Navigator.of(dialogCtx).pop(saved);
                      } else {
                        final exCountries = countriesCtrl.text
                            .split(',')
                            .map((s) => s.trim())
                            .where((s) => s.isNotEmpty)
                            .toList(growable: false);
                        final exProtos = selectedExProtos.toList(growable: false);
                        final incRx = includeRegexCtrl.text.trim();
                        final excRx = excludeRegexCtrl.text.trim();
                        final saved = await controller.saveCombinedSubscriptionGroup(
                          existingId: existingGroup?.id,
                          name: groupName,
                          memberIds: members,
                          selectedProfileIds: const [],
                          networkScope: selectedScope,
                          excludedCountries: exCountries,
                          excludedProtocols: exProtos,
                          includeRegex: incRx,
                          excludeRegex: excRx,
                          independentFilters: independentFilters,
                          selectAfterCreate: false,
                        );
                        if (dialogCtx.mounted) Navigator.of(dialogCtx).pop(saved);
                      }
                    },
              child: Text(existingGroup == null ? 'Создать группу' : 'Сохранить'),
            ),
          ],
        );
      },
    ),
  );
  nameCtrl.dispose();
  countriesCtrl.dispose();
  includeRegexCtrl.dispose();
  excludeRegexCtrl.dispose();
  serverSearchCtrl.dispose();
  return result;
}

/// Сворачиваемая карточка заголовка подписки с информацией о трафике и сроке действия.
/// Сами серверы подписки рендерятся лениво через `SliverList.builder` в `ProfilesTab`.
class _CollapsibleSubCard extends StatelessWidget {
  const _CollapsibleSubCard({
    required this.sub,
    required this.controller,
    required this.isCollapsed,
    required this.profiles,
    required this.selectedId,
    required this.onToggleCollapse,
    required this.onToggleSub,
    required this.onRemoveSub,
    required this.onRefreshSub,
    required this.onPingAllSub,
    required this.onSelectProfile,
    required this.onEditSub,
    this.onCreateSubGroup,
    this.dragHandle,
  });

  final SubscriptionEntry sub;
  final AppController controller;
  final bool isCollapsed;
  final List<Profile> profiles;
  final String selectedId;
  final VoidCallback onToggleCollapse;
  final VoidCallback onToggleSub;
  final VoidCallback onRemoveSub;
  final VoidCallback onRefreshSub;
  final VoidCallback onPingAllSub;
  final VoidCallback onEditSub;
  final VoidCallback? onCreateSubGroup;
  final void Function(String id) onSelectProfile;
  final Widget? dragHandle;

  static String _fmtBytes(int b) {
    if (b <= 0) return '0 Б';
    const gb = 1024 * 1024 * 1024;
    const mb = 1024 * 1024;
    if (b >= gb) return '${(b / gb).toStringAsFixed(1)} ГБ';
    if (b >= mb) return '${(b / mb).toStringAsFixed(0)} МБ';
    return '${(b / 1024).toStringAsFixed(0)} КБ';
  }

  static String _fmtExpire(int unixSec) {
    if (unixSec <= 0) return '';
    final dt = DateTime.fromMillisecondsSinceEpoch(unixSec * 1000);
    final days = dt.difference(DateTime.now()).inDays;
    final d = dt.day.toString().padLeft(2, '0');
    final m = dt.month.toString().padLeft(2, '0');
    final y = dt.year;
    if (days < 0) return 'Истекла $d.$m.$y';
    return 'до $d.$m.$y ($days дн.)';
  }

  static String _fmtUpdatedAt(int updatedAtMs) {
    if (updatedAtMs <= 0) return 'не обновлялась';
    final dt = DateTime.fromMillisecondsSinceEpoch(updatedAtMs);
    final now = DateTime.now();
    final hh = dt.hour.toString().padLeft(2, '0');
    final mm = dt.minute.toString().padLeft(2, '0');
    final today = DateTime(now.year, now.month, now.day);
    final targetDay = DateTime(dt.year, dt.month, dt.day);
    final diffDays = today.difference(targetDay).inDays;
    if (diffDays == 0) return 'обн. сегодня в $hh:$mm';
    if (diffDays == 1) return 'обн. вчера в $hh:$mm';
    final d = dt.day.toString().padLeft(2, '0');
    final m = dt.month.toString().padLeft(2, '0');
    if (dt.year == now.year) return 'обн. $d.$m в $hh:$mm';
    return 'обн. $d.$m.${dt.year} в $hh:$mm';
  }

  @override
  Widget build(BuildContext context) {
    final tokens = context.tokens;
    final rawHost = Uri.tryParse(sub.url)?.host ?? sub.url;
    final title = sub.name.isNotEmpty
        ? sub.name
        : (controller.privacyMode ? PrivacyMask.maskServer(rawHost) : rawHost);
    final deadCount = profiles
        .where((p) => (controller.pingOf(p.id) ?? 0) < 0)
        .length;
    final updatedLabel = _fmtUpdatedAt(sub.updatedAt);

    return HairlineCard(
      padding: const EdgeInsets.all(Space.sm),
      child: Column(
        children: [
          FocusableTap(
            borderRadius: BorderRadius.circular(Radii.card),
            onTap: onToggleCollapse,
            child: Padding(
              padding: const EdgeInsets.symmetric(
                horizontal: Space.sm,
                vertical: Space.xs,
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      if (dragHandle != null) ...[
                        dragHandle!,
                        const SizedBox(width: 2),
                      ],
                      Icon(
                        isCollapsed ? Icons.chevron_right : Icons.expand_more,
                        color: tokens.muted,
                        size: 22,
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
                                if (sub.isCombinedGroup) ...[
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
                                      sub.selectedProfileIds.isNotEmpty
                                          ? 'ГРУППА · РУЧНОЙ (${sub.selectedProfileIds.length})'
                                          : (sub.mergedSubscriptionIds.length > 1
                                              ? 'ГРУППА (${sub.mergedSubscriptionIds.length})'
                                              : 'ГРУППА · URLTEST'),
                                      style: TextStyle(
                                        fontSize: 9,
                                        fontWeight: FontWeight.w700,
                                        fontFamily: 'monospace',
                                        color: tokens.accent,
                                      ),
                                    ),
                                  ),
                                ],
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
                                if (sub.networkScope != 'all') ...[
                                  const SizedBox(width: 6),
                                  Container(
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 5,
                                      vertical: 1,
                                    ),
                                    decoration: BoxDecoration(
                                      color: tokens.accent.withValues(alpha: 0.12),
                                      borderRadius: BorderRadius.circular(3),
                                      border: Border.all(
                                        color: tokens.accent.withValues(alpha: 0.35),
                                      ),
                                    ),
                                    child: Text(
                                      sub.networkScope == 'wifi' ? 'Wi-Fi' : 'Мобильная',
                                      style: TextStyle(
                                        fontSize: 9,
                                        fontWeight: FontWeight.w700,
                                        fontFamily: 'monospace',
                                        color: tokens.accent,
                                      ),
                                    ),
                                  ),
                                ],
                                if (sub.customHwid.isNotEmpty) ...[
                                  const SizedBox(width: 6),
                                  Container(
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 5,
                                      vertical: 1,
                                    ),
                                    decoration: BoxDecoration(
                                      color: tokens.raised,
                                      borderRadius: BorderRadius.circular(3),
                                      border: Border.all(color: tokens.line),
                                    ),
                                    child: Text(
                                      'HWID',
                                      style: TextStyle(
                                        fontSize: 9,
                                        fontWeight: FontWeight.w700,
                                        fontFamily: 'monospace',
                                        color: tokens.muted,
                                      ),
                                    ),
                                  ),
                                ],
                                if (sub.activeFilterCount > 0) ...[
                                  const SizedBox(width: 6),
                                  Container(
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 5,
                                      vertical: 1,
                                    ),
                                    decoration: BoxDecoration(
                                      color: tokens.warning.withValues(alpha: 0.12),
                                      borderRadius: BorderRadius.circular(3),
                                      border: Border.all(
                                        color: tokens.warning.withValues(alpha: 0.35),
                                      ),
                                    ),
                                    child: Text(
                                      'Фильтр (${sub.activeFilterCount})',
                                      style: TextStyle(
                                        fontSize: 9,
                                        fontWeight: FontWeight.w700,
                                        fontFamily: 'monospace',
                                        color: tokens.warning,
                                      ),
                                    ),
                                  ),
                                ],
                              ],
                            ),
                            Text(
                              profiles.isEmpty
                                  ? 'нет серверов · $updatedLabel'
                                  : '${profiles.length} серверов · $updatedLabel · ${isCollapsed ? "развернуть" : "свернуть"}',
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
                      Switch(
                        value: sub.enabled,
                        onChanged: (_) => onToggleSub(),
                      ),
                    ],
                  ),
                  if (sub.hasTrafficInfo || sub.expireUnix > 0) ...[
                    const SizedBox(height: 6),
                    if (sub.totalBytes > 0) ...[
                      ClipRRect(
                        borderRadius: BorderRadius.circular(4),
                        child: LinearProgressIndicator(
                          value: sub.usageRatio,
                          minHeight: 5,
                          backgroundColor: tokens.line,
                          valueColor: AlwaysStoppedAnimation<Color>(
                            sub.usageRatio > 0.85 ? tokens.danger : tokens.accent,
                          ),
                        ),
                      ),
                      const SizedBox(height: 4),
                    ],
                    Row(
                      children: [
                        if (sub.hasTrafficInfo)
                          Text(
                            sub.totalBytes > 0
                                ? '${_fmtBytes(sub.usedBytes)} / ${_fmtBytes(sub.totalBytes)}'
                                : 'Использовано: ${_fmtBytes(sub.usedBytes)}',
                            style: TextStyle(
                              fontSize: 11,
                              color: tokens.muted,
                              fontFamily: 'monospace',
                            ),
                          ),
                        const Spacer(),
                        if (sub.expireUnix > 0)
                          Text(
                            _fmtExpire(sub.expireUnix),
                            style: TextStyle(
                              fontSize: 11,
                              color: tokens.muted,
                            ),
                          ),
                      ],
                    ),
                  ],
                  const SizedBox(height: 6),
                  Row(
                    children: [
                      Flexible(
                        child: OutlinedButton.icon(
                          style: OutlinedButton.styleFrom(
                            visualDensity: VisualDensity.compact,
                            padding: const EdgeInsets.symmetric(
                              horizontal: 8,
                              vertical: 4,
                            ),
                          ),
                          onPressed: controller.pingingAll ? null : onPingAllSub,
                          icon: controller.pingingAll
                              ? SizedBox(
                                  width: 12,
                                  height: 12,
                                  child: CircularProgressIndicator(
                                    strokeWidth: 2,
                                    color: tokens.accent,
                                  ),
                                )
                              : const Icon(Icons.network_ping, size: 13),
                          label: const Text(
                            'Пинг всех',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(fontSize: 11),
                          ),
                        ),
                      ),
                      const SizedBox(width: 6),
                      Flexible(
                        child: OutlinedButton.icon(
                          style: OutlinedButton.styleFrom(
                            visualDensity: VisualDensity.compact,
                            padding: const EdgeInsets.symmetric(
                              horizontal: 8,
                              vertical: 4,
                            ),
                          ),
                          onPressed: controller.loadingSubscription ? null : onRefreshSub,
                          icon: controller.loadingSubscription && !sub.isFptnToken
                              ? const SizedBox(
                                  width: 12,
                                  height: 12,
                                  child: CircularProgressIndicator(strokeWidth: 1.8),
                                )
                              : Icon(
                                  sub.isFptnToken ? Icons.tune_rounded : Icons.sync,
                                  size: 13,
                                ),
                          label: Text(
                            sub.isFptnToken
                                ? 'Настройки FPTN'
                                : (controller.loadingSubscription ? 'Обновление...' : 'Обновить'),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(fontSize: 11),
                          ),
                        ),
                      ),
                      const Spacer(),
                      if (deadCount > 0)
                        IconButton(
                          visualDensity: VisualDensity.compact,
                          padding: const EdgeInsets.all(4),
                          constraints: const BoxConstraints(minWidth: 30, minHeight: 30),
                          tooltip: 'Удалить недоступные ($deadCount)',
                          icon: Icon(
                            Icons.cleaning_services_outlined,
                            size: 17,
                            color: tokens.danger,
                          ),
                          onPressed: () =>
                              controller.removeDeadProfiles(subscriptionId: sub.id),
                        ),
                      IconButton(
                        visualDensity: VisualDensity.compact,
                        padding: const EdgeInsets.all(4),
                        constraints: const BoxConstraints(minWidth: 30, minHeight: 30),
                        tooltip: controller.sortByPing
                            ? 'Сортировка по пингу включена'
                            : 'Сортировать по пингу',
                        icon: Icon(
                          Icons.sort_rounded,
                          size: 17,
                          color: controller.sortByPing ? tokens.accent : tokens.muted,
                        ),
                        onPressed: controller.toggleSortByPing,
                      ),
                      if (onCreateSubGroup != null)
                        IconButton(
                          visualDensity: VisualDensity.compact,
                          padding: const EdgeInsets.all(4),
                          constraints: const BoxConstraints(minWidth: 30, minHeight: 30),
                          tooltip: 'Создать группу (URLTest) из этой подписки',
                          icon: const Icon(Icons.workspaces_outline, size: 17),
                          onPressed: onCreateSubGroup,
                        ),
                      IconButton(
                        visualDensity: VisualDensity.compact,
                        padding: const EdgeInsets.all(4),
                        constraints: const BoxConstraints(minWidth: 30, minHeight: 30),
                        tooltip: sub.isCombinedGroup
                            ? 'Настроить группу'
                            : (sub.isFptnToken
                                ? 'Настроить подписку FPTN'
                                : 'Редактировать ссылку'),
                        icon: const Icon(Icons.edit_outlined, size: 17),
                        onPressed: onEditSub,
                      ),
                      IconButton(
                        visualDensity: VisualDensity.compact,
                        padding: const EdgeInsets.all(4),
                        constraints: const BoxConstraints(minWidth: 30, minHeight: 30),
                        tooltip: sub.isCombinedGroup
                            ? 'Удалить группу'
                            : 'Удалить подписку',
                        icon: Icon(
                          Icons.close_outlined,
                          size: 17,
                          color: tokens.faint,
                        ),
                        onPressed: onRemoveSub,
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ),
          if (!isCollapsed) ...[
            if (profiles.isNotEmpty) ...[
              const Divider(height: Space.sm),
              _AutoBalancerTile(
                title: 'Автовыбор (балансировщик)',
                selected: selectedId == 'auto:${sub.id}',
                controller: controller,
                onSelect: () => onSelectProfile('auto:${sub.id}'),
                onConfigure: () => showBalancerSettingsSheet(context, controller),
              ),
            ] else ...[
              const Divider(height: Space.sm),
              Padding(
                padding: const EdgeInsets.all(Space.md),
                child: Column(
                  children: [
                    Row(
                      children: [
                        Icon(Icons.link, size: 16, color: tokens.faint),
                        const SizedBox(width: Space.sm),
                        Expanded(
                          child: Text(
                            controller.privacyMode
                                ? PrivacyMask.maskUrl(sub.url)
                                : sub.url,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 11,
                              color: tokens.faint,
                              fontFamily: 'monospace',
                            ),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: Space.sm),
                    FilledButton.icon(
                      onPressed: onRefreshSub,
                      icon: const Icon(Icons.download, size: 16),
                      label: const Text('Загрузить серверы сейчас'),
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

/// Диалог управления подпиской FPTN: токен, протокольные настройки (обфускация/SNI/MTU/транспорт),
/// фильтры стран и выбор отдельных серверов.
Future<void> showFptnTokenDialog(
  BuildContext context,
  AppController controller,
  String initialToken, {
  SubscriptionEntry? existingSub,
  String? initialName,
}) async {
  final parser = LinkParser();
  final extractedName = parser.extractFptnServiceName(initialToken);
  final nameCtrl = TextEditingController(
    text: (existingSub != null && existingSub.name.isNotEmpty)
        ? existingSub.name
        : ((initialName != null && initialName.isNotEmpty) ? initialName : extractedName),
  );
  final tokenCtrl = TextEditingController(text: initialToken.trim());
  final fptnSniCtrl = TextEditingController(text: existingSub?.fptnSni ?? '');
  final fptnMtuCtrl = TextEditingController(
    text: (existingSub != null && existingSub.fptnMtu > 0)
        ? '${existingSub.fptnMtu}'
        : '',
  );
  final countriesCtrl = TextEditingController(
    text: existingSub?.excludedCountries.join(', ') ?? '',
  );
  final includeRegexCtrl = TextEditingController(
    text: existingSub?.includeRegex ?? '',
  );
  final excludeRegexCtrl = TextEditingController(
    text: existingSub?.excludeRegex ?? '',
  );

  final rawObf = existingSub?.fptnObfuscation.trim() ?? '';
  var fptnObfuscation = Profile.fptnObfuscationOptions.any((o) => o.$1 == rawObf)
      ? rawObf
      : 'tls';
  var fptnNetwork = (existingSub?.fptnNetwork == 'tcp' || existingSub?.fptnNetwork == 'udp')
      ? existingSub!.fptnNetwork
      : '';
  var selectedScope = existingSub?.networkScope ?? 'all';
  var selectBalancer = true;

  var candidates = await controller.parseFptnCandidates(
    initialToken,
    subscriptionId: existingSub?.id ?? '',
  );
  final selectedKeys = <String>{};
  if (existingSub != null && existingSub.selectedServerKeys.isNotEmpty) {
    for (final p in candidates) {
      final k = AppController.fptnServerKey(p);
      if (existingSub.selectedServerKeys.contains(k) ||
          existingSub.selectedServerKeys.contains(p.name)) {
        selectedKeys.add(k);
      }
    }
  }
  if (selectedKeys.isEmpty) {
    for (final p in candidates) {
      selectedKeys.add(AppController.fptnServerKey(p));
    }
  }

  if (!context.mounted) {
    for (final c in [
      nameCtrl,
      tokenCtrl,
      fptnSniCtrl,
      fptnMtuCtrl,
      countriesCtrl,
      includeRegexCtrl,
      excludeRegexCtrl,
    ]) {
      c.dispose();
    }
    return;
  }

  await showDialog<void>(
    context: context,
    builder: (dialogCtx) {
      return StatefulBuilder(
        builder: (ctx, setStateDialog) {
          final tokens = ctx.tokens;
          final hasFiltersInitially = existingSub != null &&
              (existingSub.excludedCountries.isNotEmpty ||
                  existingSub.includeRegex.trim().isNotEmpty ||
                  existingSub.excludeRegex.trim().isNotEmpty);

          Future<void> reloadToken(String nextRaw, {String? fileTitle}) async {
            final trimmed = nextRaw.trim();
            tokenCtrl.text = trimmed;
            final nextCandidates = await controller.parseFptnCandidates(
              trimmed,
              subscriptionId: existingSub?.id ?? '',
            );
            final nextServiceName = parser.extractFptnServiceName(trimmed);
            if (!ctx.mounted) return;
            setStateDialog(() {
              candidates = nextCandidates;
              if (fileTitle != null && fileTitle.isNotEmpty && nameCtrl.text.trim().isEmpty) {
                nameCtrl.text = fileTitle;
              } else if (nextServiceName.isNotEmpty &&
                  (nameCtrl.text.trim().isEmpty || nameCtrl.text.trim() == 'FPTN')) {
                nameCtrl.text = nextServiceName;
              }
              selectedKeys
                ..clear()
                ..addAll(nextCandidates.map(AppController.fptnServerKey));
            });
          }

          return AlertDialog(
            title: Text(
              existingSub != null ? 'Настройки подписки FPTN' : 'Импорт токена FPTN',
            ),
            content: SizedBox(
              width: 460,
              child: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      'Серверы из токена работают как полноценная подписка со своим балансировщиком, '
                      'выбором отдельных нод в группах и общими настройками протокола FPTN.',
                      style: TextStyle(fontSize: 12, color: tokens.muted),
                    ),
                    const SizedBox(height: Space.md),
                    TextField(
                      controller: nameCtrl,
                      decoration: const InputDecoration(
                        labelText: 'Название подписки FPTN',
                        hintText: 'FPTN',
                      ),
                    ),
                    const SizedBox(height: Space.sm),
                    TextField(
                      controller: tokenCtrl,
                      maxLines: 3,
                      minLines: 2,
                      style: const TextStyle(fontSize: 12, fontFamily: 'monospace'),
                      onChanged: (v) => reloadToken(v),
                      decoration: InputDecoration(
                        labelText: 'Токен FPTN (fptn:... / fptnb:... / JSON)',
                        suffixIcon: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            IconButton(
                              tooltip: 'Вставить новый токен из буфера',
                              icon: const Icon(Icons.content_paste_rounded, size: 18),
                              onPressed: () async {
                                final d = await Clipboard.getData(Clipboard.kTextPlain);
                                final txt = d?.text?.trim() ?? '';
                                if (txt.isNotEmpty) {
                                  await reloadToken(txt);
                                }
                              },
                            ),
                            IconButton(
                              tooltip: 'Загрузить из файла (.fptn / .json)',
                              icon: const Icon(Icons.folder_open_rounded, size: 18),
                              onPressed: () async {
                                final picked = await CoreBridge.instance.pickConfigFile();
                                if (picked == null) return;
                                final fn = (picked['name'] ?? '')
                                    .replaceAll(
                                      RegExp(r'\.(fptn|json|txt)$', caseSensitive: false),
                                      '',
                                    )
                                    .trim();
                                await reloadToken(picked['content'] ?? '', fileTitle: fn);
                              },
                            ),
                          ],
                        ),
                      ),
                    ),
                    const SizedBox(height: Space.md),
                    Text(
                      'Настройки протокола FPTN',
                      style: Theme.of(ctx).textTheme.titleSmall,
                    ),
                    const SizedBox(height: Space.xs),
                    DropdownButtonFormField<String>(
                      isExpanded: true,
                      initialValue: fptnObfuscation,
                      decoration: const InputDecoration(
                        labelText: 'Обфускация / Маскировка',
                        isDense: true,
                      ),
                      items: [
                        for (final opt in Profile.fptnObfuscationOptions)
                          DropdownMenuItem(
                            value: opt.$1,
                            child: Text(opt.$2, overflow: TextOverflow.ellipsis),
                          ),
                      ],
                      onChanged: (v) {
                        setStateDialog(() {
                          fptnObfuscation = v ?? 'tls';
                          if (Profile.isFptnRealityMode(fptnObfuscation) &&
                              fptnSniCtrl.text.trim().length < 4) {
                            fptnSniCtrl.text = 'www.cloudflare.com';
                          }
                        });
                      },
                    ),
                    const SizedBox(height: Space.xs),
                    TextField(
                      controller: fptnSniCtrl,
                      onChanged: (_) => setStateDialog(() {}),
                      decoration: InputDecoration(
                        labelText: 'SNI (домен маскировки, опционально)',
                        hintText: 'Например: www.cloudflare.com или yandex.ru',
                        isDense: true,
                        helperText: Profile.isFptnRealityMode(fptnObfuscation) &&
                                (fptnSniCtrl.text.trim().isNotEmpty &&
                                    (fptnSniCtrl.text.trim().length < 4 ||
                                        fptnSniCtrl.text.trim().length > 64))
                            ? 'Для Reality длина SNI должна быть от 4 до 64 символов'
                            : null,
                      ),
                    ),
                    if (Profile.isFptnRealityMode(fptnObfuscation)) ...[
                      const SizedBox(height: 6),
                      Wrap(
                        spacing: 6,
                        runSpacing: 6,
                        children: [
                          for (final preset in Profile.fptnRealitySniPresets)
                            ActionChip(
                              label: Text(preset, style: const TextStyle(fontSize: 11)),
                              onPressed: () =>
                                  setStateDialog(() => fptnSniCtrl.text = preset),
                            ),
                        ],
                      ),
                    ],
                    const SizedBox(height: Space.xs),
                    Row(
                      children: [
                        Expanded(
                          child: TextField(
                            controller: fptnMtuCtrl,
                            keyboardType: TextInputType.number,
                            decoration: const InputDecoration(
                              labelText: 'MTU (опц.)',
                              hintText: '1400',
                              isDense: true,
                            ),
                          ),
                        ),
                        const SizedBox(width: Space.sm),
                        Expanded(
                          child: DropdownButtonFormField<String>(
                            isExpanded: true,
                            initialValue: fptnNetwork,
                            decoration: const InputDecoration(
                              labelText: 'Протоколы',
                              isDense: true,
                            ),
                            items: const [
                              DropdownMenuItem(value: '', child: Text('TCP + UDP')),
                              DropdownMenuItem(value: 'tcp', child: Text('Только TCP')),
                              DropdownMenuItem(value: 'udp', child: Text('Только UDP')),
                            ],
                            onChanged: (v) => setStateDialog(() => fptnNetwork = v ?? ''),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: Space.md),
                    Text(
                      'Сеть для подписки FPTN',
                      style: Theme.of(ctx).textTheme.titleSmall,
                    ),
                    const SizedBox(height: Space.xs),
                    Wrap(
                      spacing: 6,
                      runSpacing: 6,
                      children: [
                        for (final item in const [
                          ('all', 'Все сети', Icons.public_rounded),
                          ('wifi', 'Только Wi-Fi', Icons.wifi_rounded),
                          ('cellular', 'Мобильная сеть', Icons.signal_cellular_alt_rounded),
                        ])
                          ChoiceChip(
                            avatar: Icon(item.$3, size: 15),
                            label: Text(item.$2),
                            selected: selectedScope == item.$1,
                            onSelected: (_) =>
                                setStateDialog(() => selectedScope = item.$1),
                          ),
                      ],
                    ),
                    const SizedBox(height: Space.sm),
                    ExpansionTile(
                      tilePadding: EdgeInsets.zero,
                      initiallyExpanded: hasFiltersInitially,
                      title: Text(
                        'Фильтры стран и RegExp',
                        style: Theme.of(ctx).textTheme.titleSmall,
                      ),
                      children: [
                        Wrap(
                          spacing: 6,
                          runSpacing: 6,
                          children: [
                            for (final c in BalancerSettings.commonCountryFilters)
                              Builder(
                                builder: (_) {
                                  final currentTokens = countriesCtrl.text
                                      .split(',')
                                      .map((s) => s.trim())
                                      .where((s) => s.isNotEmpty)
                                      .toList();
                                  final isSelected = currentTokens.any(
                                    (x) => x.toUpperCase() == c.$1,
                                  );
                                  return FilterChip(
                                    label: Text(
                                      '${c.$2} ${c.$1}',
                                      style: const TextStyle(fontSize: 11.5),
                                    ),
                                    tooltip: c.$3,
                                    selected: isSelected,
                                    onSelected: (on) {
                                      final next = currentTokens
                                          .where((x) => x.toUpperCase() != c.$1)
                                          .toList();
                                      if (on) next.add(c.$1);
                                      setStateDialog(() {
                                        countriesCtrl.text = next.join(', ');
                                      });
                                    },
                                  );
                                },
                              ),
                          ],
                        ),
                        const SizedBox(height: Space.xs),
                        TextField(
                          controller: countriesCtrl,
                          onChanged: (_) => setStateDialog(() {}),
                          decoration: const InputDecoration(
                            labelText: 'Исключить страны (через запятую)',
                            hintText: 'Например: RU, KZ, NL',
                            isDense: true,
                          ),
                        ),
                        const SizedBox(height: Space.xs),
                        TextField(
                          controller: includeRegexCtrl,
                          decoration: const InputDecoration(
                            labelText: 'Включить по RegExp / слову',
                            hintText: 'Например: DE|FI|NL',
                            isDense: true,
                          ),
                        ),
                        const SizedBox(height: Space.xs),
                        TextField(
                          controller: excludeRegexCtrl,
                          decoration: const InputDecoration(
                            labelText: 'Исключить по RegExp / слову',
                            hintText: 'Например: резерв|тест',
                            isDense: true,
                          ),
                        ),
                        const SizedBox(height: Space.xs),
                      ],
                    ),
                    const SizedBox(height: Space.sm),
                    Row(
                      children: [
                        Expanded(
                          child: Text(
                            'Серверы в токене (${selectedKeys.length} из ${candidates.length})',
                            style: Theme.of(ctx).textTheme.titleSmall,
                          ),
                        ),
                        if (candidates.isNotEmpty) ...[
                          TextButton(
                            style: TextButton.styleFrom(
                              visualDensity: VisualDensity.compact,
                              padding: const EdgeInsets.symmetric(horizontal: 8),
                            ),
                            onPressed: () => setStateDialog(() {
                              selectedKeys
                                ..clear()
                                ..addAll(candidates.map(AppController.fptnServerKey));
                            }),
                            child: const Text('Все', style: TextStyle(fontSize: 12)),
                          ),
                          TextButton(
                            style: TextButton.styleFrom(
                              visualDensity: VisualDensity.compact,
                              padding: const EdgeInsets.symmetric(horizontal: 8),
                            ),
                            onPressed: () => setStateDialog(selectedKeys.clear),
                            child: const Text('Сбросить', style: TextStyle(fontSize: 12)),
                          ),
                        ],
                      ],
                    ),
                    const SizedBox(height: 4),
                    if (candidates.isEmpty)
                      Container(
                        width: double.infinity,
                        padding: const EdgeInsets.all(Space.md),
                        decoration: BoxDecoration(
                          color: tokens.raised,
                          borderRadius: BorderRadius.circular(Radii.card),
                          border: Border.all(color: tokens.line),
                        ),
                        child: Text(
                          'Вставьте корректный токен FPTN (fptn:... или fptnb:...), чтобы увидеть список серверов.',
                          style: TextStyle(fontSize: 12, color: tokens.faint),
                        ),
                      )
                    else
                      Container(
                        constraints: const BoxConstraints(maxHeight: 240),
                        decoration: BoxDecoration(
                          color: tokens.raised,
                          borderRadius: BorderRadius.circular(Radii.card),
                          border: Border.all(color: tokens.line),
                        ),
                        child: ListView.separated(
                          shrinkWrap: true,
                          itemCount: candidates.length,
                          separatorBuilder: (_, _) => Divider(height: 1, color: tokens.line),
                          itemBuilder: (_, idx) {
                            final p = candidates[idx];
                            final key = AppController.fptnServerKey(p);
                            final checked = selectedKeys.contains(key);
                            final countryName = p.detectedCountry?.$3;
                            final subParts = <String>[
                              if (countryName != null && countryName.isNotEmpty) countryName,
                              '${p.server}:${p.port}',
                            ];
                            return CheckboxListTile(
                              dense: true,
                              controlAffinity: ListTileControlAffinity.leading,
                              value: checked,
                              onChanged: (v) {
                                setStateDialog(() {
                                  if (v == true) {
                                    selectedKeys.add(key);
                                  } else {
                                    selectedKeys.remove(key);
                                  }
                                });
                              },
                              title: Text(
                                p.displayName,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                  fontSize: 13,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                              subtitle: Text(
                                subParts.join(' · '),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 11,
                                  fontFamily: 'monospace',
                                  color: tokens.faint,
                                ),
                              ),
                            );
                          },
                        ),
                      ),
                    if (candidates.length >= 2) ...[
                      const SizedBox(height: Space.xs),
                      SwitchListTile(
                        contentPadding: EdgeInsets.zero,
                        dense: true,
                        title: const Text(
                          'Активировать балансировщик FPTN после сохранения',
                          style: TextStyle(fontSize: 12.5),
                        ),
                        value: selectBalancer,
                        onChanged: (v) => setStateDialog(() => selectBalancer = v),
                      ),
                    ],
                  ],
                ),
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.of(dialogCtx).pop(),
                child: const Text('Отмена'),
              ),
              FilledButton(
                onPressed: candidates.isEmpty || selectedKeys.isEmpty
                    ? null
                    : () async {
                        final raw = tokenCtrl.text.trim();
                        final customTitle = nameCtrl.text.trim();
                        final keys = Set<String>.from(selectedKeys);
                        final sniVal = fptnSniCtrl.text.trim();
                        final mtuVal = int.tryParse(fptnMtuCtrl.text.trim()) ?? 0;
                        final exCountries = countriesCtrl.text
                            .split(',')
                            .map((s) => s.trim())
                            .where((s) => s.isNotEmpty)
                            .toList(growable: false);
                        final incRx = includeRegexCtrl.text.trim();
                        final excRx = excludeRegexCtrl.text.trim();
                        Navigator.of(dialogCtx).pop();
                        final added = await controller.importFptnToken(
                          raw,
                          customName: customTitle.isNotEmpty ? customTitle : null,
                          selectedServerKeys: keys,
                          targetSubId: existingSub?.id,
                          networkScope: selectedScope,
                          fptnObfuscation: fptnObfuscation,
                          fptnSni: sniVal,
                          fptnMtu: (mtuVal >= 576 && mtuVal <= 1500) ? mtuVal : 0,
                          fptnNetwork: fptnNetwork,
                          excludedCountries: exCountries,
                          includeRegex: incRx,
                          excludeRegex: excRx,
                          selectBalancer: selectBalancer,
                        );
                        if (!context.mounted) return;
                        ScaffoldMessenger.maybeOf(context)?.showSnackBar(
                          SnackBar(
                            content: Text(
                              added > 0
                                  ? 'Подписка FPTN сохранена: серверов — $added'
                                  : (controller.lastError.isNotEmpty
                                      ? controller.lastError
                                      : 'Не удалось обновить токен FPTN'),
                            ),
                          ),
                        );
                      },
                child: Text(
                  existingSub != null
                      ? 'Сохранить (${selectedKeys.length})'
                      : 'Добавить (${selectedKeys.length})',
                ),
              ),
            ],
          );
        },
      );
    },
  );
  for (final c in [
    nameCtrl,
    tokenCtrl,
    fptnSniCtrl,
    fptnMtuCtrl,
    countriesCtrl,
    includeRegexCtrl,
    excludeRegexCtrl,
  ]) {
    c.dispose();
  }
}

/// Панель настройки нативного балансировщика tachyon-core 0.3.9.
Future<void> showBalancerSettingsSheet(
  BuildContext context,
  AppController controller,
) async {
  await showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    backgroundColor: Colors.transparent,
    builder: (sheetCtx) {
      return StatefulBuilder(
        builder: (ctx, setStateModal) {
          final tokens = ctx.tokens;
          final current = controller.settings.balancer;
          final runtimeStatus = controller.activeBalancerStatus;
          final winner = controller.activeBalancerWinner;

          Future<void> updateBalancer(BalancerSettings next) async {
            await controller.setBalancer(next);
            if (ctx.mounted) setStateModal(() {});
          }

          return DraggableScrollableSheet(
            initialChildSize: 0.78,
            minChildSize: 0.45,
            maxChildSize: 0.94,
            expand: false,
            builder: (ctx, scrollCtrl) {
              return Container(
                decoration: BoxDecoration(
                  color: tokens.surface,
                  borderRadius: const BorderRadius.vertical(top: Radius.circular(16)),
                  border: Border.all(color: tokens.line),
                ),
                child: Column(
                  children: [
                    const SizedBox(height: 10),
                    Container(
                      width: 36,
                      height: 4,
                      decoration: BoxDecoration(
                        color: tokens.line,
                        borderRadius: BorderRadius.circular(2),
                      ),
                    ),
                    Padding(
                      padding: const EdgeInsets.fromLTRB(Space.lg, Space.md, Space.md, Space.sm),
                      child: Row(
                        children: [
                          Icon(Icons.bolt_rounded, color: tokens.accent, size: 22),
                          const SizedBox(width: Space.sm),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  'Балансировщик tachyon-core 0.3.9',
                                  style: Theme.of(ctx).textTheme.titleMedium?.copyWith(
                                        fontWeight: FontWeight.w700,
                                      ),
                                ),
                                Text(
                                  'Атомарный выбор узла без блокировок (lock-free) и телеметрия EWMA',
                                  style: Theme.of(ctx).textTheme.bodySmall?.copyWith(
                                        fontSize: 11,
                                        color: tokens.faint,
                                      ),
                                ),
                              ],
                            ),
                          ),
                          IconButton(
                            onPressed: () => Navigator.of(sheetCtx).pop(),
                            icon: const Icon(Icons.close, size: 20),
                          ),
                        ],
                      ),
                    ),
                    const Divider(height: 1),
                    Expanded(
                      child: ListView(
                        controller: scrollCtrl,
                        padding: const EdgeInsets.fromLTRB(
                          Space.lg,
                          Space.md,
                          Space.lg,
                          Space.xxl,
                        ),
                        children: [
                          if (runtimeStatus != null) ...[
                            HairlineCard(
                              padding: const EdgeInsets.all(Space.md),
                              child: Row(
                                children: [
                                  Icon(Icons.sensors_rounded, size: 18, color: tokens.success),
                                  const SizedBox(width: Space.sm),
                                  Expanded(
                                    child: Column(
                                      crossAxisAlignment: CrossAxisAlignment.start,
                                      children: [
                                        Text(
                                          winner != null
                                              ? 'Активный узел: ${winner.name}'
                                              : 'Текущий тег: ${runtimeStatus.now}',
                                          style: Theme.of(ctx).textTheme.titleSmall?.copyWith(
                                                color: tokens.success,
                                                fontWeight: FontWeight.w600,
                                              ),
                                        ),
                                        const SizedBox(height: 2),
                                        Text(
                                          'Режим ядра: ${runtimeStatus.mode} · Узлов в пуле: ${runtimeStatus.telemetry.length}',
                                          style: TextStyle(
                                            fontSize: 11,
                                            fontFamily: 'monospace',
                                            color: tokens.muted,
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                ],
                              ),
                            ),
                            const SizedBox(height: Space.md),
                          ],
                          const SectionLabel('Мульти-URL балансировщик по сервисам'),
                          HairlineCard(
                            padding: const EdgeInsets.all(Space.md),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Row(
                                  children: [
                                    Icon(
                                      Icons.hub_outlined,
                                      size: 18,
                                      color: current.multiServiceEnabled
                                          ? tokens.accent
                                          : tokens.muted,
                                    ),
                                    const SizedBox(width: Space.sm),
                                    Expanded(
                                      child: Column(
                                        crossAxisAlignment: CrossAxisAlignment.start,
                                        children: [
                                          Text(
                                            'Мульти-URL тест и привязка сервисов',
                                            style: Theme.of(ctx).textTheme.titleSmall?.copyWith(
                                                  fontWeight: FontWeight.w600,
                                                ),
                                          ),
                                          const SizedBox(height: 2),
                                          Text(
                                            'Проверяет серверы по выбранным сервисам и закрепляет наилучший отдельный или общий сервер с минимальной задержкой',
                                            style: TextStyle(fontSize: 11, color: tokens.faint),
                                          ),
                                        ],
                                      ),
                                    ),
                                    Switch(
                                      value: current.multiServiceEnabled,
                                      onChanged: (val) async {
                                        await controller.setMultiServiceBalancerEnabled(val);
                                        if (ctx.mounted) setStateModal(() {});
                                      },
                                    ),
                                  ],
                                ),
                                const SizedBox(height: Space.sm),
                                Wrap(
                                  spacing: 6,
                                  runSpacing: 6,
                                  children: [
                                    for (final svc in BalancerSettings.multiServiceCatalog)
                                      FilterChip(
                                        avatar: Icon(
                                          _multiServiceIcon(svc.id),
                                          size: 14,
                                          color: current.multiServices.contains(svc.id)
                                              ? tokens.accent
                                              : tokens.muted,
                                        ),
                                        label: Text(
                                          svc.title,
                                          style: const TextStyle(fontSize: 11.5),
                                        ),
                                        selected: current.multiServices.contains(svc.id),
                                        onSelected: (_) async {
                                          await controller.toggleMultiBalancerService(svc.id);
                                          if (ctx.mounted) setStateModal(() {});
                                        },
                                      ),
                                  ],
                                ),
                                if (current.multiServiceEnabled) ...[
                                  const SizedBox(height: Space.sm),
                                  SizedBox(
                                    width: double.infinity,
                                    child: OutlinedButton.icon(
                                      onPressed: controller.probingMultiServices
                                          ? null
                                          : () async {
                                              await controller.runMultiServiceUrlTest();
                                              if (ctx.mounted) setStateModal(() {});
                                            },
                                      icon: controller.probingMultiServices
                                          ? SizedBox(
                                              width: 14,
                                              height: 14,
                                              child: CircularProgressIndicator(
                                                strokeWidth: 2,
                                                color: tokens.accent,
                                              ),
                                            )
                                          : const Icon(Icons.network_check_rounded, size: 16),
                                      label: Text(
                                        controller.probingMultiServices
                                            ? 'Проверка отклика сервисов...'
                                            : 'Проверить выбранные сервисы',
                                        style: const TextStyle(fontSize: 12),
                                      ),
                                    ),
                                  ),
                                  const SizedBox(height: Space.sm),
                                  MultiServiceBalancerCard(
                                    controller: controller,
                                    compactHeader: true,
                                    onChanged: () {
                                      if (ctx.mounted) setStateModal(() {});
                                    },
                                  ),
                                ],
                              ],
                            ),
                          ),
                          const SizedBox(height: Space.md),
                          const SectionLabel('Алгоритм выбора узла'),
                          for (final opt in BalancerSettings.modes) ...[
                            HairlineCard(
                              onTap: () => updateBalancer(current.copyWith(mode: opt.id)),
                              padding: const EdgeInsets.symmetric(
                                horizontal: Space.md,
                                vertical: Space.sm,
                              ),
                              child: Row(
                                children: [
                                  Icon(
                                    current.modeOption == opt
                                        ? Icons.radio_button_checked
                                        : Icons.radio_button_unchecked,
                                    size: 18,
                                    color: current.modeOption == opt
                                        ? tokens.accent
                                        : tokens.muted,
                                  ),
                                  const SizedBox(width: Space.sm),
                                  Expanded(
                                    child: Column(
                                      crossAxisAlignment: CrossAxisAlignment.start,
                                      children: [
                                        Row(
                                          children: [
                                            Flexible(
                                              child: Text(
                                                opt.title,
                                                style: Theme.of(ctx).textTheme.titleSmall?.copyWith(
                                                      color: current.modeOption == opt
                                                          ? tokens.accent
                                                          : tokens.ink,
                                                      fontWeight: FontWeight.w600,
                                                    ),
                                              ),
                                            ),
                                            const SizedBox(width: 6),
                                            Container(
                                              padding: const EdgeInsets.symmetric(
                                                horizontal: 5,
                                                vertical: 1,
                                              ),
                                              decoration: BoxDecoration(
                                                color: tokens.raised,
                                                borderRadius: BorderRadius.circular(3),
                                                border: Border.all(color: tokens.line),
                                              ),
                                              child: Text(
                                                opt.shortBadge,
                                                style: TextStyle(
                                                  fontSize: 9.5,
                                                  fontWeight: FontWeight.w700,
                                                  fontFamily: 'monospace',
                                                  color: current.modeOption == opt
                                                      ? tokens.accent
                                                      : tokens.muted,
                                                ),
                                              ),
                                            ),
                                          ],
                                        ),
                                        const SizedBox(height: 2),
                                        Text(
                                          opt.subtitle,
                                          style: Theme.of(ctx).textTheme.bodySmall?.copyWith(
                                                fontSize: 11,
                                                color: tokens.faint,
                                              ),
                                        ),
                                      ],
                                    ),
                                  ),
                                ],
                              ),
                            ),
                            const SizedBox(height: 6),
                          ],
                          const SizedBox(height: Space.md),
                          const SectionLabel('Параметры пула и переключения'),
                          HairlineCard(
                            padding: const EdgeInsets.all(Space.md),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  'Кандидатов в активном пуле (Top-N)',
                                  style: Theme.of(ctx).textTheme.titleSmall,
                                ),
                                const SizedBox(height: 4),
                                Text(
                                  'Ограничивает выбор N самыми быстрыми и стабильными серверами.',
                                  style: TextStyle(fontSize: 11, color: tokens.faint),
                                ),
                                const SizedBox(height: Space.sm),
                                Wrap(
                                  spacing: 6,
                                  runSpacing: 6,
                                  children: [
                                    for (final n in const [2, 3, 4, 6, 8, 12])
                                      ChoiceChip(
                                        label: Text('Top-$n'),
                                        selected: current.pool == n,
                                        onSelected: (_) =>
                                            updateBalancer(current.copyWith(pool: n)),
                                      ),
                                  ],
                                ),
                                const Divider(height: Space.lg),
                                Text(
                                  'Допуск гистерезиса по задержке',
                                  style: Theme.of(ctx).textTheme.titleSmall,
                                ),
                                const SizedBox(height: 4),
                                Text(
                                  'Защищает от лишних переключений при небольших колебаниях пинга.',
                                  style: TextStyle(fontSize: 11, color: tokens.faint),
                                ),
                                const SizedBox(height: Space.sm),
                                Wrap(
                                  spacing: 6,
                                  runSpacing: 6,
                                  children: [
                                    for (final ms in const [30, 50, 80, 120, 200])
                                      ChoiceChip(
                                        label: Text('$ms мс'),
                                        selected: current.poolTolerance == ms,
                                        onSelected: (_) => updateBalancer(
                                          current.copyWith(
                                            tolerance: ms,
                                            poolTolerance: ms,
                                          ),
                                        ),
                                      ),
                                  ],
                                ),
                                const Divider(height: Space.lg),
                                Text(
                                  'Интервал проверки доступности',
                                  style: Theme.of(ctx).textTheme.titleSmall,
                                ),
                                const SizedBox(height: Space.sm),
                                Wrap(
                                  spacing: 6,
                                  runSpacing: 6,
                                  children: [
                                    for (final iv in const ['15s', '30s', '1m', '3m', '5m'])
                                      ChoiceChip(
                                        label: Text(iv),
                                        selected: current.interval == iv,
                                        onSelected: (_) =>
                                            updateBalancer(current.copyWith(interval: iv)),
                                      ),
                                  ],
                                ),
                                const Divider(height: Space.lg),
                                Text(
                                  'URL проверки доступности (URL-Test)',
                                  style: Theme.of(ctx).textTheme.titleSmall,
                                ),
                                const SizedBox(height: 4),
                                Text(
                                  current.url,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: 11,
                                    fontFamily: 'monospace',
                                    color: tokens.accent,
                                  ),
                                ),
                                const SizedBox(height: Space.sm),
                                Wrap(
                                  spacing: 6,
                                  runSpacing: 6,
                                  children: [
                                    for (final presetUrl in const [
                                      ('https://www.gstatic.com/generate_204', 'Gstatic (HTTPS)'),
                                      ('http://cp.cloudflare.com/generate_204', 'Cloudflare (HTTP)'),
                                      ('https://cp.cloudflare.com/generate_204', 'Cloudflare (HTTPS)'),
                                      ('http://connectivitycheck.gstatic.com/generate_204', 'Android Check'),
                                    ])
                                      ChoiceChip(
                                        label: Text(presetUrl.$2),
                                        selected: current.url == presetUrl.$1,
                                        onSelected: (_) =>
                                            updateBalancer(current.copyWith(url: presetUrl.$1)),
                                      ),
                                    ActionChip(
                                      avatar: const Icon(Icons.edit_outlined, size: 15),
                                      label: const Text('Свой URL...'),
                                      onPressed: () async {
                                        final urlCtrl = TextEditingController(text: current.url);
                                        final saved = await showDialog<String>(
                                          context: ctx,
                                          builder: (dCtx) => AlertDialog(
                                            title: const Text('Свой URL проверки'),
                                            content: TextField(
                                              controller: urlCtrl,
                                              autofocus: true,
                                              decoration: const InputDecoration(
                                                labelText: 'HTTP/HTTPS адрес (200/204)',
                                                hintText: 'https://www.gstatic.com/generate_204',
                                              ),
                                            ),
                                            actions: [
                                              TextButton(
                                                onPressed: () => Navigator.of(dCtx).pop(),
                                                child: const Text('Отмена'),
                                              ),
                                              FilledButton(
                                                onPressed: () =>
                                                    Navigator.of(dCtx).pop(urlCtrl.text.trim()),
                                                child: const Text('Сохранить'),
                                              ),
                                            ],
                                          ),
                                        );
                                        urlCtrl.dispose();
                                        if (saved != null &&
                                            (saved.startsWith('http://') ||
                                                saved.startsWith('https://') ||
                                                AppController.isEncryptedSubscriptionLink(saved))) {
                                          updateBalancer(current.copyWith(url: saved));
                                        }
                                      },
                                    ),
                                  ],
                                ),
                                if (current.modeOption.id == 'sticky') ...[
                                  const Divider(height: Space.lg),
                                  Text(
                                    'Ключи консистентного хеширования (Sticky)',
                                    style: Theme.of(ctx).textTheme.titleSmall,
                                  ),
                                  const SizedBox(height: 4),
                                  Text(
                                    'Закрепляет сессии одного сайта или IP за одним и тем же выходным узлом.',
                                    style: TextStyle(fontSize: 11, color: tokens.faint),
                                  ),
                                  const SizedBox(height: Space.sm),
                                  Wrap(
                                    spacing: 6,
                                    runSpacing: 6,
                                    children: [
                                      for (final entry in const [
                                        ('domain', 'Домен (SNI)'),
                                        ('dest_ip', 'IP назначения'),
                                        ('dest_port', 'Порт'),
                                        ('source_ip', 'IP источника'),
                                      ])
                                        FilterChip(
                                          label: Text(entry.$2),
                                          selected: current.stickyHash.contains(entry.$1),
                                          onSelected: (on) {
                                            final next = [...current.stickyHash];
                                            if (on) {
                                              if (!next.contains(entry.$1)) {
                                                next.add(entry.$1);
                                              }
                                            } else if (next.length > 1) {
                                              next.remove(entry.$1);
                                            }
                                            updateBalancer(
                                              current.copyWith(stickyHash: next),
                                            );
                                          },
                                        ),
                                    ],
                                  ),
                                ],
                                if (current.modeOption.id == 'quota') ...[
                                  const Divider(height: Space.lg),
                                  Text(
                                    'Квота трафика на один узел (МБ)',
                                    style: Theme.of(ctx).textTheme.titleSmall,
                                  ),
                                  const SizedBox(height: Space.sm),
                                  Wrap(
                                    spacing: 6,
                                    runSpacing: 6,
                                    children: [
                                      for (final mib in const [100, 256, 512, 1024, 2048])
                                        ChoiceChip(
                                          label: Text('$mib МБ'),
                                          selected: current.quotaMib == mib,
                                          onSelected: (_) =>
                                              updateBalancer(current.copyWith(quotaMib: mib)),
                                        ),
                                    ],
                                  ),
                                ],
                              ],
                            ),
                          ),
                          const SizedBox(height: Space.md),
                          const SectionLabel('Фильтр исключения стран и протоколов'),
                          HairlineCard(
                            padding: const EdgeInsets.all(Space.md),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Row(
                                  children: [
                                    Expanded(
                                      child: Text(
                                        'Исключить страны',
                                        style: Theme.of(ctx).textTheme.titleSmall,
                                      ),
                                    ),
                                    if (current.excludedCountries.isNotEmpty)
                                      TextButton(
                                        onPressed: () => updateBalancer(
                                          current.copyWith(excludedCountries: const []),
                                        ),
                                        child: const Text('Сбросить'),
                                      ),
                                  ],
                                ),
                                Text(
                                  'Отмеченные страны и ключевые слова исключаются из списка серверов и автовыбора.',
                                  style: TextStyle(fontSize: 11, color: tokens.faint),
                                ),
                                const SizedBox(height: Space.sm),
                                Wrap(
                                  spacing: 6,
                                  runSpacing: 6,
                                  children: [
                                    for (final c in BalancerSettings.commonCountryFilters)
                                      FilterChip(
                                        label: Text(
                                          '${c.$2} ${c.$1}',
                                          style: const TextStyle(fontSize: 11.5),
                                        ),
                                        tooltip: c.$3,
                                        selected: current.excludedCountries.any(
                                          (x) => x.toUpperCase() == c.$1,
                                        ),
                                        onSelected: (on) {
                                          final next = current.excludedCountries
                                              .where((x) => x.toUpperCase() != c.$1)
                                              .toList();
                                          if (on) next.add(c.$1);
                                          updateBalancer(
                                            current.copyWith(excludedCountries: next),
                                          );
                                        },
                                      ),
                                    ActionChip(
                                      avatar: const Icon(Icons.add_rounded, size: 15),
                                      label: const Text('Свои слова...'),
                                      onPressed: () async {
                                        final ctrl = TextEditingController(
                                          text: current.excludedCountries.join(', '),
                                        );
                                        final res = await showDialog<String>(
                                          context: ctx,
                                          builder: (dCtx) => AlertDialog(
                                            title: const Text('Исключить страны / слова'),
                                            content: TextField(
                                              controller: ctrl,
                                              autofocus: true,
                                              decoration: const InputDecoration(
                                                labelText: 'Коды стран или слова через запятую',
                                                hintText: 'RU, KZ, BY, реклама, vip',
                                              ),
                                            ),
                                            actions: [
                                              TextButton(
                                                onPressed: () => Navigator.of(dCtx).pop(),
                                                child: const Text('Отмена'),
                                              ),
                                              FilledButton(
                                                onPressed: () =>
                                                    Navigator.of(dCtx).pop(ctrl.text),
                                                child: const Text('Применить'),
                                              ),
                                            ],
                                          ),
                                        );
                                        ctrl.dispose();
                                        if (res != null) {
                                          final parsed = res
                                              .split(',')
                                              .map((s) => s.trim())
                                              .where((s) => s.isNotEmpty)
                                              .toList(growable: false);
                                          updateBalancer(
                                            current.copyWith(excludedCountries: parsed),
                                          );
                                        }
                                      },
                                    ),
                                  ],
                                ),
                                const Divider(height: Space.lg),
                                Row(
                                  children: [
                                    Expanded(
                                      child: Text(
                                        'Исключить протоколы',
                                        style: Theme.of(ctx).textTheme.titleSmall,
                                      ),
                                    ),
                                    if (current.excludedProtocols.isNotEmpty)
                                      TextButton(
                                        onPressed: () => updateBalancer(
                                          current.copyWith(excludedProtocols: const []),
                                        ),
                                        child: const Text('Сбросить'),
                                      ),
                                  ],
                                ),
                                const SizedBox(height: Space.sm),
                                Wrap(
                                  spacing: 6,
                                  runSpacing: 6,
                                  children: [
                                    for (final proto in BalancerSettings.commonProtocolFilters)
                                      FilterChip(
                                        label: Text(
                                          proto.$2,
                                          style: const TextStyle(fontSize: 11.5),
                                        ),
                                        selected: current.excludedProtocols.contains(proto.$1),
                                        onSelected: (on) {
                                          final next = current.excludedProtocols
                                              .where((x) => x != proto.$1)
                                              .toList();
                                          if (on) next.add(proto.$1);
                                          updateBalancer(
                                            current.copyWith(excludedProtocols: next),
                                          );
                                        },
                                      ),
                                  ],
                                ),
                                const Divider(height: Space.lg),
                                Row(
                                  children: [
                                    Expanded(
                                      child: Text(
                                        'Фильтр по регулярному выражению (RegExp)',
                                        style: Theme.of(ctx).textTheme.titleSmall,
                                      ),
                                    ),
                                    if (current.includeRegex.isNotEmpty ||
                                        current.excludeRegex.isNotEmpty)
                                      TextButton(
                                        onPressed: () => updateBalancer(
                                          current.copyWith(
                                            includeRegex: '',
                                            excludeRegex: '',
                                          ),
                                        ),
                                        child: const Text('Сбросить'),
                                      ),
                                  ],
                                ),
                                const SizedBox(height: 4),
                                Text(
                                  'Позволяет оставить только серверы с нужным словом/шаблоном (например, для мобильной сети) или скрыть лишние.',
                                  style: TextStyle(fontSize: 11, color: tokens.faint),
                                ),
                                const SizedBox(height: Space.sm),
                                Wrap(
                                  spacing: 6,
                                  runSpacing: 6,
                                  children: [
                                    ActionChip(
                                      avatar: Icon(
                                        Icons.check_circle_outline_rounded,
                                        size: 15,
                                        color: current.includeRegex.isNotEmpty
                                            ? tokens.accent
                                            : tokens.muted,
                                      ),
                                      label: Text(
                                        current.includeRegex.isNotEmpty
                                            ? 'Включить: ${current.includeRegex}'
                                            : 'Включить по RegExp...',
                                      ),
                                      onPressed: () async {
                                        final ctrl = TextEditingController(
                                          text: current.includeRegex,
                                        );
                                        final res = await showDialog<String>(
                                          context: ctx,
                                          builder: (dCtx) => AlertDialog(
                                            title: const Text('Включить по регулярному выражению'),
                                            content: TextField(
                                              controller: ctrl,
                                              autofocus: true,
                                              decoration: const InputDecoration(
                                                labelText: 'Шаблон RegExp или ключевое слово',
                                                hintText: 'Например: LTE|Whitelist|МТС',
                                              ),
                                            ),
                                            actions: [
                                              TextButton(
                                                onPressed: () => Navigator.of(dCtx).pop(),
                                                child: const Text('Отмена'),
                                              ),
                                              FilledButton(
                                                onPressed: () =>
                                                    Navigator.of(dCtx).pop(ctrl.text.trim()),
                                                child: const Text('Применить'),
                                              ),
                                            ],
                                          ),
                                        );
                                        ctrl.dispose();
                                        if (res != null) {
                                          updateBalancer(current.copyWith(includeRegex: res));
                                        }
                                      },
                                    ),
                                    ActionChip(
                                      avatar: Icon(
                                        Icons.remove_circle_outline_rounded,
                                        size: 15,
                                        color: current.excludeRegex.isNotEmpty
                                            ? tokens.accent
                                            : tokens.muted,
                                      ),
                                      label: Text(
                                        current.excludeRegex.isNotEmpty
                                            ? 'Исключить: ${current.excludeRegex}'
                                            : 'Исключить по RegExp...',
                                      ),
                                      onPressed: () async {
                                        final ctrl = TextEditingController(
                                          text: current.excludeRegex,
                                        );
                                        final res = await showDialog<String>(
                                          context: ctx,
                                          builder: (dCtx) => AlertDialog(
                                            title: const Text('Исключить по регулярному выражению'),
                                            content: TextField(
                                              controller: ctrl,
                                              autofocus: true,
                                              decoration: const InputDecoration(
                                                labelText: 'Шаблон RegExp или ключевое слово',
                                                hintText: 'Например: резерв|тест|expired',
                                              ),
                                            ),
                                            actions: [
                                              TextButton(
                                                onPressed: () => Navigator.of(dCtx).pop(),
                                                child: const Text('Отмена'),
                                              ),
                                              FilledButton(
                                                onPressed: () =>
                                                    Navigator.of(dCtx).pop(ctrl.text.trim()),
                                                child: const Text('Применить'),
                                              ),
                                            ],
                                          ),
                                        );
                                        ctrl.dispose();
                                        if (res != null) {
                                          updateBalancer(current.copyWith(excludeRegex: res));
                                        }
                                      },
                                    ),
                                  ],
                                ),
                              ],
                            ),
                          ),
                          const SizedBox(height: Space.md),
                          _NetworkListsSummaryTile(
                            controller: controller,
                            onTap: () {
                              Navigator.of(sheetCtx).pop();
                              showNetworkListsSheet(context, controller);
                            },
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              );
            },
          );
        },
      );
    },
  );
}

String _resolveProfileTargetLabel(AppController controller, String id) {
  if (id.isEmpty) return 'Не менять';
  if (id == 'auto:all') return 'Автовыбор (все серверы)';
  if (id.startsWith('auto:')) {
    final subId = id.substring(5);
    for (final s in controller.settings.visibleSubscriptions) {
      if (s.id == subId) {
        final name = s.name.isNotEmpty
            ? s.name
            : (AppController.isEncryptedSubscriptionLink(s.url)
                ? 'Зашифрованная подписка'
                : (Uri.tryParse(s.url)?.host ?? 'подписка'));
        return 'Автовыбор ($name)';
      }
    }
    return 'Автовыбор (подписка)';
  }
  for (final p in controller.settings.visibleProfiles) {
    if (p.id == id) return p.displayName;
  }
  return 'Не менять';
}

/// Компактная плитка состояния списков серверов для Wi-Fi и мобильной сети.
class _NetworkListsSummaryTile extends StatelessWidget {
  const _NetworkListsSummaryTile({
    required this.controller,
    required this.onTap,
  });

  final AppController controller;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final tokens = context.tokens;
    final wifiId = controller.settings.wifiProfileId;
    final cellId = controller.settings.cellularProfileId;
    final scopedSubs = controller.settings.visibleSubscriptions
        .where((s) => s.networkScope != 'all')
        .length;
    final scopedProfs = controller.settings.visibleProfiles
        .where((p) => p.networkScope != 'all')
        .length;
    final isConfigured =
        wifiId.isNotEmpty || cellId.isNotEmpty || scopedSubs > 0 || scopedProfs > 0;

    final String subtitle;
    if (wifiId.isNotEmpty || cellId.isNotEmpty) {
      subtitle =
          'Wi-Fi: ${_resolveProfileTargetLabel(controller, wifiId)} · Мобильная: ${_resolveProfileTargetLabel(controller, cellId)}';
    } else if (scopedSubs > 0 || scopedProfs > 0) {
      subtitle =
          'Размечено по сети: подписок — $scopedSubs, отдельных серверов — $scopedProfs';
    } else {
      subtitle = 'Настроить отдельные подписки или серверы для мобильной сети и Wi-Fi';
    }

    return HairlineCard(
      onTap: onTap,
      padding: const EdgeInsets.symmetric(
        horizontal: Space.md,
        vertical: Space.sm,
      ),
      child: Row(
        children: [
          Icon(
            Icons.swap_calls_rounded,
            size: 18,
            color: isConfigured ? tokens.accent : tokens.muted,
          ),
          const SizedBox(width: Space.sm),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  'Списки серверов для Wi-Fi и Мобильной сети',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: Theme.of(context).textTheme.titleSmall?.copyWith(
                        fontWeight: FontWeight.w600,
                        color: isConfigured ? tokens.accent : tokens.ink,
                      ),
                ),
                const SizedBox(height: 2),
                Text(
                  subtitle,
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
          Icon(Icons.chevron_right_rounded, size: 18, color: tokens.muted),
        ],
      ),
    );
  }
}

/// Панель настройки отдельных списков серверов и автопереключения для Wi-Fi и Мобильной сети.
Future<void> showNetworkListsSheet(
  BuildContext context,
  AppController controller,
) async {
  await showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    backgroundColor: Colors.transparent,
    builder: (sheetCtx) {
      return StatefulBuilder(
        builder: (ctx, setStateModal) {
          final tokens = ctx.tokens;
          final settings = controller.settings;
          final subs = settings.visibleSubscriptions;
          final profiles = settings.visibleProfiles;

          final options = <(String, String)>[
            ('', 'Не менять автоматически'),
            if (profiles.length >= 2)
              ('auto:all', 'Глобальный балансировщик (все серверы)'),
            for (final s in subs)
              (
                'auto:${s.id}',
                '${s.isCombinedGroup ? 'Группа' : 'Подписка'} (URLTest): '
                    '${s.name.isNotEmpty ? s.name : (Uri.tryParse(s.url)?.host ?? s.url)} '
                    '(${controller.effectiveProfilesForSubscription(s).length} серв.)',
              ),
            for (final p in profiles) (p.id, 'Сервер: ${p.displayName}'),
          ];

          String safeValue(String raw) =>
              options.any((o) => o.$1 == raw) ? raw : '';

          return DraggableScrollableSheet(
            initialChildSize: 0.72,
            minChildSize: 0.45,
            maxChildSize: 0.92,
            expand: false,
            builder: (ctx, scrollCtrl) {
              return Container(
                decoration: BoxDecoration(
                  color: tokens.surface,
                  borderRadius: const BorderRadius.vertical(top: Radius.circular(16)),
                  border: Border.all(color: tokens.line),
                ),
                child: Column(
                  children: [
                    const SizedBox(height: 10),
                    Container(
                      width: 36,
                      height: 4,
                      decoration: BoxDecoration(
                        color: tokens.line,
                        borderRadius: BorderRadius.circular(2),
                      ),
                    ),
                    Padding(
                      padding: const EdgeInsets.fromLTRB(
                        Space.lg,
                        Space.md,
                        Space.md,
                        Space.sm,
                      ),
                      child: Row(
                        children: [
                          Icon(Icons.swap_calls_rounded, color: tokens.accent, size: 22),
                          const SizedBox(width: Space.sm),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  'Списки серверов по типу сети',
                                  style: Theme.of(ctx).textTheme.titleMedium?.copyWith(
                                        fontWeight: FontWeight.w700,
                                      ),
                                ),
                                Text(
                                  'Отдельные подписки и автовыбор для Мобильной сети и Wi-Fi',
                                  style: Theme.of(ctx).textTheme.bodySmall?.copyWith(
                                        fontSize: 11,
                                        color: tokens.faint,
                                      ),
                                ),
                              ],
                            ),
                          ),
                          IconButton(
                            onPressed: () => Navigator.of(sheetCtx).pop(),
                            icon: const Icon(Icons.close, size: 20),
                          ),
                        ],
                      ),
                    ),
                    const Divider(height: 1),
                    Expanded(
                      child: ListView(
                        controller: scrollCtrl,
                        padding: const EdgeInsets.fromLTRB(
                          Space.lg,
                          Space.md,
                          Space.lg,
                          Space.xxl,
                        ),
                        children: [
                          const SectionLabel('Автовыбор списка при смене сети'),
                          HairlineCard(
                            padding: const EdgeInsets.all(Space.md),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Row(
                                  children: [
                                    Icon(Icons.wifi_rounded, size: 17, color: tokens.accent),
                                    const SizedBox(width: 8),
                                    Text(
                                      'Сеть Wi-Fi',
                                      style: Theme.of(ctx).textTheme.titleSmall?.copyWith(
                                            fontWeight: FontWeight.w600,
                                          ),
                                    ),
                                  ],
                                ),
                                const SizedBox(height: Space.xs),
                                DropdownButtonFormField<String>(
                                  initialValue: safeValue(settings.wifiProfileId),
                                  isExpanded: true,
                                  items: [
                                    for (final opt in options)
                                      DropdownMenuItem<String>(
                                        value: opt.$1,
                                        child: Text(
                                          opt.$2,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: const TextStyle(fontSize: 13),
                                        ),
                                      ),
                                  ],
                                  onChanged: (val) async {
                                    if (val == null) return;
                                    await controller.setNetworkProfiles(wifiProfileId: val);
                                    if (ctx.mounted) setStateModal(() {});
                                  },
                                ),
                                const Divider(height: Space.lg),
                                Row(
                                  children: [
                                    Icon(
                                      Icons.signal_cellular_alt_rounded,
                                      size: 17,
                                      color: tokens.accent,
                                    ),
                                    const SizedBox(width: 8),
                                    Text(
                                      'Мобильная сеть (LTE / 5G)',
                                      style: Theme.of(ctx).textTheme.titleSmall?.copyWith(
                                            fontWeight: FontWeight.w600,
                                          ),
                                    ),
                                  ],
                                ),
                                const SizedBox(height: Space.xs),
                                DropdownButtonFormField<String>(
                                  initialValue: safeValue(settings.cellularProfileId),
                                  isExpanded: true,
                                  items: [
                                    for (final opt in options)
                                      DropdownMenuItem<String>(
                                        value: opt.$1,
                                        child: Text(
                                          opt.$2,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: const TextStyle(fontSize: 13),
                                        ),
                                      ),
                                  ],
                                  onChanged: (val) async {
                                    if (val == null) return;
                                    await controller.setNetworkProfiles(cellularProfileId: val);
                                    if (ctx.mounted) setStateModal(() {});
                                  },
                                ),
                                if (subs.any((s) => !s.isCombinedGroup) ||
                                    profiles.length >= 2) ...[
                                  const SizedBox(height: Space.md),
                                  SizedBox(
                                    width: double.infinity,
                                    child: OutlinedButton.icon(
                                      style: OutlinedButton.styleFrom(
                                        visualDensity: VisualDensity.compact,
                                        padding: const EdgeInsets.symmetric(
                                          horizontal: Space.md,
                                          vertical: 8,
                                        ),
                                      ),
                                      onPressed: () async {
                                        await showCombinedGroupDialog(ctx, controller);
                                        if (ctx.mounted) setStateModal(() {});
                                      },
                                      icon: const Icon(Icons.workspaces_outline, size: 16),
                                      label: const Text(
                                        'Создать группу серверов (URLTest)',
                                        style: TextStyle(
                                          fontSize: 12.5,
                                          fontWeight: FontWeight.w600,
                                        ),
                                      ),
                                    ),
                                  ),
                                ],
                              ],
                            ),
                          ),
                          if (subs.isNotEmpty) ...[
                            const SizedBox(height: Space.md),
                            const SectionLabel('Фильтр подписок внутри балансировщика'),
                            Text(
                              'Если выбран «Глобальный балансировщик», подписки с пометкой «Только Wi-Fi» '
                              'или «Мобильная» будут автоматически включаться только в соответствующей сети.',
                              style: TextStyle(fontSize: 11, color: tokens.faint),
                            ),
                            const SizedBox(height: Space.sm),
                            for (final sub in subs) ...[
                              HairlineCard(
                                padding: const EdgeInsets.all(Space.md),
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Text(
                                      sub.name.isNotEmpty
                                          ? sub.name
                                          : (controller.privacyMode
                                              ? PrivacyMask.maskServer(
                                                  Uri.tryParse(sub.url)?.host ?? sub.url,
                                                )
                                              : (Uri.tryParse(sub.url)?.host ?? sub.url)),
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: Theme.of(ctx).textTheme.titleSmall?.copyWith(
                                            fontWeight: FontWeight.w600,
                                          ),
                                    ),
                                    const SizedBox(height: Space.xs),
                                    Wrap(
                                      spacing: 6,
                                      runSpacing: 6,
                                      children: [
                                        for (final item in const [
                                          ('all', 'Все сети'),
                                          ('wifi', 'Только Wi-Fi'),
                                          ('cellular', 'Мобильная'),
                                        ])
                                          ChoiceChip(
                                            label: Text(item.$2),
                                            selected: sub.networkScope == item.$1,
                                            onSelected: (_) async {
                                              await controller.editSubscription(
                                                sub.id,
                                                networkScope: item.$1,
                                              );
                                              if (ctx.mounted) setStateModal(() {});
                                            },
                                          ),
                                      ],
                                    ),
                                  ],
                                ),
                              ),
                              const SizedBox(height: 6),
                            ],
                          ],
                        ],
                      ),
                    ),
                  ],
                ),
              );
            },
          );
        },
      );
    },
  );
}

IconData _multiServiceIcon(String serviceId) {
  return switch (serviceId) {
    'youtube' => Icons.play_circle_fill_rounded,
    'telegram' => Icons.send_rounded,
    'discord' => Icons.headset_mic_rounded,
    'instagram' => Icons.camera_alt_outlined,
    'openai' => Icons.auto_awesome_rounded,
    'https' => Icons.language_rounded,
    _ => Icons.public_rounded,
  };
}

String _formatMultiServiceLatency(int ms, {required bool probing}) {
  if (probing && ms <= 0) return '...';
  if (ms <= 0) return '—';
  if (ms < 100) return '$ms мс';
  final sec = (ms / 1000).toStringAsFixed(1).replaceAll('.', ',');
  return '$sec с';
}

String _formatMultiServiceProtocolBadge(Profile? p) {
  if (p == null) return '—';
  final tr = p.transport.trim().toLowerCase();
  final ty = p.type.trim().toLowerCase();
  return switch (tr) {
    'grpc' => 'gRPC',
    'xhttp' || 'splithttp' => 'XHTTP',
    'ws' => 'WS',
    'httpupgrade' => 'HTTPUp',
    'http' || 'h2' => 'H2',
    'quic' => ty == 'naive' ? 'QUIC' : p.type.toUpperCase(),
    _ => p.type.toUpperCase(),
  };
}

/// Карточка мульти-сервисного URL-тест балансировщика (показывает привязанный сервер,
/// задержку и транспорт для каждого выбранного сервиса: YouTube, Telegram, Discord, Instagram, ChatGPT, HTTPS).
class MultiServiceBalancerCard extends StatelessWidget {
  const MultiServiceBalancerCard({
    super.key,
    required this.controller,
    this.compactHeader = false,
    this.onChanged,
  });

  final AppController controller;
  final bool compactHeader;
  final VoidCallback? onChanged;

  @override
  Widget build(BuildContext context) {
    final tokens = context.tokens;
    final bal = controller.settings.balancer;
    final services = bal.multiServices;
    if (!bal.multiServiceEnabled || services.isEmpty) {
      return const SizedBox.shrink();
    }

    final statusMap = controller.serviceBalancerStatus;
    final cands = controller.currentBalancerCandidates();
    final winnerCounts = <String, int>{};
    for (final svcId in services) {
      final st = statusMap[svcId];
      final pid = st?.profile?.id;
      if (pid != null && pid.isNotEmpty) {
        winnerCounts[pid] = (winnerCounts[pid] ?? 0) + 1;
      }
    }

    return HairlineCard(
      padding: EdgeInsets.zero,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (!compactHeader) ...[
            Padding(
              padding: const EdgeInsets.fromLTRB(Space.md, 10, Space.sm, 8),
              child: Row(
                children: [
                  Icon(Icons.hub_outlined, size: 16, color: tokens.accent),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      'Мульти-URL автоподбор по сервисам',
                      style: Theme.of(context).textTheme.bodySmall?.copyWith(
                            fontSize: 11.5,
                            fontWeight: FontWeight.w700,
                            color: tokens.ink,
                          ),
                    ),
                  ),
                  TextButton.icon(
                    style: TextButton.styleFrom(
                      visualDensity: VisualDensity.compact,
                      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                      minimumSize: Size.zero,
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    ),
                    onPressed: controller.probingMultiServices
                        ? null
                        : () => controller.runMultiServiceUrlTest(),
                    icon: controller.probingMultiServices
                        ? SizedBox(
                            width: 12,
                            height: 12,
                            child: CircularProgressIndicator(
                              strokeWidth: 1.8,
                              color: tokens.accent,
                            ),
                          )
                        : Icon(Icons.refresh_rounded, size: 14, color: tokens.accent),
                    label: Text(
                      controller.probingMultiServices ? 'Тест...' : 'Проверить',
                      style: TextStyle(
                        fontSize: 11,
                        fontWeight: FontWeight.w600,
                        color: tokens.accent,
                      ),
                    ),
                  ),
                  IconButton(
                    visualDensity: VisualDensity.compact,
                    padding: const EdgeInsets.all(4),
                    constraints: const BoxConstraints(minWidth: 28, minHeight: 28),
                    tooltip: 'Настройки балансировщика',
                    onPressed: () => showBalancerSettingsSheet(context, controller),
                    icon: Icon(Icons.tune_rounded, size: 16, color: tokens.muted),
                  ),
                ],
              ),
            ),
            const Divider(height: 1),
          ],
          for (var i = 0; i < services.length; i++) ...[
            if (i > 0) const Divider(height: 1),
            Builder(
              builder: (context) {
                final svcId = services[i];
                final spec = BalancerSettings.multiServiceById(svcId);
                final title = spec?.shortLabel ?? svcId.toUpperCase();
                final st = statusMap[svcId];
                final prof = st?.profile ?? (cands.isNotEmpty ? cands.first : null);
                final int ms = st != null && st.latencyMs > 0
                    ? st.latencyMs
                    : ((prof != null ? controller.pingOf(prof.id) : null) ?? -1);
                final isAlive = prof != null && ms > 0;
                final isShared = prof != null && (winnerCounts[prof.id] ?? 0) > 1;
                final String subtitleText;
                if (prof == null) {
                  subtitleText = 'Нет доступных серверов в пуле';
                } else if (svcId == 'https') {
                  subtitleText = isAlive ? 'HTTPS отвечает' : '$title · автовыбор пула';
                } else if (st?.isPinned == true) {
                  subtitleText = 'закреплён вручную · $title';
                } else if (isAlive) {
                  subtitleText = isShared
                      ? 'найден · общий сервер ($title)'
                      : 'найден · проверено ($title)';
                } else {
                  subtitleText = 'автовыбор · $title';
                }

                return InkWell(
                  onTap: () async {
                    await showMultiServiceServerPickerSheet(
                      context,
                      controller,
                      svcId,
                    );
                    onChanged?.call();
                  },
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: Space.md,
                      vertical: 10,
                    ),
                    child: Row(
                      children: [
                        SizedBox(
                          width: 52,
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Row(
                                children: [
                                  Container(
                                    width: 7,
                                    height: 7,
                                    decoration: BoxDecoration(
                                      shape: BoxShape.circle,
                                      color: isAlive
                                          ? tokens.success
                                          : (prof != null ? tokens.warning : tokens.muted),
                                    ),
                                  ),
                                  const SizedBox(width: 6),
                                  Icon(
                                    _multiServiceIcon(svcId),
                                    size: 16,
                                    color: tokens.ink,
                                  ),
                                ],
                              ),
                              const SizedBox(height: 4),
                              Text(
                                _formatMultiServiceLatency(
                                  ms,
                                  probing: controller.probingMultiServices,
                                ),
                                style: TextStyle(
                                  fontSize: 11,
                                  fontFamily: 'monospace',
                                  fontFeatures: const [FontFeature.tabularFigures()],
                                  color: isAlive ? tokens.muted : tokens.faint,
                                ),
                              ),
                            ],
                          ),
                        ),
                        const SizedBox(width: Space.sm),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                prof?.name ?? 'Ожидание проверки...',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                                      fontWeight: FontWeight.w600,
                                      fontSize: 13.5,
                                      color: tokens.ink,
                                    ),
                              ),
                              const SizedBox(height: 2),
                              Text(
                                subtitleText,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 11.5,
                                  fontWeight: FontWeight.w500,
                                  color: isAlive
                                      ? tokens.success
                                      : (st?.isPinned == true ? tokens.accent : tokens.faint),
                                ),
                              ),
                            ],
                          ),
                        ),
                        const SizedBox(width: Space.sm),
                        Column(
                          crossAxisAlignment: CrossAxisAlignment.end,
                          children: [
                            Text(
                              'ПРОТОКОЛ',
                              style: TextStyle(
                                fontSize: 9,
                                fontWeight: FontWeight.w600,
                                letterSpacing: 0.5,
                                color: tokens.faint,
                              ),
                            ),
                            const SizedBox(height: 2),
                            Text(
                              _formatMultiServiceProtocolBadge(prof),
                              style: TextStyle(
                                fontSize: 12.5,
                                fontWeight: FontWeight.w700,
                                fontFamily: 'monospace',
                                color: tokens.ink,
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(width: 4),
                        Icon(
                          Icons.chevron_right_rounded,
                          size: 18,
                          color: tokens.muted,
                        ),
                      ],
                    ),
                  ),
                );
              },
            ),
          ],
        ],
      ),
    );
  }
}

/// Панель выбора или ручного закрепления сервера для конкретного сервиса мульти-балансировщика.
Future<void> showMultiServiceServerPickerSheet(
  BuildContext context,
  AppController controller,
  String serviceId,
) async {
  final spec = BalancerSettings.multiServiceById(serviceId);
  final serviceTitle = spec?.title ?? serviceId.toUpperCase();

  await showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    backgroundColor: Colors.transparent,
    builder: (sheetCtx) {
      return StatefulBuilder(
        builder: (ctx, setStateModal) {
          final tokens = ctx.tokens;
          final rawRoute = serviceId == 'https'
              ? null
              : controller.settings.serviceRoutes[serviceId];
          final pinnedProfileId = (rawRoute != null && rawRoute.startsWith('profile:'))
              ? rawRoute.substring('profile:'.length)
              : null;
          final candidates = [...controller.currentBalancerCandidates()];
          candidates.sort((a, b) {
            final pa = controller.serviceServerPing(serviceId, a.id) ?? -1;
            final pb = controller.serviceServerPing(serviceId, b.id) ?? -1;
            final aOk = pa > 0;
            final bOk = pb > 0;
            if (aOk != bOk) return aOk ? -1 : 1;
            if (aOk && bOk) return pa.compareTo(pb);
            return a.name.compareTo(b.name);
          });

          return DraggableScrollableSheet(
            initialChildSize: 0.68,
            minChildSize: 0.42,
            maxChildSize: 0.92,
            expand: false,
            builder: (ctx, scrollCtrl) {
              return Container(
                decoration: BoxDecoration(
                  color: tokens.surface,
                  borderRadius: const BorderRadius.vertical(top: Radius.circular(16)),
                  border: Border.all(color: tokens.line),
                ),
                child: Column(
                  children: [
                    const SizedBox(height: 10),
                    Container(
                      width: 36,
                      height: 4,
                      decoration: BoxDecoration(
                        color: tokens.line,
                        borderRadius: BorderRadius.circular(2),
                      ),
                    ),
                    Padding(
                      padding: const EdgeInsets.fromLTRB(Space.lg, Space.md, Space.md, Space.sm),
                      child: Row(
                        children: [
                          Icon(_multiServiceIcon(serviceId), color: tokens.accent, size: 20),
                          const SizedBox(width: Space.sm),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  'Сервер для $serviceTitle',
                                  style: Theme.of(ctx).textTheme.titleMedium?.copyWith(
                                        fontWeight: FontWeight.w700,
                                      ),
                                ),
                                Text(
                                  spec != null && spec.probeUrl.isNotEmpty
                                      ? spec.probeUrl
                                      : controller.settings.balancer.url,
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
                          TextButton.icon(
                            onPressed: controller.probingMultiServices
                                ? null
                                : () async {
                                    await controller.runMultiServiceUrlTest(
                                      onlyServiceId: serviceId,
                                    );
                                    if (ctx.mounted) setStateModal(() {});
                                  },
                            icon: const Icon(Icons.refresh_rounded, size: 15),
                            label: const Text('Тест', style: TextStyle(fontSize: 12)),
                          ),
                          IconButton(
                            onPressed: () => Navigator.of(sheetCtx).pop(),
                            icon: const Icon(Icons.close, size: 20),
                          ),
                        ],
                      ),
                    ),
                    const Divider(height: 1),
                    Expanded(
                      child: ListView(
                        controller: scrollCtrl,
                        padding: const EdgeInsets.fromLTRB(
                          Space.lg,
                          Space.md,
                          Space.lg,
                          Space.xxl,
                        ),
                        children: [
                          HairlineCard(
                            onTap: () async {
                              await controller.pinServerForMultiService(serviceId, null);
                              if (sheetCtx.mounted) Navigator.of(sheetCtx).pop();
                            },
                            padding: const EdgeInsets.all(Space.md),
                            child: Row(
                              children: [
                                Icon(
                                  pinnedProfileId == null
                                      ? Icons.radio_button_checked
                                      : Icons.radio_button_unchecked,
                                  size: 18,
                                  color: pinnedProfileId == null ? tokens.accent : tokens.muted,
                                ),
                                const SizedBox(width: Space.sm),
                                Expanded(
                                  child: Column(
                                    crossAxisAlignment: CrossAxisAlignment.start,
                                    children: [
                                      Text(
                                        'Автовыбор лучшего сервера (рекомендуется)',
                                        style: Theme.of(ctx).textTheme.titleSmall?.copyWith(
                                              color: pinnedProfileId == null
                                                  ? tokens.accent
                                                  : tokens.ink,
                                              fontWeight: FontWeight.w600,
                                            ),
                                      ),
                                      const SizedBox(height: 2),
                                      Text(
                                        'Автоматически выбирает сервер с минимальной задержкой или нагрузкой для $serviceTitle',
                                        style: TextStyle(fontSize: 11, color: tokens.faint),
                                      ),
                                    ],
                                  ),
                                ),
                              ],
                            ),
                          ),
                          const SizedBox(height: Space.md),
                          const SectionLabel('Серверы пула (по отклику)'),
                          for (final cand in candidates) ...[
                            Builder(
                              builder: (ctx) {
                                final isSelected = pinnedProfileId == cand.id;
                                final ms = controller.serviceServerPing(serviceId, cand.id) ?? -1;
                                return Padding(
                                  padding: const EdgeInsets.only(bottom: 6),
                                  child: HairlineCard(
                                    onTap: () async {
                                      await controller.pinServerForMultiService(
                                        serviceId,
                                        cand.id,
                                      );
                                      if (sheetCtx.mounted) Navigator.of(sheetCtx).pop();
                                    },
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: Space.md,
                                      vertical: 10,
                                    ),
                                    child: Row(
                                      children: [
                                        Icon(
                                          isSelected
                                              ? Icons.radio_button_checked
                                              : Icons.radio_button_unchecked,
                                          size: 18,
                                          color: isSelected ? tokens.accent : tokens.muted,
                                        ),
                                        const SizedBox(width: Space.sm),
                                        Expanded(
                                          child: Column(
                                            crossAxisAlignment: CrossAxisAlignment.start,
                                            children: [
                                              Text(
                                                cand.name,
                                                maxLines: 1,
                                                overflow: TextOverflow.ellipsis,
                                                style: Theme.of(ctx).textTheme.bodyMedium?.copyWith(
                                                      fontWeight: FontWeight.w600,
                                                      color: isSelected ? tokens.accent : tokens.ink,
                                                    ),
                                              ),
                                              const SizedBox(height: 2),
                                              Text(
                                                '${_formatMultiServiceProtocolBadge(cand)} · ${cand.server}:${cand.port}',
                                                maxLines: 1,
                                                overflow: TextOverflow.ellipsis,
                                                style: TextStyle(
                                                  fontSize: 11,
                                                  fontFamily: 'monospace',
                                                  color: tokens.faint,
                                                ),
                                              ),
                                            ],
                                          ),
                                        ),
                                        const SizedBox(width: Space.sm),
                                        Text(
                                          _formatMultiServiceLatency(ms, probing: false),
                                          style: TextStyle(
                                            fontSize: 12,
                                            fontWeight: FontWeight.w700,
                                            fontFamily: 'monospace',
                                            fontFeatures: const [FontFeature.tabularFigures()],
                                            color: ms > 0 ? tokens.success : tokens.faint,
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                );
                              },
                            ),
                          ],
                        ],
                      ),
                    ),
                  ],
                ),
              );
            },
          );
        },
      );
    },
  );
}
