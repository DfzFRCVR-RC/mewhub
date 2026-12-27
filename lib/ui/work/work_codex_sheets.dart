import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../core/i18n.dart';
import '../../core/util.dart';
import '../../work/work.dart';
import '../theme.dart';
import '../widgets/common.dart';
import '../widgets/mew_dropdown.dart';

enum _WorkReviewMode { uncommitted, baseBranch, commit, custom }

/// Bottom sheet allowing the user to launch a structured Codex code review
/// against uncommitted changes, a base branch, a specific commit SHA, or custom
/// review instructions.
Future<void> showWorkReviewSheet(
  BuildContext context, {
  required WorkSessionController controller,
  List<String> branches = const [],
  String currentBranch = '',
}) => showModalBottomSheet<void>(
  context: context,
  isScrollControlled: true,
  useSafeArea: true,
  showDragHandle: true,
  builder: (_) => _WorkReviewSheet(controller: controller, branches: branches, currentBranch: currentBranch),
);

class _WorkReviewSheet extends StatefulWidget {
  const _WorkReviewSheet({required this.controller, required this.branches, required this.currentBranch});

  final WorkSessionController controller;
  final List<String> branches;
  final String currentBranch;

  @override
  State<_WorkReviewSheet> createState() => _WorkReviewSheetState();
}

class _WorkReviewSheetState extends State<_WorkReviewSheet> {
  _WorkReviewMode _mode = _WorkReviewMode.uncommitted;
  late String _selectedBranch;
  final _branchCtrl = TextEditingController();
  final _commitCtrl = TextEditingController();
  final _instructionsCtrl = TextEditingController();
  bool _submitting = false;

  late final List<String> _branchNames = _normalizeBranches(widget.branches);

  static List<String> _normalizeBranches(List<String> raw) {
    final seen = <String>{};
    final out = <String>[];
    for (final b in raw) {
      final clean = b.trim();
      if (clean.isNotEmpty && seen.add(clean)) {
        out.add(clean);
      }
    }
    return out;
  }

  @override
  void initState() {
    super.initState();
    final preferred = _branchNames.where((b) => b != widget.currentBranch).toList();
    if (preferred.contains('main')) {
      _selectedBranch = 'main';
    } else if (preferred.contains('master')) {
      _selectedBranch = 'master';
    } else if (preferred.isNotEmpty) {
      _selectedBranch = preferred.first;
    } else if (_branchNames.isNotEmpty) {
      _selectedBranch = _branchNames.first;
    } else {
      _selectedBranch = '';
    }
    _branchCtrl.text = _selectedBranch;
  }

  @override
  void dispose() {
    _branchCtrl.dispose();
    _commitCtrl.dispose();
    _instructionsCtrl.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    if (_submitting) return;
    FocusManager.instance.primaryFocus?.unfocus();

    var instructions = '';
    var baseBranch = '';
    var commitSha = '';

    switch (_mode) {
      case _WorkReviewMode.uncommitted:
        break;
      case _WorkReviewMode.baseBranch:
        baseBranch = _branchNames.isNotEmpty ? _selectedBranch.trim() : _branchCtrl.text.trim();
        if (baseBranch.isEmpty) {
          toast(context, t('请选择或输入基准分支', 'Select or enter a base branch'), error: true);
          return;
        }
      case _WorkReviewMode.commit:
        commitSha = _commitCtrl.text.trim();
        if (commitSha.isEmpty) {
          toast(context, t('请输入 Commit SHA', 'Enter a commit SHA'), error: true);
          return;
        }
      case _WorkReviewMode.custom:
        instructions = _instructionsCtrl.text.trim();
        if (instructions.isEmpty) {
          toast(context, t('请输入自定义审查要求', 'Enter custom review instructions'), error: true);
          return;
        }
    }

    setState(() => _submitting = true);
    try {
      await widget.controller.startCodeReview(instructions: instructions, baseBranch: baseBranch, commitSha: commitSha);
      if (!mounted) return;
      toast(context, t('已启动代码审查', 'Code review started'));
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
    final bottomInset = MediaQuery.viewInsetsOf(context).bottom;

    final modes = <({_WorkReviewMode mode, String label, String desc, IconData icon})>[
      (
        mode: _WorkReviewMode.uncommitted,
        label: t('未提交的改动', 'Uncommitted changes'),
        desc: t('审查工作区暂存与未暂存差异', 'Review staged and unstaged workspace diffs'),
        icon: Icons.difference_outlined,
      ),
      (
        mode: _WorkReviewMode.baseBranch,
        label: t('对比基准分支', 'Compare base branch'),
        desc: t('对比当前分支与目标分支的变更', 'Compare current branch against a base branch'),
        icon: Icons.call_split_rounded,
      ),
      (
        mode: _WorkReviewMode.commit,
        label: t('指定 Commit SHA', 'Specific Commit SHA'),
        desc: t('针对单个提交运行结构化审查', 'Run structured review on a single commit'),
        icon: Icons.commit_rounded,
      ),
      (
        mode: _WorkReviewMode.custom,
        label: t('自定义审查要求', 'Custom instructions'),
        desc: t('指定重点关注的模块、风险或规范', 'Specify focus areas, risks, or conventions'),
        icon: Icons.rate_review_outlined,
      ),
    ];

    return Padding(
      key: const ValueKey('work-review-sheet'),
      padding: EdgeInsets.fromLTRB(16, 0, 16, 16 + bottomInset),
      child: SingleChildScrollView(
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
                  child: Icon(Icons.rate_review_outlined, size: 19, color: scheme.primary),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        t('代码审查', 'Code Review'),
                        style: theme.textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w800),
                      ),
                      Text(
                        t('选择审查范围并交由 Codex 结构化检查', 'Choose review target for structured Codex inspection'),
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
            for (final item in modes) ...[
              _ReviewModeOptionCard(
                icon: item.icon,
                title: item.label,
                subtitle: item.desc,
                selected: _mode == item.mode,
                onTap: _submitting ? null : () => setState(() => _mode = item.mode),
              ),
              const SizedBox(height: 8),
            ],
            if (_mode == _WorkReviewMode.baseBranch) ...[
              const SizedBox(height: 4),
              if (_branchNames.isNotEmpty)
                Row(
                  children: [
                    Text(
                      t('基准分支', 'Base branch'),
                      style: theme.textTheme.labelMedium?.copyWith(
                        fontWeight: FontWeight.w700,
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Align(
                        alignment: Alignment.centerLeft,
                        child: MewDropdownButton<String>(
                          key: const ValueKey('work-review-branch-dropdown'),
                          value: _selectedBranch,
                          leadingIcon: Icons.account_tree_outlined,
                          title: t('选择基准分支', 'Select base branch'),
                          options: [
                            for (final b in _branchNames)
                              MewDropdownOption<String>(
                                value: b,
                                label: b,
                                subtitle: b == widget.currentBranch ? t('当前分支', 'Current branch') : null,
                                icon: Icons.call_split_rounded,
                              ),
                          ],
                          enabled: !_submitting,
                          onChanged: (v) => setState(() => _selectedBranch = v),
                        ),
                      ),
                    ),
                  ],
                )
              else
                TextField(
                  key: const ValueKey('work-review-branch-input'),
                  controller: _branchCtrl,
                  autofocus: false,
                  enabled: !_submitting,
                  decoration: InputDecoration(
                    isDense: true,
                    labelText: t('基准分支名', 'Base branch name'),
                    hintText: 'main',
                    prefixIcon: const Icon(Icons.account_tree_outlined, size: 19),
                    border: OutlineInputBorder(borderRadius: MewRadius.rSm),
                  ),
                ),
              const SizedBox(height: 8),
            ],
            if (_mode == _WorkReviewMode.commit) ...[
              const SizedBox(height: 4),
              TextField(
                key: const ValueKey('work-review-commit-input'),
                controller: _commitCtrl,
                autofocus: false,
                enabled: !_submitting,
                style: const TextStyle(fontFamily: 'monospace', fontSize: 13),
                decoration: InputDecoration(
                  isDense: true,
                  labelText: 'Commit SHA',
                  hintText: t('例如 a1b2c3d4', 'e.g. a1b2c3d4'),
                  prefixIcon: const Icon(Icons.commit_rounded, size: 19),
                  border: OutlineInputBorder(borderRadius: MewRadius.rSm),
                ),
              ),
              const SizedBox(height: 8),
            ],
            if (_mode == _WorkReviewMode.custom) ...[
              const SizedBox(height: 4),
              TextField(
                key: const ValueKey('work-review-custom-input'),
                controller: _instructionsCtrl,
                autofocus: false,
                enabled: !_submitting,
                minLines: 2,
                maxLines: 5,
                decoration: InputDecoration(
                  labelText: t('自定义审查要求', 'Custom review instructions'),
                  hintText: t(
                    '例如：重点检查并发竞态、错误处理与鉴权边界…',
                    'e.g. Focus on race conditions, error handling, and auth checks…',
                  ),
                  border: OutlineInputBorder(borderRadius: MewRadius.rSm),
                ),
              ),
              const SizedBox(height: 8),
            ],
            const SizedBox(height: 6),
            FilledButton.icon(
              key: const ValueKey('work-review-submit'),
              onPressed: _submitting ? null : () => unawaited(_submit()),
              icon: _submitting
                  ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2))
                  : const Icon(Icons.play_arrow_rounded, size: 19),
              label: Text(t('开始审查', 'Start review')),
            ),
          ],
        ),
      ),
    );
  }
}

class _ReviewModeOptionCard extends StatelessWidget {
  const _ReviewModeOptionCard({
    required this.icon,
    required this.title,
    required this.subtitle,
    required this.selected,
    required this.onTap,
  });

  final IconData icon;
  final String title;
  final String subtitle;
  final bool selected;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);
    return Material(
      color: selected ? mew.accentSoft : mew.cardSurface,
      shape: RoundedRectangleBorder(
        borderRadius: MewRadius.rMd,
        side: BorderSide(
          color: selected ? scheme.primary.withValues(alpha: 0.65) : mew.cardBorder,
          width: selected ? 1.15 : 0.85,
        ),
      ),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
          child: Row(
            children: [
              Icon(icon, size: 19, color: selected ? scheme.primary : scheme.onSurfaceVariant),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      title,
                      style: theme.textTheme.bodyMedium?.copyWith(
                        fontWeight: FontWeight.w700,
                        color: selected ? scheme.primary : scheme.onSurface,
                      ),
                    ),
                    Text(subtitle, style: theme.textTheme.labelSmall?.copyWith(color: scheme.onSurfaceVariant)),
                  ],
                ),
              ),
              Icon(
                selected ? Icons.radio_button_checked_rounded : Icons.radio_button_off_rounded,
                size: 19,
                color: selected ? scheme.primary : scheme.onSurfaceVariant.withValues(alpha: 0.55),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Live MCP status sheet showing active servers, exposed tools, errors, reload,
/// and shortcut to `/settings/mcp`.
Future<void> showWorkMcpStatusSheet(
  BuildContext context, {
  required WorkSessionController controller,
  VoidCallback? onManageConfig,
}) => showModalBottomSheet<void>(
  context: context,
  isScrollControlled: true,
  useSafeArea: true,
  showDragHandle: true,
  builder: (_) => _WorkMcpStatusSheet(controller: controller, onManageConfig: onManageConfig),
);

class _WorkMcpStatusSheet extends StatefulWidget {
  const _WorkMcpStatusSheet({required this.controller, this.onManageConfig});

  final WorkSessionController controller;
  final VoidCallback? onManageConfig;

  @override
  State<_WorkMcpStatusSheet> createState() => _WorkMcpStatusSheetState();
}

class _WorkMcpStatusSheetState extends State<_WorkMcpStatusSheet> {
  List<WorkMcpServerStatus> _servers = const [];
  final Set<String> _expandedIds = <String>{};
  bool _loading = true;
  bool _reloading = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    unawaited(_fetch());
  }

  Future<void> _fetch() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final list = await widget.controller.fetchMcpStatus();
      if (!mounted) return;
      setState(() {
        _servers = list;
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

  Future<void> _reload() async {
    if (_reloading) return;
    setState(() {
      _reloading = true;
      _error = null;
    });
    try {
      final list = await widget.controller.reloadMcpServers();
      if (!mounted) return;
      setState(() {
        _servers = list;
        _reloading = false;
      });
      toast(context, t('已重载 MCP 服务状态', 'MCP servers reloaded'));
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _reloading = false;
        _error = '$e';
      });
      toast(context, '$e', error: true);
    }
  }

  (String label, Color color) _statusBadge(BuildContext context, WorkMcpServerStatus s) {
    final scheme = Theme.of(context).colorScheme;
    final mew = MewThemeColors.of(context);
    final raw = s.status.trim().toLowerCase();
    if (s.toolsError.trim().isNotEmpty || raw.contains('error') || raw.contains('fail')) {
      return (t('错误', 'Error'), scheme.error);
    }
    if (raw.contains('connect') ||
        raw.contains('ready') ||
        raw.contains('ok') ||
        raw.contains('running') ||
        raw.contains('active') ||
        s.tools.isNotEmpty) {
      return (t('已连接', 'Connected'), mew.success);
    }
    return (t('已配置', 'Configured'), scheme.onSurfaceVariant);
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);
    final maxHeight = MediaQuery.sizeOf(context).height * 0.78;

    return ConstrainedBox(
      key: const ValueKey('work-mcp-status-sheet'),
      constraints: BoxConstraints(maxHeight: maxHeight),
      child: Padding(
        padding: EdgeInsets.fromLTRB(16, 0, 16, 16 + MediaQuery.paddingOf(context).bottom),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Icon(Icons.extension_outlined, size: 20, color: scheme.primary),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    t('实时 MCP 服务', 'Live MCP Servers'),
                    style: theme.textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w800),
                  ),
                ),
                IconButton(
                  tooltip: t('刷新', 'Refresh'),
                  onPressed: _loading || _reloading ? null : () => unawaited(_fetch()),
                  icon: const Icon(Icons.refresh_rounded, size: 20),
                ),
                IconButton(
                  tooltip: t('关闭', 'Close'),
                  onPressed: () => Navigator.of(context).pop(),
                  icon: const Icon(Icons.close_rounded, size: 20),
                ),
              ],
            ),
            const SizedBox(height: 8),
            if (_error != null) ...[
              Container(
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: scheme.error.withValues(alpha: 0.08),
                  borderRadius: MewRadius.rSm,
                  border: Border.all(color: scheme.error.withValues(alpha: 0.35)),
                ),
                child: Row(
                  children: [
                    Icon(Icons.error_outline_rounded, size: 17, color: scheme.error),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(_error!, style: theme.textTheme.bodySmall?.copyWith(color: scheme.error)),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 8),
            ],
            Flexible(
              child: _loading
                  ? const Padding(
                      padding: EdgeInsets.symmetric(vertical: 36),
                      child: Center(child: CircularProgressIndicator()),
                    )
                  : _servers.isEmpty
                  ? Padding(
                      padding: const EdgeInsets.symmetric(vertical: 32),
                      child: Center(
                        child: Text(
                          t('当前会话暂未发现 MCP 服务', 'No MCP servers reported for this session'),
                          style: theme.textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
                        ),
                      ),
                    )
                  : ListView.separated(
                      shrinkWrap: true,
                      itemCount: _servers.length,
                      separatorBuilder: (_, _) => const SizedBox(height: 8),
                      itemBuilder: (ctx, idx) {
                        final s = _servers[idx];
                        final key = s.id.isNotEmpty ? s.id : s.name;
                        final expanded = _expandedIds.contains(key);
                        final (statusLabel, statusColor) = _statusBadge(ctx, s);
                        return Material(
                          color: mew.cardSurface,
                          shape: RoundedRectangleBorder(
                            borderRadius: MewRadius.rMd,
                            side: BorderSide(color: mew.cardBorder, width: 0.85),
                          ),
                          clipBehavior: Clip.antiAlias,
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              InkWell(
                                onTap: s.tools.isEmpty
                                    ? null
                                    : () => setState(() {
                                        if (!_expandedIds.add(key)) _expandedIds.remove(key);
                                      }),
                                child: Padding(
                                  padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
                                  child: Row(
                                    children: [
                                      Expanded(
                                        child: Column(
                                          crossAxisAlignment: CrossAxisAlignment.start,
                                          children: [
                                            Row(
                                              children: [
                                                Flexible(
                                                  child: Text(
                                                    s.name,
                                                    maxLines: 1,
                                                    overflow: TextOverflow.ellipsis,
                                                    style: theme.textTheme.bodyMedium?.copyWith(
                                                      fontWeight: FontWeight.w700,
                                                    ),
                                                  ),
                                                ),
                                                const SizedBox(width: 8),
                                                MewPillBadge(label: statusLabel, color: statusColor, compact: true),
                                              ],
                                            ),
                                            if (s.url.trim().isNotEmpty) ...[
                                              const SizedBox(height: 3),
                                              Text(
                                                s.url.trim(),
                                                maxLines: 1,
                                                overflow: TextOverflow.ellipsis,
                                                style: theme.textTheme.labelSmall?.copyWith(
                                                  fontFamily: 'monospace',
                                                  color: scheme.onSurfaceVariant,
                                                ),
                                              ),
                                            ],
                                          ],
                                        ),
                                      ),
                                      if (s.tools.isNotEmpty) ...[
                                        const SizedBox(width: 8),
                                        MewPillBadge(
                                          label: t('${s.tools.length} 个工具', '${s.tools.length} tools'),
                                          color: scheme.primary,
                                          compact: true,
                                        ),
                                        const SizedBox(width: 2),
                                        Icon(
                                          expanded ? Icons.expand_less_rounded : Icons.expand_more_rounded,
                                          size: 18,
                                          color: scheme.onSurfaceVariant,
                                        ),
                                      ],
                                    ],
                                  ),
                                ),
                              ),
                              if (s.toolsError.trim().isNotEmpty)
                                Container(
                                  margin: const EdgeInsets.fromLTRB(12, 0, 12, 10),
                                  padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
                                  decoration: BoxDecoration(
                                    color: scheme.error.withValues(alpha: 0.08),
                                    borderRadius: MewRadius.rSm,
                                    border: Border.all(color: scheme.error.withValues(alpha: 0.3)),
                                  ),
                                  child: Text(
                                    s.toolsError.trim(),
                                    style: theme.textTheme.labelSmall?.copyWith(color: scheme.error),
                                  ),
                                ),
                              if (expanded && s.tools.isNotEmpty)
                                Padding(
                                  padding: const EdgeInsets.fromLTRB(12, 0, 12, 12),
                                  child: Wrap(
                                    spacing: 6,
                                    runSpacing: 6,
                                    children: [
                                      for (final tool in s.tools)
                                        MewPillBadge(
                                          label: tool,
                                          icon: Icons.build_outlined,
                                          color: scheme.onSurfaceVariant,
                                          compact: true,
                                        ),
                                    ],
                                  ),
                                ),
                            ],
                          ),
                        );
                      },
                    ),
            ),
            const SizedBox(height: 12),
            Row(
              children: [
                Expanded(
                  child: OutlinedButton.icon(
                    key: const ValueKey('work-mcp-reload-btn'),
                    onPressed: _reloading ? null : () => unawaited(_reload()),
                    icon: _reloading
                        ? const SizedBox(width: 15, height: 15, child: CircularProgressIndicator(strokeWidth: 2))
                        : const Icon(Icons.sync_rounded, size: 17),
                    label: Text(t('重载 MCP', 'Reload MCP')),
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: FilledButton.tonalIcon(
                    onPressed: () {
                      final nav = Navigator.of(context);
                      nav.pop();
                      if (widget.onManageConfig != null) {
                        widget.onManageConfig!();
                      } else {
                        unawaited(nav.pushNamed('/settings/mcp'));
                      }
                    },
                    icon: const Icon(Icons.settings_outlined, size: 17),
                    label: Text(t('管理 MCP 配置', 'Manage MCP')),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

/// Live Codex background terminal manager allowing inspection, single termination,
/// and bulk cleanup.
Future<void> showWorkBackgroundTerminalsSheet(BuildContext context, {required WorkSessionController controller}) =>
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      showDragHandle: true,
      builder: (_) => _WorkBackgroundTerminalsSheet(controller: controller),
    );

class _WorkBackgroundTerminalsSheet extends StatefulWidget {
  const _WorkBackgroundTerminalsSheet({required this.controller});

  final WorkSessionController controller;

  @override
  State<_WorkBackgroundTerminalsSheet> createState() => _WorkBackgroundTerminalsSheetState();
}

class _WorkBackgroundTerminalsSheetState extends State<_WorkBackgroundTerminalsSheet> {
  List<WorkBackgroundTerminal> _terminals = const [];
  final Set<String> _killingIds = <String>{};
  bool _loading = true;
  bool _cleaning = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    unawaited(_fetch());
  }

  Future<void> _fetch() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final list = await widget.controller.listBackgroundTerminals();
      if (!mounted) return;
      setState(() {
        _terminals = list;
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

  Future<void> _terminate(WorkBackgroundTerminal term) async {
    if (_killingIds.contains(term.processId)) return;
    setState(() => _killingIds.add(term.processId));
    try {
      await widget.controller.terminateBackgroundTerminal(term.processId);
      unawaited(HapticFeedback.lightImpact());
      if (!mounted) return;
      toast(context, t('已终止后台终端', 'Background terminal terminated'));
      await _fetch();
    } catch (e) {
      if (mounted) toast(context, '$e', error: true);
    } finally {
      if (mounted) setState(() => _killingIds.remove(term.processId));
    }
  }

  Future<void> _cleanAll() async {
    if (_cleaning) return;
    setState(() => _cleaning = true);
    try {
      await widget.controller.cleanBackgroundTerminals();
      unawaited(HapticFeedback.lightImpact());
      if (!mounted) return;
      toast(context, t('已清理后台终端', 'Background terminals cleaned'));
      await _fetch();
    } catch (e) {
      if (mounted) toast(context, '$e', error: true);
    } finally {
      if (mounted) setState(() => _cleaning = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);
    final maxHeight = MediaQuery.sizeOf(context).height * 0.78;

    return ConstrainedBox(
      key: const ValueKey('work-bg-terminals-sheet'),
      constraints: BoxConstraints(maxHeight: maxHeight),
      child: Padding(
        padding: EdgeInsets.fromLTRB(16, 0, 16, 16 + MediaQuery.paddingOf(context).bottom),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Icon(Icons.developer_board_rounded, size: 20, color: scheme.primary),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    t('后台终端 (/ps)', 'Background Terminals (/ps)'),
                    style: theme.textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w800),
                  ),
                ),
                IconButton(
                  tooltip: t('刷新', 'Refresh'),
                  onPressed: _loading || _cleaning ? null : () => unawaited(_fetch()),
                  icon: const Icon(Icons.refresh_rounded, size: 20),
                ),
                IconButton(
                  tooltip: t('关闭', 'Close'),
                  onPressed: () => Navigator.of(context).pop(),
                  icon: const Icon(Icons.close_rounded, size: 20),
                ),
              ],
            ),
            const SizedBox(height: 8),
            if (_error != null) ...[
              Container(
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: scheme.error.withValues(alpha: 0.08),
                  borderRadius: MewRadius.rSm,
                  border: Border.all(color: scheme.error.withValues(alpha: 0.35)),
                ),
                child: Text(_error!, style: theme.textTheme.bodySmall?.copyWith(color: scheme.error)),
              ),
              const SizedBox(height: 8),
            ],
            Flexible(
              child: _loading
                  ? const Padding(
                      padding: EdgeInsets.symmetric(vertical: 36),
                      child: Center(child: CircularProgressIndicator()),
                    )
                  : _terminals.isEmpty
                  ? Padding(
                      padding: const EdgeInsets.symmetric(vertical: 32),
                      child: Center(
                        child: Text(
                          t('当前没有运行中的后台终端进程', 'No active background terminals'),
                          style: theme.textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
                        ),
                      ),
                    )
                  : ListView.separated(
                      shrinkWrap: true,
                      itemCount: _terminals.length,
                      separatorBuilder: (_, _) => const SizedBox(height: 8),
                      itemBuilder: (ctx, idx) {
                        final term = _terminals[idx];
                        final killing = _killingIds.contains(term.processId);
                        final memText = term.rssKb > 0 ? formatBytes(term.rssKb * 1024) : '';
                        return Material(
                          color: mew.cardSurface,
                          shape: RoundedRectangleBorder(
                            borderRadius: MewRadius.rMd,
                            side: BorderSide(color: mew.cardBorder, width: 0.85),
                          ),
                          clipBehavior: Clip.antiAlias,
                          child: Padding(
                            padding: const EdgeInsets.fromLTRB(12, 10, 10, 10),
                            child: Row(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Expanded(
                                  child: Column(
                                    crossAxisAlignment: CrossAxisAlignment.start,
                                    children: [
                                      Text(
                                        term.command.trim().isNotEmpty ? term.command.trim() : term.processId,
                                        maxLines: 2,
                                        overflow: TextOverflow.ellipsis,
                                        style: const TextStyle(
                                          fontFamily: 'monospace',
                                          fontFamilyFallback: ['Menlo', 'Courier'],
                                          fontSize: 12.5,
                                          fontWeight: FontWeight.w600,
                                        ),
                                      ),
                                      const SizedBox(height: 5),
                                      Wrap(
                                        spacing: 6,
                                        runSpacing: 4,
                                        children: [
                                          if (term.osPid > 0)
                                            MewPillBadge(
                                              label: 'PID ${term.osPid}',
                                              color: scheme.primary,
                                              compact: true,
                                            ),
                                          if (term.cpuPercent > 0)
                                            MewPillBadge(
                                              label: 'CPU ${term.cpuPercent.toStringAsFixed(1)}%',
                                              color: mew.warning,
                                              compact: true,
                                            ),
                                          if (memText.isNotEmpty)
                                            MewPillBadge(
                                              label: 'RAM $memText',
                                              color: scheme.onSurfaceVariant,
                                              compact: true,
                                            ),
                                        ],
                                      ),
                                      if (term.cwd.trim().isNotEmpty) ...[
                                        const SizedBox(height: 4),
                                        Text(
                                          term.cwd.trim(),
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: theme.textTheme.labelSmall?.copyWith(
                                            color: scheme.onSurfaceVariant,
                                            fontFamily: 'monospace',
                                          ),
                                        ),
                                      ],
                                    ],
                                  ),
                                ),
                                const SizedBox(width: 8),
                                OutlinedButton(
                                  style: OutlinedButton.styleFrom(
                                    foregroundColor: scheme.error,
                                    side: BorderSide(color: scheme.error.withValues(alpha: 0.45)),
                                    visualDensity: VisualDensity.compact,
                                    shape: const StadiumBorder(),
                                    padding: const EdgeInsets.symmetric(horizontal: 10),
                                  ),
                                  onPressed: killing || _cleaning ? null : () => unawaited(_terminate(term)),
                                  child: killing
                                      ? const SizedBox(
                                          width: 13,
                                          height: 13,
                                          child: CircularProgressIndicator(strokeWidth: 1.8),
                                        )
                                      : Text(t('终止', 'Kill')),
                                ),
                              ],
                            ),
                          ),
                        );
                      },
                    ),
            ),
            const SizedBox(height: 12),
            FilledButton.tonalIcon(
              key: const ValueKey('work-bg-terminals-clean'),
              onPressed: _cleaning ? null : () => unawaited(_cleanAll()),
              icon: _cleaning
                  ? const SizedBox(width: 15, height: 15, child: CircularProgressIndicator(strokeWidth: 2))
                  : const Icon(Icons.cleaning_services_outlined, size: 17),
              label: Text(t('全部清理', 'Clean all')),
            ),
          ],
        ),
      ),
    );
  }
}
