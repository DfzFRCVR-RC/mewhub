import 'dart:async';
import 'dart:math' as math;

import 'package:fl_chart/fl_chart.dart';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../core/i18n.dart';
import '../../core/util.dart';
import '../../data/database.dart';
import '../../data/storage_manager.dart';
import '../../state/app_state.dart';
import '../../work/work.dart';
import '../theme.dart';
import '../widgets/common.dart';
import '../widgets/mew_dropdown.dart';
import '../work/work_node_detail_page.dart';

const _kCacheCategoryPresets = <String>[
  'node_modules',
  'build',
  '.dart_tool',
  'target',
  '__pycache__',
  'dist',
  '.gradle',
];

bool _isRemoteNotFoundError(String? err) {
  if (err == null) return false;
  final lower = err.toLowerCase();
  return lower.contains('404') || lower.contains('not found') || lower.contains('server outdated');
}

AppState? _maybeReadAppState(BuildContext context) {
  try {
    return context.read<AppState>();
  } on ProviderNotFoundException {
    return null;
  }
}

WorkAppState? _maybeWatchWorkState(BuildContext context) {
  try {
    return context.watch<WorkAppState>();
  } on ProviderNotFoundException {
    return null;
  }
}

WorkAppState? _maybeReadWorkState(BuildContext context) {
  try {
    return context.read<WorkAppState>();
  } on ProviderNotFoundException {
    return null;
  }
}

/// Unified storage and data management console covering remote Workspaces,
/// the `_none` scratch cache, and local/remote chat & session maintenance.
class DataManagementPage extends StatefulWidget {
  const DataManagementPage({super.key, this.initialTab = 0});

  final int initialTab;

  @override
  State<DataManagementPage> createState() => _DataManagementPageState();
}

class _DataManagementPageState extends State<DataManagementPage> with SingleTickerProviderStateMixin {
  late final TabController _tabController = TabController(
    length: 3,
    vsync: this,
    initialIndex: widget.initialTab.clamp(0, 2),
  );
  final TextEditingController _chatSearchCtrl = TextEditingController();

  String? _selectedNodeId;
  bool _loadingRemote = false;
  String? _remoteError;
  WorkStorageOverview? _overview;
  List<WorkScratchFile> _scratchFiles = const [];

  bool _loadingLocal = false;
  String? _localError;
  LocalStorageBreakdown? _localBreakdown;
  List<ConversationStorageEntry> _localChats = const [];

  int _dataSubTab = 0; // 0 = local chats, 1 = remote sessions
  String _chatSort = 'size'; // 'size' | 'time'
  final Set<String> _selectedChatIds = <String>{};
  final Set<String> _selectedSessionIds = <String>{};
  bool _busyAction = false;
  bool _upgradingRemote = false;

  @override
  void initState() {
    super.initState();
    _tabController.addListener(() {
      if (mounted) setState(() {});
    });
    _chatSearchCtrl.addListener(() {
      if (mounted) setState(() {});
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final work = _maybeReadWorkState(context);
      if (work != null && work.nodes.isNotEmpty) {
        _selectedNodeId = work.activeNodeId ?? work.nodes.first.id;
      }
      unawaited(_refreshAll());
    });
  }

  @override
  void dispose() {
    _tabController.dispose();
    _chatSearchCtrl.dispose();
    super.dispose();
  }

  String? _effectiveNodeId(WorkAppState? work) {
    if (work == null || work.nodes.isEmpty) return null;
    if (_selectedNodeId != null && work.nodes.any((n) => n.id == _selectedNodeId)) {
      return _selectedNodeId;
    }
    return work.activeNodeId ?? work.nodes.first.id;
  }

  Future<void> _refreshAll() async {
    await Future.wait([_loadRemote(), _loadLocal()]);
  }

  Future<void> _loadRemote() async {
    final work = _maybeReadWorkState(context);
    final nodeId = _effectiveNodeId(work);
    if (work == null || nodeId == null) {
      if (mounted) {
        setState(() {
          _overview = null;
          _scratchFiles = const [];
          _remoteError = null;
          _loadingRemote = false;
        });
      }
      return;
    }
    setState(() {
      _loadingRemote = true;
      _remoteError = null;
    });
    try {
      final overview = await work.fetchStorageOverview(nodeId);
      final files = overview.scratchFiles.isNotEmpty ? overview.scratchFiles : await _tryListScratch(work, nodeId);
      if (!mounted) return;
      setState(() {
        _overview = overview;
        _scratchFiles = files;
        _selectedSessionIds.removeWhere((id) => !overview.sessions.any((s) => s.sessionId == id));
      });
    } catch (e) {
      if (mounted) setState(() => _remoteError = '$e');
    } finally {
      if (mounted) setState(() => _loadingRemote = false);
    }
  }

  Future<List<WorkScratchFile>> _tryListScratch(WorkAppState work, String nodeId) async {
    try {
      return await work.listScratchFiles(nodeId);
    } catch (_) {
      return const [];
    }
  }

  Future<void> _loadLocal() async {
    final app = _maybeReadAppState(context);
    if (app == null) return;
    setState(() {
      _loadingLocal = true;
      _localError = null;
    });
    try {
      final breakdown = await LocalStorageManager.inspect(app.db);
      final chats = await app.db.conversationStorageEntries();
      if (!mounted) return;
      setState(() {
        _localBreakdown = breakdown;
        _localChats = chats;
        _selectedChatIds.removeWhere((id) => !chats.any((c) => c.id == id));
      });
    } catch (e) {
      if (mounted) setState(() => _localError = '$e');
    } finally {
      if (mounted) setState(() => _loadingLocal = false);
    }
  }

  Future<void> _runAction(Future<void> Function() action) async {
    if (_busyAction) return;
    setState(() => _busyAction = true);
    try {
      await action();
    } catch (e) {
      if (mounted) toast(context, '$e', error: true);
    } finally {
      if (mounted) setState(() => _busyAction = false);
    }
  }

  Future<void> _upgradeRemoteNode(WorkAppState work, String nodeId) async {
    if (_upgradingRemote) return;
    setState(() => _upgradingRemote = true);
    try {
      await work.triggerNodeUpgrade(nodeId, force: true);
      if (!mounted) return;
      toast(context, t('已下发远端热更任务，完成后正在刷新存储状态', 'Remote upgrade started'));
      await _loadRemote();
    } catch (e) {
      if (mounted) toast(context, t('触发热更失败：$e', 'Remote upgrade failed: $e'), error: true);
    } finally {
      if (mounted) setState(() => _upgradingRemote = false);
    }
  }

  Future<void> _cleanWorkspaceCache(WorkAppState work, String nodeId, WorkWorkspaceStorageInfo ws) async {
    final detected = ws.cacheDirs.where((d) => d.trim().isNotEmpty).toSet();
    final categories = <String>{..._kCacheCategoryPresets, ...detected}.toList();
    final selected = await showDialog<List<String>>(
      context: context,
      builder: (_) => _CacheCategoryDialog(workspaceName: ws.name, categories: categories, detected: detected),
    );
    if (selected == null || selected.isEmpty || !mounted) return;
    await _runAction(() async {
      final res = await work.cleanWorkspaceCache(nodeId, ws.id, categories: selected);
      if (!mounted) return;
      toast(
        context,
        t(
          '已清理「${ws.name}」缓存，释放 ${formatStorageBytes(res.freedBytes)}',
          'Cleaned "${ws.name}" cache — freed ${formatStorageBytes(res.freedBytes)}',
        ),
      );
      await _loadRemote();
    });
  }

  Future<void> _removeWorkspaceRecord(WorkAppState work, String nodeId, WorkWorkspaceStorageInfo ws) async {
    final ok = await confirm(
      context,
      t('移除工作区记录「${ws.name}」？', 'Remove workspace record "${ws.name}"?'),
      message: t(
        '仅从节点注册列表中移除该记录，不会删除服务器磁盘上的源代码文件。',
        'Removes only the registry entry on the node. Files on disk are kept.',
      ),
      ok: t('移除记录', 'Remove record'),
    );
    if (!ok || !mounted) return;
    await _runAction(() async {
      await _deleteWorkspace(work, nodeId, ws.id, deleteFiles: false);
      if (!mounted) return;
      toast(context, t('已移除工作区记录「${ws.name}」', 'Removed workspace "${ws.name}"'));
      await _loadRemote();
    });
  }

  Future<void> _deleteWorkspaceAndFiles(WorkAppState work, String nodeId, WorkWorkspaceStorageInfo ws) async {
    final step1 = await confirm(
      context,
      t('删除项目及磁盘文件？', 'Delete project and disk files?'),
      message: t(
        '将移除「${ws.name}」并永久删除服务器目录 ${ws.path} 下的所有文件。',
        'Removes "${ws.name}" and permanently deletes all files under ${ws.path}.',
      ),
      ok: t('继续确认', 'Continue'),
      destructive: true,
    );
    if (!step1 || !mounted) return;

    final step2 = await showDialog<bool>(
      context: context,
      builder: (_) => _DoubleConfirmDeleteDialog(workspaceName: ws.name, workspacePath: ws.path),
    );
    if (step2 != true || !mounted) return;

    await _runAction(() async {
      await _deleteWorkspace(work, nodeId, ws.id, deleteFiles: true);
      if (!mounted) return;
      toast(context, t('已永久删除「${ws.name}」及磁盘文件', 'Permanently deleted "${ws.name}" and files'));
      await _loadRemote();
    });
  }

  Future<void> _deleteWorkspace(
    WorkAppState work,
    String nodeId,
    String workspaceId, {
    required bool deleteFiles,
  }) async {
    if (work.activeNodeId == nodeId) {
      await work.deleteProjectWorkspace(workspaceId, deleteFiles: deleteFiles);
      return;
    }
    final transport = work.transportForNode(nodeId);
    if (transport != null) {
      await transport.deleteWorkspace(workspaceId, deleteFiles: deleteFiles);
      return;
    }
    await work.deleteProjectWorkspace(workspaceId, deleteFiles: deleteFiles);
  }

  Future<void> _previewScratchFile(WorkAppState work, String nodeId, WorkScratchFile file) async {
    if (file.isDir) return;
    try {
      final content = await work.readScratchFile(nodeId, file.relPath);
      if (!mounted) return;
      await showDialog<void>(
        context: context,
        builder: (ctx) => _ScratchPreviewDialog(file: file, content: content),
      );
    } catch (e) {
      if (mounted) toast(context, t('读取文件失败：$e', 'Failed to read file: $e'), error: true);
    }
  }

  Future<void> _deleteScratchFile(WorkAppState work, String nodeId, WorkScratchFile file) async {
    final ok = await confirm(
      context,
      t('删除缓存文件「${file.name}」？', 'Delete scratch file "${file.name}"?'),
      message: file.relPath,
      ok: t('删除', 'Delete'),
      destructive: true,
    );
    if (!ok || !mounted) return;
    await _runAction(() async {
      await work.deleteScratchFile(nodeId, file.relPath);
      if (!mounted) return;
      toast(context, t('已删除 ${file.name}', 'Deleted ${file.name}'));
      await _loadRemote();
    });
  }

  Future<void> _clearAllScratch(WorkAppState work, String nodeId) async {
    final ok = await confirm(
      context,
      t('清空无项目缓存？', 'Clear all scratch files?'),
      message: t('将删除远端 scratch 目录中的所有临时文件与目录。', 'Deletes all temporary files in the remote scratch directory.'),
      ok: t('清空', 'Clear all'),
      destructive: true,
    );
    if (!ok || !mounted) return;
    await _runAction(() async {
      final res = await work.clearAllScratchFiles(nodeId);
      if (!mounted) return;
      final freed = asInt(res['freed_bytes'] ?? res['freedBytes']);
      toast(context, t('已清空无项目缓存，释放 ${formatStorageBytes(freed)}', 'Cleared scratch (${formatStorageBytes(freed)})'));
      await _loadRemote();
    });
  }

  Future<void> _pruneRemote(
    WorkAppState work,
    String nodeId, {
    bool blobs = false,
    bool staging = false,
    bool archivedSessions = false,
    bool vacuumDb = false,
    required String title,
    required String message,
  }) async {
    final ok = await confirm(context, title, message: message, ok: t('执行', 'Proceed'));
    if (!ok || !mounted) return;
    await _runAction(() async {
      final res = await work.pruneNodeStorage(
        nodeId,
        blobs: blobs,
        staging: staging,
        archivedSessions: archivedSessions,
        vacuumDb: vacuumDb,
      );
      if (!mounted) return;
      final parts = <String>[
        if (res.freedBytes > 0)
          t('释放 ${formatStorageBytes(res.freedBytes)}', 'freed ${formatStorageBytes(res.freedBytes)}'),
        if (res.removedBlobs > 0) t('清理 ${res.removedBlobs} 个 Blob', '${res.removedBlobs} blobs'),
        if (res.purgedSessions > 0) t('删除 ${res.purgedSessions} 个会话', '${res.purgedSessions} sessions'),
        if (res.vacuumed) t('已完成 VACUUM', 'VACUUM complete'),
      ];
      toast(context, parts.isEmpty ? t('维护操作已完成', 'Maintenance complete') : parts.join(' · '));
      await _loadRemote();
    });
  }

  Future<void> _cleanOrphanAttachments(AppState app) async {
    await _runAction(() async {
      final res = await LocalStorageManager.cleanOrphanAttachments(app.db);
      if (!mounted) return;
      toast(
        context,
        t(
          '已清理 ${res.removedFiles} 个孤立附件，释放 ${formatStorageBytes(res.freedBytes)}',
          'Removed ${res.removedFiles} orphan files (${formatStorageBytes(res.freedBytes)})',
        ),
      );
      await _loadLocal();
    });
  }

  Future<void> _clearExports() async {
    await _runAction(() async {
      final res = await LocalStorageManager.clearExports();
      if (!mounted) return;
      toast(
        context,
        t(
          '已清空 ${res.removedFiles} 个导出文件，释放 ${formatStorageBytes(res.freedBytes)}',
          'Cleared ${res.removedFiles} export files (${formatStorageBytes(res.freedBytes)})',
        ),
      );
      await _loadLocal();
    });
  }

  Future<void> _clearLocalWorkCache(AppState app, WorkAppState? work) async {
    final ok = await confirm(
      context,
      t('清空本地 Work 缓存？', 'Clear local Work cache?'),
      message: t(
        '清除本地缓存的工作事件与未置顶会话，不影响已配对节点及远端数据。',
        'Clears cached work events and unpinned sessions. Paired nodes and remote data stay intact.',
      ),
      ok: t('清空缓存', 'Clear cache'),
    );
    if (!ok || !mounted) return;
    await _runAction(() async {
      final res = work != null ? await work.clearLocalWorkCache() : await app.db.clearLocalWorkEventsCache();
      if (!mounted) return;
      toast(
        context,
        t(
          '已清理 ${res.clearedEvents} 条事件与 ${res.clearedSessions} 个缓存会话',
          'Cleared ${res.clearedEvents} events & ${res.clearedSessions} cached sessions',
        ),
      );
      await _loadLocal();
    });
  }

  Future<void> _vacuumLocalDb(AppState app) async {
    await _runAction(() async {
      final res = await LocalStorageManager.vacuumDatabase(app.db);
      if (!mounted) return;
      toast(
        context,
        t(
          '本地数据库已压缩：${formatStorageBytes(res.beforeBytes)} → ${formatStorageBytes(res.afterBytes)}',
          'DB vacuumed: ${formatStorageBytes(res.beforeBytes)} → ${formatStorageBytes(res.afterBytes)}',
        ),
      );
      await _loadLocal();
    });
  }

  Future<void> _deleteSelectedChats(AppState app) async {
    final ids = _selectedChatIds.toList();
    if (ids.isEmpty) return;
    final ok = await confirm(
      context,
      t('批量删除 ${ids.length} 条对话？', 'Delete ${ids.length} conversations?'),
      message: t('删除后无法恢复。', 'This action cannot be undone.'),
      ok: t('删除', 'Delete'),
      destructive: true,
    );
    if (!ok || !mounted) return;
    await _runAction(() async {
      final deleted = await app.db.deleteConversationsBulk(ids);
      await app.refreshList();
      if (!mounted) return;
      setState(() => _selectedChatIds.clear());
      toast(context, t('已删除 $deleted 条对话', 'Deleted $deleted conversations'));
      await _loadLocal();
    });
  }

  Future<void> _deleteEmptyChats(AppState app) async {
    await _runAction(() async {
      final deleted = await app.db.deleteEmptyConversations();
      await app.refreshList();
      if (!mounted) return;
      toast(context, t('已清理 $deleted 条空对话', 'Removed $deleted empty conversations'));
      await _loadLocal();
    });
  }

  Future<void> _deleteOldChats(AppState app) async {
    final ok = await confirm(
      context,
      t('清理 30 天前未置顶对话？', 'Delete unpinned chats older than 30 days?'),
      message: t('已置顶的对话将被保留。', 'Pinned conversations will be preserved.'),
      ok: t('清理', 'Delete'),
      destructive: true,
    );
    if (!ok || !mounted) return;
    await _runAction(() async {
      final cutoff = DateTime.now().subtract(const Duration(days: 30));
      final deleted = await app.db.deleteConversationsOlderThan(cutoff, keepPinned: true);
      await app.refreshList();
      if (!mounted) return;
      toast(context, t('已清理 $deleted 条历史对话', 'Deleted $deleted old conversations'));
      await _loadLocal();
    });
  }

  Future<void> _bulkRemoteSessions(WorkAppState work, String nodeId, {required bool hardDelete}) async {
    final ids = _selectedSessionIds.toList();
    if (ids.isEmpty) return;
    final ok = await confirm(
      context,
      hardDelete
          ? t('彻底删除 ${ids.length} 个远端会话？', 'Permanently delete ${ids.length} sessions?')
          : t('归档 ${ids.length} 个远端会话？', 'Archive ${ids.length} sessions?'),
      message: hardDelete
          ? t('将永久移除远端事件日志与本地缓存，无法恢复。', 'Permanently deletes remote ledgers and local cache.')
          : t('会话将移入已归档列表，可稍后彻底清理。', 'Moves selected sessions to archived state.'),
      ok: hardDelete ? t('彻底删除', 'Delete') : t('归档', 'Archive'),
      destructive: hardDelete,
    );
    if (!ok || !mounted) return;
    await _runAction(() async {
      final res = await work.bulkDeleteSessions(nodeId, ids, hardDelete: hardDelete);
      if (!mounted) return;
      setState(() => _selectedSessionIds.clear());
      toast(
        context,
        hardDelete
            ? t(
                '已删除 ${res.deletedCount} 个会话（${res.freedEvents} 条事件）',
                'Deleted ${res.deletedCount} sessions (${res.freedEvents} events)',
              )
            : t('已归档 ${res.deletedCount} 个会话', 'Archived ${res.deletedCount} sessions'),
      );
      await _loadRemote();
    });
  }

  List<ConversationStorageEntry> get _filteredChats {
    final q = _chatSearchCtrl.text.trim().toLowerCase();
    final filtered = _localChats.where((c) {
      if (q.isEmpty) return true;
      return c.title.toLowerCase().contains(q) || c.id.toLowerCase().contains(q);
    }).toList();
    filtered.sort((a, b) {
      if (_chatSort == 'time') {
        return b.updatedAt.compareTo(a.updatedAt);
      }
      final cmp = b.bytes.compareTo(a.bytes);
      return cmp != 0 ? cmp : b.updatedAt.compareTo(a.updatedAt);
    });
    return filtered;
  }

  @override
  Widget build(BuildContext context) {
    final work = _maybeWatchWorkState(context);
    final app = _maybeReadAppState(context);
    final nodeId = _effectiveNodeId(work);
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;

    return Scaffold(
      appBar: AppBar(
        title: Text(t('存储与数据管理', 'Storage & Data')),
        actions: [
          if (work != null && work.nodes.length > 1 && nodeId != null)
            Padding(
              padding: const EdgeInsets.only(right: 4),
              child: MewDropdownButton<String>(
                key: const ValueKey('storage-node-selector'),
                compact: true,
                title: null,
                leadingIcon: Icons.dns_outlined,
                value: nodeId,
                options: [
                  for (final n in work.nodes)
                    MewDropdownOption<String>(
                      value: n.id,
                      label: n.name,
                      subtitle: n.address,
                      icon: Icons.dns_outlined,
                    ),
                ],
                onChanged: (nextId) {
                  setState(() {
                    _selectedNodeId = nextId;
                    _selectedSessionIds.clear();
                  });
                  unawaited(_loadRemote());
                },
              ),
            ),
          IconButton(
            key: const ValueKey('storage-refresh-btn'),
            tooltip: t('刷新', 'Refresh'),
            onPressed: (_loadingRemote || _loadingLocal || _busyAction) ? null : () => unawaited(_refreshAll()),
            icon: (_loadingRemote || _loadingLocal)
                ? SizedBox(
                    width: 18,
                    height: 18,
                    child: CircularProgressIndicator(strokeWidth: 2, color: scheme.primary),
                  )
                : const Icon(Icons.refresh_rounded),
          ),
        ],
      ),
      body: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 960),
          child: Column(
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 8, 16, 10),
                child: _StorageSummaryHeroCard(
                  tabIndex: _tabController.index,
                  overview: _overview,
                  localBreakdown: _localBreakdown,
                  loading: _tabController.index == 2 ? _loadingLocal : _loadingRemote,
                ),
              ),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16),
                child: _StorageSegmentedTabs(
                  key: const ValueKey('storage-segmented-tabs'),
                  controller: _tabController,
                  tabs: [
                    (Icons.folder_outlined, t('工作区', 'Workspaces')),
                    (Icons.auto_awesome_outlined, t('无项目缓存', 'Scratch')),
                    (Icons.storage_rounded, t('聊天与数据', 'Chats & Data')),
                  ],
                ),
              ),
              const SizedBox(height: 10),
              Expanded(
                child: TabBarView(
                  controller: _tabController,
                  children: [
                    _buildWorkspacesTab(work, nodeId),
                    _buildScratchTab(work, nodeId),
                    _buildDataTab(app, work, nodeId),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildRemoteUpgradeView(WorkAppState work, String nodeId, {required bool isScratch}) {
    return SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 28),
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 520),
          child: _RemoteStorageUpgradeCard(
            endpointHint: isScratch ? '/api/v1/storage/scratch' : '/api/v1/storage/overview',
            upgrading: _upgradingRemote,
            onUpgrade: () => unawaited(_upgradeRemoteNode(work, nodeId)),
            onOpenNodeDetail: () => unawaited(
              Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => WorkNodeDetailPage(nodeId: nodeId))),
            ),
            onRetry: () => unawaited(_loadRemote()),
          ),
        ),
      ),
    );
  }

  Widget _buildWorkspacesTab(WorkAppState? work, String? nodeId) {
    if (work == null || nodeId == null) {
      return EmptyState(
        icon: Icons.dns_outlined,
        title: t('暂无云电脑节点', 'No cloud nodes connected'),
        subtitle: t('连接远程工作节点后即可查看与清理项目工作区缓存。', 'Connect a remote node to inspect and clean workspaces.'),
      );
    }
    if (_loadingRemote && _overview == null) {
      return const Center(child: CircularProgressIndicator());
    }
    if (_remoteError != null && _overview == null) {
      if (_isRemoteNotFoundError(_remoteError)) {
        return _buildRemoteUpgradeView(work, nodeId, isScratch: false);
      }
      return EmptyState(
        icon: Icons.cloud_off_rounded,
        title: t('无法读取远端存储信息', 'Remote storage unavailable'),
        subtitle: _remoteError!,
        action: OutlinedButton.icon(
          onPressed: () => unawaited(_loadRemote()),
          icon: const Icon(Icons.refresh_rounded, size: 16),
          label: Text(t('重试', 'Retry')),
        ),
      );
    }

    final overview = _overview;
    final workspaces = overview?.workspaces ?? const <WorkWorkspaceStorageInfo>[];
    final maxWsBytes = workspaces.fold<int>(1, (acc, w) => math.max(acc, w.sizeBytes));
    final totalWs = overview?.workspacesTotalBytes ?? workspaces.fold<int>(0, (acc, w) => acc + w.sizeBytes);
    final freeDisk = overview?.diskFreeBytes ?? 0;
    final diskTotal = overview?.diskTotalBytes ?? 0;
    final usedRatio = diskTotal > 0 ? (totalWs / diskTotal).clamp(0.0, 1.0) : 0.0;
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);

    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 28),
      children: [
        MewCard(
          borderRadius: MewRadius.rLg,
          borderColor: mew.cardBorder,
          padding: const EdgeInsets.all(16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Wrap(
                spacing: 12,
                runSpacing: 6,
                alignment: WrapAlignment.spaceBetween,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  Text(
                    t('工作区总占用 ${formatStorageBytes(totalWs)}', 'Workspaces: ${formatStorageBytes(totalWs)}'),
                    style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w700),
                  ),
                  Text(
                    t('磁盘可用 ${formatStorageBytes(freeDisk)}', 'Free disk: ${formatStorageBytes(freeDisk)}'),
                    style: theme.textTheme.labelSmall?.copyWith(
                      color: scheme.onSurfaceVariant,
                      fontFeatures: const [FontFeature.tabularFigures()],
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              ClipRRect(
                borderRadius: MewRadius.rPill,
                child: LinearProgressIndicator(value: usedRatio, minHeight: 7),
              ),
            ],
          ),
        ),
        const SizedBox(height: 12),
        if (workspaces.isEmpty)
          EmptyState(
            icon: Icons.folder_open_rounded,
            title: t('还没有已登记的工作区', 'No registered workspaces'),
            subtitle: t('在云电脑模式中打开或克隆项目后将在此显示占用详情。', 'Projects added on this node appear here.'),
          )
        else
          for (final ws in workspaces) ...[
            _WorkspaceStorageCard(
              workspace: ws,
              maxBytes: maxWsBytes,
              busy: _busyAction,
              onCleanCache: () => unawaited(_cleanWorkspaceCache(work, nodeId, ws)),
              onRemoveRecord: () => unawaited(_removeWorkspaceRecord(work, nodeId, ws)),
              onDeleteFiles: () => unawaited(_deleteWorkspaceAndFiles(work, nodeId, ws)),
            ),
            const SizedBox(height: 12),
          ],
      ],
    );
  }

  Widget _buildScratchTab(WorkAppState? work, String? nodeId) {
    if (work == null || nodeId == null) {
      return EmptyState(
        icon: Icons.cleaning_services_outlined,
        title: t('暂无云电脑节点', 'No cloud nodes connected'),
        subtitle: t('连接远程节点后即可管理无项目临时文件与服务端缓存。', 'Connect a remote node to manage scratch files and caches.'),
      );
    }
    if (_loadingRemote && _overview == null) {
      return const Center(child: CircularProgressIndicator());
    }
    if (_remoteError != null && _overview == null) {
      if (_isRemoteNotFoundError(_remoteError)) {
        return _buildRemoteUpgradeView(work, nodeId, isScratch: true);
      }
      return EmptyState(
        icon: Icons.cloud_off_rounded,
        title: t('无法读取无项目缓存', 'Scratch cache unavailable'),
        subtitle: _remoteError!,
        action: OutlinedButton.icon(
          onPressed: () => unawaited(_loadRemote()),
          icon: const Icon(Icons.refresh_rounded, size: 16),
          label: Text(t('重试', 'Retry')),
        ),
      );
    }

    final overview = _overview;
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);
    final scratchDir = (overview != null && overview.scratchDir.isNotEmpty)
        ? overview.scratchDir
        : r'$MEWHUB_HOME/data/scratch';

    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 28),
      children: [
        MewCard(
          padding: const EdgeInsets.all(14),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  IconBadge(Icons.folder_special_outlined, color: scheme.primary),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          t('无项目缓存 (_none)', 'No-Project Cache (_none)'),
                          style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w700),
                        ),
                        Text(
                          scratchDir,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.labelSmall?.copyWith(
                            fontFamily: 'monospace',
                            color: scheme.onSurfaceVariant,
                          ),
                        ),
                      ],
                    ),
                  ),
                  Text(
                    formatStorageBytes(overview?.scratchBytes ?? 0),
                    style: theme.textTheme.titleSmall?.copyWith(
                      fontWeight: FontWeight.w800,
                      color: scheme.primary,
                      fontFeatures: const [FontFeature.tabularFigures()],
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 10),
              Wrap(
                spacing: 6,
                runSpacing: 6,
                children: [
                  MewPillBadge(
                    label: t(
                      '文件 ${overview?.scratchFileCount ?? _scratchFiles.length}',
                      '${overview?.scratchFileCount ?? _scratchFiles.length} files',
                    ),
                    color: scheme.primary,
                    compact: true,
                  ),
                  MewPillBadge(
                    label: 'Blobs ${formatStorageBytes(overview?.blobsBytes ?? 0)} (${overview?.blobsCount ?? 0})',
                    color: const Color(0xFF2D82B5),
                    compact: true,
                  ),
                  MewPillBadge(
                    label: 'Staging ${formatStorageBytes(overview?.stagingBytes ?? 0)}',
                    color: mew.warning,
                    compact: true,
                  ),
                  MewPillBadge(
                    label: 'SQLite DB ${formatStorageBytes(overview?.dbBytes ?? 0)}',
                    color: mew.success,
                    compact: true,
                  ),
                ],
              ),
              const SizedBox(height: 12),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  FilledButton.tonalIcon(
                    key: const ValueKey('scratch-clear-all-btn'),
                    onPressed: _busyAction ? null : () => unawaited(_clearAllScratch(work, nodeId)),
                    icon: const Icon(Icons.delete_sweep_outlined, size: 16),
                    label: Text(t('清空无项目缓存', 'Clear scratch')),
                  ),
                  OutlinedButton.icon(
                    key: const ValueKey('scratch-prune-blobs-btn'),
                    onPressed: _busyAction
                        ? null
                        : () => unawaited(
                            _pruneRemote(
                              work,
                              nodeId,
                              blobs: true,
                              title: t('清理无引用 Blobs？', 'Prune unused blobs?'),
                              message: t('仅删除不再被任何会话引用的附件对象。', 'Removes unreferenced blob objects only.'),
                            ),
                          ),
                    icon: const Icon(Icons.auto_delete_outlined, size: 16),
                    label: Text(t('清理 Blobs', 'Prune Blobs')),
                  ),
                  OutlinedButton.icon(
                    key: const ValueKey('scratch-prune-staging-btn'),
                    onPressed: _busyAction
                        ? null
                        : () => unawaited(
                            _pruneRemote(
                              work,
                              nodeId,
                              staging: true,
                              title: t('清理 Staging 暂存目录？', 'Clean staging cache?'),
                              message: t('删除中断上传或热更残留的临时包文件。', 'Removes leftover staging upload packages.'),
                            ),
                          ),
                    icon: const Icon(Icons.layers_clear_outlined, size: 16),
                    label: Text(t('清理 Staging', 'Clean Staging')),
                  ),
                  OutlinedButton.icon(
                    key: const ValueKey('scratch-vacuum-db-btn'),
                    onPressed: _busyAction
                        ? null
                        : () => unawaited(
                            _pruneRemote(
                              work,
                              nodeId,
                              vacuumDb: true,
                              title: t('压缩远端数据库？', 'VACUUM remote database?'),
                              message: t('整理 SQLite 空闲页以回收磁盘空间。', 'Reclaims unused SQLite pages on the remote node.'),
                            ),
                          ),
                    icon: const Icon(Icons.compress_rounded, size: 16),
                    label: Text(t('压缩远端数据库 (VACUUM)', 'VACUUM Remote DB')),
                  ),
                ],
              ),
            ],
          ),
        ),
        const SizedBox(height: 10),
        if (_scratchFiles.isEmpty)
          EmptyState(
            icon: Icons.check_circle_outline_rounded,
            title: t('无项目缓存很干净', 'Scratch directory is empty'),
            subtitle: t('当前没有临时生成的 scratch 文件。', 'No temporary scratch files found.'),
          )
        else
          MewCard(
            padding: const EdgeInsets.symmetric(vertical: 4),
            child: Column(
              children: [
                for (var i = 0; i < _scratchFiles.length; i++) ...[
                  if (i > 0) const Divider(height: 1, indent: 56),
                  _ScratchFileTile(
                    file: _scratchFiles[i],
                    onTap: () => unawaited(_previewScratchFile(work, nodeId, _scratchFiles[i])),
                    onDelete: () => unawaited(_deleteScratchFile(work, nodeId, _scratchFiles[i])),
                  ),
                ],
              ],
            ),
          ),
      ],
    );
  }

  Widget _buildDataTab(AppState? app, WorkAppState? work, String? nodeId) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final b = _localBreakdown;
    final chats = _filteredChats;
    final remoteSessions = _overview?.sessions ?? const <WorkRemoteSessionStorageInfo>[];

    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 28),
      children: [
        if (b != null)
          MewCard(
            padding: const EdgeInsets.all(14),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(
                  t('本地存储明细', 'Local Storage Breakdown'),
                  style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w700),
                ),
                const SizedBox(height: 10),
                SizedBox(height: 146, child: _LocalBarChart(breakdown: b)),
                const SizedBox(height: 10),
                Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  children: [
                    MewPillBadge(label: 'DB ${formatStorageBytes(b.dbBytes)}', color: scheme.primary, compact: true),
                    MewPillBadge(
                      label: t(
                        '附件 ${formatStorageBytes(b.filesBytes)} (${b.filesCount})',
                        'Files ${formatStorageBytes(b.filesBytes)} (${b.filesCount})',
                      ),
                      color: const Color(0xFF2D82B5),
                      compact: true,
                    ),
                    MewPillBadge(
                      label: t(
                        '头像 ${formatStorageBytes(b.avatarsBytes + b.backgroundsBytes)}',
                        'Avatars ${formatStorageBytes(b.avatarsBytes + b.backgroundsBytes)}',
                      ),
                      color: const Color(0xFF7B5AC8),
                      compact: true,
                    ),
                    MewPillBadge(
                      label: t(
                        '导出 ${formatStorageBytes(b.exportsBytes)}',
                        'Exports ${formatStorageBytes(b.exportsBytes)}',
                      ),
                      color: MewThemeColors.of(context).warning,
                      compact: true,
                    ),
                    MewPillBadge(
                      label: t(
                        '备份 ${formatStorageBytes(b.backupsBytes)}',
                        'Backups ${formatStorageBytes(b.backupsBytes)}',
                      ),
                      color: MewThemeColors.of(context).success,
                      compact: true,
                    ),
                  ],
                ),
                if (app != null) ...[
                  const SizedBox(height: 12),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      OutlinedButton.icon(
                        key: const ValueKey('local-clean-orphans-btn'),
                        onPressed: _busyAction ? null : () => unawaited(_cleanOrphanAttachments(app)),
                        icon: const Icon(Icons.cleaning_services_outlined, size: 16),
                        label: Text(t('清理孤立附件', 'Clean orphans')),
                      ),
                      OutlinedButton.icon(
                        key: const ValueKey('local-clear-exports-btn'),
                        onPressed: _busyAction ? null : () => unawaited(_clearExports()),
                        icon: const Icon(Icons.folder_delete_outlined, size: 16),
                        label: Text(t('清空导出缓存', 'Clear exports')),
                      ),
                      OutlinedButton.icon(
                        key: const ValueKey('local-clear-work-cache-btn'),
                        onPressed: _busyAction ? null : () => unawaited(_clearLocalWorkCache(app, work)),
                        icon: const Icon(Icons.layers_clear_outlined, size: 16),
                        label: Text(t('清空本地 Work 缓存', 'Clear Work cache')),
                      ),
                      OutlinedButton.icon(
                        key: const ValueKey('local-vacuum-db-btn'),
                        onPressed: _busyAction ? null : () => unawaited(_vacuumLocalDb(app)),
                        icon: const Icon(Icons.compress_rounded, size: 16),
                        label: Text(t('压缩本地数据库 (VACUUM)', 'VACUUM Local DB')),
                      ),
                    ],
                  ),
                ],
              ],
            ),
          )
        else if (_loadingLocal)
          const Padding(
            padding: EdgeInsets.all(24),
            child: Center(child: CircularProgressIndicator()),
          )
        else if (_localError != null)
          MewCard(
            padding: const EdgeInsets.all(14),
            child: Text(_localError!, style: TextStyle(color: scheme.error)),
          ),
        const SizedBox(height: 12),
        SegmentedButton<int>(
          key: const ValueKey('data-subtab-segment'),
          showSelectedIcon: false,
          segments: [
            ButtonSegment<int>(
              value: 0,
              icon: const Icon(Icons.chat_bubble_outline_rounded, size: 16),
              label: Text(t('本地聊天记录', 'Local Chats'), maxLines: 1, overflow: TextOverflow.ellipsis),
            ),
            ButtonSegment<int>(
              value: 1,
              icon: const Icon(Icons.terminal_rounded, size: 16),
              label: Text(t('远端工作会话', 'Remote Sessions'), maxLines: 1, overflow: TextOverflow.ellipsis),
            ),
          ],
          selected: {_dataSubTab},
          onSelectionChanged: (sel) => setState(() => _dataSubTab = sel.first),
        ),
        const SizedBox(height: 10),
        if (_dataSubTab == 0)
          _buildLocalChatsSection(app, chats)
        else
          _buildRemoteSessionsSection(work, nodeId, remoteSessions),
      ],
    );
  }

  Widget _buildLocalChatsSection(AppState? app, List<ConversationStorageEntry> chats) {
    if (app == null) {
      return EmptyState(
        icon: Icons.chat_bubble_outline_rounded,
        title: t('无法访问本地数据库', 'Local database unavailable'),
        subtitle: t('请在主应用打开此页面管理本地对话。', 'Open from the main app to manage chats.'),
      );
    }
    return MewCard(
      padding: const EdgeInsets.all(12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Expanded(
                child: TextField(
                  key: const ValueKey('storage-chat-search'),
                  controller: _chatSearchCtrl,
                  decoration: InputDecoration(
                    isDense: true,
                    prefixIcon: const Icon(Icons.search_rounded, size: 18),
                    hintText: t('搜索对话标题…', 'Search chats…'),
                    contentPadding: const EdgeInsets.symmetric(horizontal: 10, vertical: 9),
                    border: const OutlineInputBorder(borderRadius: MewRadius.rPill),
                  ),
                ),
              ),
              const SizedBox(width: 8),
              MewDropdownButton<String>(
                key: const ValueKey('storage-chat-sort'),
                compact: true,
                title: null,
                value: _chatSort,
                options: [
                  MewDropdownOption<String>(value: 'size', label: t('按大小', 'Size'), icon: Icons.data_usage_rounded),
                  MewDropdownOption<String>(value: 'time', label: t('按时间', 'Recent'), icon: Icons.schedule_rounded),
                ],
                onChanged: (v) => setState(() => _chatSort = v),
              ),
            ],
          ),
          const SizedBox(height: 10),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              TextButton.icon(
                onPressed: () {
                  setState(() {
                    for (final c in chats) {
                      if (!c.pinned) _selectedChatIds.add(c.id);
                    }
                  });
                },
                icon: const Icon(Icons.select_all_rounded, size: 16),
                label: Text(t('全选未置顶', 'Select unpinned')),
              ),
              FilledButton.tonalIcon(
                key: const ValueKey('storage-chat-delete-selected-btn'),
                onPressed: (_selectedChatIds.isEmpty || _busyAction)
                    ? null
                    : () => unawaited(_deleteSelectedChats(app)),
                icon: const Icon(Icons.delete_outline_rounded, size: 16),
                label: Text(
                  _selectedChatIds.isEmpty
                      ? t('批量删除', 'Delete selected')
                      : t('删除 (${_selectedChatIds.length})', 'Delete (${_selectedChatIds.length})'),
                ),
              ),
              OutlinedButton(
                onPressed: _busyAction ? null : () => unawaited(_deleteEmptyChats(app)),
                child: Text(t('清理空对话', 'Empty chats')),
              ),
              OutlinedButton(
                onPressed: _busyAction ? null : () => unawaited(_deleteOldChats(app)),
                child: Text(t('清理 30 天前未置顶', 'Older than 30d')),
              ),
            ],
          ),
          const SizedBox(height: 6),
          const Divider(height: 1),
          if (chats.isEmpty)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 20),
              child: Center(child: Text(t('没有匹配的本地对话', 'No matching local conversations'))),
            )
          else
            for (final c in chats)
              CheckboxListTile(
                dense: true,
                contentPadding: const EdgeInsets.symmetric(horizontal: 2),
                controlAffinity: ListTileControlAffinity.leading,
                value: _selectedChatIds.contains(c.id),
                onChanged: (checked) {
                  setState(() {
                    if (checked == true) {
                      _selectedChatIds.add(c.id);
                    } else {
                      _selectedChatIds.remove(c.id);
                    }
                  });
                },
                title: Row(
                  children: [
                    if (c.pinned) ...[
                      Icon(Icons.push_pin_rounded, size: 14, color: Theme.of(context).colorScheme.primary),
                      const SizedBox(width: 4),
                    ],
                    Expanded(
                      child: Text(
                        c.title.trim().isEmpty ? t('未命名对话', 'Untitled') : c.title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                  ],
                ),
                subtitle: Text(
                  t(
                    '${c.messageCount} 条消息 · ${formatDateTime(c.updatedAt)}',
                    '${c.messageCount} msgs · ${formatDateTime(c.updatedAt)}',
                  ),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
                secondary: Text(
                  formatStorageBytes(c.bytes),
                  style: Theme.of(context).textTheme.labelSmall
                      ?.copyWith(fontWeight: FontWeight.w700, fontFeatures: const [FontFeature.tabularFigures()]),
                ),
              ),
        ],
      ),
    );
  }

  Widget _buildRemoteSessionsSection(WorkAppState? work, String? nodeId, List<WorkRemoteSessionStorageInfo> sessions) {
    if (work == null || nodeId == null) {
      return EmptyState(
        icon: Icons.cloud_off_rounded,
        title: t('暂无云电脑节点', 'No remote node connected'),
        subtitle: t('连接远端节点后可批量归档或删除工作会话。', 'Connect a remote node to manage sessions.'),
      );
    }
    final archivedCount = sessions.where((s) => s.archived).length;
    return MewCard(
      padding: const EdgeInsets.all(12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              TextButton.icon(
                onPressed: () {
                  setState(() {
                    for (final s in sessions) {
                      _selectedSessionIds.add(s.sessionId);
                    }
                  });
                },
                icon: const Icon(Icons.select_all_rounded, size: 16),
                label: Text(t('全选', 'Select all')),
              ),
              OutlinedButton.icon(
                key: const ValueKey('remote-sessions-archive-btn'),
                onPressed: (_selectedSessionIds.isEmpty || _busyAction)
                    ? null
                    : () => unawaited(_bulkRemoteSessions(work, nodeId, hardDelete: false)),
                icon: const Icon(Icons.archive_outlined, size: 16),
                label: Text(t('批量归档', 'Archive')),
              ),
              FilledButton.tonalIcon(
                key: const ValueKey('remote-sessions-delete-btn'),
                onPressed: (_selectedSessionIds.isEmpty || _busyAction)
                    ? null
                    : () => unawaited(_bulkRemoteSessions(work, nodeId, hardDelete: true)),
                icon: const Icon(Icons.delete_forever_outlined, size: 16),
                label: Text(
                  _selectedSessionIds.isEmpty
                      ? t('彻底删除', 'Delete')
                      : t('删除 (${_selectedSessionIds.length})', 'Delete (${_selectedSessionIds.length})'),
                ),
              ),
              OutlinedButton.icon(
                key: const ValueKey('remote-sessions-purge-archived-btn'),
                onPressed: (_busyAction || archivedCount == 0)
                    ? null
                    : () => unawaited(
                        _pruneRemote(
                          work,
                          nodeId,
                          archivedSessions: true,
                          title: t('彻底清理 $archivedCount 个已归档会话？', 'Purge $archivedCount archived sessions?'),
                          message: t(
                            '此操作将从远端数据库中永久删除所有已归档会话及事件。',
                            'Permanently purges all archived sessions on the node.',
                          ),
                        ),
                      ),
                icon: const Icon(Icons.cleaning_services_outlined, size: 16),
                label: Text(t('彻底清理已归档 ($archivedCount)', 'Purge archived ($archivedCount)')),
              ),
            ],
          ),
          const SizedBox(height: 6),
          const Divider(height: 1),
          if (sessions.isEmpty)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 20),
              child: Center(child: Text(t('暂无远端工作会话', 'No remote work sessions'))),
            )
          else
            for (final s in sessions)
              CheckboxListTile(
                dense: true,
                contentPadding: const EdgeInsets.symmetric(horizontal: 2),
                controlAffinity: ListTileControlAffinity.leading,
                value: _selectedSessionIds.contains(s.sessionId),
                onChanged: (checked) {
                  setState(() {
                    if (checked == true) {
                      _selectedSessionIds.add(s.sessionId);
                    } else {
                      _selectedSessionIds.remove(s.sessionId);
                    }
                  });
                },
                title: Row(
                  children: [
                    Expanded(
                      child: Text(
                        s.title.trim().isEmpty ? s.sessionId : s.title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    if (s.archived) ...[
                      const SizedBox(width: 6),
                      MewPillBadge(
                        label: t('已归档', 'Archived'),
                        color: Theme.of(context).colorScheme.onSurfaceVariant,
                        compact: true,
                      ),
                    ],
                  ],
                ),
                subtitle: Text(
                  [
                    if (s.workspaceName.isNotEmpty) s.workspaceName,
                    t('${s.eventCount} 条事件', '${s.eventCount} events'),
                    if (s.updatedAtMs > 0) formatDateTime(DateTime.fromMillisecondsSinceEpoch(s.updatedAtMs)),
                  ].join(' · '),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
                secondary: Text(
                  formatStorageBytes(s.approxBytes),
                  style: Theme.of(context).textTheme.labelSmall
                      ?.copyWith(fontWeight: FontWeight.w700, fontFeatures: const [FontFeature.tabularFigures()]),
                ),
              ),
        ],
      ),
    );
  }
}

class _StorageSummaryHeroCard extends StatelessWidget {
  const _StorageSummaryHeroCard({
    required this.tabIndex,
    required this.overview,
    required this.localBreakdown,
    required this.loading,
  });

  final int tabIndex;
  final WorkStorageOverview? overview;
  final LocalStorageBreakdown? localBreakdown;
  final bool loading;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);
    final useLocal = tabIndex == 2 || overview == null;

    final segments = <(String, int, Color)>[
      if (useLocal && localBreakdown != null) ...[
        ('DB', localBreakdown!.dbBytes, scheme.primary),
        (t('附件', 'Files'), localBreakdown!.filesBytes, const Color(0xFF2D82B5)),
        (t('头像/背景', 'Media'), localBreakdown!.avatarsBytes + localBreakdown!.backgroundsBytes, const Color(0xFF7B5AC8)),
        (t('导出', 'Exports'), localBreakdown!.exportsBytes, mew.warning),
        (t('备份', 'Backups'), localBreakdown!.backupsBytes, mew.success),
      ] else if (overview != null) ...[
        (t('工作区', 'Workspaces'), overview!.workspacesTotalBytes, scheme.primary),
        (t('无项目缓存', 'Scratch'), overview!.scratchBytes, mew.warning),
        ('Blobs', overview!.blobsBytes, const Color(0xFF2D82B5)),
        ('SQLite DB', overview!.dbBytes, mew.success),
        (
          t('运行时/暂存', 'Runtime'),
          overview!.runtimesBytes + overview!.releasesBytes + overview!.stagingBytes,
          const Color(0xFF7B5AC8),
        ),
      ],
    ];

    final totalBytes = segments.fold<int>(0, (sum, seg) => sum + seg.$2);
    final subtitle = useLocal
        ? t('本机应用总占用（SQLite / 附件 / 导出 / 备份）', 'Local app footprint (DB, files, exports & backups)')
        : t(
            '远端磁盘可用 ${formatStorageBytes(overview?.diskFreeBytes ?? 0)} / ${formatStorageBytes(overview?.diskTotalBytes ?? 0)}',
            'Remote free ${formatStorageBytes(overview?.diskFreeBytes ?? 0)} / ${formatStorageBytes(overview?.diskTotalBytes ?? 0)}',
          );

    final chart = SizedBox(
      width: 112,
      height: 112,
      child: PieChart(
        PieChartData(
          centerSpaceRadius: 34,
          sectionsSpace: 2,
          sections: totalBytes <= 0
              ? [
                  PieChartSectionData(
                    value: 1,
                    radius: 14,
                    showTitle: false,
                    color: scheme.outlineVariant.withValues(alpha: 0.4),
                  ),
                ]
              : [
                  for (final seg in segments)
                    if (seg.$2 > 0)
                      PieChartSectionData(value: seg.$2.toDouble(), radius: 16, showTitle: false, color: seg.$3),
                ],
        ),
      ),
    );

    final legend = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Row(
          children: [
            Flexible(
              child: Text(
                formatStorageBytes(totalBytes),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.headlineSmall?.copyWith(
                  fontWeight: FontWeight.w800,
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              ),
            ),
            if (loading) ...[
              const SizedBox(width: 8),
              const SizedBox(width: 14, height: 14, child: CircularProgressIndicator(strokeWidth: 2)),
            ],
          ],
        ),
        const SizedBox(height: 2),
        Text(
          subtitle,
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
          style: theme.textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
        ),
        const SizedBox(height: 8),
        Wrap(
          spacing: 10,
          runSpacing: 5,
          children: [
            for (final seg in segments)
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Container(
                    width: 8,
                    height: 8,
                    decoration: BoxDecoration(color: seg.$3, shape: BoxShape.circle),
                  ),
                  const SizedBox(width: 4),
                  Text(
                    '${seg.$1} ${formatStorageBytes(seg.$2)}',
                    style: theme.textTheme.labelSmall?.copyWith(
                      fontSize: 10.5,
                      fontFeatures: const [FontFeature.tabularFigures()],
                    ),
                  ),
                ],
              ),
          ],
        ),
      ],
    );

    return MewCard(
      padding: const EdgeInsets.all(16),
      borderRadius: MewRadius.rLg,
      borderColor: mew.cardBorder,
      elevated: true,
      child: LayoutBuilder(
        builder: (context, constraints) {
          if (constraints.maxWidth < 460) {
            return Column(children: [chart, const SizedBox(height: 10), legend]);
          }
          return Row(
            children: [
              chart,
              const SizedBox(width: 18),
              Expanded(child: legend),
            ],
          );
        },
      ),
    );
  }
}

class _LocalBarChart extends StatelessWidget {
  const _LocalBarChart({required this.breakdown});

  final LocalStorageBreakdown breakdown;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);
    final items = <(String, int, Color)>[
      ('DB', breakdown.dbBytes, scheme.primary),
      (t('附件', 'Files'), breakdown.filesBytes, const Color(0xFF2D82B5)),
      (t('头像', 'Avatars'), breakdown.avatarsBytes + breakdown.backgroundsBytes, const Color(0xFF7B5AC8)),
      (t('导出', 'Exports'), breakdown.exportsBytes, mew.warning),
      (t('备份', 'Backups'), breakdown.backupsBytes, mew.success),
    ];
    final maxBytes = items.fold<int>(1024, (acc, e) => math.max(acc, e.$2));
    return BarChart(
      BarChartData(
        maxY: maxBytes * 1.18,
        alignment: BarChartAlignment.spaceAround,
        gridData: FlGridData(
          drawVerticalLine: false,
          horizontalInterval: math.max(1.0, maxBytes / 2),
          getDrawingHorizontalLine: (_) =>
              FlLine(color: scheme.outlineVariant.withValues(alpha: 0.45), strokeWidth: 0.8, dashArray: const [4, 4]),
        ),
        borderData: FlBorderData(show: false),
        barTouchData: BarTouchData(
          touchTooltipData: BarTouchTooltipData(
            getTooltipColor: (_) => scheme.onSurface,
            getTooltipItem: (group, groupIndex, rod, rodIndex) {
              final item = items[group.x];
              return BarTooltipItem(
                '${item.$1}\n${formatStorageBytes(item.$2)}',
                TextStyle(color: scheme.surface, fontSize: 11.5, fontWeight: FontWeight.w600),
              );
            },
          ),
        ),
        titlesData: FlTitlesData(
          topTitles: const AxisTitles(sideTitles: SideTitles(showTitles: false)),
          rightTitles: const AxisTitles(sideTitles: SideTitles(showTitles: false)),
          leftTitles: const AxisTitles(sideTitles: SideTitles(showTitles: false)),
          bottomTitles: AxisTitles(
            sideTitles: SideTitles(
              showTitles: true,
              reservedSize: 22,
              getTitlesWidget: (value, meta) {
                final idx = value.toInt();
                if (idx < 0 || idx >= items.length) return const SizedBox.shrink();
                return SideTitleWidget(
                  meta: meta,
                  child: Text(
                    items[idx].$1,
                    style: theme.textTheme.labelSmall?.copyWith(fontSize: 10.5, color: scheme.onSurfaceVariant),
                  ),
                );
              },
            ),
          ),
        ),
        barGroups: [
          for (var i = 0; i < items.length; i++)
            BarChartGroupData(
              x: i,
              barRods: [
                BarChartRodData(
                  toY: items[i].$2.toDouble(),
                  width: 22,
                  color: items[i].$3,
                  borderRadius: const BorderRadius.vertical(top: Radius.circular(6)),
                ),
              ],
            ),
        ],
      ),
    );
  }
}

class _WorkspaceStorageCard extends StatelessWidget {
  const _WorkspaceStorageCard({
    required this.workspace,
    required this.maxBytes,
    required this.busy,
    required this.onCleanCache,
    required this.onRemoveRecord,
    required this.onDeleteFiles,
  });

  final WorkWorkspaceStorageInfo workspace;
  final int maxBytes;
  final bool busy;
  final VoidCallback onCleanCache;
  final VoidCallback onRemoveRecord;
  final VoidCallback onDeleteFiles;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);
    final ratio = maxBytes > 0 ? (workspace.sizeBytes / maxBytes).clamp(0.0, 1.0) : 0.0;

    return MewCard(
      key: ValueKey('workspace-storage-card-${workspace.id}'),
      borderRadius: MewRadius.rLg,
      borderColor: mew.cardBorder,
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              IconBadge(Icons.folder_rounded, size: 34, iconSize: 18, color: scheme.primary),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Wrap(
                      spacing: 6,
                      runSpacing: 4,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        Text(
                          workspace.name.isNotEmpty ? workspace.name : workspace.id,
                          style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w700),
                        ),
                        if (workspace.isGitRepo) MewPillBadge(label: 'Git', color: mew.success, compact: true),
                      ],
                    ),
                    Text(
                      workspace.path,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.labelSmall?.copyWith(
                        fontFamily: 'monospace',
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              Text(
                formatStorageBytes(workspace.sizeBytes),
                style: theme.textTheme.titleSmall?.copyWith(
                  fontWeight: FontWeight.w800,
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          ClipRRect(
            borderRadius: MewRadius.rPill,
            child: LinearProgressIndicator(value: ratio, minHeight: 6),
          ),
          const SizedBox(height: 8),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: [
              MewPillBadge(
                label: t('${workspace.fileCount} 文件', '${workspace.fileCount} files'),
                color: scheme.onSurfaceVariant,
                compact: true,
              ),
              MewPillBadge(
                label: t('${workspace.sessionCount} 会话', '${workspace.sessionCount} sessions'),
                color: scheme.primary,
                compact: true,
              ),
              if (workspace.cacheBytes > 0 || workspace.cacheDirs.isNotEmpty)
                MewPillBadge(
                  label: t(
                    '缓存 ${formatStorageBytes(workspace.cacheBytes)} (${workspace.cacheDirs.length})',
                    'Cache ${formatStorageBytes(workspace.cacheBytes)} (${workspace.cacheDirs.length})',
                  ),
                  color: mew.warning,
                  compact: true,
                ),
            ],
          ),
          const SizedBox(height: 10),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              FilledButton.tonalIcon(
                key: ValueKey('ws-clean-cache-${workspace.id}'),
                onPressed: busy ? null : onCleanCache,
                icon: const Icon(Icons.cleaning_services_outlined, size: 16),
                label: Text(t('清理缓存', 'Clean cache')),
              ),
              OutlinedButton.icon(
                key: ValueKey('ws-remove-record-${workspace.id}'),
                onPressed: busy ? null : onRemoveRecord,
                icon: const Icon(Icons.link_off_rounded, size: 16),
                label: Text(t('移除记录', 'Remove record')),
              ),
              TextButton.icon(
                key: ValueKey('ws-delete-files-${workspace.id}'),
                style: TextButton.styleFrom(foregroundColor: scheme.error),
                onPressed: busy ? null : onDeleteFiles,
                icon: const Icon(Icons.delete_forever_outlined, size: 16),
                label: Text(t('删除项目及文件', 'Delete w/ files')),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _ScratchFileTile extends StatelessWidget {
  const _ScratchFileTile({required this.file, required this.onTap, required this.onDelete});

  final WorkScratchFile file;
  final VoidCallback onTap;
  final VoidCallback onDelete;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final icon = file.isDir ? Icons.folder_outlined : Icons.description_outlined;
    final modText = file.modifiedMs > 0 ? formatDateTime(DateTime.fromMillisecondsSinceEpoch(file.modifiedMs)) : '';

    return ListTile(
      dense: true,
      leading: Icon(icon, size: 20, color: file.isDir ? scheme.primary : scheme.onSurfaceVariant),
      title: Text(
        file.relPath.isNotEmpty ? file.relPath : file.name,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: theme.textTheme.bodySmall?.copyWith(fontFamily: 'monospace', fontWeight: FontWeight.w600),
      ),
      subtitle: Text(
        [formatStorageBytes(file.sizeBytes), if (modText.isNotEmpty) modText].join(' · '),
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: theme.textTheme.labelSmall?.copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
      ),
      trailing: IconButton(
        tooltip: t('删除', 'Delete'),
        icon: Icon(Icons.delete_outline_rounded, size: 18, color: scheme.error),
        onPressed: onDelete,
      ),
      onTap: file.isDir ? null : onTap,
    );
  }
}

class _CacheCategoryDialog extends StatefulWidget {
  const _CacheCategoryDialog({required this.workspaceName, required this.categories, required this.detected});

  final String workspaceName;
  final List<String> categories;
  final Set<String> detected;

  @override
  State<_CacheCategoryDialog> createState() => _CacheCategoryDialogState();
}

class _CacheCategoryDialogState extends State<_CacheCategoryDialog> {
  late final Set<String> _selected = widget.detected.isNotEmpty
      ? Set<String>.from(widget.detected)
      : Set<String>.from(_kCacheCategoryPresets);

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: Text(t('清理缓存 · ${widget.workspaceName}', 'Clean cache · ${widget.workspaceName}')),
      content: SizedBox(
        width: 360,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                t('勾选需要移除的构建/依赖缓存目录：', 'Select cache directories to remove:'),
                style: Theme.of(context).textTheme.bodySmall,
              ),
              const SizedBox(height: 8),
              for (final cat in widget.categories)
                CheckboxListTile(
                  dense: true,
                  contentPadding: EdgeInsets.zero,
                  value: _selected.contains(cat),
                  title: Text(cat, style: const TextStyle(fontFamily: 'monospace', fontSize: 13)),
                  subtitle: widget.detected.contains(cat)
                      ? Text(t('已检测到', 'Detected'), style: const TextStyle(fontSize: 11))
                      : null,
                  onChanged: (v) {
                    setState(() {
                      if (v == true) {
                        _selected.add(cat);
                      } else {
                        _selected.remove(cat);
                      }
                    });
                  },
                ),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.of(context).pop(), child: Text(t('取消', 'Cancel'))),
        FilledButton(
          onPressed: _selected.isEmpty ? null : () => Navigator.of(context).pop(_selected.toList()),
          child: Text(t('立即清理', 'Clean now')),
        ),
      ],
    );
  }
}

class _DoubleConfirmDeleteDialog extends StatefulWidget {
  const _DoubleConfirmDeleteDialog({required this.workspaceName, required this.workspacePath});

  final String workspaceName;
  final String workspacePath;

  @override
  State<_DoubleConfirmDeleteDialog> createState() => _DoubleConfirmDeleteDialogState();
}

class _DoubleConfirmDeleteDialogState extends State<_DoubleConfirmDeleteDialog> {
  bool _ack = false;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return AlertDialog(
      icon: Icon(Icons.warning_amber_rounded, color: scheme.error, size: 30),
      title: Text(t('二次确认：永久删除磁盘文件', 'Confirm permanent deletion')),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            t(
              '目录 ${widget.workspacePath} 将被递归删除且无法恢复。',
              'Directory ${widget.workspacePath} will be deleted recursively and cannot be recovered.',
            ),
            style: Theme.of(context).textTheme.bodySmall?.copyWith(height: 1.4),
          ),
          const SizedBox(height: 10),
          CheckboxListTile(
            contentPadding: EdgeInsets.zero,
            dense: true,
            controlAffinity: ListTileControlAffinity.leading,
            value: _ack,
            onChanged: (v) => setState(() => _ack = v == true),
            title: Text(
              t(
                '我确认永久删除「${widget.workspaceName}」的全部文件',
                'I understand all files in "${widget.workspaceName}" will be lost',
              ),
              style: Theme.of(context).textTheme.bodySmall?.copyWith(fontWeight: FontWeight.w600),
            ),
          ),
        ],
      ),
      actions: [
        TextButton(onPressed: () => Navigator.of(context).pop(false), child: Text(t('取消', 'Cancel'))),
        FilledButton(
          style: FilledButton.styleFrom(backgroundColor: scheme.error, foregroundColor: scheme.onError),
          onPressed: _ack ? () => Navigator.of(context).pop(true) : null,
          child: Text(t('永久删除', 'Delete forever')),
        ),
      ],
    );
  }
}

class _ScratchPreviewDialog extends StatelessWidget {
  const _ScratchPreviewDialog({required this.file, required this.content});

  final WorkScratchFile file;
  final WorkFileContent content;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);
    return Dialog(
      insetPadding: const EdgeInsets.symmetric(horizontal: 20, vertical: 28),
      shape: const RoundedRectangleBorder(borderRadius: MewRadius.rLg),
      clipBehavior: Clip.antiAlias,
      child: ConstrainedBox(
        constraints: BoxConstraints(maxWidth: 720, maxHeight: MediaQuery.sizeOf(context).height * 0.8),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 10, 8, 8),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      file.relPath.isNotEmpty ? file.relPath : file.name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.titleSmall?.copyWith(fontFamily: 'monospace', fontWeight: FontWeight.w700),
                    ),
                  ),
                  if (!content.isBinary && content.content.isNotEmpty)
                    IconButton(
                      tooltip: t('复制内容', 'Copy'),
                      icon: const Icon(Icons.copy_rounded, size: 18),
                      onPressed: () => unawaited(copyText(context, content.content)),
                    ),
                  IconButton(
                    tooltip: t('关闭', 'Close'),
                    icon: const Icon(Icons.close_rounded, size: 20),
                    onPressed: () => Navigator.of(context).pop(),
                  ),
                ],
              ),
            ),
            const Divider(height: 1),
            Flexible(
              child: content.isBinary
                  ? Padding(
                      padding: const EdgeInsets.all(24),
                      child: Center(
                        child: Text(
                          t(
                            '二进制文件，无法以文本方式预览（${formatStorageBytes(content.size)}）',
                            'Binary file (${formatStorageBytes(content.size)})',
                          ),
                          style: theme.textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
                        ),
                      ),
                    )
                  : SingleChildScrollView(
                      padding: const EdgeInsets.all(14),
                      child: Container(
                        width: double.infinity,
                        padding: const EdgeInsets.all(12),
                        decoration: BoxDecoration(color: mew.codeSurface, borderRadius: MewRadius.rSm),
                        child: SelectableText(
                          content.content.isEmpty ? t('（空文件）', '(empty file)') : content.content,
                          style: TextStyle(
                            fontFamily: 'monospace',
                            fontFamilyFallback: const ['Menlo', 'Courier'],
                            fontSize: 12,
                            height: 1.45,
                            color: scheme.onSurface,
                          ),
                        ),
                      ),
                    ),
            ),
            if (content.truncated)
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
                color: mew.warning.withValues(alpha: 0.14),
                child: Text(
                  t('文件过大，仅显示部分内容', 'Content truncated for preview'),
                  style: theme.textTheme.labelSmall?.copyWith(color: scheme.onSurface),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

class _StorageSegmentedTabs extends StatelessWidget {
  const _StorageSegmentedTabs({super.key, required this.controller, required this.tabs});

  final TabController controller;
  final List<(IconData, String)> tabs;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);
    final dark = theme.brightness == Brightness.dark;
    final listenable = controller.animation ?? controller;

    return Container(
      decoration: BoxDecoration(
        color: scheme.surfaceContainerLow,
        borderRadius: MewRadius.rPill,
        border: Border.all(color: mew.subtleBorder, width: 0.9),
      ),
      child: ClipRRect(
        borderRadius: MewRadius.rPill,
        child: Padding(
          padding: const EdgeInsets.all(4),
          child: AnimatedBuilder(
            animation: listenable,
            builder: (context, _) {
              final rawValue = controller.animation?.value ?? controller.index.toDouble();
              final activeIndex = rawValue.round().clamp(0, tabs.length - 1);
              return Row(
                children: [
                  for (var i = 0; i < tabs.length; i++)
                    Expanded(
                      child: Material(
                        color: Colors.transparent,
                        child: InkWell(
                          borderRadius: MewRadius.rPill,
                          onTap: () => controller.animateTo(i),
                          child: AnimatedContainer(
                            duration: const Duration(milliseconds: 220),
                            curve: Curves.easeOutCubic,
                            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 9),
                            decoration: BoxDecoration(
                              color: i == activeIndex ? mew.elevatedSurface : Colors.transparent,
                              borderRadius: MewRadius.rPill,
                              border: i == activeIndex
                                  ? Border.all(color: dark ? mew.cardBorder : mew.subtleBorder, width: 0.8)
                                  : null,
                              boxShadow: i == activeIndex ? MewShadows.soft(context) : null,
                            ),
                            child: Row(
                              mainAxisAlignment: MainAxisAlignment.center,
                              children: [
                                Icon(
                                  tabs[i].$1,
                                  size: 16,
                                  color: i == activeIndex ? scheme.primary : scheme.onSurfaceVariant,
                                ),
                                const SizedBox(width: 5),
                                Flexible(
                                  child: Text(
                                    tabs[i].$2,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontSize: 12.5,
                                      fontWeight: i == activeIndex ? FontWeight.w700 : FontWeight.w500,
                                      color: i == activeIndex ? scheme.primary : scheme.onSurfaceVariant,
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                      ),
                    ),
                ],
              );
            },
          ),
        ),
      ),
    );
  }
}

class _RemoteStorageUpgradeCard extends StatelessWidget {
  const _RemoteStorageUpgradeCard({
    required this.endpointHint,
    required this.upgrading,
    required this.onUpgrade,
    required this.onOpenNodeDetail,
    required this.onRetry,
  });

  final String endpointHint;
  final bool upgrading;
  final VoidCallback onUpgrade;
  final VoidCallback onOpenNodeDetail;
  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);

    return MewCard(
      key: const ValueKey('storage-remote-upgrade-card'),
      borderRadius: MewRadius.rLg,
      borderColor: mew.warning.withValues(alpha: 0.45),
      elevated: true,
      padding: const EdgeInsets.all(20),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              IconBadge(Icons.system_update_alt_rounded, size: 40, iconSize: 21, color: mew.warning),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      t('需要升级远端服务器', 'Server upgrade required'),
                      style: theme.textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w700),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      t('缺少 $endpointHint 接口', 'Missing $endpointHint endpoint'),
                      style: theme.textTheme.labelSmall?.copyWith(
                        fontFamily: 'monospace',
                        color: mew.warning,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
          Text(
            t(
              '当前连接的云电脑运行较旧版本的 mewhubd，暂不支持工作区存储分析与无项目缓存接口（v2.2+）。请立即更新服务器拓展包后再重试。',
              'The connected cloud computer is running an older mewhubd version that lacks storage and scratch APIs (v2.2+). Upgrade the server WorkPack and retry.',
            ),
            style: theme.textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant, height: 1.5),
          ),
          const SizedBox(height: 16),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              FilledButton.icon(
                key: const ValueKey('storage-upgrade-node-btn'),
                onPressed: upgrading ? null : onUpgrade,
                icon: upgrading
                    ? const SizedBox(width: 15, height: 15, child: CircularProgressIndicator(strokeWidth: 2))
                    : const Icon(Icons.upgrade_rounded, size: 17),
                label: Text(t('立即更新服务器', 'Upgrade server now')),
              ),
              FilledButton.tonalIcon(
                key: const ValueKey('storage-open-node-detail-btn'),
                onPressed: onOpenNodeDetail,
                icon: const Icon(Icons.tune_rounded, size: 16),
                label: Text(t('版本管理', 'Version & updates')),
              ),
              OutlinedButton.icon(
                onPressed: onRetry,
                icon: const Icon(Icons.refresh_rounded, size: 16),
                label: Text(t('重试', 'Retry')),
              ),
            ],
          ),
        ],
      ),
    );
  }
}
