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

enum _WorkSessionMenuAction { pin, rename, branch, archive, delete }

enum _WorkWorkspaceMenuAction { newTask, edit, gitWorkflow, storage, remove }

SettingsStore? _maybeWatchSettingsStore(BuildContext context) {
  try {
    return Provider.of<SettingsStore>(context, listen: true);
  } on ProviderNotFoundException {
    return null;
  }
}

class _FolderGroup {
  const _FolderGroup({
    required this.id,
    required this.label,
    required this.path,
    required this.sessions,
    this.workspace,
    this.isNoProject = false,
    this.isOrphan = false,
  });

  final String id;
  final String label;
  final String path;
  final WorkWorkspaceInfo? workspace;
  final bool isNoProject;
  final bool isOrphan;
  final List<WorkSession> sessions;

  bool get isGitRepo => workspace?.isGitRepo ?? false;
  String get gitBranch => workspace?.gitBranch ?? '';
  int get dirtyCount => workspace?.dirtyCount ?? 0;

  DateTime? get latestUpdate => sessions.isEmpty ? null : sessions.first.updatedAt;
}

/// Work Mode sidebar content rendered inside [ChatDrawer] when the user toggles
/// the dual-mode pill to Work (`⚡ 工作`).
///
/// Renders a Codex/Antigravity Desktop-style collapsible project folder tree
/// scoped strictly to the single active cloud computer, with live status badges,
/// search auto-expansion, per-folder task caps, and rich context actions.
class WorkDrawerPanel extends StatefulWidget {
  const WorkDrawerPanel({super.key, this.embedded = false, required this.onClose});

  final bool embedded;
  final VoidCallback onClose;

  @override
  State<WorkDrawerPanel> createState() => _WorkDrawerPanelState();
}

class _WorkDrawerPanelState extends State<WorkDrawerPanel> {
  final _searchCtrl = TextEditingController();
  final Map<String, bool> _expandedOverrides = {};
  final Set<String> _showAllFolders = {};

  String? _menuOpenId;
  String? _workspaceMenuOpenId;
  String? _hoveredFolderId;
  String? _hoveredSessionId;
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

  String _stateKey(String nodeId, String folderId) => '$nodeId::$folderId';

  bool _isFolderExpanded(String nodeId, String folderId, bool defaultExpanded) =>
      _expandedOverrides[_stateKey(nodeId, folderId)] ?? defaultExpanded;

  void _toggleFolderExpanded(String nodeId, String folderId, bool currentExpanded) {
    unawaited(HapticFeedback.selectionClick());
    setState(() {
      _expandedOverrides[_stateKey(nodeId, folderId)] = !currentExpanded;
    });
  }

  void _toggleAllFolders(String nodeId, List<_FolderGroup> folders, bool allExpanded) {
    unawaited(HapticFeedback.selectionClick());
    setState(() {
      final target = !allExpanded;
      for (final folder in folders) {
        _expandedOverrides[_stateKey(nodeId, folder.id)] = target;
      }
    });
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
      if (!widget.embedded) widget.onClose();
    } catch (e) {
      if (mounted) toast(context, '$e', error: true);
    }
  }

  String _labelFromPath(String rawPath) {
    final last = rawPath.split('/').where((e) => e.isNotEmpty).lastOrNull;
    return (last != null && last.isNotEmpty) ? last : rawPath;
  }

  String _workspaceLabelFor(WorkSession session, List<WorkWorkspaceInfo> workspaces) {
    if (session.isNoProject) return t('无项目', 'No project');
    if (session.workspaceName.trim().isNotEmpty) return session.workspaceName.trim();
    for (final ws in workspaces) {
      if (ws.id == session.workspacePath || ws.path == session.workspacePath) {
        if (ws.name.trim().isNotEmpty) return ws.name.trim();
      }
    }
    return _labelFromPath(session.workspacePath);
  }

  int _compareSessions(WorkSession a, WorkSession b) {
    if (a.pinned != b.pinned) return a.pinned ? -1 : 1;
    return b.updatedAt.compareTo(a.updatedAt);
  }

  List<_FolderGroup> _buildFolderGroups(List<WorkWorkspaceInfo> workspaces, List<WorkSession> nodeSessions) {
    final groups = <_FolderGroup>[];
    final assignedIds = <String>{};

    for (final ws in workspaces) {
      final folderId = ws.id.isNotEmpty ? ws.id : ws.path;
      final matched = <WorkSession>[];
      for (final session in nodeSessions) {
        if (session.isNoProject || assignedIds.contains(session.id)) continue;
        final matchesId = ws.id.isNotEmpty && session.workspacePath == ws.id;
        final matchesPath = ws.path.isNotEmpty && session.workspacePath == ws.path;
        if (matchesId || matchesPath) {
          matched.add(session);
          assignedIds.add(session.id);
        }
      }
      matched.sort(_compareSessions);
      final label = ws.name.trim().isNotEmpty ? ws.name.trim() : _labelFromPath(ws.path);
      groups.add(
        _FolderGroup(
          id: folderId,
          label: label.isEmpty ? folderId : label,
          path: ws.path.isNotEmpty ? ws.path : folderId,
          workspace: ws,
          sessions: matched,
        ),
      );
    }

    // Auto-group orphan session paths not matching any registered workspace.
    final orphanBuckets = <String, List<WorkSession>>{};
    for (final session in nodeSessions) {
      if (session.isNoProject || assignedIds.contains(session.id)) continue;
      orphanBuckets.putIfAbsent(session.workspacePath, () => []).add(session);
      assignedIds.add(session.id);
    }
    final orphanGroups = <_FolderGroup>[];
    for (final entry in orphanBuckets.entries) {
      final bucket = entry.value..sort(_compareSessions);
      final label = _workspaceLabelFor(bucket.first, workspaces);
      orphanGroups.add(
        _FolderGroup(
          id: entry.key,
          label: label.isEmpty ? entry.key : label,
          path: entry.key,
          isOrphan: true,
          sessions: bucket,
        ),
      );
    }
    orphanGroups.sort((a, b) {
      final aDate = a.latestUpdate ?? DateTime.fromMillisecondsSinceEpoch(0);
      final bDate = b.latestUpdate ?? DateTime.fromMillisecondsSinceEpoch(0);
      return bDate.compareTo(aDate);
    });
    groups.addAll(orphanGroups);

    // Virtual No-Project scratch folder.
    final scratch = nodeSessions.where((s) => s.isNoProject).toList()..sort(_compareSessions);
    groups.add(
      _FolderGroup(id: '_none', label: t('无项目', 'No project'), path: '_none', isNoProject: true, sessions: scratch),
    );

    return groups;
  }

  Future<void> _folderMenu(BuildContext anchorContext, WorkAppState work, _FolderGroup folder) async {
    FocusManager.instance.primaryFocus?.unfocus();
    unawaited(HapticFeedback.mediumImpact());
    final anchorRect = anchorRectOf(anchorContext);
    final ws = folder.workspace;
    setState(() => _workspaceMenuOpenId = folder.id);
    _WorkWorkspaceMenuAction? action;
    try {
      final actions = ws != null
          ? [
              CompactPopoverAction(
                key: const ValueKey('work-ws-action-new'),
                value: _WorkWorkspaceMenuAction.newTask,
                icon: Icons.add_task_rounded,
                label: t('在此项目新建任务', 'New task here'),
              ),
              CompactPopoverAction(
                key: const ValueKey('work-ws-action-edit'),
                value: _WorkWorkspaceMenuAction.edit,
                icon: Icons.edit_outlined,
                label: t('编辑项目', 'Edit project'),
              ),
              CompactPopoverAction(
                key: const ValueKey('work-ws-action-git'),
                value: _WorkWorkspaceMenuAction.gitWorkflow,
                icon: Icons.commit_rounded,
                label: t('Git 工作流 / 提交 PR', 'Git Workflow / PR'),
              ),
              CompactPopoverAction(
                key: const ValueKey('work-ws-action-storage'),
                value: _WorkWorkspaceMenuAction.storage,
                icon: Icons.storage_rounded,
                label: t('存储与缓存', 'Storage & cache'),
              ),
              CompactPopoverAction(
                key: const ValueKey('work-ws-action-remove'),
                value: _WorkWorkspaceMenuAction.remove,
                icon: Icons.delete_outline_rounded,
                label: t('移除项目', 'Remove project'),
                destructive: true,
                dividerBefore: true,
              ),
            ]
          : [
              CompactPopoverAction(
                key: const ValueKey('work-ws-action-new'),
                value: _WorkWorkspaceMenuAction.newTask,
                icon: Icons.add_task_rounded,
                label: folder.isNoProject ? t('新建无项目任务', 'New scratch task') : t('在此目录新建任务', 'New task here'),
              ),
              CompactPopoverAction(
                key: const ValueKey('work-ws-action-storage'),
                value: _WorkWorkspaceMenuAction.storage,
                icon: Icons.storage_rounded,
                label: t('存储与缓存', 'Storage & cache'),
              ),
            ];
      action = await showAnchoredPopoverMenu<_WorkWorkspaceMenuAction>(
        context,
        anchorRect: anchorRect,
        menuKey: const ValueKey('work-workspace-popover'),
        actions: actions,
      );
    } finally {
      if (mounted && _workspaceMenuOpenId == folder.id) {
        setState(() => _workspaceMenuOpenId = null);
      }
    }
    if (!mounted || action == null) return;
    switch (action) {
      case _WorkWorkspaceMenuAction.newTask:
        await _createSession(work, workspacePath: folder.id);
      case _WorkWorkspaceMenuAction.edit:
        if (ws != null) {
          await showEditProjectSheet(context, work, ws);
        }
      case _WorkWorkspaceMenuAction.gitWorkflow:
        if (ws != null) {
          await showGitWorkflowSheet(context, work, ws.id);
        }
      case _WorkWorkspaceMenuAction.storage:
        if (!widget.embedded) widget.onClose();
        unawaited(Navigator.of(context).pushNamed('/settings/storage', arguments: folder.isNoProject ? 1 : 0));
      case _WorkWorkspaceMenuAction.remove:
        if (ws != null) {
          await _confirmRemoveWorkspace(work, ws);
        }
    }
  }

  Future<void> _confirmRemoveWorkspace(WorkAppState work, WorkWorkspaceInfo ws) async {
    var deleteFiles = false;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogCtx) => StatefulBuilder(
        builder: (ctx, setDialogState) {
          final scheme = Theme.of(ctx).colorScheme;
          return AlertDialog(
            title: Text(t('移除项目「${ws.name}」', 'Remove "${ws.name}"')),
            content: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  t(
                    '默认仅从项目列表中移除注册记录，保留服务器文件。',
                    'By default this removes only the workspace registration and keeps server files intact.',
                  ),
                  style: Theme.of(ctx).textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant, height: 1.45),
                ),
                const SizedBox(height: 8),
                CheckboxListTile(
                  key: const ValueKey('work-ws-remove-delete-files'),
                  dense: true,
                  contentPadding: EdgeInsets.zero,
                  controlAffinity: ListTileControlAffinity.leading,
                  value: deleteFiles,
                  onChanged: (v) => setDialogState(() => deleteFiles = v ?? false),
                  title: Text(
                    t('同时删除服务器上的项目文件', 'Also delete project files on server'),
                    style: Theme.of(ctx).textTheme.bodySmall?.copyWith(
                      color: deleteFiles ? scheme.error : scheme.onSurface,
                      fontWeight: deleteFiles ? FontWeight.w700 : FontWeight.w500,
                    ),
                  ),
                ),
              ],
            ),
            actions: [
              TextButton(onPressed: () => Navigator.of(dialogCtx).pop(false), child: Text(t('取消', 'Cancel'))),
              FilledButton(
                style: FilledButton.styleFrom(backgroundColor: scheme.error, foregroundColor: scheme.onError),
                onPressed: () => Navigator.of(dialogCtx).pop(true),
                child: Text(deleteFiles ? t('移除并删除文件', 'Remove & Delete') : t('移除项目', 'Remove')),
              ),
            ],
          );
        },
      ),
    );
    if (confirmed != true || !mounted) return;
    try {
      await work.deleteProjectWorkspace(ws.id, deleteFiles: deleteFiles);
      if (mounted) {
        toast(
          context,
          deleteFiles
              ? t('已移除项目并删除远端文件', 'Project removed and remote files deleted')
              : t('已从列表移除项目', 'Project removed'),
        );
      }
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
            key: const ValueKey('work-action-branch'),
            value: _WorkSessionMenuAction.branch,
            icon: Icons.call_split_rounded,
            label: t('创建新分支', 'Create branch'),
          ),
          CompactPopoverAction(
            key: const ValueKey('work-action-archive'),
            value: _WorkSessionMenuAction.archive,
            icon: Icons.archive_outlined,
            label: t('归档', 'Archive'),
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
      case _WorkSessionMenuAction.branch:
        await _promptBranchSession(work, session);
      case _WorkSessionMenuAction.archive:
        try {
          await work.archiveSession(session.id);
          if (mounted) {
            toast(context, t('已归档，可在「数据管理」中查看或彻底清理', 'Archived. Manage or purge it in Data Management.'));
          }
        } catch (e) {
          if (mounted) toast(context, '$e', error: true);
        }
      case _WorkSessionMenuAction.delete:
        if (await confirm(
          context,
          t('永久删除这个工作任务？此操作不可恢复。', 'Permanently delete this work task? This cannot be undone.'),
          destructive: true,
        )) {
          try {
            await work.hardDeleteSession(session.id);
          } catch (e) {
            if (mounted) toast(context, '$e', error: true);
          }
        }
    }
  }

  Future<void> _promptBranchSession(WorkAppState work, WorkSession session) async {
    final result = await showDialog<({String title, bool createGitWorktree})>(
      context: context,
      builder: (_) => _BranchSessionDialog(isNoProject: session.isNoProject),
    );
    if (result == null || !mounted) return;
    try {
      await work.forkSession(
        session.id,
        title: result.title.isEmpty ? null : result.title,
        createGitWorktree: result.createGitWorktree,
      );
      work.setMode(AppWorkspaceMode.work);
      if (mounted) {
        toast(
          context,
          result.createGitWorktree
              ? t('已创建独立 Worktree 分支并打开', 'Branched task opened in new worktree')
              : t('已创建新分支并打开任务', 'Branched task opened'),
        );
        if (!widget.embedded) widget.onClose();
      }
    } catch (e) {
      if (mounted) toast(context, '$e', error: true);
    }
  }

  @override
  Widget build(BuildContext context) {
    final work = context.watch<WorkAppState>();
    final settingsStore = _maybeWatchSettingsStore(context);
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);
    final dark = theme.brightness == Brightness.dark;
    final activeNode = work.activeNode;
    final workspaces = work.activeWorkspaces;
    final query = _searchCtrl.text.trim().toLowerCase();
    final isDesktop = widget.embedded || MediaQuery.sizeOf(context).width >= 900;
    final previewLimit = isDesktop ? 5 : 3;

    final nodeSessions = activeNode == null ? const <WorkSession>[] : work.sessionsForNode(activeNode.id);
    final allFolders = activeNode == null ? const <_FolderGroup>[] : _buildFolderGroups(workspaces, nodeSessions);

    final visibleFolders = <_FolderGroup>[];
    if (query.isEmpty) {
      visibleFolders.addAll(allFolders);
    } else {
      for (final folder in allFolders) {
        final labelLower = folder.label.toLowerCase();
        final matches = folder.sessions.where((s) {
          return s.title.toLowerCase().contains(query) ||
              labelLower.contains(query) ||
              s.gitBranch.toLowerCase().contains(query) ||
              s.lastPreview.toLowerCase().contains(query);
        }).toList();
        if (matches.isNotEmpty) {
          visibleFolders.add(
            _FolderGroup(
              id: folder.id,
              label: folder.label,
              path: folder.path,
              workspace: folder.workspace,
              isNoProject: folder.isNoProject,
              isOrphan: folder.isOrphan,
              sessions: matches,
            ),
          );
        }
      }
    }

    final activeNodeId = activeNode?.id ?? '';
    final allExpanded =
        allFolders.isNotEmpty && allFolders.every((f) => _isFolderExpanded(activeNodeId, f.id, isDesktop));

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // Top CTA row
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 6, 10, 6),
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
                    style: const TextStyle(fontWeight: FontWeight.w700, fontSize: 12.6),
                  ),
                ),
              ),
              if (activeNode != null) ...[
                const SizedBox(width: 5),
                OutlinedButton.icon(
                  key: const ValueKey('work-drawer-new-project'),
                  style: OutlinedButton.styleFrom(
                    shape: const StadiumBorder(),
                    padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 8),
                    minimumSize: const Size(0, 36),
                    side: BorderSide(color: mew.cardBorder, width: 0.9),
                  ),
                  onPressed: () => unawaited(showCreateProjectSheet(context, work)),
                  icon: const Icon(Icons.create_new_folder_outlined, size: 15.5),
                  label: Text(
                    t('新建项目', 'Project'),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 12.0),
                  ),
                ),
                const SizedBox(width: 2),
                IconButton(
                  key: const ValueKey('work-drawer-toggle-all-folders'),
                  tooltip: allExpanded ? t('全部折起', 'Collapse all') : t('全部展开', 'Expand all'),
                  visualDensity: VisualDensity.compact,
                  constraints: const BoxConstraints.tightFor(width: 32, height: 32),
                  padding: EdgeInsets.zero,
                  onPressed: allFolders.isEmpty ? null : () => _toggleAllFolders(activeNodeId, allFolders, allExpanded),
                  icon: Icon(
                    allExpanded ? Icons.unfold_less_rounded : Icons.unfold_more_rounded,
                    size: 18.5,
                    color: scheme.onSurfaceVariant,
                  ),
                ),
                IconButton(
                  key: const ValueKey('work-drawer-refresh'),
                  tooltip: t('刷新项目与历史', 'Refresh projects & history'),
                  visualDensity: VisualDensity.compact,
                  constraints: const BoxConstraints.tightFor(width: 32, height: 32),
                  padding: EdgeInsets.zero,
                  onPressed: _refreshing ? null : () => unawaited(_refreshAll(work)),
                  icon: _refreshing
                      ? SizedBox(
                          width: 14.5,
                          height: 14.5,
                          child: CircularProgressIndicator(strokeWidth: 2, color: scheme.primary),
                        )
                      : Icon(Icons.refresh_rounded, size: 18, color: scheme.onSurfaceVariant),
                ),
              ],
            ],
          ),
        ),

        // Search filter
        if (activeNode != null)
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 2, 12, 8),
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
                  fillColor: scheme.surfaceContainerLow.withValues(alpha: dark ? 0.72 : 0.92),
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
                    borderSide: BorderSide(color: mew.cardBorder.withValues(alpha: 0.78), width: 0.8),
                  ),
                  focusedBorder: OutlineInputBorder(
                    borderRadius: MewRadius.rPill,
                    borderSide: BorderSide(color: scheme.primary.withValues(alpha: 0.60), width: 1.0),
                  ),
                ),
              ),
            ),
          ),

        // Vertical Collapsible Project Folder Tree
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
                  child: visibleFolders.isEmpty
                      ? ListView(
                          physics: const AlwaysScrollableScrollPhysics(),
                          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 24),
                          children: [
                            EmptyState(
                              icon: Icons.search_off_rounded,
                              title: t('未找到匹配任务', 'No matching tasks'),
                              subtitle: t('试试更换关键词或清除搜索。', 'Try a different keyword or clear the search.'),
                            ),
                          ],
                        )
                      : ListView.separated(
                          physics: const AlwaysScrollableScrollPhysics(),
                          keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
                          padding: const EdgeInsets.fromLTRB(10, 0, 10, 10),
                          itemCount: visibleFolders.length,
                          separatorBuilder: (_, _) => const SizedBox(height: 8),
                          itemBuilder: (context, index) => _buildFolderCard(
                            context,
                            work: work,
                            nodeId: activeNodeId,
                            folder: visibleFolders[index],
                            query: query,
                            defaultExpanded: isDesktop,
                            previewLimit: previewLimit,
                          ),
                        ),
                ),
        ),

        Divider(height: 1, color: scheme.outlineVariant.withValues(alpha: 0.7)),
        _WorkCompactFooter(work: work, settingsStore: settingsStore, onClose: widget.onClose),
      ],
    );
  }

  Widget _buildFolderCard(
    BuildContext context, {
    required WorkAppState work,
    required String nodeId,
    required _FolderGroup folder,
    required String query,
    required bool defaultExpanded,
    required int previewLimit,
  }) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);
    final dark = theme.brightness == Brightness.dark;
    final stateKey = _stateKey(nodeId, folder.id);
    final isSearching = query.isNotEmpty;
    final expanded = isSearching || _isFolderExpanded(nodeId, folder.id, defaultExpanded);
    final showAll = isSearching || _showAllFolders.contains(stateKey);
    final hovered = _hoveredFolderId == folder.id;
    final menuOpen = _workspaceMenuOpenId == folder.id;

    // Live folder-level status rollup.
    var runningCount = 0;
    var pendingApprovals = 0;
    for (final session in folder.sessions) {
      final controller = work.controllerForSession(session.id);
      pendingApprovals += controller != null ? controller.pendingApprovals.length : session.unreadApprovals;
      final state = controller != null ? controller.sessionState : session.state;
      final activeAgents = controller != null ? controller.activeAgentCount : session.activeAgentCount;
      if (state.isActive || activeAgents > 0) runningCount++;
    }

    final animDuration = MewMotion.duration(context, MewMotion.fast);
    final cardFill = expanded
        ? Color.alphaBlend(scheme.primary.withValues(alpha: dark ? 0.08 : 0.045), mew.cardSurface)
        : (hovered
              ? Color.alphaBlend(scheme.primary.withValues(alpha: dark ? 0.05 : 0.025), mew.cardSurface)
              : mew.cardSurface);
    final cardBorder = menuOpen
        ? scheme.primary.withValues(alpha: dark ? 0.65 : 0.55)
        : expanded
        ? scheme.primary.withValues(alpha: dark ? 0.42 : 0.30)
        : mew.cardBorder.withValues(alpha: dark ? 0.85 : 0.90);
    final cardShadow = expanded
        ? [
            BoxShadow(
              color: scheme.primary.withValues(alpha: dark ? 0.14 : 0.08),
              blurRadius: 12,
              offset: const Offset(0, 3),
            ),
            BoxShadow(
              color: mew.shadowColor.withValues(alpha: dark ? 0.24 : 0.05),
              blurRadius: 6,
              offset: const Offset(0, 1),
            ),
          ]
        : const <BoxShadow>[];

    final visibleSessions = showAll ? folder.sessions : folder.sessions.take(previewLimit).toList();
    final hiddenCount = folder.sessions.length - previewLimit;
    final showInlineActions = expanded || hovered || menuOpen;

    return AnimatedContainer(
      duration: animDuration,
      curve: MewMotion.decelerate,
      decoration: BoxDecoration(
        color: cardFill,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: cardBorder, width: (expanded || menuOpen) ? 1.15 : 0.85),
        boxShadow: cardShadow,
      ),
      clipBehavior: Clip.antiAlias,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          MouseRegion(
            onEnter: (_) {
              if (_hoveredFolderId != folder.id) setState(() => _hoveredFolderId = folder.id);
            },
            onExit: (_) {
              if (_hoveredFolderId == folder.id) setState(() => _hoveredFolderId = null);
            },
            child: Builder(
              builder: (headerContext) => Material(
                color: Colors.transparent,
                child: GestureDetector(
                  onSecondaryTapUp: (_) => unawaited(_folderMenu(headerContext, work, folder)),
                  child: InkWell(
                    key: ValueKey('work-folder-${folder.id}'),
                    hoverColor: scheme.primary.withValues(alpha: dark ? 0.10 : 0.05),
                    onTap: isSearching ? null : () => _toggleFolderExpanded(nodeId, folder.id, expanded),
                    onLongPress: () => unawaited(_folderMenu(headerContext, work, folder)),
                    child: Padding(
                      padding: const EdgeInsets.fromLTRB(0, 8, 6, 8),
                      child: Row(
                        children: [
                          // Crisp 3px vertical primary accent bar when expanded
                          AnimatedContainer(
                            duration: animDuration,
                            curve: MewMotion.decelerate,
                            width: 3,
                            height: expanded ? 26 : 0,
                            margin: const EdgeInsets.only(right: 6),
                            decoration: BoxDecoration(
                              color: expanded ? scheme.primary : Colors.transparent,
                              borderRadius: const BorderRadius.horizontal(right: Radius.circular(3)),
                            ),
                          ),
                          // 30x30 Folder Icon Badge
                          AnimatedContainer(
                            duration: animDuration,
                            curve: MewMotion.decelerate,
                            width: 30,
                            height: 30,
                            decoration: BoxDecoration(
                              borderRadius: BorderRadius.circular(9),
                              gradient: expanded
                                  ? LinearGradient(
                                      begin: Alignment.topLeft,
                                      end: Alignment.bottomRight,
                                      colors: [
                                        scheme.primary.withValues(alpha: dark ? 0.30 : 0.20),
                                        mew.accentGlow.withValues(alpha: dark ? 0.18 : 0.22),
                                      ],
                                    )
                                  : null,
                              color: expanded
                                  ? null
                                  : scheme.surfaceContainerHigh.withValues(alpha: dark ? 0.72 : 0.90),
                              border: Border.all(
                                color: expanded
                                    ? scheme.primary.withValues(alpha: dark ? 0.50 : 0.38)
                                    : mew.cardBorder.withValues(alpha: 0.75),
                                width: expanded ? 1.0 : 0.8,
                              ),
                              boxShadow: expanded
                                  ? [
                                      BoxShadow(
                                        color: scheme.primary.withValues(alpha: dark ? 0.28 : 0.18),
                                        blurRadius: 8,
                                        offset: const Offset(0, 2),
                                      ),
                                    ]
                                  : null,
                            ),
                            child: Icon(
                              folder.isNoProject
                                  ? (expanded ? Icons.auto_awesome_rounded : Icons.auto_awesome_outlined)
                                  : (expanded ? Icons.folder_open_rounded : Icons.folder_rounded),
                              size: 16.5,
                              color: expanded ? scheme.primary : scheme.onSurfaceVariant,
                            ),
                          ),
                          const SizedBox(width: 8),
                          // Name + optional git branch subtitle
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Row(
                                  children: [
                                    Flexible(
                                      child: Text(
                                        folder.label,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: theme.textTheme.titleSmall?.copyWith(
                                          fontSize: 13.0,
                                          fontWeight: expanded ? FontWeight.w800 : FontWeight.w700,
                                          color: expanded ? scheme.onSurface : scheme.onSurface.withValues(alpha: 0.90),
                                          height: 1.2,
                                        ),
                                      ),
                                    ),
                                    if (folder.dirtyCount > 0) ...[
                                      const SizedBox(width: 5),
                                      Container(
                                        width: 6,
                                        height: 6,
                                        decoration: BoxDecoration(color: mew.warning, shape: BoxShape.circle),
                                      ),
                                    ],
                                    if (pendingApprovals > 0) ...[
                                      const SizedBox(width: 5),
                                      Container(
                                        constraints: const BoxConstraints(minWidth: 16),
                                        height: 16,
                                        padding: const EdgeInsets.symmetric(horizontal: 4),
                                        alignment: Alignment.center,
                                        decoration: BoxDecoration(color: scheme.error, borderRadius: MewRadius.rPill),
                                        child: Text(
                                          pendingApprovals > 9 ? '9+' : '$pendingApprovals',
                                          style: TextStyle(
                                            color: scheme.onError,
                                            fontSize: 9.5,
                                            fontWeight: FontWeight.w800,
                                            height: 1,
                                          ),
                                        ),
                                      ),
                                    ] else if (runningCount > 0) ...[
                                      const SizedBox(width: 5),
                                      SizedBox(
                                        width: 11,
                                        height: 11,
                                        child: CircularProgressIndicator(strokeWidth: 1.8, color: scheme.primary),
                                      ),
                                    ],
                                  ],
                                ),
                                if (folder.isGitRepo && folder.gitBranch.isNotEmpty) ...[
                                  const SizedBox(height: 1.5),
                                  Text(
                                    '⎇ ${folder.gitBranch}',
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: theme.textTheme.labelSmall?.copyWith(
                                      fontSize: 10.2,
                                      color: expanded
                                          ? scheme.primary.withValues(alpha: 0.85)
                                          : scheme.onSurfaceVariant.withValues(alpha: 0.82),
                                      fontWeight: FontWeight.w600,
                                      height: 1.15,
                                    ),
                                  ),
                                ],
                              ],
                            ),
                          ),
                          const SizedBox(width: 4),
                          // Compact task count pill
                          Container(
                            constraints: const BoxConstraints(minWidth: 20),
                            padding: const EdgeInsets.symmetric(horizontal: 5.5, vertical: 2),
                            alignment: Alignment.center,
                            decoration: BoxDecoration(
                              color: expanded
                                  ? scheme.primary.withValues(alpha: dark ? 0.24 : 0.14)
                                  : scheme.surfaceContainerHigh.withValues(alpha: dark ? 0.72 : 0.85),
                              borderRadius: MewRadius.rPill,
                            ),
                            child: Text(
                              '${folder.sessions.length}',
                              style: theme.textTheme.labelSmall?.copyWith(
                                fontSize: 10.2,
                                fontWeight: FontWeight.w700,
                                color: expanded ? scheme.primary : scheme.onSurfaceVariant,
                                fontFeatures: const [FontFeature.tabularFigures()],
                                height: 1.1,
                              ),
                            ),
                          ),
                          if (showInlineActions) ...[
                            const SizedBox(width: 2),
                            _FolderActionIcon(
                              actionKey: ValueKey('work-folder-new-${folder.id}'),
                              icon: Icons.add_rounded,
                              tooltip: t('在此新建任务', 'New task here'),
                              onTap: () => unawaited(_createSession(work, workspacePath: folder.id)),
                            ),
                            Builder(
                              builder: (menuBtnCtx) => _FolderActionIcon(
                                actionKey: ValueKey('work-folder-menu-${folder.id}'),
                                icon: Icons.more_horiz_rounded,
                                tooltip: t('项目操作', 'Folder actions'),
                                onTap: () => unawaited(_folderMenu(menuBtnCtx, work, folder)),
                              ),
                            ),
                          ],
                          const SizedBox(width: 2),
                          AnimatedRotation(
                            turns: expanded ? 0.25 : 0.0,
                            duration: animDuration,
                            curve: MewMotion.decelerate,
                            child: Icon(
                              Icons.chevron_right_rounded,
                              size: 17,
                              color: expanded ? scheme.primary : scheme.onSurfaceVariant,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),

          // Collapsible Body with vertical tree guide rail
          Builder(
            builder: (context) {
              final body = !expanded
                  ? const SizedBox.shrink()
                  : Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Divider(height: 1, thickness: 0.7, color: scheme.primary.withValues(alpha: dark ? 0.20 : 0.14)),
                        if (folder.sessions.isEmpty)
                          InkWell(
                            hoverColor: scheme.primary.withValues(alpha: dark ? 0.08 : 0.04),
                            onTap: () => unawaited(_createSession(work, workspacePath: folder.id)),
                            child: Padding(
                              padding: const EdgeInsets.fromLTRB(34, 10, 12, 11),
                              child: Text(
                                folder.isNoProject
                                    ? t('暂无无项目任务 · 点击新建', 'No scratch tasks · Tap to start')
                                    : t('暂无任务 · 点击新建', 'No tasks yet · Tap to start'),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: theme.textTheme.labelSmall?.copyWith(
                                  color: scheme.onSurfaceVariant.withValues(alpha: 0.78),
                                  fontSize: 11.4,
                                ),
                              ),
                            ),
                          )
                        else
                          Padding(
                            padding: const EdgeInsets.fromLTRB(0, 5, 6, 7),
                            child: Stack(
                              children: [
                                Positioned(
                                  left: 22,
                                  top: 6,
                                  bottom: 8,
                                  child: IgnorePointer(
                                    child: Container(
                                      width: 1.5,
                                      decoration: BoxDecoration(
                                        color: scheme.primary.withValues(alpha: dark ? 0.30 : 0.22),
                                        borderRadius: MewRadius.rPill,
                                      ),
                                    ),
                                  ),
                                ),
                                Padding(
                                  padding: const EdgeInsets.only(left: 30),
                                  child: Column(
                                    mainAxisSize: MainAxisSize.min,
                                    crossAxisAlignment: CrossAxisAlignment.stretch,
                                    children: [
                                      for (final session in visibleSessions)
                                        _sessionTile(
                                          context,
                                          work,
                                          session,
                                          folder,
                                          session.id == work.activeSessionId,
                                        ),
                                      if (!isSearching && folder.sessions.length > previewLimit)
                                        _buildExpandLimitButton(
                                          context,
                                          folderId: folder.id,
                                          stateKey: stateKey,
                                          showAll: showAll,
                                          hiddenCount: hiddenCount,
                                        ),
                                    ],
                                  ),
                                ),
                              ],
                            ),
                          ),
                      ],
                    );
              if (MewMotion.reduceMotion(context)) return body;
              return AnimatedSize(
                duration: animDuration,
                curve: MewMotion.decelerate,
                alignment: Alignment.topCenter,
                child: body,
              );
            },
          ),
        ],
      ),
    );
  }

  Widget _buildExpandLimitButton(
    BuildContext context, {
    required String folderId,
    required String stateKey,
    required bool showAll,
    required int hiddenCount,
  }) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final dark = theme.brightness == Brightness.dark;
    return Padding(
      padding: const EdgeInsets.only(top: 4, bottom: 2),
      child: Material(
        color: scheme.primary.withValues(alpha: dark ? 0.12 : 0.07),
        borderRadius: MewRadius.rPill,
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          key: ValueKey(showAll ? 'work-folder-collapse-some-$folderId' : 'work-folder-expand-all-$folderId'),
          hoverColor: scheme.primary.withValues(alpha: dark ? 0.20 : 0.12),
          onTap: () {
            unawaited(HapticFeedback.selectionClick());
            setState(() {
              if (showAll) {
                _showAllFolders.remove(stateKey);
              } else {
                _showAllFolders.add(stateKey);
              }
            });
          },
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Icon(showAll ? Icons.expand_less_rounded : Icons.expand_more_rounded, size: 15, color: scheme.primary),
                const SizedBox(width: 4),
                Flexible(
                  child: Text(
                    showAll ? t('收起部分', 'Show less') : t('展开全部 (还有 $hiddenCount 条)', 'Show all ($hiddenCount more)'),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.labelSmall?.copyWith(
                      color: scheme.primary,
                      fontWeight: FontWeight.w700,
                      fontSize: 11.0,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _sessionTile(
    BuildContext context,
    WorkAppState work,
    WorkSession session,
    _FolderGroup folder,
    bool selected,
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
    final hovered = _hoveredSessionId == session.id;
    final title = session.title.trim().isEmpty
        ? (folder.label.isEmpty ? t('新工作任务', 'New work task') : folder.label)
        : session.title.trim();
    final preview = session.lastPreview.replaceAll(RegExp(r'\s+'), ' ').trim();
    final hasSubMeta = session.gitBranch.isNotEmpty || additions > 0 || deletions > 0;

    final tileColor = highlighted
        ? scheme.primaryContainer.withValues(alpha: dark ? 0.65 : 0.78)
        : selected
        ? scheme.secondaryContainer.withValues(alpha: dark ? 0.90 : 0.96)
        : hovered
        ? scheme.primary.withValues(alpha: dark ? 0.09 : 0.05)
        : Colors.transparent;

    return KeyedSubtree(
      key: ValueKey('work-session-${session.id}'),
      child: Dismissible(
        key: ValueKey('dismiss-work-${session.id}'),
        direction: DismissDirection.endToStart,
        confirmDismiss: (_) => confirm(
          context,
          t('永久删除这个工作任务？此操作不可恢复。', 'Permanently delete this work task? This cannot be undone.'),
          destructive: true,
        ),
        onDismissed: (_) => unawaited(work.hardDeleteSession(session.id)),
        background: Container(
          alignment: Alignment.centerRight,
          padding: const EdgeInsets.only(right: 16),
          margin: const EdgeInsets.symmetric(vertical: 2),
          decoration: BoxDecoration(color: scheme.errorContainer, borderRadius: BorderRadius.circular(10)),
          child: Icon(Icons.delete_outline_rounded, size: 18, color: scheme.onErrorContainer),
        ),
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 1.5),
          child: MouseRegion(
            onEnter: (_) {
              if (_hoveredSessionId != session.id) setState(() => _hoveredSessionId = session.id);
            },
            onExit: (_) {
              if (_hoveredSessionId == session.id) setState(() => _hoveredSessionId = null);
            },
            child: Builder(
              builder: (rowContext) => Material(
                color: tileColor,
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(10),
                  side: highlighted
                      ? BorderSide(color: scheme.primary.withValues(alpha: 0.55), width: 1.1)
                      : selected
                      ? BorderSide(color: scheme.primary.withValues(alpha: dark ? 0.30 : 0.22), width: 0.8)
                      : BorderSide.none,
                ),
                clipBehavior: Clip.antiAlias,
                child: GestureDetector(
                  onSecondaryTapUp: (_) => unawaited(_sessionMenu(rowContext, work, session)),
                  child: InkWell(
                    hoverColor: scheme.primary.withValues(alpha: dark ? 0.10 : 0.05),
                    onTap: () {
                      FocusManager.instance.primaryFocus?.unfocus();
                      unawaited(work.openSession(session.id));
                      work.setMode(AppWorkspaceMode.work);
                      if (!widget.embedded) widget.onClose();
                    },
                    onLongPress: () => unawaited(_sessionMenu(rowContext, work, session)),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 7),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            children: [
                              if (session.pinned) ...[
                                Icon(Icons.push_pin_rounded, size: 11.5, color: scheme.primary),
                                const SizedBox(width: 4),
                              ],
                              Expanded(
                                child: Text(
                                  title,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontWeight: (selected || highlighted) ? FontWeight.w700 : FontWeight.w600,
                                    fontSize: 12.6,
                                    height: 1.22,
                                  ),
                                ),
                              ),
                              if (pendingApprovals > 0) ...[
                                const SizedBox(width: 5),
                                Container(
                                  constraints: const BoxConstraints(minWidth: 17),
                                  height: 17,
                                  padding: const EdgeInsets.symmetric(horizontal: 4.5),
                                  alignment: Alignment.center,
                                  decoration: BoxDecoration(color: scheme.error, borderRadius: MewRadius.rPill),
                                  child: Text(
                                    pendingApprovals > 9 ? '9+' : '$pendingApprovals',
                                    style: TextStyle(color: scheme.onError, fontSize: 9.5, fontWeight: FontWeight.w800),
                                  ),
                                ),
                              ] else if (effectiveState.isActive || activeAgents > 0) ...[
                                const SizedBox(width: 5),
                                SizedBox(
                                  width: 12,
                                  height: 12,
                                  child: CircularProgressIndicator(strokeWidth: 1.9, color: scheme.primary),
                                ),
                              ],
                            ],
                          ),
                          if (hasSubMeta) ...[
                            const SizedBox(height: 3),
                            Wrap(
                              spacing: 6,
                              runSpacing: 2,
                              crossAxisAlignment: WrapCrossAlignment.center,
                              children: [
                                if (session.gitBranch.isNotEmpty)
                                  Text(
                                    '⎇ ${session.gitBranch}',
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: theme.textTheme.labelSmall?.copyWith(
                                      color: scheme.onSurfaceVariant,
                                      fontSize: 10.0,
                                    ),
                                  ),
                                if (additions > 0 || deletions > 0)
                                  RichText(
                                    text: TextSpan(
                                      style: theme.textTheme.labelSmall?.copyWith(
                                        fontSize: 9.8,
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
                          ],
                          if (preview.isNotEmpty) ...[
                            const SizedBox(height: 2.5),
                            Text(
                              preview,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: theme.textTheme.labelSmall?.copyWith(
                                color: scheme.onSurfaceVariant.withValues(alpha: 0.78),
                                fontSize: 10.8,
                                height: 1.22,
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
      ),
    );
  }
}

class _FolderActionIcon extends StatelessWidget {
  const _FolderActionIcon({required this.actionKey, required this.icon, required this.tooltip, required this.onTap});

  final Key actionKey;
  final IconData icon;
  final String tooltip;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final dark = Theme.of(context).brightness == Brightness.dark;
    return Tooltip(
      message: tooltip,
      child: Material(
        color: Colors.transparent,
        shape: const CircleBorder(),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          key: actionKey,
          hoverColor: scheme.primary.withValues(alpha: dark ? 0.22 : 0.12),
          onTap: onTap,
          child: SizedBox(width: 24, height: 24, child: Icon(icon, size: 15.5, color: scheme.onSurfaceVariant)),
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
                hoverColor: (githubConnected ? mew.success : scheme.primary).withValues(alpha: dark ? 0.14 : 0.08),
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

class _BranchSessionDialog extends StatefulWidget {
  const _BranchSessionDialog({required this.isNoProject});

  final bool isNoProject;

  @override
  State<_BranchSessionDialog> createState() => _BranchSessionDialogState();
}

class _BranchSessionDialogState extends State<_BranchSessionDialog> {
  final _titleCtrl = TextEditingController();
  late bool _createWorktree;

  @override
  void initState() {
    super.initState();
    _createWorktree = !widget.isNoProject;
  }

  @override
  void dispose() {
    _titleCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: Text(t('创建新分支任务', 'Create branched task')),
    content: SingleChildScrollView(
      child: SizedBox(
        width: 340,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            TextField(
              key: const ValueKey('work-branch-title-input'),
              controller: _titleCtrl,
              autofocus: false,
              decoration: InputDecoration(
                isDense: true,
                labelText: t('新任务标题（可选）', 'Branch task title (optional)'),
                hintText: t('留空则自动生成', 'Leave blank to auto-generate'),
                prefixIcon: const Icon(Icons.call_split_rounded, size: 19),
                border: OutlineInputBorder(borderRadius: MewRadius.rSm),
              ),
            ),
            const SizedBox(height: 8),
            SwitchListTile(
              key: const ValueKey('work-branch-worktree-switch'),
              dense: true,
              contentPadding: EdgeInsets.zero,
              title: Text(t('创建独立 Git Worktree 分支', 'Create isolated Git worktree branch')),
              subtitle: widget.isNoProject
                  ? Text(t('无项目会话不支持 Git Worktree', 'Scratch sessions have no Git repository'))
                  : null,
              value: _createWorktree,
              onChanged: widget.isNoProject ? null : (v) => setState(() => _createWorktree = v),
            ),
          ],
        ),
      ),
    ),
    actions: [
      TextButton(onPressed: () => Navigator.of(context).pop(), child: Text(t('取消', 'Cancel'))),
      FilledButton.icon(
        onPressed: () => Navigator.of(context).pop((title: _titleCtrl.text.trim(), createGitWorktree: _createWorktree)),
        icon: const Icon(Icons.call_split_rounded, size: 16),
        label: Text(t('创建分支', 'Create branch')),
      ),
    ],
  );
}
