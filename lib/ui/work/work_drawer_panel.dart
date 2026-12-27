import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

import '../../core/i18n.dart';
import '../../work/work.dart';
import '../chat/compact_popover.dart';
import '../theme.dart';
import '../widgets/common.dart';
import '../widgets/motion.dart';
import 'work_node_detail_page.dart';

enum _WorkSessionMenuAction { pin, rename, delete }

/// Work Mode sidebar content rendered inside [ChatDrawer] when the user toggles
/// the dual-mode pill to Work (`⚡ 工作`).
///
/// Displays nodes with grouped workspace/session trees, a "New work task" CTA,
/// and a pinned [_WorkNodeFooter] with online latency, quick node switcher, and
/// a gear shortcut straight into [WorkNodeDetailPage].
class WorkDrawerPanel extends StatefulWidget {
  const WorkDrawerPanel({super.key, required this.onClose});

  final VoidCallback onClose;

  @override
  State<WorkDrawerPanel> createState() => _WorkDrawerPanelState();
}

class _WorkDrawerPanelState extends State<WorkDrawerPanel> {
  String? _menuOpenId;

  @override
  void initState() {
    super.initState();
    unawaited(
      Future<void>.microtask(() async {
        if (!mounted) return;
        try {
          await context.read<WorkAppState>().refreshAllConnectedSessions();
        } catch (_) {}
      }),
    );
  }

  Future<void> _createSession(WorkAppState work, {String? nodeId}) async {
    FocusManager.instance.primaryFocus?.unfocus();
    if (work.nodes.isEmpty) {
      widget.onClose();
      unawaited(Navigator.of(context).pushNamed('/work/pair'));
      return;
    }
    try {
      await work.createSession(nodeId: nodeId);
      work.setMode(AppWorkspaceMode.work);
      widget.onClose();
    } catch (e) {
      if (mounted) toast(context, '$e', error: true);
    }
  }

  Future<void> _sessionMenu(BuildContext rowContext, WorkAppState work, WorkSession session) async {
    FocusManager.instance.primaryFocus?.unfocus();
    unawaited(HapticFeedback.mediumImpact());
    final anchorRect = anchorRectOf(rowContext);
    setState(() => _menuOpenId = session.id);
    _WorkSessionMenuAction? action;
    try {
      action = await showAnchoredPopoverMenu<_WorkSessionMenuAction>(
        context,
        anchorRect: anchorRect,
        menuKey: const ValueKey('work-session-popover'),
        actions: [
          CompactPopoverAction(
            value: _WorkSessionMenuAction.pin,
            icon: session.pinned ? Icons.push_pin_outlined : Icons.push_pin_rounded,
            label: session.pinned ? MewL10n.unpinAction : MewL10n.pinAction,
          ),
          CompactPopoverAction(
            value: _WorkSessionMenuAction.rename,
            icon: Icons.drive_file_rename_outline_rounded,
            label: MewL10n.renameAction,
          ),
          CompactPopoverAction(
            value: _WorkSessionMenuAction.delete,
            icon: Icons.delete_outline_rounded,
            label: MewL10n.deleteAction,
            destructive: true,
            dividerBefore: true,
          ),
        ],
      );
    } finally {
      if (mounted && _menuOpenId == session.id) {
        setState(() => _menuOpenId = null);
      }
    }
    if (!mounted || action == null) return;
    switch (action) {
      case _WorkSessionMenuAction.pin:
        await work.togglePinSession(session.id);
      case _WorkSessionMenuAction.rename:
        final next = await promptText(context, t('重命名工作任务', 'Rename work task'), initial: session.title);
        if (next != null && mounted) {
          final ctrl = await work.openSession(session.id);
          await ctrl.rename(next.trim());
        }
      case _WorkSessionMenuAction.delete:
        if (await confirm(context, t('删除这个工作任务？', 'Delete this work task?'), destructive: true)) {
          await work.deleteSession(session.id);
        }
    }
  }

  @override
  Widget build(BuildContext context) {
    final work = context.watch<WorkAppState>();
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final nodes = work.nodes;
    final activeNode = work.activeNode;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 8, 12, 6),
          child: Row(
            children: [
              Expanded(
                child: FilledButton.tonalIcon(
                  key: const ValueKey('work-drawer-new-session'),
                  style: FilledButton.styleFrom(
                    shape: const StadiumBorder(),
                    padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 9),
                  ),
                  onPressed: () => unawaited(_createSession(work)),
                  icon: const Icon(Icons.add_task_rounded, size: 18),
                  label: Text(
                    nodes.isEmpty ? t('连接服务器', 'Connect server') : t('新建工作任务', 'New work task'),
                    style: const TextStyle(fontWeight: FontWeight.w700),
                  ),
                ),
              ),
              const SizedBox(width: 6),
              IconButton.filledTonal(
                key: const ValueKey('work-drawer-nodes-btn'),
                tooltip: t('管理工作节点', 'Manage nodes'),
                onPressed: () {
                  widget.onClose();
                  unawaited(Navigator.of(context).pushNamed('/work/nodes'));
                },
                icon: const Icon(Icons.dns_outlined, size: 19),
              ),
            ],
          ),
        ),
        Expanded(
          child: nodes.isEmpty
              ? EmptyState(
                  icon: Icons.cloud_queue_rounded,
                  title: t('尚未连接远端服务器', 'No remote server yet'),
                  subtitle: t('连接你的 Linux/macOS 服务器后即可在此查看仓库与任务。', 'Connect your server to see repos & tasks here.'),
                )
              : RefreshIndicator(
                  onRefresh: work.refreshAllConnectedSessions,
                  child: ListView(
                    physics: const AlwaysScrollableScrollPhysics(),
                    padding: const EdgeInsets.fromLTRB(8, 2, 8, 8),
                    children: [
                      for (final node in nodes) ...[
                        _NodeGroupHeader(
                          node: node,
                          connectionState: work.connectionStateFor(node.id),
                          latencyMs: work.latencyFor(node.id),
                          selected: activeNode?.id == node.id,
                          onSelect: () => work.selectNode(node.id),
                          onNewTask: () => unawaited(_createSession(work, nodeId: node.id)),
                        ),
                        ..._buildNodeSessions(context, work, node),
                      ],
                    ],
                  ),
                ),
        ),
        Divider(height: 1, color: scheme.outlineVariant.withValues(alpha: 0.7)),
        _WorkNodeFooter(work: work, onClose: widget.onClose),
      ],
    );
  }

  List<Widget> _buildNodeSessions(BuildContext context, WorkAppState work, WorkNode node) {
    final sessions = work.sessionsForNode(node.id);
    if (sessions.isEmpty) {
      return [
        Padding(
          padding: const EdgeInsets.fromLTRB(18, 2, 14, 10),
          child: Text(
            t('暂无任务 · 点击右侧 + 创建', 'No tasks yet · tap + to create'),
            style: Theme.of(context).textTheme.labelSmall
                ?.copyWith(color: Theme.of(context).colorScheme.onSurfaceVariant),
          ),
        ),
      ];
    }

    final sorted = [...sessions]
      ..sort((a, b) {
        if (a.pinned != b.pinned) return a.pinned ? -1 : 1;
        return b.updatedAt.compareTo(a.updatedAt);
      });

    return [
      for (var i = 0; i < sorted.length; i++)
        _sessionTile(context, work, sorted[i], sorted[i].id == work.activeSessionId, i),
    ];
  }

  Widget _sessionTile(BuildContext context, WorkAppState work, WorkSession session, bool selected, int index) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final dark = theme.brightness == Brightness.dark;
    final controller = work.controllerForSession(session.id);
    final pendingApprovals = controller != null ? controller.pendingApprovals.length : session.unreadApprovals;
    final effectiveState = controller != null ? controller.sessionState : session.state;
    final highlighted = _menuOpenId == session.id;
    final repoName = session.workspacePath.split('/').where((e) => e.isNotEmpty).lastOrNull ?? session.workspacePath;
    final title = session.title.trim().isEmpty
        ? (repoName.isEmpty ? t('新工作任务', 'New work task') : repoName)
        : session.title.trim();

    final tileColor = highlighted
        ? scheme.primaryContainer.withValues(alpha: dark ? 0.65 : 0.78)
        : selected
        ? scheme.secondaryContainer
        : Colors.transparent;

    return EntranceFx(
      key: ValueKey('work-session-${session.id}'),
      index: index,
      dy: 6,
      child: Dismissible(
        key: ValueKey('dismiss-work-${session.id}'),
        direction: DismissDirection.endToStart,
        confirmDismiss: (_) => confirm(context, t('删除这个工作任务？', 'Delete this work task?'), destructive: true),
        onDismissed: (_) => unawaited(work.deleteSession(session.id)),
        background: Container(
          alignment: Alignment.centerRight,
          padding: const EdgeInsets.only(right: 18),
          margin: const EdgeInsets.symmetric(vertical: 2),
          decoration: BoxDecoration(color: scheme.errorContainer, borderRadius: MewRadius.rPill),
          child: Icon(Icons.delete_outline_rounded, color: scheme.onErrorContainer),
        ),
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 1.5),
          child: Builder(
            builder: (rowContext) => Material(
              color: tileColor,
              shape: RoundedRectangleBorder(
                borderRadius: MewRadius.rMd,
                side: highlighted
                    ? BorderSide(color: scheme.primary.withValues(alpha: 0.55), width: 1.1)
                    : BorderSide.none,
              ),
              clipBehavior: Clip.antiAlias,
              child: ListTile(
                dense: true,
                visualDensity: const VisualDensity(vertical: -2),
                contentPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 2),
                title: Row(
                  children: [
                    if (session.pinned) ...[
                      Icon(Icons.push_pin_rounded, size: 12, color: scheme.primary),
                      const SizedBox(width: 5),
                    ],
                    Expanded(
                      child: Text(
                        title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontWeight: (selected || highlighted) ? FontWeight.w700 : FontWeight.w500,
                          fontSize: 13.4,
                        ),
                      ),
                    ),
                    if (pendingApprovals > 0) ...[
                      const SizedBox(width: 6),
                      Container(
                        constraints: const BoxConstraints(minWidth: 18),
                        height: 18,
                        padding: const EdgeInsets.symmetric(horizontal: 5),
                        alignment: Alignment.center,
                        decoration: BoxDecoration(color: scheme.error, borderRadius: MewRadius.rPill),
                        child: Text(
                          pendingApprovals > 9 ? '9+' : '$pendingApprovals',
                          style: TextStyle(color: scheme.onError, fontSize: 10, fontWeight: FontWeight.w800),
                        ),
                      ),
                    ] else if (effectiveState.isActive) ...[
                      const SizedBox(width: 6),
                      SizedBox(
                        width: 13,
                        height: 13,
                        child: CircularProgressIndicator(strokeWidth: 2, color: scheme.primary),
                      ),
                    ],
                  ],
                ),
                subtitle: repoName.isEmpty && session.gitBranch.isEmpty
                    ? null
                    : Text(
                        [
                          if (repoName.isNotEmpty) repoName,
                          if (session.gitBranch.isNotEmpty) '⎇ ${session.gitBranch}',
                        ].join(' · '),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.labelSmall?.copyWith(color: scheme.onSurfaceVariant, fontSize: 11),
                      ),
                onTap: () {
                  FocusManager.instance.primaryFocus?.unfocus();
                  unawaited(work.openSession(session.id));
                  work.setMode(AppWorkspaceMode.work);
                  widget.onClose();
                },
                onLongPress: () => unawaited(_sessionMenu(rowContext, work, session)),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _NodeGroupHeader extends StatelessWidget {
  const _NodeGroupHeader({
    required this.node,
    required this.connectionState,
    required this.latencyMs,
    required this.selected,
    required this.onSelect,
    required this.onNewTask,
  });

  final WorkNode node;
  final WorkConnectionState connectionState;
  final int? latencyMs;
  final bool selected;
  final VoidCallback onSelect;
  final VoidCallback onNewTask;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);
    final dotColor = switch (connectionState) {
      WorkConnectionState.connected => mew.success,
      WorkConnectionState.degradedSse ||
      WorkConnectionState.connecting ||
      WorkConnectionState.reconnecting => mew.warning,
      WorkConnectionState.error => scheme.error,
      _ => scheme.outline,
    };

    return Padding(
      padding: const EdgeInsets.fromLTRB(10, 10, 4, 4),
      child: Row(
        children: [
          Expanded(
            child: InkWell(
              borderRadius: MewRadius.rXs,
              onTap: onSelect,
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 3),
                child: Row(
                  children: [
                    Container(
                      width: 7,
                      height: 7,
                      decoration: BoxDecoration(color: dotColor, shape: BoxShape.circle),
                    ),
                    const SizedBox(width: 7),
                    Flexible(
                      child: Text(
                        node.name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.labelMedium?.copyWith(
                          color: selected ? scheme.primary : scheme.onSurfaceVariant,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ),
                    if (latencyMs != null) ...[
                      const SizedBox(width: 6),
                      Text(
                        '${latencyMs}ms',
                        style: theme.textTheme.labelSmall?.copyWith(
                          color: scheme.onSurfaceVariant.withValues(alpha: 0.78),
                          fontSize: 10.5,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ),
          IconButton(
            tooltip: t('在此节点新建任务', 'New task on node'),
            visualDensity: VisualDensity.compact,
            iconSize: 17,
            onPressed: onNewTask,
            icon: Icon(Icons.add_rounded, color: scheme.primary),
          ),
        ],
      ),
    );
  }
}

class _WorkNodeFooter extends StatelessWidget {
  const _WorkNodeFooter({required this.work, required this.onClose});

  final WorkAppState work;
  final VoidCallback onClose;

  void _pickNode(BuildContext context) {
    FocusManager.instance.primaryFocus?.unfocus();
    showModalBottomSheet<void>(
      context: context,
      useSafeArea: true,
      showDragHandle: true,
      builder: (ctx) => SafeArea(
        child: ListView(
          shrinkWrap: true,
          padding: const EdgeInsets.fromLTRB(12, 0, 12, 16),
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(8, 0, 8, 8),
              child: Text(
                t('切换工作节点', 'Switch remote node'),
                style: Theme.of(ctx).textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w700),
              ),
            ),
            for (final node in work.nodes)
              ListTile(
                shape: RoundedRectangleBorder(borderRadius: MewRadius.rSm),
                selected: node.id == work.activeNode?.id,
                leading: Icon(
                  Icons.dns_rounded,
                  color: work.connectionStateFor(node.id) == WorkConnectionState.connected
                      ? MewThemeColors.of(ctx).success
                      : Theme.of(ctx).colorScheme.outline,
                ),
                title: Text(node.name, style: const TextStyle(fontWeight: FontWeight.w600)),
                subtitle: Text('${node.address}:${node.port} · ${node.securityTier.wire}'),
                trailing: node.id == work.activeNode?.id ? const Icon(Icons.check_rounded) : null,
                onTap: () {
                  Navigator.pop(ctx);
                  work.selectNode(node.id);
                },
              ),
            const Divider(),
            ListTile(
              leading: const Icon(Icons.add_link_rounded),
              title: Text(t('添加新节点', 'Add remote node')),
              onTap: () {
                Navigator.pop(ctx);
                onClose();
                unawaited(Navigator.of(context).pushNamed('/work/pair'));
              },
            ),
            ListTile(
              leading: const Icon(Icons.tune_rounded),
              title: Text(t('管理全部节点', 'Manage all nodes')),
              onTap: () {
                Navigator.pop(ctx);
                onClose();
                unawaited(Navigator.of(context).pushNamed('/work/nodes'));
              },
            ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);
    final dark = theme.brightness == Brightness.dark;
    final node = work.activeNode;
    final state = node == null ? WorkConnectionState.disconnected : work.connectionStateFor(node.id);
    final latency = node == null ? null : work.latencyFor(node.id);
    final dotColor = switch (state) {
      WorkConnectionState.connected => mew.success,
      WorkConnectionState.degradedSse ||
      WorkConnectionState.reconnecting ||
      WorkConnectionState.connecting => mew.warning,
      WorkConnectionState.error => scheme.error,
      _ => scheme.outline,
    };
    final statusText = node == null
        ? t('点击连接服务器', 'Tap to connect a server')
        : switch (state) {
            WorkConnectionState.connected =>
              latency != null ? t('在线 · ${latency}ms', 'Online · ${latency}ms') : t('在线', 'Online'),
            WorkConnectionState.degradedSse => t('SSE 降级通道', 'SSE fallback'),
            WorkConnectionState.reconnecting || WorkConnectionState.connecting => t('连接中…', 'Connecting…'),
            WorkConnectionState.error => t('连接异常', 'Connection error'),
            _ => t('已断开', 'Offline'),
          };

    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 8, 12, 2),
      child: Material(
        color: Color.alphaBlend(scheme.primary.withValues(alpha: dark ? 0.05 : 0.025), scheme.surfaceContainerLow),
        shape: RoundedRectangleBorder(
          borderRadius: MewRadius.rMd,
          side: BorderSide(color: scheme.outlineVariant.withValues(alpha: 0.65), width: 0.8),
        ),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          key: const ValueKey('work-drawer-node-footer'),
          onTap: () {
            if (node == null) {
              onClose();
              unawaited(Navigator.of(context).pushNamed('/work/pair'));
            } else {
              _pickNode(context);
            }
          },
          child: Padding(
            padding: const EdgeInsets.fromLTRB(12, 8, 6, 8),
            child: Row(
              children: [
                Container(
                  width: 34,
                  height: 34,
                  decoration: BoxDecoration(color: dotColor.withValues(alpha: 0.14), shape: BoxShape.circle),
                  child: Icon(Icons.dns_rounded, size: 17, color: dotColor),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        node?.name ?? t('未配置节点', 'No node'),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w600),
                      ),
                      Row(
                        children: [
                          Container(
                            width: 6,
                            height: 6,
                            decoration: BoxDecoration(color: dotColor, shape: BoxShape.circle),
                          ),
                          const SizedBox(width: 5),
                          Expanded(
                            child: Text(
                              statusText,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: theme.textTheme.labelSmall?.copyWith(color: scheme.onSurfaceVariant),
                            ),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
                IconButton(
                  key: const ValueKey('work-drawer-node-settings'),
                  tooltip: t('节点详情与热更', 'Node details'),
                  visualDensity: VisualDensity.compact,
                  onPressed: () {
                    onClose();
                    if (node != null) {
                      unawaited(
                        Navigator.of(context)
                            .push(MaterialPageRoute<void>(builder: (_) => WorkNodeDetailPage(nodeId: node.id))),
                      );
                    } else {
                      unawaited(Navigator.of(context).pushNamed('/work/nodes'));
                    }
                  },
                  icon: Icon(Icons.settings_outlined, size: 19, color: scheme.onSurfaceVariant),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
