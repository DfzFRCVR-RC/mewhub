import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../core/i18n.dart';
import '../../state/settings_store.dart';
import '../../work/work.dart';
import '../theme.dart';
import '../widgets/common.dart';
import '../widgets/mew_dropdown.dart';
import '../widgets/motion.dart';
import 'work_node_detail_page.dart';

SettingsStore? _maybeSettingsStore(BuildContext context) {
  try {
    return Provider.of<SettingsStore>(context, listen: false);
  } on ProviderNotFoundException {
    return null;
  }
}

const double _kDesktopDialogBreakpoint = 900;

Future<T?> _presentAdaptiveSheet<T>(BuildContext context, {required WidgetBuilder builder}) {
  FocusManager.instance.primaryFocus?.unfocus();
  final mew = MewThemeColors.of(context);
  final isDesktop = MediaQuery.sizeOf(context).width >= _kDesktopDialogBreakpoint;
  if (isDesktop) {
    return showDialog<T>(
      context: context,
      builder: (dialogContext) => Dialog(
        backgroundColor: mew.elevatedSurface,
        insetPadding: const EdgeInsets.symmetric(horizontal: 24, vertical: 24),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(MewRadius.sheet)),
        clipBehavior: Clip.antiAlias,
        child: ConstrainedBox(constraints: const BoxConstraints(maxWidth: 540), child: builder(dialogContext)),
      ),
    );
  }
  return showModalBottomSheet<T>(
    context: context,
    useSafeArea: true,
    isScrollControlled: true,
    showDragHandle: true,
    backgroundColor: mew.elevatedSurface,
    shape: const RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(MewRadius.sheet))),
    builder: builder,
  );
}

/// Opens the 3-tab sheet for creating, cloning from GitHub, or binding an
/// existing remote project workspace on the currently active cloud computer.
Future<void> showCreateProjectSheet(BuildContext context, WorkAppState work) =>
    _presentAdaptiveSheet<void>(context, builder: (_) => _CreateProjectSheet(work: work));

/// Opens the sheet/dialog for editing an existing project workspace's name,
/// remote path, default coding engine, and default approval policy.
Future<void> showEditProjectSheet(BuildContext context, WorkAppState work, WorkWorkspaceInfo ws) =>
    _presentAdaptiveSheet<void>(
      context,
      builder: (_) => _EditProjectSheet(work: work, workspace: ws),
    );

/// Opens the 1-click Git & GitHub Pull Request workflow sheet for [workspaceId]
/// on the currently active cloud computer.
Future<void> showGitWorkflowSheet(BuildContext context, WorkAppState work, String workspaceId) =>
    _presentAdaptiveSheet<void>(
      context,
      builder: (_) => _GitWorkflowSheet(work: work, workspaceId: workspaceId),
    );

String _normalizeRemotePath(String path) {
  final trimmed = path.trim();
  if (trimmed.isEmpty) return '';
  if (RegExp(r'^/+$').hasMatch(trimmed)) return '/';
  return trimmed.replaceAll(RegExp(r'/+$'), '');
}

String _joinRemotePath(String baseDir, String name) {
  final cleanBase = _normalizeRemotePath(baseDir);
  final cleanName = name.trim().replaceAll(RegExp(r'^/+'), '');
  final root = cleanBase.isEmpty ? '~/projects' : cleanBase;
  if (cleanName.isEmpty) return root;
  if (root == '/') return '/$cleanName';
  return '$root/$cleanName';
}

// ============================================================================
// Create Project Sheet
// ============================================================================

class _CreateProjectSheet extends StatefulWidget {
  const _CreateProjectSheet({required this.work});

  final WorkAppState work;

  @override
  State<_CreateProjectSheet> createState() => _CreateProjectSheetState();
}

class _CreateProjectSheetState extends State<_CreateProjectSheet> {
  static const _github = GitHubService();

  int _tabIndex = 0;
  bool _submitting = false;
  bool _autoCreateSession = true;

  // GitHub Clone tab state.
  final _repoSearchCtrl = TextEditingController();
  final _cloneDirCtrl = TextEditingController();
  String _githubToken = '';
  String _defaultCloneDir = '~/projects';
  bool _loadingRepos = false;
  String? _repoError;
  List<GitHubRepo> _repos = const [];
  GitHubRepo? _selectedRepo;
  List<String> _repoBranches = const [];
  bool _loadingBranches = false;
  String _selectedBranch = 'main';

  // New Folder tab state.
  final _folderNameCtrl = TextEditingController();
  final _folderPathCtrl = TextEditingController();
  bool _folderPathEdited = false;
  bool _gitInit = true;

  // Existing Path tab state.
  final _existingNameCtrl = TextEditingController();
  final _existingPathCtrl = TextEditingController();

  @override
  void initState() {
    super.initState();
    final store = _maybeSettingsStore(context);
    final prefsDir = store?.value.work.githubDefaultCloneDir.trim() ?? '';
    _defaultCloneDir = prefsDir.isEmpty ? '~/projects' : prefsDir;
    _githubToken = store?.githubToken.trim() ?? '';
    _folderPathCtrl.text = '$_defaultCloneDir/';
    if (_githubToken.isNotEmpty) {
      unawaited(_loadRepos());
    }
  }

  @override
  void dispose() {
    _repoSearchCtrl.dispose();
    _cloneDirCtrl.dispose();
    _folderNameCtrl.dispose();
    _folderPathCtrl.dispose();
    _existingNameCtrl.dispose();
    _existingPathCtrl.dispose();
    super.dispose();
  }

  Future<void> _loadRepos({String? query}) async {
    if (_githubToken.isEmpty || _loadingRepos) return;
    setState(() {
      _loadingRepos = true;
      _repoError = null;
    });
    try {
      final list = await _github.listRepos(_githubToken, query: query);
      if (!mounted) return;
      setState(() {
        _repos = list;
        _loadingRepos = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _repoError = '$e';
        _loadingRepos = false;
      });
    }
  }

  Future<void> _selectRepo(GitHubRepo repo) async {
    FocusManager.instance.primaryFocus?.unfocus();
    setState(() {
      _selectedRepo = repo;
      _selectedBranch = repo.defaultBranch.isNotEmpty ? repo.defaultBranch : 'main';
      _repoBranches = [_selectedBranch];
      _cloneDirCtrl.text = _joinRemotePath(_defaultCloneDir, repo.name);
      _loadingBranches = true;
    });
    try {
      final branches = await _github.listBranches(_githubToken, repo.owner, repo.name);
      if (!mounted || _selectedRepo?.fullName != repo.fullName) return;
      final effective = branches.isEmpty ? [_selectedBranch] : branches;
      setState(() {
        _repoBranches = effective;
        if (!effective.contains(_selectedBranch)) {
          _selectedBranch = effective.first;
        }
        _loadingBranches = false;
      });
    } catch (_) {
      if (!mounted || _selectedRepo?.fullName != repo.fullName) return;
      setState(() => _loadingBranches = false);
    }
  }

  Future<void> _finishCreated(WorkWorkspaceInfo created) async {
    final targetId = created.id.isNotEmpty ? created.id : created.path;
    widget.work.setWorkspaceFilter(targetId);
    if (_autoCreateSession) {
      try {
        await widget.work.createSession(workspacePath: targetId);
      } catch (e) {
        if (mounted) toast(context, '$e', error: true);
      }
    }
    if (!mounted) return;
    toast(context, t('已创建项目：${created.name}', 'Project created: ${created.name}'));
    Navigator.of(context).pop();
  }

  Future<void> _submitClone() async {
    final repo = _selectedRepo;
    if (repo == null || _submitting) return;
    FocusManager.instance.primaryFocus?.unfocus();
    final targetDir = _cloneDirCtrl.text.trim();
    if (targetDir.isEmpty) {
      toast(context, t('请填写拉取目标目录', 'Enter a target clone directory'), error: true);
      return;
    }
    setState(() => _submitting = true);
    try {
      final created = await widget.work.createProjectWorkspace(
        mode: 'clone',
        name: repo.name,
        path: targetDir,
        repoUrl: repo.cloneUrl.isNotEmpty ? repo.cloneUrl : repo.htmlUrl,
        branch: _selectedBranch,
        githubToken: _githubToken,
      );
      await _finishCreated(created);
    } catch (e) {
      if (mounted) toast(context, '$e', error: true);
    } finally {
      if (mounted) setState(() => _submitting = false);
    }
  }

  Future<void> _submitCreateFolder() async {
    if (_submitting) return;
    FocusManager.instance.primaryFocus?.unfocus();
    final name = _folderNameCtrl.text.trim();
    final rawPath = _folderPathCtrl.text.trim();
    final baseDefault = _normalizeRemotePath(_defaultCloneDir);

    String resolvedPath;
    if (rawPath.isEmpty) {
      toast(context, t('请填写项目名称或完整的目标目录路径', 'Enter a project name or full target directory path'), error: true);
      return;
    } else if (rawPath != '/' && rawPath.endsWith('/')) {
      if (name.isEmpty) {
        toast(context, t('请填写项目名称或完整的目标目录路径', 'Enter a project name or full target directory path'), error: true);
        return;
      }
      final slug = name.replaceAll(RegExp(r'\s+'), '-');
      resolvedPath = _joinRemotePath(rawPath, slug);
    } else {
      final normalized = _normalizeRemotePath(rawPath);
      if (name.isEmpty && (normalized == baseDefault || normalized == _defaultCloneDir.trim())) {
        toast(context, t('请填写项目名称或完整的目标目录路径', 'Enter a project name or full target directory path'), error: true);
        return;
      }
      resolvedPath = normalized;
    }

    setState(() => _submitting = true);
    try {
      final created = await widget.work.createProjectWorkspace(
        mode: 'create',
        name: name.isEmpty ? null : name,
        path: resolvedPath,
        gitInit: _gitInit,
      );
      await _finishCreated(created);
    } catch (e) {
      if (!mounted) return;
      final isLegacyMissingDir = e.toString().toLowerCase().contains('must be an existing directory');
      if (isLegacyMissingDir) {
        await _handleLegacyCreateDirError(resolvedPath, name);
      } else {
        toast(context, '$e', error: true);
      }
    } finally {
      if (mounted) setState(() => _submitting = false);
    }
  }

  Future<void> _handleLegacyCreateDirError(String normalizedPath, String name) async {
    final activeNode = widget.work.activeNode;
    final navigator = Navigator.of(context);
    final scheme = Theme.of(context).colorScheme;
    final mew = MewThemeColors.of(context);
    final action = await showDialog<_LegacyCreateAction>(
      context: context,
      builder: (dialogCtx) => AlertDialog(
        icon: Icon(Icons.system_update_alt_rounded, color: mew.warning, size: 28),
        title: Text(t('需要升级云电脑服务端', 'Cloud computer update required')),
        content: Text(
          t(
            '当前云电脑上的 mewhubd 版本较旧，暂不支持自动创建远端项目目录。\n\n你可以先升级云电脑服务端，或改用「绑定已有路径」绑定服务器上的现有目录。',
            'The mewhubd daemon on this cloud computer is an older version that does not support creating remote directories automatically yet.\n\nUpgrade the cloud computer daemon, or switch to "Existing" to bind a directory that already exists.',
          ),
          style: Theme.of(dialogCtx).textTheme.bodyMedium?.copyWith(color: scheme.onSurfaceVariant, height: 1.45),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.of(dialogCtx).pop(), child: Text(t('关闭', 'Close'))),
          OutlinedButton(
            key: const ValueKey('create-project-legacy-switch-existing'),
            onPressed: () => Navigator.of(dialogCtx).pop(_LegacyCreateAction.switchExisting),
            child: Text(t('改用「绑定已有路径」', 'Use Existing Path')),
          ),
          FilledButton(
            key: const ValueKey('create-project-legacy-upgrade'),
            onPressed: () => Navigator.of(dialogCtx).pop(_LegacyCreateAction.upgrade),
            child: Text(t('一键升级云电脑', 'Upgrade Node')),
          ),
        ],
      ),
    );
    if (!mounted || action == null) return;
    switch (action) {
      case _LegacyCreateAction.switchExisting:
        _existingPathCtrl.text = normalizedPath;
        if (name.isNotEmpty) {
          _existingNameCtrl.text = name;
        }
        setState(() => _tabIndex = 2);
      case _LegacyCreateAction.upgrade:
        navigator.pop();
        if (activeNode != null) {
          unawaited(navigator.push(MaterialPageRoute<void>(builder: (_) => WorkNodeDetailPage(nodeId: activeNode.id))));
        } else {
          unawaited(navigator.pushNamed('/work/nodes'));
        }
    }
  }

  Future<void> _submitExistingPath() async {
    if (_submitting) return;
    FocusManager.instance.primaryFocus?.unfocus();
    final path = _existingPathCtrl.text.trim();
    if (path.isEmpty) {
      toast(context, t('请填写服务器上的绝对路径', 'Enter the absolute path on the server'), error: true);
      return;
    }
    final name = _existingNameCtrl.text.trim();
    setState(() => _submitting = true);
    try {
      final created = await widget.work.createProjectWorkspace(
        mode: 'existing',
        name: name.isEmpty ? null : name,
        path: path,
      );
      await _finishCreated(created);
    } catch (e) {
      if (mounted) toast(context, '$e', error: true);
    } finally {
      if (mounted) setState(() => _submitting = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);
    final activeNode = widget.work.activeNode;
    final isDesktop = MediaQuery.sizeOf(context).width >= _kDesktopDialogBreakpoint;
    final maxHeight = MediaQuery.sizeOf(context).height * (isDesktop ? 0.85 : 0.88);
    final bottomInset = MediaQuery.viewInsetsOf(context).bottom;

    return ConstrainedBox(
      constraints: BoxConstraints(maxHeight: maxHeight),
      child: Padding(
        padding: EdgeInsets.fromLTRB(16, isDesktop ? 14 : 2, 16, 16 + bottomInset),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Container(
                  width: 36,
                  height: 36,
                  decoration: BoxDecoration(
                    color: mew.accentSoft,
                    shape: BoxShape.circle,
                    border: Border.all(color: mew.cardBorder, width: 0.8),
                  ),
                  child: Icon(Icons.create_new_folder_outlined, size: 19, color: scheme.primary),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        t('新建项目', 'Create project'),
                        style: theme.textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w800),
                      ),
                      Text(
                        activeNode == null
                            ? t('请先连接云电脑', 'Connect a cloud computer first')
                            : t('目标节点：${activeNode.name}', 'Target: ${activeNode.name}'),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.labelSmall?.copyWith(color: scheme.onSurfaceVariant),
                      ),
                    ],
                  ),
                ),
                IconButton(
                  tooltip: t('关闭', 'Close'),
                  onPressed: () => Navigator.of(context).pop(),
                  icon: const Icon(Icons.close_rounded, size: 20),
                ),
              ],
            ),
            const SizedBox(height: 12),
            if (activeNode == null)
              _NoNodeNotice(
                onPair: () {
                  Navigator.of(context).pop();
                  unawaited(Navigator.of(context).pushNamed('/work/pair'));
                },
              )
            else ...[
              _SegmentedTabs(
                index: _tabIndex,
                labels: [t('从 GitHub 拉取', 'GitHub'), t('新建目录', 'New folder'), t('绑定已有路径', 'Existing')],
                onChanged: (idx) {
                  FocusManager.instance.primaryFocus?.unfocus();
                  setState(() => _tabIndex = idx);
                },
              ),
              const SizedBox(height: 12),
              Flexible(
                child: SingleChildScrollView(
                  keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
                  child: switch (_tabIndex) {
                    0 => _buildGitHubTab(context),
                    1 => _buildCreateFolderTab(context),
                    _ => _buildExistingPathTab(context),
                  },
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildGitHubTab(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);

    if (_githubToken.isEmpty) {
      return Container(
        key: const ValueKey('create-project-github-empty'),
        padding: const EdgeInsets.all(16),
        decoration: BoxDecoration(
          color: mew.cardSurface,
          borderRadius: MewRadius.rMd,
          border: Border.all(color: mew.cardBorder, width: 0.85),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Icon(Icons.hub_outlined, size: 22, color: scheme.primary),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    t('尚未配置 GitHub Token', 'GitHub token not configured'),
                    style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w700),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),
            Text(
              t(
                '配置 Personal Access Token 后即可搜索仓库、选择分支并一键拉取到云电脑。',
                'Add a Personal Access Token to browse repositories, pick branches, and clone directly to your node.',
              ),
              style: theme.textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant, height: 1.45),
            ),
            const SizedBox(height: 14),
            FilledButton.icon(
              key: const ValueKey('create-project-goto-github'),
              onPressed: () {
                Navigator.of(context).pop();
                unawaited(Navigator.of(context).pushNamed('/work/github'));
              },
              icon: const Icon(Icons.key_rounded, size: 18),
              label: Text(t('前往配置 GitHub', 'Configure GitHub')),
            ),
          ],
        ),
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        Row(
          children: [
            Expanded(
              child: TextField(
                key: const ValueKey('create-project-repo-search'),
                controller: _repoSearchCtrl,
                autofocus: false,
                textInputAction: TextInputAction.search,
                onSubmitted: (q) => unawaited(_loadRepos(query: q)),
                decoration: InputDecoration(
                  isDense: true,
                  hintText: t('搜索 GitHub 仓库…', 'Search GitHub repos…'),
                  prefixIcon: const Icon(Icons.search_rounded, size: 19),
                  border: OutlineInputBorder(borderRadius: MewRadius.rPill),
                  contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                ),
              ),
            ),
            const SizedBox(width: 8),
            IconButton.filledTonal(
              tooltip: t('搜索 / 刷新', 'Search / refresh'),
              onPressed: _loadingRepos ? null : () => unawaited(_loadRepos(query: _repoSearchCtrl.text)),
              icon: _loadingRepos
                  ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2))
                  : const Icon(Icons.refresh_rounded, size: 19),
            ),
          ],
        ),
        const SizedBox(height: 10),
        if (_repoError != null)
          Container(
            padding: const EdgeInsets.all(10),
            margin: const EdgeInsets.only(bottom: 10),
            decoration: BoxDecoration(
              color: scheme.errorContainer.withValues(alpha: 0.45),
              borderRadius: MewRadius.rSm,
            ),
            child: Text(_repoError!, style: theme.textTheme.bodySmall?.copyWith(color: scheme.onErrorContainer)),
          ),
        if (_selectedRepo != null) ...[_buildSelectedRepoForm(context, _selectedRepo!), const SizedBox(height: 12)],
        if (_loadingRepos && _repos.isEmpty)
          const Padding(
            padding: EdgeInsets.symmetric(vertical: 28),
            child: Center(child: CircularProgressIndicator()),
          )
        else if (_repos.isEmpty)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 20),
            child: Text(
              t('未找到匹配的仓库。', 'No matching repositories found.'),
              textAlign: TextAlign.center,
              style: theme.textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
            ),
          )
        else
          ConstrainedBox(
            constraints: const BoxConstraints(maxHeight: 240),
            child: ListView.separated(
              shrinkWrap: true,
              itemCount: _repos.length,
              separatorBuilder: (_, _) => const SizedBox(height: 6),
              itemBuilder: (context, index) {
                final repo = _repos[index];
                final isSelected = _selectedRepo?.fullName == repo.fullName;
                return Material(
                  color: isSelected ? mew.accentSoft : mew.cardSurface,
                  shape: RoundedRectangleBorder(
                    borderRadius: MewRadius.rSm,
                    side: BorderSide(
                      color: isSelected ? scheme.primary.withValues(alpha: 0.45) : mew.cardBorder,
                      width: isSelected ? 1.1 : 0.8,
                    ),
                  ),
                  clipBehavior: Clip.antiAlias,
                  child: InkWell(
                    onTap: () => unawaited(_selectRepo(repo)),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            children: [
                              Expanded(
                                child: Text(
                                  repo.fullName,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: theme.textTheme.titleSmall?.copyWith(
                                    fontSize: 13.2,
                                    fontWeight: FontWeight.w700,
                                  ),
                                ),
                              ),
                              const SizedBox(width: 6),
                              MewPillBadge(
                                label: repo.isPrivate ? t('私有', 'Private') : t('公开', 'Public'),
                                color: repo.isPrivate ? mew.warning : mew.success,
                                compact: true,
                              ),
                            ],
                          ),
                          if (repo.description.isNotEmpty) ...[
                            const SizedBox(height: 3),
                            Text(
                              repo.description,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: theme.textTheme.bodySmall?.copyWith(
                                color: scheme.onSurfaceVariant,
                                fontSize: 11.5,
                              ),
                            ),
                          ],
                          const SizedBox(height: 4),
                          Wrap(
                            spacing: 6,
                            runSpacing: 4,
                            children: [
                              if (repo.language.isNotEmpty)
                                MewPillBadge(label: repo.language, color: scheme.primary, compact: true),
                              MewPillBadge(label: '⎇ ${repo.defaultBranch}', compact: true),
                            ],
                          ),
                        ],
                      ),
                    ),
                  ),
                );
              },
            ),
          ),
      ],
    );
  }

  Widget _buildSelectedRepoForm(BuildContext context, GitHubRepo repo) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);
    final branchOptions = [
      for (final b in _repoBranches) MewDropdownOption<String>(value: b, label: b, icon: Icons.fork_right_rounded),
    ];

    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: mew.cardSurface,
        borderRadius: MewRadius.rMd,
        border: Border.all(color: scheme.primary.withValues(alpha: 0.35), width: 0.9),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Icon(Icons.cloud_download_outlined, size: 17, color: scheme.primary),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  repo.fullName,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w700),
                ),
              ),
              if (_loadingBranches)
                const SizedBox(width: 14, height: 14, child: CircularProgressIndicator(strokeWidth: 2)),
            ],
          ),
          const SizedBox(height: 10),
          MewDropdownField<String>(
            labelText: t('分支', 'Branch'),
            leadingIcon: Icons.fork_right_rounded,
            value: _selectedBranch,
            options: branchOptions,
            onChanged: (v) => setState(() => _selectedBranch = v),
          ),
          const SizedBox(height: 10),
          TextField(
            controller: _cloneDirCtrl,
            autofocus: false,
            decoration: InputDecoration(
              isDense: true,
              labelText: t('拉取到远端目录', 'Target directory on server'),
              prefixIcon: const Icon(Icons.folder_outlined, size: 19),
              border: OutlineInputBorder(borderRadius: MewRadius.rSm),
            ),
          ),
          const SizedBox(height: 6),
          _AutoSessionSwitch(value: _autoCreateSession, onChanged: (v) => setState(() => _autoCreateSession = v)),
          const SizedBox(height: 8),
          FilledButton.icon(
            key: const ValueKey('create-project-clone-submit'),
            onPressed: _submitting ? null : () => unawaited(_submitClone()),
            icon: _submitting
                ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2))
                : const Icon(Icons.download_rounded, size: 18),
            label: Text(t('一键拉取并创建项目', 'Clone & Create Project')),
          ),
        ],
      ),
    );
  }

  Widget _buildCreateFolderTab(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    mainAxisSize: MainAxisSize.min,
    children: [
      TextField(
        key: const ValueKey('create-project-folder-name'),
        controller: _folderNameCtrl,
        autofocus: false,
        onChanged: (val) {
          if (_folderPathEdited) return;
          final slug = val.trim().replaceAll(RegExp(r'\s+'), '-');
          _folderPathCtrl.text = slug.isEmpty ? '$_defaultCloneDir/' : _joinRemotePath(_defaultCloneDir, slug);
        },
        decoration: InputDecoration(
          isDense: true,
          labelText: t('项目名称', 'Project name'),
          hintText: 'my-awesome-app',
          prefixIcon: const Icon(Icons.badge_outlined, size: 19),
          border: OutlineInputBorder(borderRadius: MewRadius.rSm),
        ),
      ),
      const SizedBox(height: 10),
      TextField(
        key: const ValueKey('create-project-folder-path'),
        controller: _folderPathCtrl,
        autofocus: false,
        onChanged: (_) => _folderPathEdited = true,
        decoration: InputDecoration(
          isDense: true,
          labelText: t('远端目录路径', 'Remote directory path'),
          hintText: '~/projects/my-awesome-app',
          prefixIcon: const Icon(Icons.folder_outlined, size: 19),
          border: OutlineInputBorder(borderRadius: MewRadius.rSm),
        ),
      ),
      const SizedBox(height: 6),
      SwitchListTile(
        dense: true,
        contentPadding: EdgeInsets.zero,
        title: Text(t('初始化 Git 仓库 (git init)', 'Initialize Git repository (git init)')),
        value: _gitInit,
        onChanged: (v) => setState(() => _gitInit = v),
      ),
      _AutoSessionSwitch(value: _autoCreateSession, onChanged: (v) => setState(() => _autoCreateSession = v)),
      const SizedBox(height: 10),
      FilledButton.icon(
        key: const ValueKey('create-project-folder-submit'),
        onPressed: _submitting ? null : () => unawaited(_submitCreateFolder()),
        icon: _submitting
            ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2))
            : const Icon(Icons.create_new_folder_rounded, size: 18),
        label: Text(t('创建项目目录', 'Create project')),
      ),
    ],
  );

  Widget _buildExistingPathTab(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    mainAxisSize: MainAxisSize.min,
    children: [
      TextField(
        key: const ValueKey('create-project-existing-name'),
        controller: _existingNameCtrl,
        autofocus: false,
        decoration: InputDecoration(
          isDense: true,
          labelText: t('显示名称（可选）', 'Display name (optional)'),
          prefixIcon: const Icon(Icons.label_outline_rounded, size: 19),
          border: OutlineInputBorder(borderRadius: MewRadius.rSm),
        ),
      ),
      const SizedBox(height: 10),
      TextField(
        key: const ValueKey('create-project-existing-path'),
        controller: _existingPathCtrl,
        autofocus: false,
        decoration: InputDecoration(
          isDense: true,
          labelText: t('服务器绝对路径', 'Absolute path on server'),
          hintText: '/srv/my-project',
          prefixIcon: const Icon(Icons.terminal_rounded, size: 19),
          border: OutlineInputBorder(borderRadius: MewRadius.rSm),
        ),
      ),
      const SizedBox(height: 6),
      _AutoSessionSwitch(value: _autoCreateSession, onChanged: (v) => setState(() => _autoCreateSession = v)),
      const SizedBox(height: 10),
      FilledButton.icon(
        key: const ValueKey('create-project-existing-submit'),
        onPressed: _submitting ? null : () => unawaited(_submitExistingPath()),
        icon: _submitting
            ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2))
            : const Icon(Icons.link_rounded, size: 18),
        label: Text(t('绑定已有项目', 'Bind project')),
      ),
    ],
  );
}

class _AutoSessionSwitch extends StatelessWidget {
  const _AutoSessionSwitch({required this.value, required this.onChanged});

  final bool value;
  final ValueChanged<bool> onChanged;

  @override
  Widget build(BuildContext context) => SwitchListTile(
    dense: true,
    contentPadding: EdgeInsets.zero,
    title: Text(t('创建后自动新建首个任务', 'Start a new task in this project')),
    value: value,
    onChanged: onChanged,
  );
}

class _SegmentedTabs extends StatelessWidget {
  const _SegmentedTabs({required this.index, required this.labels, required this.onChanged});

  final int index;
  final List<String> labels;
  final ValueChanged<int> onChanged;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);
    final dark = theme.brightness == Brightness.dark;

    return Container(
      padding: const EdgeInsets.all(4),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerHigh.withValues(alpha: dark ? 0.72 : 0.84),
        borderRadius: MewRadius.rPill,
        border: Border.all(color: mew.cardBorder.withValues(alpha: 0.75), width: 0.8),
      ),
      child: Row(
        children: [
          for (var i = 0; i < labels.length; i++)
            Expanded(
              child: GestureDetector(
                onTap: () {
                  unawaited(HapticFeedback.selectionClick());
                  onChanged(i);
                },
                child: AnimatedContainer(
                  duration: MewMotion.duration(context, MewMotion.fast),
                  curve: MewMotion.decelerate,
                  padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 7),
                  decoration: BoxDecoration(
                    color: index == i ? mew.elevatedSurface : Colors.transparent,
                    borderRadius: MewRadius.rPill,
                    boxShadow: index == i ? MewShadows.soft(context) : null,
                  ),
                  child: Text(
                    labels[i],
                    textAlign: TextAlign.center,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.labelMedium?.copyWith(
                      fontSize: 12,
                      fontWeight: index == i ? FontWeight.w700 : FontWeight.w500,
                      color: index == i ? scheme.primary : scheme.onSurfaceVariant,
                    ),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

class _NoNodeNotice extends StatelessWidget {
  const _NoNodeNotice({required this.onPair});

  final VoidCallback onPair;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 20),
      child: Column(
        children: [
          Icon(Icons.cloud_off_rounded, size: 36, color: scheme.outline),
          const SizedBox(height: 10),
          Text(
            t('请先添加并连接一台云电脑', 'Add and connect a cloud computer first'),
            style: Theme.of(context).textTheme.bodyMedium?.copyWith(color: scheme.onSurfaceVariant),
          ),
          const SizedBox(height: 14),
          FilledButton.icon(
            onPressed: onPair,
            icon: const Icon(Icons.add_link_rounded, size: 18),
            label: Text(t('SSH 部署 / 添加云电脑', 'SSH Deploy / Add Node')),
          ),
        ],
      ),
    );
  }
}

enum _LegacyCreateAction { switchExisting, upgrade }

// ============================================================================
// Edit Project Sheet
// ============================================================================

class _EditProjectSheet extends StatefulWidget {
  const _EditProjectSheet({required this.work, required this.workspace});

  final WorkAppState work;
  final WorkWorkspaceInfo workspace;

  @override
  State<_EditProjectSheet> createState() => _EditProjectSheetState();
}

class _EditProjectSheetState extends State<_EditProjectSheet> {
  late final TextEditingController _nameCtrl;
  late final TextEditingController _pathCtrl;
  bool _createIfMissing = true;
  late String _defaultEngine;
  late String _approvalPolicy;
  bool _submitting = false;

  @override
  void initState() {
    super.initState();
    final ws = widget.workspace;
    _nameCtrl = TextEditingController(text: ws.name);
    _pathCtrl = TextEditingController(text: ws.path);
    _defaultEngine = ws.defaultEngine.trim().isNotEmpty ? ws.defaultEngine.trim() : WorkCodingEngine.codex.id;
    _approvalPolicy = WorkApprovalPolicy.fromWire(ws.approvalPolicy, WorkApprovalPolicy.ask).wire;
  }

  @override
  void dispose() {
    _nameCtrl.dispose();
    _pathCtrl.dispose();
    super.dispose();
  }

  List<MewDropdownOption<String>> _engineOptions() {
    final options = <MewDropdownOption<String>>[
      for (final engine in kWorkBuiltInCodingEngines)
        MewDropdownOption<String>(
          value: engine.id,
          label: engine.comingSoon
              ? t('${engine.displayName}（即将支持）', '${engine.displayName} (Soon)')
              : engine.displayName,
          subtitle: t(engine.descZh, engine.descEn),
          icon: engine.id == WorkCodingEngine.codex.id ? Icons.terminal_rounded : Icons.auto_awesome_outlined,
          badge: engine.comingSoon ? t('即将支持', 'Soon') : null,
        ),
    ];
    if (!options.any((o) => o.value == _defaultEngine)) {
      options.add(
        MewDropdownOption<String>(value: _defaultEngine, label: _defaultEngine, icon: Icons.extension_outlined),
      );
    }
    return options;
  }

  List<MewDropdownOption<String>> _policyOptions() => [
    MewDropdownOption<String>(
      value: WorkApprovalPolicy.plan.wire,
      label: t('规划 (Plan)', 'Plan'),
      subtitle: t('仅输出方案与只读分析，不修改文件', 'Read-only planning without editing files'),
      icon: Icons.architecture_rounded,
    ),
    MewDropdownOption<String>(
      value: WorkApprovalPolicy.ask.wire,
      label: t('审批 (Ask)', 'Ask'),
      subtitle: t('危险命令与写入操作前请求确认', 'Ask confirmation before risky actions'),
      icon: Icons.verified_user_outlined,
    ),
    MewDropdownOption<String>(
      value: WorkApprovalPolicy.sandboxAuto.wire,
      label: t('自动 (Sandbox Auto)', 'Sandbox Auto'),
      subtitle: t('沙箱内自动执行常规操作', 'Auto-run routine commands inside sandbox'),
      icon: Icons.auto_mode_rounded,
    ),
    MewDropdownOption<String>(
      value: WorkApprovalPolicy.fullBypass.wire,
      label: t('完全放行 (Full Bypass)', 'Full Bypass'),
      subtitle: t('跳过审批提示直接执行命令', 'Execute commands without approval prompts'),
      icon: Icons.bolt_rounded,
      destructive: true,
    ),
  ];

  Future<void> _submit() async {
    if (_submitting) return;
    FocusManager.instance.primaryFocus?.unfocus();
    final name = _nameCtrl.text.trim();
    final normalizedPath = _normalizeRemotePath(_pathCtrl.text);
    if (name.isEmpty) {
      toast(context, t('请填写项目名称', 'Enter a project name'), error: true);
      return;
    }
    if (normalizedPath.isEmpty) {
      toast(context, t('请填写远端目录路径', 'Enter a remote directory path'), error: true);
      return;
    }
    setState(() => _submitting = true);
    try {
      await widget.work.updateProjectWorkspace(
        widget.workspace.id,
        name: name,
        path: normalizedPath,
        createIfMissing: _createIfMissing,
        defaultEngine: _defaultEngine,
        approvalPolicy: _approvalPolicy,
      );
      await widget.work.refreshActiveWorkspaces();
      if (!mounted) return;
      toast(context, t('已保存项目设置：$name', 'Project updated: $name'));
      Navigator.of(context).pop();
    } catch (e) {
      if (mounted) toast(context, '$e', error: true);
    } finally {
      if (mounted) setState(() => _submitting = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);
    final isDesktop = MediaQuery.sizeOf(context).width >= _kDesktopDialogBreakpoint;
    final maxHeight = MediaQuery.sizeOf(context).height * (isDesktop ? 0.85 : 0.88);
    final bottomInset = MediaQuery.viewInsetsOf(context).bottom;

    return ConstrainedBox(
      constraints: BoxConstraints(maxHeight: maxHeight),
      child: Padding(
        padding: EdgeInsets.fromLTRB(16, isDesktop ? 14 : 2, 16, 16 + bottomInset),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Container(
                  width: 36,
                  height: 36,
                  decoration: BoxDecoration(
                    color: mew.accentSoft,
                    shape: BoxShape.circle,
                    border: Border.all(color: mew.cardBorder, width: 0.8),
                  ),
                  child: Icon(Icons.edit_note_rounded, size: 20, color: scheme.primary),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        t('编辑项目', 'Edit project'),
                        style: theme.textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w800),
                      ),
                      Text(
                        widget.workspace.path,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.labelSmall?.copyWith(color: scheme.onSurfaceVariant),
                      ),
                    ],
                  ),
                ),
                IconButton(
                  tooltip: t('关闭', 'Close'),
                  onPressed: () => Navigator.of(context).pop(),
                  icon: const Icon(Icons.close_rounded, size: 20),
                ),
              ],
            ),
            const SizedBox(height: 14),
            Flexible(
              child: SingleChildScrollView(
                keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    TextField(
                      key: const ValueKey('edit-project-name'),
                      controller: _nameCtrl,
                      autofocus: false,
                      decoration: InputDecoration(
                        isDense: true,
                        labelText: t('项目名称', 'Project name'),
                        prefixIcon: const Icon(Icons.badge_outlined, size: 19),
                        border: OutlineInputBorder(borderRadius: MewRadius.rSm),
                      ),
                    ),
                    const SizedBox(height: 10),
                    TextField(
                      key: const ValueKey('edit-project-path'),
                      controller: _pathCtrl,
                      autofocus: false,
                      decoration: InputDecoration(
                        isDense: true,
                        labelText: t('远端目录路径', 'Remote workspace path'),
                        hintText: '~/projects/my-app',
                        prefixIcon: const Icon(Icons.folder_outlined, size: 19),
                        border: OutlineInputBorder(borderRadius: MewRadius.rSm),
                      ),
                    ),
                    const SizedBox(height: 4),
                    SwitchListTile(
                      key: const ValueKey('edit-project-create-if-missing'),
                      dense: true,
                      contentPadding: EdgeInsets.zero,
                      title: Text(t('不存在时自动创建目录', 'Create directory if missing')),
                      value: _createIfMissing,
                      onChanged: _submitting ? null : (v) => setState(() => _createIfMissing = v),
                    ),
                    const SizedBox(height: 8),
                    MewDropdownField<String>(
                      key: const ValueKey('edit-project-engine'),
                      labelText: t('默认编程引擎', 'Default coding engine'),
                      leadingIcon: Icons.memory_rounded,
                      value: _defaultEngine,
                      options: _engineOptions(),
                      enabled: !_submitting,
                      onChanged: (v) => setState(() => _defaultEngine = v),
                    ),
                    const SizedBox(height: 10),
                    MewDropdownField<String>(
                      key: const ValueKey('edit-project-policy'),
                      labelText: t('默认审批策略', 'Default approval policy'),
                      leadingIcon: Icons.shield_outlined,
                      value: _approvalPolicy,
                      options: _policyOptions(),
                      enabled: !_submitting,
                      onChanged: (v) => setState(() => _approvalPolicy = v),
                    ),
                    const SizedBox(height: 14),
                    FilledButton.icon(
                      key: const ValueKey('edit-project-submit'),
                      onPressed: _submitting ? null : () => unawaited(_submit()),
                      icon: _submitting
                          ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2))
                          : const Icon(Icons.save_outlined, size: 18),
                      label: Text(t('保存更改', 'Save changes')),
                    ),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

// ============================================================================
// Git & GitHub Workflow Sheet
// ============================================================================

class _GitWorkflowSheet extends StatefulWidget {
  const _GitWorkflowSheet({required this.work, required this.workspaceId});

  final WorkAppState work;
  final String workspaceId;

  @override
  State<_GitWorkflowSheet> createState() => _GitWorkflowSheetState();
}

class _GitWorkflowSheetState extends State<_GitWorkflowSheet> {
  final _commitCtrl = TextEditingController();
  final _prTitleCtrl = TextEditingController();
  final _prBodyCtrl = TextEditingController();

  bool _loading = true;
  bool _busy = false;
  bool _showFiles = false;
  String? _error;

  WorkGitStatus? _status;
  List<WorkGitBranch> _branches = const [];
  WorkDiffSummary _summary = const WorkDiffSummary();
  String _selectedBase = 'main';
  WorkGitHubPrResult? _createdPr;

  WorkWorkspaceInfo? get _workspace {
    for (final ws in widget.work.activeWorkspaces) {
      if (ws.id == widget.workspaceId || ws.path == widget.workspaceId) return ws;
    }
    return null;
  }

  WorkTransportClient? get _transport {
    final node = widget.work.activeNode;
    if (node == null) return null;
    return widget.work.transportForNode(node.id);
  }

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  @override
  void dispose() {
    _commitCtrl.dispose();
    _prTitleCtrl.dispose();
    _prBodyCtrl.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    final transport = _transport;
    if (transport == null || !transport.isConnected) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = t('当前云电脑未连接，请先重连。', 'Active cloud computer is offline.');
      });
      return;
    }

    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final results = await Future.wait<Object>([
        transport.gitStatus(widget.workspaceId),
        transport.gitBranches(widget.workspaceId),
        transport.gitDiffSummary(widget.workspaceId),
      ]);
      if (!mounted) return;
      final status = results[0] as WorkGitStatus;
      final branches = results[1] as List<WorkGitBranch>;
      final diffTuple = results[2] as ({List<WorkDiffFile> files, WorkDiffSummary summary});
      final localBranchNames = _localBranchNames(branches, status.branch);
      var nextBase = _selectedBase;
      if (!localBranchNames.contains(nextBase)) {
        if (localBranchNames.contains('main')) {
          nextBase = 'main';
        } else if (localBranchNames.contains('master')) {
          nextBase = 'master';
        } else if (localBranchNames.isNotEmpty) {
          nextBase = localBranchNames.first;
        }
      }
      setState(() {
        _status = status;
        _branches = branches;
        _summary = diffTuple.summary;
        _selectedBase = nextBase;
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = '$e';
        _loading = false;
      });
    }
  }

  List<String> _localBranchNames(List<WorkGitBranch> branches, String fallbackCurrent) {
    final seen = <String>{};
    final out = <String>[];
    for (final b in branches) {
      if (!b.remote && b.name.trim().isNotEmpty && seen.add(b.name.trim())) {
        out.add(b.name.trim());
      }
    }
    if (fallbackCurrent.trim().isNotEmpty && seen.add(fallbackCurrent.trim())) {
      out.insert(0, fallbackCurrent.trim());
    }
    return out;
  }

  Future<void> _checkoutBranch(String branch, {bool create = false}) async {
    final transport = _transport;
    if (transport == null || !transport.isConnected || _busy) return;
    FocusManager.instance.primaryFocus?.unfocus();
    setState(() => _busy = true);
    try {
      await transport.gitCheckout(widget.workspaceId, branch: branch, create: create);
      if (mounted) {
        toast(
          context,
          create ? t('已创建并切换到分支 $branch', 'Created & switched to $branch') : t('已切换到分支 $branch', 'Switched to $branch'),
        );
      }
      unawaited(widget.work.refreshActiveWorkspaces());
      await _load();
    } catch (e) {
      if (mounted) toast(context, '$e', error: true);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _promptNewBranch() async {
    FocusManager.instance.primaryFocus?.unfocus();
    final name = await promptText(context, t('新建并切换分支', 'Create new branch'), hint: 'feat/my-change');
    if (name == null || name.trim().isEmpty || !mounted) return;
    await _checkoutBranch(name.trim(), create: true);
  }

  Future<void> _pull() async {
    final transport = _transport;
    if (transport == null || !transport.isConnected || _busy) return;
    FocusManager.instance.primaryFocus?.unfocus();
    setState(() => _busy = true);
    try {
      await transport.gitPull(widget.workspaceId);
      if (mounted) toast(context, t('已拉取最新代码', 'Pulled latest changes'));
      await _load();
    } catch (e) {
      if (mounted) toast(context, '$e', error: true);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _commitAndPush() async {
    final transport = _transport;
    if (transport == null || !transport.isConnected || _busy) return;
    FocusManager.instance.primaryFocus?.unfocus();
    final message = _commitCtrl.text.trim();
    if (message.isEmpty) {
      toast(context, t('请输入提交说明 (Commit message)', 'Enter a commit message'), error: true);
      return;
    }
    setState(() => _busy = true);
    try {
      final result = await transport.gitSync(widget.workspaceId, message: message, branch: _status?.branch);
      if (mounted) {
        final shaShort = result.sha.length > 7 ? result.sha.substring(0, 7) : result.sha;
        toast(
          context,
          shaShort.isNotEmpty
              ? t('已提交并推送 ($shaShort)', 'Committed & pushed ($shaShort)')
              : t('已提交并推送', 'Committed & pushed'),
        );
        if (_prTitleCtrl.text.trim().isEmpty) {
          _prTitleCtrl.text = message;
        }
        _commitCtrl.clear();
      }
      unawaited(widget.work.refreshActiveWorkspaces());
      await _load();
    } catch (e) {
      if (mounted) toast(context, '$e', error: true);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _createPr() async {
    final transport = _transport;
    if (transport == null || !transport.isConnected || _busy) return;
    FocusManager.instance.primaryFocus?.unfocus();
    final head = _status?.branch.trim() ?? '';
    if (head.isEmpty) {
      toast(context, t('未能识别当前分支', 'Current branch is unknown'), error: true);
      return;
    }
    if (head == _selectedBase) {
      toast(context, t('目标分支不能与当前分支相同', 'Base branch must differ from head branch'), error: true);
      return;
    }
    final title = _prTitleCtrl.text.trim().isNotEmpty ? _prTitleCtrl.text.trim() : head;
    setState(() => _busy = true);
    try {
      final pr = await transport.createGitHubPr(
        widget.workspaceId,
        title: title,
        body: _prBodyCtrl.text.trim(),
        base: _selectedBase,
        head: head,
      );
      if (!mounted) return;
      setState(() => _createdPr = pr);
      toast(context, t('已创建 PR #${pr.number}', 'Created PR #${pr.number}'));
    } catch (e) {
      if (mounted) toast(context, '$e', error: true);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _openPrUrl(String url) async {
    final uri = Uri.tryParse(url);
    if (uri == null) return;
    try {
      final ok = await launchUrl(uri, mode: LaunchMode.externalApplication);
      if (!ok && mounted) {
        toast(context, t('无法打开链接，已提供复制按钮', 'Could not open URL; use copy instead.'), error: true);
      }
    } catch (_) {
      if (mounted) {
        toast(context, t('无法打开链接，已提供复制按钮', 'Could not open URL; use copy instead.'), error: true);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);
    final ws = _workspace;
    final titleName = ws?.name.isNotEmpty == true
        ? ws!.name
        : (widget.workspaceId.split('/').where((e) => e.isNotEmpty).lastOrNull ?? widget.workspaceId);
    final isDesktop = MediaQuery.sizeOf(context).width >= _kDesktopDialogBreakpoint;
    final maxHeight = MediaQuery.sizeOf(context).height * (isDesktop ? 0.85 : 0.9);
    final bottomInset = MediaQuery.viewInsetsOf(context).bottom;

    return ConstrainedBox(
      constraints: BoxConstraints(maxHeight: maxHeight),
      child: Padding(
        padding: EdgeInsets.fromLTRB(16, isDesktop ? 14 : 2, 16, 16 + bottomInset),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Container(
                  width: 36,
                  height: 36,
                  decoration: BoxDecoration(
                    color: mew.accentSoft,
                    shape: BoxShape.circle,
                    border: Border.all(color: mew.cardBorder, width: 0.8),
                  ),
                  child: Icon(Icons.commit_rounded, size: 19, color: scheme.primary),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        t('Git 工作流 / 提交 PR', 'Git Workflow / PR'),
                        style: theme.textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w800),
                      ),
                      Text(
                        ws?.path.isNotEmpty == true ? '$titleName · ${ws!.path}' : titleName,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.labelSmall?.copyWith(color: scheme.onSurfaceVariant),
                      ),
                    ],
                  ),
                ),
                IconButton(
                  tooltip: t('刷新', 'Refresh'),
                  onPressed: (_loading || _busy) ? null : () => unawaited(_load()),
                  icon: _loading
                      ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2))
                      : const Icon(Icons.refresh_rounded, size: 20),
                ),
                if (isDesktop)
                  IconButton(
                    tooltip: t('关闭', 'Close'),
                    onPressed: () => Navigator.of(context).pop(),
                    icon: const Icon(Icons.close_rounded, size: 20),
                  ),
              ],
            ),
            const SizedBox(height: 12),
            if (_loading && _status == null)
              const Padding(
                padding: EdgeInsets.symmetric(vertical: 32),
                child: Center(child: CircularProgressIndicator()),
              )
            else if (_error != null && _status == null)
              Container(
                padding: const EdgeInsets.all(14),
                decoration: BoxDecoration(
                  color: scheme.errorContainer.withValues(alpha: 0.45),
                  borderRadius: MewRadius.rMd,
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Text(_error!, style: theme.textTheme.bodySmall?.copyWith(color: scheme.onErrorContainer)),
                    const SizedBox(height: 10),
                    OutlinedButton.icon(
                      onPressed: () async {
                        final node = widget.work.activeNode;
                        if (node != null) await widget.work.connectNode(node.id);
                        if (mounted) await _load();
                      },
                      icon: const Icon(Icons.refresh_rounded, size: 18),
                      label: Text(t('重试', 'Retry')),
                    ),
                  ],
                ),
              )
            else
              Flexible(
                child: SingleChildScrollView(
                  keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
                  child: _buildBody(context),
                ),
              ),
          ],
        ),
      ),
    );
  }

  Widget _buildBody(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);
    final status = _status ?? const WorkGitStatus();
    final localBranches = _localBranchNames(_branches, status.branch);
    final currentBranch = status.branch.isNotEmpty
        ? status.branch
        : (localBranches.isNotEmpty ? localBranches.first : 'main');
    final modifiedCount = _summary.filesChanged > 0 ? _summary.filesChanged : status.totalChanges;
    final allFiles = [...status.staged, ...status.unstaged, ...status.untracked];
    final branchOptions = [
      for (final b in localBranches)
        MewDropdownOption<String>(
          value: b,
          label: b,
          icon: b == status.branch ? Icons.check_rounded : Icons.fork_right_rounded,
        ),
    ];

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // Status summary card
        Container(
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(
            color: mew.cardSurface,
            borderRadius: MewRadius.rMd,
            border: Border.all(color: mew.cardBorder, width: 0.85),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Wrap(
                spacing: 8,
                runSpacing: 6,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  MewPillBadge(label: '⎇ $currentBranch', color: scheme.primary, compact: true),
                  if (status.ahead > 0) MewPillBadge(label: '↑${status.ahead}', color: mew.success, compact: true),
                  if (status.behind > 0) MewPillBadge(label: '↓${status.behind}', color: mew.warning, compact: true),
                  Text(
                    t('$modifiedCount 个修改文件', '$modifiedCount changed'),
                    style: theme.textTheme.labelMedium?.copyWith(
                      fontWeight: FontWeight.w700,
                      fontFeatures: const [FontFeature.tabularFigures()],
                    ),
                  ),
                  if (_summary.additions > 0 || _summary.deletions > 0)
                    RichText(
                      text: TextSpan(
                        style: theme.textTheme.labelMedium?.copyWith(
                          fontWeight: FontWeight.w700,
                          fontFeatures: const [FontFeature.tabularFigures()],
                        ),
                        children: [
                          TextSpan(
                            text: '+${_summary.additions}',
                            style: TextStyle(color: mew.success),
                          ),
                          const TextSpan(text: '  '),
                          TextSpan(
                            text: '-${_summary.deletions}',
                            style: TextStyle(color: scheme.error),
                          ),
                        ],
                      ),
                    ),
                ],
              ),
              if (allFiles.isNotEmpty) ...[
                const SizedBox(height: 6),
                InkWell(
                  borderRadius: MewRadius.rXs,
                  onTap: () => setState(() => _showFiles = !_showFiles),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(vertical: 2),
                    child: Row(
                      children: [
                        Text(
                          _showFiles
                              ? t('收起变更文件列表', 'Hide changed files')
                              : t('查看 ${allFiles.length} 个变更文件', 'Show ${allFiles.length} changed files'),
                          style: theme.textTheme.labelSmall?.copyWith(color: scheme.primary),
                        ),
                        Icon(
                          _showFiles ? Icons.expand_less_rounded : Icons.expand_more_rounded,
                          size: 16,
                          color: scheme.primary,
                        ),
                      ],
                    ),
                  ),
                ),
                if (_showFiles)
                  Padding(
                    padding: const EdgeInsets.only(top: 6),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        for (final f in allFiles.take(30))
                          Padding(
                            padding: const EdgeInsets.symmetric(vertical: 1.5),
                            child: Text(
                              f,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: theme.textTheme.labelSmall?.copyWith(
                                fontFamily: 'monospace',
                                color: scheme.onSurfaceVariant,
                              ),
                            ),
                          ),
                      ],
                    ),
                  ),
              ],
            ],
          ),
        ),
        const SizedBox(height: 12),

        // Branch switcher + Create branch
        Row(
          crossAxisAlignment: CrossAxisAlignment.end,
          children: [
            Expanded(
              child: MewDropdownField<String>(
                key: const ValueKey('git-workflow-branch-dropdown'),
                labelText: t('切换分支', 'Branch'),
                leadingIcon: Icons.fork_right_rounded,
                value: currentBranch,
                options: branchOptions.isEmpty
                    ? [MewDropdownOption<String>(value: currentBranch, label: currentBranch)]
                    : branchOptions,
                enabled: !_busy,
                onChanged: (next) {
                  if (next != status.branch) {
                    unawaited(_checkoutBranch(next));
                  }
                },
              ),
            ),
            const SizedBox(width: 8),
            FilledButton.tonalIcon(
              key: const ValueKey('git-workflow-new-branch'),
              onPressed: _busy ? null : () => unawaited(_promptNewBranch()),
              icon: const Icon(Icons.add_rounded, size: 17),
              label: Text(t('新建分支', 'New')),
            ),
          ],
        ),
        const SizedBox(height: 14),

        // Commit & Push / Pull
        TextField(
          key: const ValueKey('git-workflow-commit-message'),
          controller: _commitCtrl,
          autofocus: false,
          maxLines: 2,
          minLines: 1,
          decoration: InputDecoration(
            isDense: true,
            labelText: t('提交说明', 'Commit message'),
            hintText: t('例如：feat: 优化侧边栏节点切换体验', 'e.g. feat: refine node switcher'),
            prefixIcon: const Icon(Icons.edit_note_rounded, size: 20),
            border: OutlineInputBorder(borderRadius: MewRadius.rSm),
          ),
        ),
        const SizedBox(height: 10),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            OutlinedButton.icon(
              key: const ValueKey('git-workflow-pull'),
              onPressed: _busy ? null : () => unawaited(_pull()),
              icon: const Icon(Icons.cloud_download_outlined, size: 18),
              label: Text(t('拉取最新 (Pull)', 'Pull')),
            ),
            FilledButton.icon(
              key: const ValueKey('git-workflow-sync'),
              onPressed: _busy ? null : () => unawaited(_commitAndPush()),
              icon: _busy
                  ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2))
                  : const Icon(Icons.cloud_upload_outlined, size: 18),
              label: Text(t('一键提交并推送', 'Commit & Push')),
            ),
          ],
        ),
        const SizedBox(height: 16),
        Divider(height: 1, color: mew.cardBorder.withValues(alpha: 0.8)),
        const SizedBox(height: 14),

        // Create GitHub PR
        Row(
          children: [
            Icon(Icons.merge_type_rounded, size: 18, color: scheme.primary),
            const SizedBox(width: 6),
            Text(
              t('创建 GitHub Pull Request', 'Create GitHub Pull Request'),
              style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w700),
            ),
          ],
        ),
        const SizedBox(height: 10),
        MewDropdownField<String>(
          key: const ValueKey('git-workflow-pr-base'),
          labelText: t('目标分支 (Base)', 'Base branch'),
          leadingIcon: Icons.merge_rounded,
          value: localBranches.contains(_selectedBase) ? _selectedBase : currentBranch,
          options: branchOptions.isEmpty
              ? [MewDropdownOption<String>(value: currentBranch, label: currentBranch)]
              : branchOptions,
          enabled: !_busy,
          onChanged: (v) => setState(() => _selectedBase = v),
        ),
        const SizedBox(height: 10),
        TextField(
          key: const ValueKey('git-workflow-pr-title'),
          controller: _prTitleCtrl,
          autofocus: false,
          decoration: InputDecoration(
            isDense: true,
            labelText: t('PR 标题', 'PR title'),
            hintText: currentBranch,
            border: OutlineInputBorder(borderRadius: MewRadius.rSm),
          ),
        ),
        const SizedBox(height: 10),
        TextField(
          key: const ValueKey('git-workflow-pr-body'),
          controller: _prBodyCtrl,
          autofocus: false,
          minLines: 2,
          maxLines: 4,
          decoration: InputDecoration(
            isDense: true,
            labelText: t('PR 描述（可选）', 'PR description (optional)'),
            border: OutlineInputBorder(borderRadius: MewRadius.rSm),
          ),
        ),
        const SizedBox(height: 10),
        FilledButton.tonalIcon(
          key: const ValueKey('git-workflow-create-pr'),
          onPressed: _busy ? null : () => unawaited(_createPr()),
          icon: const Icon(Icons.add_box_outlined, size: 18),
          label: Text(t('创建 GitHub PR', 'Create GitHub PR')),
        ),
        if (_createdPr != null) ...[
          const SizedBox(height: 12),
          _CreatedPrCard(
            pr: _createdPr!,
            onOpen: () => unawaited(_openPrUrl(_createdPr!.url)),
            onCopy: () => unawaited(copyText(context, _createdPr!.url)),
          ),
        ],
      ],
    );
  }
}

class _CreatedPrCard extends StatelessWidget {
  const _CreatedPrCard({required this.pr, required this.onOpen, required this.onCopy});

  final WorkGitHubPrResult pr;
  final VoidCallback onOpen;
  final VoidCallback onCopy;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);

    return Container(
      key: const ValueKey('git-workflow-pr-card'),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: mew.success.withValues(alpha: 0.10),
        borderRadius: MewRadius.rMd,
        border: Border.all(color: mew.success.withValues(alpha: 0.35), width: 0.9),
      ),
      child: Row(
        children: [
          Icon(Icons.check_circle_rounded, size: 22, color: mew.success),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  'PR #${pr.number} · ${pr.title}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w700),
                ),
                if (pr.url.isNotEmpty)
                  InkWell(
                    onTap: onOpen,
                    child: Text(
                      pr.url,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.labelSmall?.copyWith(
                        color: scheme.primary,
                        decoration: TextDecoration.underline,
                      ),
                    ),
                  ),
              ],
            ),
          ),
          if (pr.url.isNotEmpty)
            IconButton(
              tooltip: t('复制链接', 'Copy URL'),
              onPressed: onCopy,
              icon: const Icon(Icons.copy_rounded, size: 18),
            ),
          if (pr.url.isNotEmpty)
            IconButton(
              tooltip: t('在浏览器打开', 'Open in browser'),
              onPressed: onOpen,
              icon: Icon(Icons.open_in_new_rounded, size: 18, color: scheme.primary),
            ),
        ],
      ),
    );
  }
}
