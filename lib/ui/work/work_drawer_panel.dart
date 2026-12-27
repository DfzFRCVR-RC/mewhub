import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

import '../../core/i18n.dart';
import '../../state/settings_store.dart';
import '../../work/work.dart';
import '../chat/compact_popover.dart';
import '../theme.dart';
import '../widgets/common.dart';
import '../widgets/motion.dart';
import 'work_node_detail_page.dart';
import 'work_node_switcher_popover.dart';
import 'work_project_sheets.dart';

enum _WorkSessionMenuAction { pin, rename, fork, delete }

enum _WorkWorkspaceMenuAction { gitWorkflow, newTask, remove }

SettingsStore? _maybeWatchSettingsStore(BuildContext context) {
  try {
    return Provider.of<SettingsStore>(context, listen: true);
  } on ProviderNotFoundException {
    return null;
  }
}

/// Work Mode sidebar content rendered inside [ChatDrawer] when the user toggles
/// the dual-mode pill to Work (`⚡ 工作`).
///
/// Strictly focused on the single active cloud computer: displays its projects
/// (including the Antigravity-style `无项目` scratch mode), search filter, full
/// cross-device synced session history, and a compact footer with GitHub status
/// and node settings.
class WorkDrawerPanel extends StatefulWidget {
  const WorkDrawerPanel({super.key, required this.onClose});

  final VoidCallback onClose;

  @override
  State<WorkDrawerPanel> createState() => _WorkDrawerPanelState();
}

class _WorkDrawerPanelState extends State<WorkDrawerPanel> {
  final _searchCtrl = TextEditingController();
  String? _menuOpenId;
  String? _workspaceMenuOpenId;
  bool _refreshing = false;

  @override
  void initState() {
    super.initState();
    _searchCtrl.addListener(() {
      if (mounted) setState(() {});
    });
    unawaited(
      Future<void>.microtask(() async {
        if (!mounted) return;
        final work = context.read<WorkAppState>();
        await _refreshAll(work, silent: true);
      }),
    );
  }

  @override
  void dispose() {
    _searchCtrl.dispose();
    super.dispose();
  }

  Future<void> _refreshAll(WorkAppState work, {bool silent = false}) async {
    if (_refreshing) return;
    if (!silent && mounted) setState(() => _refreshing = true);
    try {
      await Future.wait([work.refreshAllConnectedSessions(), work.refreshActiveWorkspaces()]);
    } catch (_) {
    } finally {
      if (!silent && mounted) setState(() => _refreshing = false);
    }
  }

  Future<void> _createSession(WorkAppState work, {String? workspacePath}) async {
    FocusManager.instance.primaryFocus?.unfocus();
    final activeNode = work.activeNode;
    if (activeNode == null) {
      widget.onClose();
      unawaited(Navigator.of(context).pushNamed('/work/pair'));
      return;
    }
    final filter = workspacePath ?? work.selectedWorkspaceFilter;
    final effectiveWorkspace = (filter != null && filter.trim().isNotEmpty) ? filter.trim() : null;
    try {
      await work.createSession(nodeId: activeNode.id, workspacePath: effectiveWorkspace);
      work.setMode(AppWorkspaceMode.work);
      widget.onClose();
    } catch (e) {
      if (mounted) toast(context, '$e', error: true);
    }
  }

  bool _matchesWorkspaceFilter(WorkSession session, String? filter, List<WorkWorkspaceInfo> workspaces) {
    if (filter == null || filter.isEmpty) return true;
    if (filter == '_none') return session.isNoProject;
    if (session.workspacePath == filter) return true;
    for (final ws in workspaces) {
      if (ws.id == filter || ws.path == filter) {
        return session.workspacePath == ws.id || session.workspacePath == ws.path;
      }
    }
    return false;
  }

  String _workspaceLabelFor(WorkSession session, List<WorkWorkspaceInfo> workspaces) {
    if (session.isNoProject) return t('无项目', 'No project');
    if (session.workspaceName.trim().isNotEmpty) return session.workspaceName.trim();
    for (final ws in workspaces) {
      if (ws.id == session.workspacePath || ws.path == session.workspacePath) {
        if (ws.name.trim().isNotEmpty) return ws.name.trim();
      }
    }
    final last = session.workspacePath.split('/').where((e) => e.isNotEmpty).lastOrNull;
    return (last != null && last.isNotEmpty) ? last : session.workspacePath;
  }

  Future<void> _workspaceMenu(BuildContext chipContext, WorkAppState work, WorkWorkspaceInfo ws) async {
    FocusManager.instance.primaryFocus?.unfocus();
    unawaited(HapticFeedback.mediumImpact());
    final anchorRect = anchorRectOf(chipContext);
    setState(() => _workspaceMenuOpenId = ws.id);
    _WorkWorkspaceMenuAction? action;
    try {
      action = await showAnchoredPopoverMenu<_WorkWorkspaceMenuAction>(
        context,
        anchorRect: anchorRect,
        menuKey: const ValueKey('work-workspace-popover'),
        actions: [
          CompactPopoverAction(
            key: const ValueKey('work-ws-action-git'),
            value: _WorkWorkspaceMenuAction.gitWorkflow,
            icon: Icons.commit_rounded,
            label: t('Git 工作流 / 提交 PR', 'Git Workflow / PR'),
          ),
          CompactPopoverAction(
            key: const ValueKey('work-ws-action-new'),
            value: _WorkWorkspaceMenuAction.newTask,
            icon: Icons.add_task_rounded,
            label: t('在此项目新建任务', 'New task here'),
          ),
          CompactPopoverAction(
            key: const ValueKey('work-ws-action-remove'),
            value: _WorkWorkspaceMenuAction.remove,
            icon: Icons.delete_outline_rounded,
            label: t('移除项目', 'Remove project'),
            destructive: true,
            dividerBefore: true,
          ),
        ],
      );
    } finally {
      if (mounted && _workspaceMenuOpenId == ws.id) {
        setState(() => _workspaceMenuOpenId = null);
      }
    }
    if (!mounted || action == null) return;
    switch (action) {
      case _WorkWorkspaceMenuAction.gitWorkflow:
        await showGitWorkflowSheet(context, work, ws.id);
      case _WorkWorkspaceMenuAction.newTask:
        await _createSession(work, workspacePath: ws.id);
      case _WorkWorkspaceMenuAction.remove:
        if (await confirm(
          context,
          t('从列表移除项目「${ws.name}」？（不会删除服务器文件）', 'Remove "${ws.name}" from list? Server files stay intact.'),
          destructive: true,
        )) {
          try {
            await work.deleteProjectWorkspace(ws.id);
          } catch (e) {
            if (mounted) toast(context, '$e', error: true);
          }
        }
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
            key: const ValueKey('work-action-pin'),
            value: _WorkSessionMenuAction.pin,
            icon: session.pinned ? Icons.push_pin_outlined : Icons.push_pin_rounded,
            label: session.pinned ? MewL10n.unpinAction : MewL10n.pinAction,
          ),
          CompactPopoverAction(
            key: const ValueKey('work-action-rename'),
            value: _WorkSessionMenuAction.rename,
            icon: Icons.drive_file_rename_outline_rounded,
            label: MewL10n.renameAction,
          ),
          CompactPopoverAction(
            key: const ValueKey('work-action-fork'),
            value: _WorkSessionMenuAction.fork,
            icon: Icons.call_split_rounded,
            label: t('分叉任务', 'Fork task'),
          ),
          CompactPopoverAction(
            key: const ValueKey('work-action-delete'),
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
      case _WorkSessionMenuAction.fork:
        try {
          await work.forkSession(session.id);
          work.setMode(AppWorkspaceMode.work);
          if (mounted) {
            toast(context, t('已分叉并打开新任务', 'Forked task opened'));
            widget.onClose();
          }
        } catch (e) {
          if (mounted) toast(context, '$e', error: true);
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
    final settingsStore = _maybeWatchSettingsStore(context);
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);
    final activeNode = work.activeNode;
    final workspaces = work.activeWorkspaces;
    final filter = work.selectedWorkspaceFilter;
    final query = _searchCtrl.text.trim().toLowerCase();

    final nodeSessions = activeNode == null ? const <WorkSession>[] : work.sessionsForNode(activeNode.id);
    final filtered = nodeSessions.where((s) {
      if (!_matchesWorkspaceFilter(s, filter, workspaces)) return false;
      if (query.isEmpty) return true;
      final wsLabel = _workspaceLabelFor(s, workspaces).toLowerCase();
      return s.title.toLowerCase().contains(query) ||
          wsLabel.contains(query) ||
          s.gitBranch.toLowerCase().contains(query) ||
          s.lastPreview.toLowerCase().contains(query);
    }).toList();

    filtered.sort((a, b) {
      if (a.pinned != b.pinned) return a.pinned ? -1 : 1;
      return b.updatedAt.compareTo(a.updatedAt);
    });

    final pinned = filtered.where((s) => s.pinned).toList();
    final regular = filtered.where((s) => !s.pinned).toList();

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // Top CTA row
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 6, 12, 6),
          child: Row(
            children: [
              Expanded(
                child: FilledButton.tonalIcon(
                  key: const ValueKey('work-drawer-new-session'),
                  style: FilledButton.styleFrom(
                    shape: const StadiumBorder(),
                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                    minimumSize: const Size(0, 36),
                  ),
                  onPressed: () => unawaited(_createSession(work)),
                  icon: const Icon(Icons.add_task_rounded, size: 17),
                  label: Text(
                    activeNode == null ? t('连接云电脑', 'Connect') : t('新建任务', 'New task'),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontWeight: FontWeight.w700, fontSize: 12.8),
                  ),
                ),
              ),
              if (activeNode != null) ...[
                const SizedBox(width: 6),
                OutlinedButton.icon(
                  key: const ValueKey('work-drawer-new-project'),
                  style: OutlinedButton.styleFrom(
                    shape: const StadiumBorder(),
                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                    minimumSize: const Size(0, 36),
                    side: BorderSide(color: mew.cardBorder, width: 0.9),
                  ),
                  onPressed: () => unawaited(showCreateProjectSheet(context, work)),
                  icon: const Icon(Icons.create_new_folder_outlined, size: 16),
                  label: Text(
                    t('新建项目', 'Project'),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 12.2),
                  ),
                ),
                const SizedBox(width: 2),
                IconButton(
                  key: const ValueKey('work-drawer-refresh'),
                  tooltip: t('刷新项目与历史', 'Refresh projects & history'),
                  visualDensity: VisualDensity.compact,
                  constraints: const BoxConstraints.tightFor(width: 34, height: 34),
                  padding: EdgeInsets.zero,
                  onPressed: _refreshing ? null : () => unawaited(_refreshAll(work)),
                  icon: _refreshing
                      ? SizedBox(
                          width: 15,
                          height: 15,
                          child: CircularProgressIndicator(strokeWidth: 2, color: scheme.primary),
                        )
                      : Icon(Icons.refresh_rounded, size: 18.5, color: scheme.onSurfaceVariant),
                ),
              ],
            ],
          ),
        ),

        // Projects / Workspaces strip (single active node)
        if (activeNode != null) ...[
          SizedBox(
            height: 36,
            child: ListView(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.fromLTRB(12, 0, 12, 4),
              children: [
                _WorkspaceChip(
                  chipKey: const ValueKey('work-ws-filter-all'),
                  label: t('全部', 'All'),
                  icon: Icons.layers_outlined,
                  selected: filter == null || filter.isEmpty,
                  onTap: () => work.setWorkspaceFilter(null),
                ),
                const SizedBox(width: 6),
                _WorkspaceChip(
                  chipKey: const ValueKey('work-ws-filter-none'),
                  label: t('无项目', 'No project'),
                  icon: Icons.auto_awesome_outlined,
                  selected: filter == '_none',
                  onTap: () => work.setWorkspaceFilter('_none'),
                ),
                for (final ws in workspaces) ...[
                  const SizedBox(width: 6),
                  Builder(
                    builder: (chipContext) => _WorkspaceChip(
                      chipKey: ValueKey('work-ws-filter-${ws.id}'),
                      label: ws.name,
                      branch: ws.isGitRepo ? ws.gitBranch : '',
                      icon: ws.isGitRepo ? Icons.folder_outlined : Icons.folder_open_outlined,
                      selected: filter == ws.id || filter == ws.path || _workspaceMenuOpenId == ws.id,
                      highlighted: _workspaceMenuOpenId == ws.id,
                      dirty: ws.dirtyCount > 0,
                      onTap: () => work.setWorkspaceFilter(ws.id),
                      onLongPress: () => unawaited(_workspaceMenu(chipContext, work, ws)),
                      onSecondaryTapUp: (_) => unawaited(_workspaceMenu(chipContext, work, ws)),
                    ),
                  ),
                ],
                const SizedBox(width: 6),
                _WorkspaceChip(
                  chipKey: const ValueKey('work-ws-add-chip'),
                  label: t('项目', 'Project'),
                  icon: Icons.add_rounded,
                  selected: false,
                  dashedAccent: true,
                  onTap: () => unawaited(showCreateProjectSheet(context, work)),
                ),
              ],
            ),
          ),

          // Search filter
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 2, 12, 6),
            child: SizedBox(
              height: 36,
              child: TextField(
                key: const ValueKey('work-drawer-search'),
                controller: _searchCtrl,
                autofocus: false,
                style: theme.textTheme.bodySmall?.copyWith(fontSize: 12.6),
                decoration: InputDecoration(
                  isDense: true,
                  filled: true,
                  fillColor: scheme.surfaceContainerLow,
                  hintText: t('搜索任务、项目或分支…', 'Search tasks, projects, branches…'),
                  hintStyle: theme.textTheme.labelSmall?.copyWith(
                    color: scheme.onSurfaceVariant.withValues(alpha: 0.72),
                  ),
                  prefixIcon: Icon(Icons.search_rounded, size: 17, color: scheme.onSurfaceVariant),
                  prefixIconConstraints: const BoxConstraints(minWidth: 34, minHeight: 34),
                  suffixIcon: query.isEmpty
                      ? null
                      : IconButton(
                          tooltip: t('清除搜索', 'Clear'),
                          iconSize: 15,
                          padding: EdgeInsets.zero,
                          constraints: const BoxConstraints.tightFor(width: 30, height: 30),
                          onPressed: _searchCtrl.clear,
                          icon: const Icon(Icons.close_rounded),
                        ),
                  contentPadding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                  border: OutlineInputBorder(
                    borderRadius: MewRadius.rPill,
                    borderSide: BorderSide(color: mew.cardBorder.withValues(alpha: 0.8), width: 0.8),
                  ),
                  enabledBorder: OutlineInputBorder(
                    borderRadius: MewRadius.rPill,
                    borderSide: BorderSide(color: mew.cardBorder.withValues(alpha: 0.75), width: 0.8),
                  ),
                  focusedBorder: OutlineInputBorder(
                    borderRadius: MewRadius.rPill,
                    borderSide: BorderSide(color: scheme.primary.withValues(alpha: 0.55), width: 1.0),
                  ),
                ),
              ),
            ),
          ),
        ],

        // Full cross-device history list for active node only
        Expanded(
          child: activeNode == null
              ? EmptyState(
                  icon: Icons.cloud_queue_rounded,
                  title: t('尚未连接云电脑', 'No cloud computer yet'),
                  subtitle: t(
                    'SSH 一键部署或扫码配对后，即可在此查看当前云电脑的项目与历史任务。',
                    'Deploy via SSH or pair a node to browse its projects and task history.',
                  ),
                )
              : RefreshIndicator(
                  onRefresh: () => _refreshAll(work),
                  child: filtered.isEmpty
                      ? ListView(
                          physics: const AlwaysScrollableScrollPhysics(),
                          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 24),
                          children: [
                            EmptyState(
                              icon: query.isNotEmpty ? Icons.search_off_rounded : Icons.history_rounded,
                              title: query.isNotEmpty
                                  ? t('未找到匹配任务', 'No matching tasks')
                                  : (filter == '_none'
                                        ? t('暂无无项目任务', 'No scratch tasks yet')
                                        : t('当前云电脑暂无历史任务', 'No task history yet')),
                              subtitle: query.isNotEmpty
                                  ? t('试试更换关键词或切换项目筛选。', 'Try another keyword or project filter.')
                                  : t('点击上方「新建任务」开始，或下拉同步跨端历史。', 'Tap New task above or pull down to sync history.'),
                            ),
                          ],
                        )
                      : ListView(
                          physics: const AlwaysScrollableScrollPhysics(),
                          keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
                          padding: const EdgeInsets.fromLTRB(8, 0, 8, 8),
                          children: [
                            if (pinned.isNotEmpty) ...[
                              _WorkSectionHeader(icon: Icons.push_pin_rounded, label: t('置顶', 'Pinned')),
                              for (var i = 0; i < pinned.length; i++)
                                _sessionTile(
                                  context,
                                  work,
                                  pinned[i],
                                  workspaces,
                                  pinned[i].id == work.activeSessionId,
                                  i,
                                ),
                            ],
                            if (regular.isNotEmpty) ...[
                              _WorkSectionHeader(
                                icon: Icons.history_rounded,
                                label: t('历史任务 (${regular.length})', 'Tasks (${regular.length})'),
                              ),
                              for (var i = 0; i < regular.length; i++)
                                _sessionTile(
                                  context,
                                  work,
                                  regular[i],
                                  workspaces,
                                  regular[i].id == work.activeSessionId,
                                  pinned.length + i,
                                ),
                            ],
                          ],
                        ),
                ),
        ),

        Divider(height: 1, color: scheme.outlineVariant.withValues(alpha: 0.7)),
        _WorkCompactFooter(work: work, settingsStore: settingsStore, onClose: widget.onClose),
      ],
    );
  }

  Widget _sessionTile(
    BuildContext context,
    WorkAppState work,
    WorkSession session,
    List<WorkWorkspaceInfo> workspaces,
    bool selected,
    int index,
  ) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);
    final dark = theme.brightness == Brightness.dark;
    final controller = work.controllerForSession(session.id);
    final pendingApprovals = controller != null ? controller.pendingApprovals.length : session.unreadApprovals;
    final effectiveState = controller != null ? controller.sessionState : session.state;
    final activeAgents = controller != null ? controller.activeAgentCount : session.activeAgentCount;
    final additions = controller != null && (controller.totalAdditions > 0 || controller.totalDeletions > 0)
        ? controller.totalAdditions
        : session.additions;
    final deletions = controller != null && (controller.totalAdditions > 0 || controller.totalDeletions > 0)
        ? controller.totalDeletions
        : session.deletions;
    final highlighted = _menuOpenId == session.id;
    final wsLabel = _workspaceLabelFor(session, workspaces);
    final title = session.title.trim().isEmpty
        ? (wsLabel.isEmpty ? t('新工作任务', 'New work task') : wsLabel)
        : session.title.trim();
    final preview = session.lastPreview.replaceAll(RegExp(r'\s+'), ' ').trim();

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
              child: GestureDetector(
                onSecondaryTapUp: (_) => unawaited(_sessionMenu(rowContext, work, session)),
                child: InkWell(
                  onTap: () {
                    FocusManager.instance.primaryFocus?.unfocus();
                    unawaited(work.openSession(session.id));
                    work.setMode(AppWorkspaceMode.work);
                    widget.onClose();
                  },
                  onLongPress: () => unawaited(_sessionMenu(rowContext, work, session)),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            if (session.pinned) ...[
                              Icon(Icons.push_pin_rounded, size: 12, color: scheme.primary),
                              const SizedBox(width: 4),
                            ],
                            Expanded(
                              child: Text(
                                title,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontWeight: (selected || highlighted) ? FontWeight.w700 : FontWeight.w600,
                                  fontSize: 13.3,
                                  height: 1.25,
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
                            ] else if (effectiveState.isActive || activeAgents > 0) ...[
                              const SizedBox(width: 6),
                              SizedBox(
                                width: 13,
                                height: 13,
                                child: CircularProgressIndicator(strokeWidth: 2, color: scheme.primary),
                              ),
                            ],
                          ],
                        ),
                        const SizedBox(height: 4),
                        Wrap(
                          spacing: 5,
                          runSpacing: 3,
                          crossAxisAlignment: WrapCrossAlignment.center,
                          children: [
                            Container(
                              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1.5),
                              decoration: BoxDecoration(
                                color: session.isNoProject
                                    ? scheme.surfaceContainerHigh.withValues(alpha: dark ? 0.65 : 0.9)
                                    : mew.accentSoft.withValues(alpha: dark ? 0.65 : 0.85),
                                borderRadius: MewRadius.rPill,
                              ),
                              child: Text(
                                wsLabel,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: theme.textTheme.labelSmall?.copyWith(
                                  fontSize: 10.2,
                                  fontWeight: FontWeight.w600,
                                  color: session.isNoProject ? scheme.onSurfaceVariant : scheme.primary,
                                  height: 1.2,
                                ),
                              ),
                            ),
                            if (session.gitBranch.isNotEmpty)
                              Text(
                                '⎇ ${session.gitBranch}',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: theme.textTheme.labelSmall?.copyWith(
                                  color: scheme.onSurfaceVariant,
                                  fontSize: 10.4,
                                ),
                              ),
                            if (additions > 0 || deletions > 0)
                              RichText(
                                text: TextSpan(
                                  style: theme.textTheme.labelSmall?.copyWith(
                                    fontSize: 10.2,
                                    fontWeight: FontWeight.w700,
                                    fontFeatures: const [FontFeature.tabularFigures()],
                                  ),
                                  children: [
                                    TextSpan(
                                      text: '+$additions',
                                      style: TextStyle(color: mew.success),
                                    ),
                                    const TextSpan(text: ' '),
                                    TextSpan(
                                      text: '-$deletions',
                                      style: TextStyle(color: scheme.error),
                                    ),
                                  ],
                                ),
                              ),
                          ],
                        ),
                        if (preview.isNotEmpty) ...[
                          const SizedBox(height: 3),
                          Text(
                            preview,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: theme.textTheme.labelSmall?.copyWith(
                              color: scheme.onSurfaceVariant.withValues(alpha: 0.78),
                              fontSize: 11,
                              height: 1.25,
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
      ),
    );
  }
}

class _WorkSectionHeader extends StatelessWidget {
  const _WorkSectionHeader({required this.label, required this.icon});

  final String label;
  final IconData icon;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 8, 12, 3),
      child: Row(
        children: [
          Icon(icon, size: 12.5, color: scheme.primary),
          const SizedBox(width: 5),
          Expanded(
            child: Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: Theme.of(context).textTheme.labelMedium
                  ?.copyWith(color: scheme.primary, fontWeight: FontWeight.w700, fontSize: 11.4, letterSpacing: 0.15),
            ),
          ),
        ],
      ),
    );
  }
}

class _WorkspaceChip extends StatelessWidget {
  const _WorkspaceChip({
    required this.chipKey,
    required this.label,
    required this.icon,
    required this.selected,
    required this.onTap,
    this.onLongPress,
    this.onSecondaryTapUp,
    this.branch = '',
    this.highlighted = false,
    this.dirty = false,
    this.dashedAccent = false,
  });

  final Key chipKey;
  final String label;
  final IconData icon;
  final bool selected;
  final VoidCallback onTap;
  final VoidCallback? onLongPress;
  final GestureTapUpCallback? onSecondaryTapUp;
  final String branch;
  final bool highlighted;
  final bool dirty;
  final bool dashedAccent;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);
    final dark = theme.brightness == Brightness.dark;
    final bg = selected
        ? mew.accentSoft.withValues(alpha: dark ? 0.95 : 1.0)
        : (dashedAccent ? Colors.transparent : scheme.surfaceContainerLow);
    final borderColor = highlighted || selected
        ? scheme.primary.withValues(alpha: dark ? 0.55 : 0.42)
        : (dashedAccent ? scheme.primary.withValues(alpha: 0.35) : mew.cardBorder.withValues(alpha: 0.85));
    final fg = selected || dashedAccent ? scheme.primary : scheme.onSurfaceVariant;

    return Material(
      color: bg,
      shape: StadiumBorder(
        side: BorderSide(color: borderColor, width: selected || highlighted ? 1.0 : 0.8),
      ),
      clipBehavior: Clip.antiAlias,
      child: GestureDetector(
        onSecondaryTapUp: onSecondaryTapUp,
        child: InkWell(
          key: chipKey,
          onTap: () {
            unawaited(HapticFeedback.selectionClick());
            onTap();
          },
          onLongPress: onLongPress,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(icon, size: 13.5, color: fg),
                const SizedBox(width: 4),
                ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 112),
                  child: Text(
                    label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.labelSmall?.copyWith(
                      color: fg,
                      fontWeight: selected ? FontWeight.w700 : FontWeight.w600,
                      fontSize: 11.4,
                    ),
                  ),
                ),
                if (branch.isNotEmpty) ...[
                  const SizedBox(width: 4),
                  ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 68),
                    child: Text(
                      '⎇ $branch',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.labelSmall?.copyWith(color: fg.withValues(alpha: 0.78), fontSize: 10.0),
                    ),
                  ),
                ],
                if (dirty) ...[
                  const SizedBox(width: 4),
                  Container(
                    width: 5.5,
                    height: 5.5,
                    decoration: BoxDecoration(color: mew.warning, shape: BoxShape.circle),
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _WorkCompactFooter extends StatelessWidget {
  const _WorkCompactFooter({required this.work, required this.settingsStore, required this.onClose});

  final WorkAppState work;
  final SettingsStore? settingsStore;
  final VoidCallback onClose;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);
    final dark = theme.brightness == Brightness.dark;
    final node = work.activeNode;
    final token = settingsStore?.githubToken.trim() ?? '';
    final username = settingsStore?.value.work.githubUsername.trim() ?? '';
    final githubConnected = token.isNotEmpty;
    final githubLabel = githubConnected
        ? (username.isNotEmpty ? '@$username' : t('GitHub 已连接', 'GitHub ready'))
        : t('连接 GitHub', 'Connect GitHub');
    final nodeState = node == null ? WorkConnectionState.disconnected : work.connectionStateFor(node.id);
    final dotColor = workNodeStatusColor(context, nodeState);

    return Padding(
      key: const ValueKey('work-drawer-node-footer'),
      padding: const EdgeInsets.fromLTRB(12, 6, 8, 2),
      child: Row(
        children: [
          Expanded(
            child: Material(
              color: Color.alphaBlend(
                (githubConnected ? mew.success : scheme.primary).withValues(alpha: dark ? 0.08 : 0.045),
                mew.cardSurface,
              ),
              shape: StadiumBorder(
                side: BorderSide(
                  color: githubConnected ? mew.success.withValues(alpha: 0.32) : mew.cardBorder.withValues(alpha: 0.85),
                  width: 0.8,
                ),
              ),
              clipBehavior: Clip.antiAlias,
              child: InkWell(
                key: const ValueKey('work-drawer-github-badge'),
                onTap: () {
                  FocusManager.instance.primaryFocus?.unfocus();
                  onClose();
                  unawaited(Navigator.of(context).pushNamed('/work/github'));
                },
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
                  child: Row(
                    children: [
                      Container(
                        width: 7,
                        height: 7,
                        decoration: BoxDecoration(
                          color: githubConnected ? mew.success : scheme.outline,
                          shape: BoxShape.circle,
                        ),
                      ),
                      const SizedBox(width: 6),
                      Icon(
                        Icons.hub_outlined,
                        size: 14.5,
                        color: githubConnected ? mew.success : scheme.onSurfaceVariant,
                      ),
                      const SizedBox(width: 5),
                      Expanded(
                        child: Text(
                          githubLabel,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.labelSmall?.copyWith(
                            fontSize: 11.4,
                            fontWeight: FontWeight.w600,
                            color: githubConnected ? scheme.onSurface : scheme.onSurfaceVariant,
                          ),
                        ),
                      ),
                      Icon(
                        Icons.chevron_right_rounded,
                        size: 15,
                        color: scheme.onSurfaceVariant.withValues(alpha: 0.7),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
          const SizedBox(width: 2),
          IconButton(
            key: const ValueKey('work-drawer-storage'),
            tooltip: t('存储与缓存管理', 'Storage & cache'),
            visualDensity: VisualDensity.compact,
            onPressed: () {
              FocusManager.instance.primaryFocus?.unfocus();
              onClose();
              unawaited(Navigator.of(context).pushNamed('/settings/storage'));
            },
            icon: Icon(Icons.storage_rounded, size: 18.5, color: scheme.onSurfaceVariant),
          ),
          Stack(
            clipBehavior: Clip.none,
            children: [
              IconButton(
                key: const ValueKey('work-drawer-node-settings'),
                tooltip: t('云电脑详情与热更', 'Node details'),
                visualDensity: VisualDensity.compact,
                onPressed: () {
                  FocusManager.instance.primaryFocus?.unfocus();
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
              if (node != null)
                Positioned(
                  right: 7,
                  top: 7,
                  child: IgnorePointer(
                    child: Container(
                      width: 7,
                      height: 7,
                      decoration: BoxDecoration(
                        color: dotColor,
                        shape: BoxShape.circle,
                        border: Border.all(color: scheme.surface, width: 1.2),
                      ),
                    ),
                  ),
                ),
            ],
          ),
        ],
      ),
    );
  }
}
