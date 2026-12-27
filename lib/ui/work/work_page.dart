import 'dart:async';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:share_plus/share_plus.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../core/i18n.dart';
import '../../core/release_update.dart';
import '../../state/settings_store.dart';
import '../../work/work.dart';
import '../chat/chat_drawer.dart';
import '../chat/map_swipe.dart';
import '../chat/model_picker.dart';
import '../theme.dart';
import '../widgets/common.dart';
import '../widgets/desktop_layout.dart';
import '../widgets/mew_dropdown.dart';
import '../widgets/motion.dart';
import 'agents_inspector_sheet.dart';
import 'approval_dock.dart';
import 'diff_reviewer_sheet.dart';
import 'file_tree_pane.dart';
import 'mission_plan_pill.dart';
import 'skills_manager_sheet.dart';
import 'work_composer.dart';
import 'work_header.dart';
import 'work_node_detail_page.dart';
import 'work_node_metrics_card.dart';
import 'work_node_switcher_popover.dart';
import 'work_onboarding_card.dart';
import 'work_project_sheets.dart';
import 'work_tool_cards.dart';

/// Main Antigravity ("哈基米") agentic workspace stage for MewHub v2.2.0.
///
/// Adapts across three responsive form factors:
/// - Phone portrait (`<600dp`): single-column timeline + telemetry bar + sticky
///   [MissionPlanPill] + floating [ApprovalDock]/[WorkComposer], with [MapSwipe]
///   left-swipe revealing the full-screen Work Inspector (Diff / Files / Terminal).
/// - Landscape / foldable (`600–899dp`): 55/45 split Timeline + Inspector.
/// - Tablet / desktop (`>=900dp`): collapsible dual-mode [ChatDrawer] + centered
///   Timeline + collapsible right-side Inspector (`>=1080dp`).
class WorkPage extends StatefulWidget {
  const WorkPage({super.key});

  @override
  State<WorkPage> createState() => _WorkPageState();
}

class _WorkPageState extends State<WorkPage> {
  final _scaffoldKey = GlobalKey<ScaffoldState>();
  final _composerKey = GlobalKey<WorkComposerState>();
  final _timelineScroll = ScrollController();
  final _terminalInputCtrl = TextEditingController();
  bool _inspectorOpen = false;
  bool _sidebarOpen = true;
  bool _desktopInspectorVisible = true;
  int _inspectorTab = 0; // 0: Diff, 1: Files, 2: Terminal
  String? _selectedDiffPath;
  WorkSessionController? _boundController;

  @override
  void dispose() {
    _boundController?.removeListener(_onControllerChanged);
    _timelineScroll.dispose();
    _terminalInputCtrl.dispose();
    super.dispose();
  }

  void _dismissFocus() {
    _composerKey.currentState?.unfocus();
    FocusManager.instance.primaryFocus?.unfocus();
  }

  void _bindController(WorkSessionController? controller) {
    if (identical(_boundController, controller)) return;
    _boundController?.removeListener(_onControllerChanged);
    _boundController = controller;
    _boundController?.addListener(_onControllerChanged);
  }

  void _onControllerChanged() {
    if (!mounted) return;
    if (_timelineScroll.hasClients && _timelineScroll.position.extentAfter < 120) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || !_timelineScroll.hasClients) return;
        unawaited(
          _timelineScroll.animateTo(
            _timelineScroll.position.maxScrollExtent,
            duration: const Duration(milliseconds: 180),
            curve: Curves.easeOutCubic,
          ),
        );
      });
    }
  }

  void _consumeHandoffIfAny(WorkAppState work) {
    if (work.pendingHandoffContext == null) return;
    final handoff = work.consumePendingHandoff();
    if (handoff == null) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _composerKey.currentState?.setText(handoff.contextText);
    });
  }

  bool _isNoProjectPath(String path) {
    final trimmed = path.trim();
    return trimmed.isEmpty || trimmed == '_none';
  }

  String _formatWorkspaceLabel(String workspacePath, String workspaceName) {
    if (_isNoProjectPath(workspacePath)) return t('无项目', 'No Project');
    if (workspaceName.trim().isNotEmpty) return workspaceName.trim();
    return workspacePath.split('/').where((s) => s.isNotEmpty).lastOrNull ?? workspacePath;
  }

  Future<WorkSessionController?> _ensureActiveController(WorkAppState work) async {
    final existing = work.activeSessionController;
    if (existing != null) return existing;
    if (work.activeSessionId != null) {
      try {
        return await work.openSession(work.activeSessionId!);
      } catch (_) {}
    }
    if (work.activeNode == null) return null;
    return work.createSession(nodeId: work.activeNode!.id);
  }

  Future<void> _sendPrompt(WorkAppState work, String prompt) async {
    final trimmed = prompt.trim();
    if (trimmed.isEmpty) return;

    final invocation = parseWorkSlashInput(trimmed);
    if (invocation.kind == WorkSlashInvocationKind.nativeCommand && invocation.command != null) {
      await _handleNativeSlashCommand(work, invocation);
      return;
    }
    if (invocation.kind == WorkSlashInvocationKind.visualCompat && invocation.visualTarget != null) {
      await _handleVisualCompatSlash(work, invocation);
      return;
    }

    final controller = await _ensureActiveController(work);
    if (controller == null) {
      if (mounted) toast(context, t('请先连接一个远端工作节点', 'Please connect a remote work node first'), error: true);
      return;
    }
    await controller.sendTurn(prompt);
  }

  Future<void> _handleNativeSlashCommand(WorkAppState work, WorkSlashInvocation invocation) async {
    final node = work.activeNode;
    final controller = work.activeSessionController;
    final cmd = invocation.command!;

    switch (cmd.id) {
      case WorkSlashCommandId.compact:
        final target = await _ensureActiveController(work);
        if (target == null) {
          if (mounted) toast(context, t('请先连接一个远端工作节点', 'Please connect a remote work node first'), error: true);
          return;
        }
        if (mounted) toast(context, t('正在压缩上下文…', 'Compacting context…'));
        try {
          await target.compactContext();
          if (mounted) toast(context, t('上下文已压缩', 'Context compacted'));
        } catch (e) {
          if (mounted) toast(context, '$e', error: true);
        }
      case WorkSlashCommandId.review:
        final target = await _ensureActiveController(work);
        if (target == null) {
          if (mounted) toast(context, t('请先连接一个远端工作节点', 'Please connect a remote work node first'), error: true);
          return;
        }
        try {
          await target.startCodeReview(instructions: invocation.args);
          if (mounted) toast(context, t('已启动代码审查', 'Code review started'));
        } catch (e) {
          if (mounted) toast(context, '$e', error: true);
        }
      case WorkSlashCommandId.plan:
        if (invocation.args.isNotEmpty) {
          final target = await _ensureActiveController(work);
          if (target == null) {
            if (mounted) toast(context, t('请先连接一个远端工作节点', 'Please connect a remote work node first'), error: true);
            return;
          }
          await target.sendTurn(
            'Draft a clear step-by-step implementation plan before making any code edits:\n\n${invocation.args}',
          );
        } else {
          if (controller != null) {
            await controller.updateApprovalPolicy(WorkApprovalPolicy.plan);
          } else if (node != null) {
            await work.saveNode(node.copyWith(defaultApprovalPolicy: WorkApprovalPolicy.plan));
          }
          if (mounted) toast(context, t('已切换为规划 (Plan) 模式', 'Switched to Plan mode'));
        }
      case WorkSlashCommandId.init:
        final target = await _ensureActiveController(work);
        if (target == null) {
          if (mounted) toast(context, t('请先连接一个远端工作节点', 'Please connect a remote work node first'), error: true);
          return;
        }
        await target.sendTurn(
          'Inspect this repository and initialize or update a concise AGENTS.md guide covering project structure, build/test commands, coding conventions, and safety boundaries.',
        );
      case WorkSlashCommandId.status:
      case WorkSlashCommandId.metrics:
        if (node == null) {
          if (mounted) toast(context, t('请先连接一个远端工作节点', 'Please connect a remote work node first'), error: true);
          return;
        }
        unawaited(showNodeMetricsSheet(context, work: work, nodeId: node.id));
      case WorkSlashCommandId.newSession:
        if (node == null) {
          if (mounted) toast(context, t('请先连接一个远端工作节点', 'Please connect a remote work node first'), error: true);
          return;
        }
        try {
          await work.createSession(nodeId: node.id);
          if (mounted) toast(context, t('已创建新任务', 'Started new task'));
        } catch (e) {
          if (mounted) toast(context, '$e', error: true);
        }
      case WorkSlashCommandId.fork:
        if (controller == null) {
          if (mounted) toast(context, t('当前没有可分叉的会话', 'No active session to fork'), error: true);
          return;
        }
        try {
          final forked = await work.forkSession(controller.session.id);
          if (invocation.args.isNotEmpty) {
            await forked.rename(invocation.args);
          }
          if (mounted) toast(context, t('已分叉创建新任务', 'Forked task session'));
        } catch (e) {
          if (mounted) toast(context, '$e', error: true);
        }
      case WorkSlashCommandId.checkpoint:
        await _createShadowCheckpoint(work, controller, label: invocation.args);
      case WorkSlashCommandId.rollback:
        await _showCheckpointsSheet(work, controller);
      case WorkSlashCommandId.mcp:
        unawaited(Navigator.of(context).pushNamed('/settings/mcp'));
      case WorkSlashCommandId.storage:
        unawaited(Navigator.of(context).pushNamed('/settings/storage'));
      case WorkSlashCommandId.export:
        await _exportTranscriptMarkdown(work, controller);
      case WorkSlashCommandId.stop:
        await _showKillSwitchSheet(work, controller);
    }
  }

  Future<void> _handleVisualCompatSlash(WorkAppState work, WorkSlashInvocation invocation) async {
    final node = work.activeNode;
    final controller = work.activeSessionController;
    final workspacePath = controller?.session.workspacePath ?? node?.defaultWorkspace ?? '';
    final width = MediaQuery.sizeOf(context).width;
    final hasDockedInspector = width >= kDesktopInspectorBreakpoint ? _desktopInspectorVisible : width >= 600;

    switch (invocation.visualTarget!) {
      case WorkVisualCompatTarget.model:
        await _pickModel(work, controller);
      case WorkVisualCompatTarget.reasoningEffort:
        if (node == null) return;
        final raw = invocation.args.trim().toLowerCase();
        const valid = {
          'none',
          'off',
          'disabled',
          'minimal',
          'min',
          'low',
          'medium',
          'med',
          'middle',
          'moddle',
          'high',
          'xhigh',
          'x_high',
          'max',
          'ultra',
        };
        if (raw.isEmpty || !valid.contains(raw)) {
          if (mounted) {
            toast(
              context,
              t('可选档位：low / medium / high / xhigh / max / ultra', 'Levels: low / medium / high / xhigh / max / ultra'),
            );
          }
          return;
        }
        final effort = WorkReasoningEffort.fromWire(raw);
        await _updateReasoningEffort(work, controller, node, effort);
        if (mounted) toast(context, effort.label);
      case WorkVisualCompatTarget.approvalPolicy:
        if (node == null) return;
        final raw = invocation.args.trim().toLowerCase();
        if (raw.isEmpty) {
          if (mounted) {
            toast(context, t('可选策略：plan / ask / auto / full_bypass', 'Policies: plan / ask / auto / full_bypass'));
          }
          return;
        }
        final policy = WorkApprovalPolicy.fromWire(raw);
        if (policy == WorkApprovalPolicy.fullBypass) {
          final ok = await confirm(
            context,
            t('启用「完全放行」模式？', 'Enable Full Bypass mode?'),
            message: t('L0–L3 全部操作将直接执行，不再弹窗审批。', 'All L0–L3 actions will run without approval prompts.'),
            ok: t('确认完全放行', 'Enable Full Bypass'),
            destructive: true,
          );
          if (!ok || !mounted) return;
        }
        if (controller != null) {
          await controller.updateApprovalPolicy(policy);
        } else {
          await work.saveNode(node.copyWith(defaultApprovalPolicy: policy));
        }
        if (mounted) toast(context, policy.wire);
      case WorkVisualCompatTarget.executionTier:
        if (node == null) return;
        final raw = invocation.args.trim().toLowerCase();
        final turnOff = raw == 'standard' || raw == 'off' || raw == 'false';
        final nextEffort = turnOff ? WorkReasoningEffort.high : WorkReasoningEffort.ultra;
        await _updateReasoningEffort(work, controller, node, nextEffort);
        if (mounted) toast(context, nextEffort.label);
      case WorkVisualCompatTarget.skills:
        await _openSkillsManager(work, workspacePath);
      case WorkVisualCompatTarget.agents:
        unawaited(showAgentsInspectorSheet(context, work: work, controller: controller));
      case WorkVisualCompatTarget.diff:
        await _openDiffReviewer(work, controller, controller?.diffs ?? const [], null, hasDockedInspector);
    }
  }

  Future<void> _createShadowCheckpoint(
    WorkAppState work,
    WorkSessionController? controller, {
    String label = '',
  }) async {
    final node = work.activeNode;
    final transport = node == null ? null : work.transportForNode(node.id);
    if (node == null || transport == null || !transport.isConnected) {
      if (mounted) toast(context, t('节点离线，无法创建检查点', 'Node offline; cannot create checkpoint'), error: true);
      return;
    }
    final workspaceId = controller?.session.workspacePath ?? node.defaultWorkspace;
    if (_isNoProjectPath(workspaceId)) {
      if (mounted) {
        toast(context, t('无项目临时模式不支持影子 Git 检查点', 'No-project scratch mode does not support Git checkpoints'));
      }
      return;
    }
    try {
      final cp = await transport.createCheckpoint(workspaceId, label: label);
      final tag = cp.checkpointId.isNotEmpty ? cp.checkpointId : cp.gitRef;
      if (mounted) {
        toast(
          context,
          tag.isNotEmpty
              ? t('已创建检查点 $tag', 'Checkpoint created: $tag')
              : t('已创建影子 Git 检查点', 'Shadow Git checkpoint created'),
        );
      }
    } catch (e) {
      if (mounted) toast(context, '$e', error: true);
    }
  }

  Future<void> _steerTurn(WorkAppState work, String instruction) async {
    final controller = work.activeSessionController;
    if (controller == null) return;
    await controller.steerTurn(instruction);
  }

  Future<void> _sendReviewFeedback(WorkAppState work, String feedback) async {
    final controller = await _ensureActiveController(work);
    if (controller == null) return;
    if (controller.isRunning) {
      await controller.steerTurn(feedback);
    } else {
      await controller.sendTurn(feedback);
    }
    if (mounted && _inspectorOpen) {
      setState(() => _inspectorOpen = false);
    }
  }

  Future<void> _openDiffReviewer(
    WorkAppState work,
    WorkSessionController? controller,
    List<WorkDiffFile> files,
    String? initialPath,
    bool hasPermanentInspector,
  ) async {
    _dismissFocus();
    if (hasPermanentInspector) {
      setState(() {
        _inspectorTab = 0;
        _selectedDiffPath = initialPath;
      });
      return;
    }
    final node = work.activeNode;
    final transport = node == null ? null : work.transportForNode(node.id);
    final workspaceId = controller?.session.workspacePath ?? node?.defaultWorkspace ?? '';
    final isNoProject = _isNoProjectPath(workspaceId);
    final effectiveWid = isNoProject ? '.' : workspaceId;
    await showDiffReviewerSheet(
      context,
      files: files,
      initialPath: initialPath,
      onRevertHunk: transport == null
          ? null
          : (path, hunkIndex) => transport.revertHunk(effectiveWid, path: path, hunkIndex: hunkIndex),
      onRefresh: transport == null ? null : () => transport.gitDiff(effectiveWid),
      onSendReviewFeedback: (prompt) => _sendReviewFeedback(work, prompt),
      onOpenGitWorkflow: isNoProject ? null : () => unawaited(showGitWorkflowSheet(context, work, workspaceId)),
    );
  }

  Future<void> _updateReasoningEffort(
    WorkAppState work,
    WorkSessionController? controller,
    WorkNode activeNode,
    WorkReasoningEffort effort,
  ) async {
    if (controller != null) {
      await controller.updateReasoningEffort(effort);
    } else {
      await work.saveNode(
        activeNode.copyWith(defaultReasoningEffort: effort, defaultExecutionTier: effort.impliedExecutionTier),
      );
    }
  }

  Future<void> _updateExecutionTier(
    WorkAppState work,
    WorkSessionController? controller,
    WorkNode activeNode,
    WorkExecutionTier tier,
  ) async {
    if (controller != null) {
      await controller.updateExecutionTier(tier);
    } else {
      await work.saveNode(
        activeNode.copyWith(
          defaultExecutionTier: tier,
          defaultReasoningEffort: tier == WorkExecutionTier.ultra
              ? WorkReasoningEffort.ultra
              : WorkReasoningEffort.high,
        ),
      );
    }
  }

  Future<void> _openSkillsManager(WorkAppState work, String workspacePath) async {
    _dismissFocus();
    final isNoProject = _isNoProjectPath(workspacePath);
    await showSkillsManagerSheet(
      context,
      work: work,
      workspaceId: isNoProject ? null : workspacePath,
      onInsertSkill: (token) {
        _composerKey.currentState?.insertInline(token);
      },
    );
  }

  Future<void> _exportTranscriptMarkdown(WorkAppState work, WorkSessionController? controller) async {
    if (controller == null) return;
    final session = controller.session;
    final nodeName = work.activeNode?.name ?? '';
    final wsLabel = _formatWorkspaceLabel(session.workspacePath, session.workspaceName);
    final title = session.title.isNotEmpty ? session.title : t('工作区任务记录', 'Work Task Transcript');
    final buf = StringBuffer()
      ..writeln('# $title')
      ..writeln()
      ..writeln('- **Node**: ${nodeName.isEmpty ? '-' : nodeName}')
      ..writeln('- **Workspace**: $wsLabel')
      ..writeln(session.gitBranch.isNotEmpty ? '- **Branch**: `${session.gitBranch}`' : '- **Branch**: -')
      ..writeln('- **Policy**: `${session.approvalPolicy.wire}`')
      ..writeln('- **Reasoning Effort**: `${controller.activeReasoningEffort}`')
      ..writeln('- **Execution Tier**: `${session.executionTier.wire}`')
      ..writeln();

    for (final entry in controller.entries) {
      switch (entry) {
        case UserPromptEntry():
          buf
            ..writeln('## User')
            ..writeln()
            ..writeln(entry.text)
            ..writeln();
        case ReasoningEntry():
          if (entry.text.trim().isNotEmpty) {
            final label = entry.reasoningEffort.isNotEmpty ? ' (${entry.reasoningEffort})' : '';
            buf
              ..writeln('<details><summary>Reasoning$label</summary>')
              ..writeln()
              ..writeln(entry.text)
              ..writeln()
              ..writeln('</details>')
              ..writeln();
          }
        case AssistantMessageEntry():
          final model = entry.modelId?.isNotEmpty == true ? ' (${entry.modelId})' : '';
          buf
            ..writeln('## Assistant$model')
            ..writeln()
            ..writeln(entry.text)
            ..writeln();
        case ExplorationGroupEntry():
          buf.writeln('> _Explored ${entry.group.calls.length} read-only ops_\n');
        case ToolCallEntry():
          final c = entry.call;
          buf
            ..writeln('### Tool: `${c.title.isNotEmpty ? c.title : c.kind}`')
            ..writeln()
            ..writeln(c.argsPreview.isNotEmpty ? '`${c.argsPreview}`' : '')
            ..writeln();
          if (c.output.trim().isNotEmpty) {
            buf
              ..writeln('```')
              ..writeln(c.output.trim())
              ..writeln('```')
              ..writeln();
          }
        case ApprovalEntry():
          buf.writeln('> **Approval** (${entry.request.riskLevel.wire}): ${entry.request.title}\n');
        case DiffSummaryEntry():
          buf.writeln(
            '> **Diff Summary**: ${entry.files.length} files (+${entry.totalAdditions} / -${entry.totalDeletions})\n',
          );
        case ArtifactEntry():
          buf.writeln('> **Artifact**: ${entry.artifact.title} (${entry.artifact.kind})\n');
        case PreviewPortEntry():
          buf.writeln('> **Preview Port**: :${entry.preview.port} ${entry.preview.previewUrl}\n');
        case SystemNoticeEntry():
          buf.writeln('> **${entry.severity.toUpperCase()}**: ${entry.message}\n');
        case AgentActivityEntry():
          buf.writeln('> **Agent [${entry.agent.role}] ${entry.agent.name}**: ${entry.eventType} ${entry.message}\n');
      }
    }

    final md = buf.toString().trim();
    try {
      await SharePlus.instance.share(ShareParams(text: md, subject: title));
    } catch (_) {
      if (mounted) {
        await copyText(context, md);
        if (mounted) toast(context, t('已复制 Markdown 记录到剪贴板', 'Markdown transcript copied to clipboard'));
      }
    }
  }

  Future<void> _forkCurrentSession(WorkAppState work, WorkSessionController? controller) async {
    if (controller == null) return;
    try {
      await work.forkSession(controller.session.id);
      if (mounted) toast(context, t('已分叉创建新任务', 'Forked task session'));
    } catch (e) {
      if (mounted) toast(context, '$e', error: true);
    }
  }

  Future<void> _showKillSwitchSheet(WorkAppState work, WorkSessionController? controller) async {
    _dismissFocus();
    final level = await showModalBottomSheet<WorkKillSwitchLevel>(
      context: context,
      useSafeArea: true,
      showDragHandle: true,
      builder: (ctx) {
        final scheme = Theme.of(ctx).colorScheme;
        final mew = MewThemeColors.of(ctx);
        return SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 18),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(
                  t('紧急急停 (Kill Switch)', 'Emergency Kill Switch'),
                  style: Theme.of(ctx).textTheme.titleMedium
                      ?.copyWith(fontWeight: FontWeight.w800, color: scheme.error),
                ),
                const SizedBox(height: 6),
                Text(
                  t('按风险级别立即停止当前节点任务：', 'Choose termination severity for the active node:'),
                  style: Theme.of(ctx).textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
                ),
                const SizedBox(height: 12),
                ListTile(
                  key: const ValueKey('kill-level-soft'),
                  shape: RoundedRectangleBorder(borderRadius: MewRadius.rSm),
                  leading: IconBadge(Icons.pause_circle_outline_rounded, color: mew.warning),
                  title: Text(t('软中断 (Soft)', 'Soft interrupt'), style: const TextStyle(fontWeight: FontWeight.w700)),
                  subtitle: Text(t('优雅通知代理停止当前回合，保留上下文', 'Gracefully interrupt current turn and keep context')),
                  onTap: () => Navigator.pop(ctx, WorkKillSwitchLevel.soft),
                ),
                ListTile(
                  key: const ValueKey('kill-level-hard'),
                  shape: RoundedRectangleBorder(borderRadius: MewRadius.rSm),
                  leading: IconBadge(Icons.cancel_rounded, color: const Color(0xFFD96B27)),
                  title: Text(
                    t('强杀进程组 (Hard)', 'Hard kill process group'),
                    style: const TextStyle(fontWeight: FontWeight.w700),
                  ),
                  subtitle: Text(t('立即 SIGKILL 当前会话及其全部子进程', 'Immediately kill the active session process tree')),
                  onTap: () => Navigator.pop(ctx, WorkKillSwitchLevel.hard),
                ),
                ListTile(
                  key: const ValueKey('kill-level-panic'),
                  shape: RoundedRectangleBorder(borderRadius: MewRadius.rSm),
                  leading: IconBadge(Icons.gpp_bad_rounded, color: scheme.error),
                  title: Text(
                    t('全节点紧急急停 (Panic)', 'Node-wide Panic Stop'),
                    style: TextStyle(fontWeight: FontWeight.w800, color: scheme.error),
                  ),
                  subtitle: Text(t('终止全部运行中会话并关闭端口预览通道', 'Kill all running sessions and close preview tunnels')),
                  onTap: () => Navigator.pop(ctx, WorkKillSwitchLevel.panic),
                ),
              ],
            ),
          ),
        );
      },
    );
    if (level == null || !mounted) return;
    if (controller != null) {
      try {
        if (level == WorkKillSwitchLevel.soft) {
          await controller.interruptTurn();
        } else {
          await controller.killSwitch(level: level);
        }
        if (mounted) toast(context, t('已下发急停指令 (${level.wire})', 'Kill switch sent (${level.wire})'));
      } catch (e) {
        if (mounted) toast(context, '$e', error: true);
      }
    }
  }

  Future<void> _showCheckpointsSheet(WorkAppState work, WorkSessionController? controller) async {
    _dismissFocus();
    final node = work.activeNode;
    if (node == null || controller == null) return;
    final transport = work.transportForNode(node.id);
    final workspaceId = controller.session.workspacePath;
    var checkpoints = controller.checkpoints;
    if (transport != null && transport.isConnected) {
      try {
        final git = await transport.gitStatus(workspaceId);
        if (git.checkpoints.isNotEmpty) checkpoints = git.checkpoints;
      } catch (_) {}
    }
    if (!mounted) return;
    await showModalBottomSheet<void>(
      context: context,
      useSafeArea: true,
      showDragHandle: true,
      builder: (ctx) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                t('影子检查点回滚', 'Shadow Git Checkpoints'),
                style: Theme.of(ctx).textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w700),
              ),
              const SizedBox(height: 8),
              if (checkpoints.isEmpty)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 24),
                  child: Text(
                    t('当前会话尚未生成检查点', 'No checkpoints recorded yet in this session'),
                    textAlign: TextAlign.center,
                  ),
                )
              else
                ConstrainedBox(
                  constraints: const BoxConstraints(maxHeight: 320),
                  child: ListView.builder(
                    shrinkWrap: true,
                    itemCount: checkpoints.length,
                    itemBuilder: (_, index) {
                      final cp = checkpoints[index];
                      return ListTile(
                        leading: const Icon(Icons.restore_rounded),
                        title: Text(cp.summary.isNotEmpty ? cp.summary : cp.checkpointId),
                        subtitle: Text(cp.gitRef.isNotEmpty ? cp.gitRef : cp.checkpointId),
                        trailing: FilledButton.tonal(
                          onPressed: () async {
                            Navigator.pop(ctx);
                            await _rollbackCheckpoint(work, controller, cp.checkpointId);
                          },
                          child: Text(t('回滚', 'Rollback')),
                        ),
                      );
                    },
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _rollbackCheckpoint(WorkAppState work, WorkSessionController? controller, String checkpointId) async {
    final node = work.activeNode;
    final transport = node == null ? null : work.transportForNode(node.id);
    if (transport == null || controller == null) {
      toast(context, t('节点离线，无法回滚检查点', 'Node offline; cannot rollback checkpoint'), error: true);
      return;
    }
    final ok = await confirm(
      context,
      t('回滚工作区到此检查点？', 'Rollback workspace to this checkpoint?'),
      message: t('工作目录将被恢复至检查点 $checkpointId 的文件快照。', 'Workspace files will be restored to checkpoint $checkpointId.'),
      ok: t('确认回滚', 'Rollback'),
      destructive: true,
    );
    if (!ok || !mounted) return;
    try {
      await transport.rollbackCheckpoint(controller.session.workspacePath, checkpointId);
      if (mounted) toast(context, t('已回滚至检查点 $checkpointId', 'Rolled back to $checkpointId'));
    } catch (e) {
      if (mounted) toast(context, '$e', error: true);
    }
  }

  Future<void> _showContextSheet(WorkAppState work, WorkSessionController? controller) async {
    _dismissFocus();
    final node = work.activeNode;
    final transport = node == null ? null : work.transportForNode(node.id);
    var workspaces = work.activeWorkspaces;
    if (transport != null && transport.isConnected) {
      try {
        workspaces = await transport.listWorkspaces();
      } catch (_) {}
    }
    if (!mounted) return;
    final currentWorkspace = controller?.session.workspacePath ?? node?.defaultWorkspace ?? '';
    final isCurrentNoProject = _isNoProjectPath(currentWorkspace);

    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      showDragHandle: true,
      builder: (ctx) => SafeArea(
        child: SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                t('工作区上下文', 'Workspace Context'),
                style: Theme.of(ctx).textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w700),
              ),
              const SizedBox(height: 12),
              Row(
                children: [
                  Text(
                    t('远端节点', 'Remote Node'),
                    style: Theme.of(ctx).textTheme.labelMedium?.copyWith(color: Theme.of(ctx).colorScheme.primary),
                  ),
                  const Spacer(),
                  Builder(
                    builder: (anchorCtx) => TextButton.icon(
                      style: TextButton.styleFrom(
                        visualDensity: VisualDensity.compact,
                        padding: const EdgeInsets.symmetric(horizontal: 8),
                      ),
                      onPressed: () {
                        final box = anchorCtx.findRenderObject();
                        final rect = box is RenderBox && box.hasSize
                            ? (box.localToGlobal(Offset.zero) & box.size)
                            : Rect.fromCenter(
                                center: Offset(MediaQuery.sizeOf(context).width / 2, 120),
                                width: 120,
                                height: 36,
                              );
                        Navigator.pop(ctx);
                        unawaited(
                          showWorkNodeSwitcherPopover(
                            context,
                            anchorRect: rect,
                            work: work,
                            switchToWorkModeOnSelect: false,
                          ),
                        );
                      },
                      icon: const Icon(Icons.swap_horiz_rounded, size: 16),
                      label: Text(t('快速切换', 'Switch'), style: const TextStyle(fontSize: 12)),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 6),
              Wrap(
                spacing: 8,
                runSpacing: 6,
                children: [
                  for (final n in work.nodes)
                    ChoiceChip(
                      selected: n.id == node?.id,
                      label: Text(n.name),
                      onSelected: (_) {
                        work.selectNode(n.id);
                        Navigator.pop(ctx);
                      },
                    ),
                  ActionChip(
                    avatar: const Icon(Icons.dns_outlined, size: 16),
                    label: Text(t('管理节点', 'Manage')),
                    onPressed: () {
                      Navigator.pop(ctx);
                      unawaited(Navigator.of(context).pushNamed('/work/nodes'));
                    },
                  ),
                ],
              ),
              const SizedBox(height: 14),
              Text(
                t('项目与工作目录', 'Projects & Workspaces'),
                style: Theme.of(ctx).textTheme.labelMedium?.copyWith(color: Theme.of(ctx).colorScheme.primary),
              ),
              const SizedBox(height: 6),
              ListTile(
                dense: true,
                key: const ValueKey('context-no-project-tile'),
                shape: RoundedRectangleBorder(borderRadius: MewRadius.rSm),
                selected: isCurrentNoProject,
                leading: const Icon(Icons.all_inclusive_rounded, size: 19),
                title: Text(
                  t('无项目（临时模式）', 'No Project (Scratch Mode)'),
                  style: const TextStyle(fontWeight: FontWeight.w600),
                ),
                subtitle: Text(t('不绑定 Git 仓库，适合快速问答与脚本', 'Standalone session without a Git repository')),
                onTap: () {
                  Navigator.pop(ctx);
                  unawaited(work.createSession(nodeId: node?.id, workspacePath: '_none'));
                },
              ),
              for (final ws in workspaces)
                ListTile(
                  dense: true,
                  shape: RoundedRectangleBorder(borderRadius: MewRadius.rSm),
                  selected: ws.path == currentWorkspace,
                  leading: const Icon(Icons.folder_outlined, size: 19),
                  title: Text(ws.name, style: const TextStyle(fontWeight: FontWeight.w600)),
                  subtitle: Text(
                    [ws.path, if (ws.gitBranch.isNotEmpty) '⎇ ${ws.gitBranch}'].join(' · '),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                  onTap: () {
                    Navigator.pop(ctx);
                    unawaited(work.createSession(nodeId: node?.id, workspacePath: ws.path));
                  },
                ),
              ListTile(
                dense: true,
                key: const ValueKey('context-create-project-tile'),
                shape: RoundedRectangleBorder(borderRadius: MewRadius.rSm),
                leading: Icon(Icons.create_new_folder_outlined, size: 19, color: Theme.of(ctx).colorScheme.primary),
                title: Text(
                  t('+ 新建项目 / 拉取 GitHub', '+ New project / Clone GitHub'),
                  style: TextStyle(fontWeight: FontWeight.w600, color: Theme.of(ctx).colorScheme.primary),
                ),
                onTap: () {
                  Navigator.pop(ctx);
                  unawaited(showCreateProjectSheet(context, work));
                },
              ),
              if (!isCurrentNoProject) ...[
                const SizedBox(height: 6),
                ListTile(
                  shape: RoundedRectangleBorder(borderRadius: MewRadius.rSm),
                  leading: const Icon(Icons.commit_rounded),
                  title: Text(t('Git 工作流（提交 / 分支 / PR）', 'Git workflow (Commit / Branch / PR)')),
                  trailing: const Icon(Icons.chevron_right_rounded),
                  onTap: () {
                    Navigator.pop(ctx);
                    unawaited(showGitWorkflowSheet(context, work, currentWorkspace));
                  },
                ),
              ],
              const SizedBox(height: 6),
              ListTile(
                shape: RoundedRectangleBorder(borderRadius: MewRadius.rSm),
                leading: const Icon(Icons.auto_awesome_rounded),
                title: Text(t('切换模型', 'Switch model')),
                subtitle: Text(_resolveModelDisplay(context, controller, node)),
                trailing: const Icon(Icons.chevron_right_rounded),
                onTap: () {
                  Navigator.pop(ctx);
                  unawaited(_pickModel(work, controller));
                },
              ),
              if (node != null)
                ListTile(
                  shape: RoundedRectangleBorder(borderRadius: MewRadius.rSm),
                  leading: const Icon(Icons.settings_outlined),
                  title: Text(t('节点详情、同步与热更', 'Node details, sync & updates')),
                  trailing: const Icon(Icons.chevron_right_rounded),
                  onTap: () {
                    Navigator.pop(ctx);
                    unawaited(
                      Navigator.of(context)
                          .push(MaterialPageRoute<void>(builder: (_) => WorkNodeDetailPage(nodeId: node.id))),
                    );
                  },
                ),
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _pickModel(WorkAppState work, WorkSessionController? controller) async {
    _dismissFocus();
    final settings = context.read<SettingsStore>().value;
    final currentRef = controller?.session.modelRef.isNotEmpty == true
        ? controller!.session.modelRef
        : (work.activeNode?.defaultModelRef ?? '');
    final picked = await pickModel(
      context,
      selected: currentRef.isEmpty ? null : resolveLocalModelId(settings, currentRef),
      allowNone: true,
    );
    if (picked == null || !mounted) return;
    final canonical = picked.isEmpty ? '' : canonicalWorkModelRef(settings, picked);
    if (controller != null) {
      await controller.updateModelRef(canonical);
    } else if (work.activeNode != null) {
      await work.saveNode(work.activeNode!.copyWith(defaultModelRef: canonical));
    }
  }

  String _resolveModelDisplay(BuildContext context, WorkSessionController? controller, WorkNode? node) {
    final ref = controller?.session.modelRef.isNotEmpty == true
        ? controller!.session.modelRef
        : (node?.defaultModelRef ?? '');
    if (ref.isEmpty) return t('默认模型', 'Default');
    final settings = context.read<SettingsStore>().value;
    return formatWorkModelLabel(settings, ref);
  }

  Future<void> _handleHeaderMenu(
    WorkAppState work,
    WorkSessionController? controller,
    String action,
    bool wideSplit,
  ) async {
    final node = work.activeNode;
    final isWideDesktop = MediaQuery.sizeOf(context).width >= kDesktopInspectorBreakpoint;
    switch (action) {
      case 'export':
        await _exportTranscriptMarkdown(work, controller);
      case 'fork':
        await _forkCurrentSession(work, controller);
      case 'metrics':
        if (node != null) {
          unawaited(showNodeMetricsSheet(context, work: work, nodeId: node.id));
        }
      case 'storage':
        unawaited(Navigator.of(context).pushNamed('/settings/storage'));
      case 'inspector':
        if (isWideDesktop) {
          setState(() {
            _desktopInspectorVisible = !_desktopInspectorVisible;
            if (_desktopInspectorVisible) _inspectorTab = 0;
          });
        } else if (!wideSplit) {
          setState(() => _inspectorOpen = !_inspectorOpen);
        } else {
          setState(() => _inspectorTab = 0);
        }
      case 'sync':
        if (node == null) return;
        try {
          await work.syncNodeNow(node.id);
          if (mounted) toast(context, t('已加密同步配置到 ${node.name}', 'Encrypted config synced to ${node.name}'));
        } catch (e) {
          if (mounted) toast(context, '$e', error: true);
        }
      case 'checkpoints':
        await _showCheckpointsSheet(work, controller);
      case 'node_detail':
        if (node != null) {
          await Navigator.of(context)
              .push(MaterialPageRoute<void>(builder: (_) => WorkNodeDetailPage(nodeId: node.id)));
        } else {
          await Navigator.of(context).pushNamed('/work/nodes');
        }
      case 'kill_switch':
        await _showKillSwitchSheet(work, controller);
    }
  }

  Future<void> _triggerUpgradeFromBanner(WorkAppState work, String nodeId) async {
    try {
      await work.triggerNodeUpgrade(nodeId);
    } catch (e) {
      if (mounted) toast(context, '$e', error: true);
    }
  }

  Future<void> _openLatestReleasePage() async {
    final uri = Uri.parse(latestReleaseWebUrl);
    try {
      final ok = await launchUrl(uri, mode: LaunchMode.externalApplication);
      if (!ok && mounted) {
        toast(context, t('无法打开浏览器，请访问 GitHub Releases', 'Could not open browser'), error: true);
      }
    } catch (e) {
      if (mounted) toast(context, '$e', error: true);
    }
  }

  @override
  Widget build(BuildContext context) {
    final work = context.watch<WorkAppState>();
    final settings = context.watch<SettingsStore>().value;
    _consumeHandoffIfAny(work);

    final width = MediaQuery.sizeOf(context).width;
    final isTablet = width >= kDesktopSidebarBreakpoint;
    final isWideDesktop = width >= kDesktopInspectorBreakpoint;
    final isLandscapeSplit = width >= 600 && width < kDesktopSidebarBreakpoint;
    final hasPermanentInspector = isTablet || isLandscapeSplit;
    final showDockedInspector = isWideDesktop ? _desktopInspectorVisible : hasPermanentInspector;
    final activeNode = work.activeNode;
    final controller = work.activeSessionController;
    _bindController(controller);

    final connState = activeNode == null ? WorkConnectionState.disconnected : work.connectionStateFor(activeNode.id);
    final isOnline = connState == WorkConnectionState.connected || connState == WorkConnectionState.degradedSse;

    // Empty state: no remote server node paired yet.
    if (work.nodes.isEmpty) {
      final emptyScaffold = Scaffold(
        key: _scaffoldKey,
        backgroundColor: Colors.transparent,
        extendBodyBehindAppBar: true,
        drawer: isTablet ? null : const ChatDrawer(),
        onDrawerChanged: (_) => _dismissFocus(),
        appBar: WorkHeader(
          title: t('远端工作区', 'Remote Work'),
          nodeName: t('未连接服务器', 'No server'),
          engineLabel: '',
          workspaceLabel: '',
          gitBranch: '',
          connectionState: WorkConnectionState.disconnected,
          hasSession: false,
          inInspector: false,
          onDrawer: isTablet
              ? null
              : () {
                  _dismissFocus();
                  _scaffoldKey.currentState?.openDrawer();
                },
          onToggleSidebar: isTablet ? () => setState(() => _sidebarOpen = !_sidebarOpen) : null,
          sidebarOpen: _sidebarOpen,
          onContextTap: () => unawaited(Navigator.of(context).pushNamed('/work/pair')),
          onPickNode: (_) {
            _dismissFocus();
            unawaited(Navigator.of(context).pushNamed('/work/pair'));
          },
          onNewSession: () => unawaited(Navigator.of(context).pushNamed('/work/pair')),
          onMenu: (a) => unawaited(_handleHeaderMenu(work, null, a, hasPermanentInspector)),
        ),
        body: const WorkOnboardingCard(),
      );
      final wrapped = AmbientBackground(child: emptyScaffold);
      if (!isTablet) return wrapped;
      return Row(
        children: [
          if (_sidebarOpen) ...[
            const SizedBox(width: 320, child: ChatDrawer(embedded: true)),
            VerticalDivider(width: 1, color: Theme.of(context).colorScheme.outlineVariant),
          ],
          Expanded(child: wrapped),
        ],
      );
    }

    final session = controller?.session ?? work.activeSession;
    final listenable = controller ?? work;

    return ListenableBuilder(
      listenable: listenable,
      builder: (context, _) {
        final entries = controller?.entries ?? const <WorkTimelineEntry>[];
        final planSteps = controller?.planSteps ?? const <WorkPlanStep>[];
        final pendingApprovals = controller?.pendingApprovals ?? const <WorkApprovalRequest>[];
        final diffs = controller?.diffs ?? const <WorkDiffFile>[];
        final outbox = controller?.pendingOutbox ?? const <WorkOutboxItem>[];
        final sessionState = controller?.sessionState ?? session?.state ?? WorkSessionState.idle;
        final isRunning = controller?.isRunning ?? sessionState.isActive;
        final workspacePath = session?.workspacePath ?? activeNode?.defaultWorkspace ?? '';
        final isNoProject = _isNoProjectPath(workspacePath);
        final workspaceLabel = _formatWorkspaceLabel(workspacePath, session?.workspaceName ?? '');
        final gitBranch = session?.gitBranch ?? '';
        final approvalPolicy = session?.approvalPolicy ?? activeNode?.defaultApprovalPolicy ?? WorkApprovalPolicy.ask;
        final executionTier = session?.executionTier ?? activeNode?.defaultExecutionTier ?? WorkExecutionTier.standard;
        final rawReasoningEffort = controller != null
            ? WorkReasoningEffort.fromWire(controller.activeReasoningEffort)
            : (session?.reasoningEffort ?? activeNode?.defaultReasoningEffort ?? WorkReasoningEffort.high);
        final reasoningEffort = WorkReasoningEffort.effective(rawReasoningEffort, executionTier);
        final activeEngine = WorkCodingEngine.resolve(activeNode?.defaultEngineId);
        final activeAgentCount = controller?.activeAgentCount ?? session?.activeAgentCount ?? 0;
        final filesChanged = controller?.totalFilesChanged ?? session?.filesChanged ?? diffs.length;
        final additions = controller?.totalAdditions ?? session?.additions ?? 0;
        final deletions = controller?.totalDeletions ?? session?.deletions ?? 0;

        final header = WorkHeader(
          title: session?.title ?? '',
          nodeName: activeNode?.name ?? '',
          engineLabel: activeEngine.shortName,
          workspaceLabel: workspaceLabel,
          gitBranch: isNoProject ? '' : gitBranch,
          connectionState: connState,
          hasSession: session != null,
          inInspector: !hasPermanentInspector && _inspectorOpen,
          diffCount: filesChanged > 0 ? filesChanged : diffs.length,
          isRunning: isRunning,
          executionTier: executionTier,
          activeAgentCount: activeAgentCount,
          onExport: session == null ? null : () => unawaited(_exportTranscriptMarkdown(work, controller)),
          onFork: session == null ? null : () => unawaited(_forkCurrentSession(work, controller)),
          onDrawer: isTablet
              ? null
              : () {
                  _dismissFocus();
                  _scaffoldKey.currentState?.openDrawer();
                },
          onToggleSidebar: isTablet ? () => setState(() => _sidebarOpen = !_sidebarOpen) : null,
          sidebarOpen: _sidebarOpen,
          onToggleInspector: isWideDesktop
              ? () => setState(() => _desktopInspectorVisible = !_desktopInspectorVisible)
              : null,
          inspectorVisible: _desktopInspectorVisible,
          onCloseInspector: () => setState(() => _inspectorOpen = false),
          onRename: controller == null
              ? null
              : () async {
                  final next = await promptText(
                    context,
                    t('重命名工作任务', 'Rename work task'),
                    initial: controller.session.title,
                  );
                  if (next != null && mounted) await controller.rename(next.trim());
                },
          onContextTap: () => unawaited(_showContextSheet(work, controller)),
          onPickNode: (rect) {
            _dismissFocus();
            if (work.nodes.isEmpty) {
              unawaited(Navigator.of(context).pushNamed('/work/pair'));
            } else {
              unawaited(showWorkNodeSwitcherPopover(context, anchorRect: rect, work: work));
            }
          },
          onNewSession: () async {
            _dismissFocus();
            try {
              await work.createSession(nodeId: activeNode?.id);
            } catch (e) {
              if (context.mounted) toast(context, '$e', error: true);
            }
          },
          onMenu: (action) => unawaited(_handleHeaderMenu(work, controller, action, hasPermanentInspector)),
        );

        final timelinePane = _buildTimelineColumn(
          context: context,
          work: work,
          controller: controller,
          activeNode: activeNode!,
          connState: connState,
          isOnline: isOnline,
          entries: entries,
          planSteps: planSteps,
          pendingApprovals: pendingApprovals,
          outbox: outbox,
          diffs: diffs,
          workspacePath: workspacePath,
          isNoProject: isNoProject,
          gitBranch: gitBranch,
          sessionState: sessionState,
          isRunning: isRunning,
          approvalPolicy: approvalPolicy,
          reasoningEffort: reasoningEffort,
          executionTier: executionTier,
          activeAgentCount: activeAgentCount,
          filesChanged: filesChanged,
          additions: additions,
          deletions: deletions,
          hasPermanentInspector: showDockedInspector,
          sendOnEnter: settings.display.sendOnEnter,
          engineLabel: activeEngine.shortName,
        );

        final inspectorPane = _buildInspectorPane(
          context: context,
          work: work,
          controller: controller,
          node: activeNode,
          workspaceId: isNoProject ? '.' : workspacePath,
          isNoProject: isNoProject,
          diffs: diffs,
          terminalOutput: controller?.terminalOutput ?? '',
          isRunning: isRunning,
          topPadding: hasPermanentInspector
              ? MediaQuery.paddingOf(context).top + 8
              : MediaQuery.paddingOf(context).top + kToolbarHeight + 8,
        );

        Widget stageBody;
        if (isTablet) {
          stageBody = Row(
            children: [
              Expanded(flex: 58, child: timelinePane),
              if (showDockedInspector) ...[
                VerticalDivider(width: 1, color: Theme.of(context).colorScheme.outlineVariant),
                Expanded(flex: 42, child: inspectorPane),
              ],
            ],
          );
        } else if (isLandscapeSplit) {
          stageBody = Row(
            children: [
              Expanded(flex: 55, child: timelinePane),
              VerticalDivider(width: 1, color: Theme.of(context).colorScheme.outlineVariant),
              Expanded(flex: 45, child: inspectorPane),
            ],
          );
        } else {
          stageBody = MapSwipe(
            key: ValueKey('work-swipe-${session?.id ?? activeNode.id}'),
            open: _inspectorOpen,
            onChanged: (open) {
              _dismissFocus();
              setState(() => _inspectorOpen = open);
            },
            chat: timelinePane,
            map: inspectorPane,
          );
        }

        final scaffold = Scaffold(
          key: _scaffoldKey,
          backgroundColor: Colors.transparent,
          extendBodyBehindAppBar: true,
          drawer: isTablet ? null : const ChatDrawer(),
          onDrawerChanged: (_) => _dismissFocus(),
          drawerEnableOpenDragGesture: !_inspectorOpen,
          appBar: header,
          body: stageBody,
        );

        final page = PopScope(
          canPop: !_inspectorOpen,
          onPopInvokedWithResult: (didPop, _) {
            if (!didPop && _inspectorOpen) setState(() => _inspectorOpen = false);
          },
          child: AmbientBackground(child: scaffold),
        );

        if (!isTablet) return page;
        return Row(
          children: [
            if (_sidebarOpen) ...[
              const SizedBox(width: 320, child: ChatDrawer(embedded: true)),
              VerticalDivider(width: 1, color: Theme.of(context).colorScheme.outlineVariant),
            ],
            Expanded(child: page),
          ],
        );
      },
    );
  }

  Widget _buildTimelineColumn({
    required BuildContext context,
    required WorkAppState work,
    required WorkSessionController? controller,
    required WorkNode activeNode,
    required WorkConnectionState connState,
    required bool isOnline,
    required List<WorkTimelineEntry> entries,
    required List<WorkPlanStep> planSteps,
    required List<WorkApprovalRequest> pendingApprovals,
    required List<WorkOutboxItem> outbox,
    required List<WorkDiffFile> diffs,
    required String workspacePath,
    required bool isNoProject,
    required String gitBranch,
    required WorkSessionState sessionState,
    required bool isRunning,
    required WorkApprovalPolicy approvalPolicy,
    required WorkReasoningEffort reasoningEffort,
    required WorkExecutionTier executionTier,
    required int activeAgentCount,
    required int filesChanged,
    required int additions,
    required int deletions,
    required bool hasPermanentInspector,
    required bool sendOnEnter,
    required String engineLabel,
  }) {
    final topInset = MediaQuery.paddingOf(context).top + kToolbarHeight + 8;
    final showHydrating = controller != null && controller.isHydrating && entries.isEmpty;
    final updateProgress = work.updateProgressFor(activeNode.id);
    final showLiveUpdate = updateProgress != null && updateProgress.stage != 'idle';
    final assessment = work.versionStatusFor(activeNode.id);
    final noticeKey = '${assessment.kind.name}:${assessment.serverVersion}:${assessment.cloudVersion}';
    final showVersionBanner =
        !showLiveUpdate && assessment.hasMismatch && !work.isVersionNoticeDismissed(activeNode.id, noticeKey);

    return GestureDetector(
      behavior: HitTestBehavior.translucent,
      onTap: _dismissFocus,
      child: Column(
        children: [
          SizedBox(height: topInset),
          MewReadableColumn(
            maxWidth: kReadableWorkMaxWidth,
            child: _WorkTelemetryBar(
              approvalPolicy: approvalPolicy,
              executionTier: executionTier,
              activeAgentCount: activeAgentCount,
              isRunning: isRunning,
              skillCount: work.activeSkills.length,
              filesChanged: filesChanged,
              additions: additions,
              deletions: deletions,
              gitBranch: gitBranch,
              showGitPill: !isNoProject,
              onPolicyChanged: (policy) {
                if (controller != null) {
                  unawaited(controller.updateApprovalPolicy(policy));
                } else {
                  unawaited(work.saveNode(activeNode.copyWith(defaultApprovalPolicy: policy)));
                }
              },
              onOpenAgents: () => unawaited(showAgentsInspectorSheet(context, work: work, controller: controller)),
              onOpenSkills: () => unawaited(_openSkillsManager(work, workspacePath)),
              onOpenDiff: () => unawaited(_openDiffReviewer(work, controller, diffs, null, hasPermanentInspector)),
              onOpenGit: () {
                _dismissFocus();
                unawaited(showGitWorkflowSheet(context, work, workspacePath));
              },
            ),
          ),
          if (showLiveUpdate)
            MewReadableColumn(
              maxWidth: kReadableWorkMaxWidth,
              child: _LiveUpdateBanner(
                progress: updateProgress,
                onDismiss: () => work.dismissUpdateProgress(activeNode.id),
              ),
            )
          else if (showVersionBanner)
            MewReadableColumn(
              maxWidth: kReadableWorkMaxWidth,
              child: _VersionMismatchBanner(
                assessment: assessment,
                onUpgrade: () => unawaited(_triggerUpgradeFromBanner(work, activeNode.id)),
                onOpenSettings: () => unawaited(
                  Navigator.of(context)
                      .push(MaterialPageRoute<void>(builder: (_) => WorkNodeDetailPage(nodeId: activeNode.id))),
                ),
                onDownloadClient: () => unawaited(_openLatestReleasePage()),
                onDismiss: () => work.dismissVersionNotice(activeNode.id, noticeKey),
              ),
            ),
          if (!isOnline || connState == WorkConnectionState.degradedSse)
            MewReadableColumn(
              maxWidth: kReadableWorkMaxWidth,
              child: _ConnectionBanner(
                state: connState,
                error: work.connectionErrorFor(activeNode.id),
                onReconnect: () => unawaited(work.connectNode(activeNode.id)),
              ),
            ),
          MewReadableColumn(
            maxWidth: kReadableWorkMaxWidth,
            child: MissionPlanPill(
              steps: planSteps,
              sessionState: sessionState,
              startedAt: controller?.session.updatedAt,
              onSteer: isRunning ? (text) => _steerTurn(work, text) : null,
            ),
          ),
          Expanded(
            child: showHydrating
                ? _HydratingHistoryCard(nodeName: activeNode.name)
                : entries.isEmpty
                ? MewReadableColumn(
                    maxWidth: kReadableWorkMaxWidth,
                    alignment: Alignment.center,
                    child: _WorkEmptySessionStage(
                      node: activeNode,
                      workspacePath: isNoProject ? '' : workspacePath,
                      onPickStarter: (prompt) => _composerKey.currentState?.setText(prompt),
                    ),
                  )
                : ListView.builder(
                    key: ValueKey('work-timeline-${controller?.session.id ?? 'none'}'),
                    controller: _timelineScroll,
                    keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
                    padding: const EdgeInsets.fromLTRB(14, 6, 14, 14),
                    itemCount: entries.length,
                    itemBuilder: (context, index) => MewReadableColumn(
                      maxWidth: kReadableWorkMaxWidth,
                      child: _buildTimelineEntry(
                        context,
                        work,
                        controller,
                        activeNode,
                        entries[index],
                        hasPermanentInspector,
                      ),
                    ),
                  ),
          ),
          if (pendingApprovals.isNotEmpty && controller != null)
            MewReadableColumn(
              maxWidth: kReadableWorkMaxWidth,
              child: ApprovalDock(approvals: pendingApprovals, onRespond: controller.respondApproval),
            ),
          MewReadableColumn(
            maxWidth: kReadableWorkMaxWidth,
            child: WorkComposer(
              key: _composerKey,
              isRunning: isRunning,
              isOnline: isOnline,
              approvalPolicy: approvalPolicy,
              reasoningEffort: reasoningEffort,
              executionTier: executionTier,
              engineLabel: engineLabel,
              modelLabel: _resolveModelDisplay(context, controller, activeNode),
              pendingOutbox: outbox,
              sendOnEnter: sendOnEnter,
              onSend: (text) => _sendPrompt(work, text),
              onSteer: (text) => _steerTurn(work, text),
              onKillSwitch: () => unawaited(_showKillSwitchSheet(work, controller)),
              onReasoningChanged: (effort) => unawaited(_updateReasoningEffort(work, controller, activeNode, effort)),
              onExecutionTierChanged: (tier) => unawaited(_updateExecutionTier(work, controller, activeNode, tier)),
              onPickModel: () => unawaited(_pickModel(work, controller)),
              onFlushOutbox: controller == null ? null : () => unawaited(controller.flushOutbox()),
              onCancelOutbox: controller == null ? null : (id) => unawaited(controller.cancelQueuedCommand(id)),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildTimelineEntry(
    BuildContext context,
    WorkAppState work,
    WorkSessionController? controller,
    WorkNode activeNode,
    WorkTimelineEntry entry,
    bool hasPermanentInspector,
  ) => switch (entry) {
    UserPromptEntry() => WorkUserPromptBubble(
      entry: entry,
      onCancelQueued: entry.queuedOffline && entry.clientMsgId != null && controller != null
          ? () => unawaited(controller.cancelQueuedCommand(entry.clientMsgId!))
          : null,
    ),
    ReasoningEntry() => WorkReasoningTile(entry: entry),
    AssistantMessageEntry() => WorkAssistantMessageCard(
      entry: entry,
      nodeName: activeNode.name,
      engineId: activeNode.defaultEngineId,
    ),
    ExplorationGroupEntry() => ExplorationGroupCard(group: entry.group),
    ToolCallEntry() => WorkShellCard(call: entry.call),
    ApprovalEntry() => ApprovalInlineCard(
      request: entry.request,
      onOpenL3: controller == null
          ? null
          : () =>
                unawaited(showL3ApprovalSheet(context, request: entry.request, onRespond: controller.respondApproval)),
    ),
    DiffSummaryEntry() => WorkDiffSummaryCard(
      entry: entry,
      onReviewDiff: (files, path) => unawaited(_openDiffReviewer(work, controller, files, path, hasPermanentInspector)),
      onRollbackCheckpoint: (cpId) => unawaited(_rollbackCheckpoint(work, controller, cpId)),
    ),
    ArtifactEntry() => WorkArtifactCard(artifact: entry.artifact),
    PreviewPortEntry() => WorkPreviewPortCard(preview: entry.preview),
    SystemNoticeEntry() => WorkSystemNoticeCard(entry: entry),
    AgentActivityEntry() => WorkAgentActivityCard(
      entry: entry,
      onTap: () => unawaited(showAgentsInspectorSheet(context, work: work, controller: controller)),
    ),
  };

  Widget _buildInspectorPane({
    required BuildContext context,
    required WorkAppState work,
    required WorkSessionController? controller,
    required WorkNode node,
    required String workspaceId,
    required bool isNoProject,
    required List<WorkDiffFile> diffs,
    required String terminalOutput,
    required bool isRunning,
    required double topPadding,
  }) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);
    final transport = work.transportForNode(node.id);

    return ColoredBox(
      color: scheme.surface.withValues(alpha: 0.96),
      child: Column(
        key: const ValueKey('work-inspector-pane'),
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SizedBox(height: topPadding),
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 4, 12, 6),
            child: SegmentedButton<int>(
              key: const ValueKey('work-inspector-tabs'),
              style: ButtonStyle(visualDensity: VisualDensity.compact, tapTargetSize: MaterialTapTargetSize.shrinkWrap),
              segments: [
                ButtonSegment(
                  value: 0,
                  icon: const Icon(Icons.difference_outlined, size: 15),
                  label: Text(diffs.isEmpty ? 'Diff' : 'Diff (${diffs.length})', style: const TextStyle(fontSize: 12)),
                ),
                ButtonSegment(
                  value: 1,
                  icon: const Icon(Icons.account_tree_outlined, size: 15),
                  label: Text(t('文件', 'Files'), style: const TextStyle(fontSize: 12)),
                ),
                ButtonSegment(
                  value: 2,
                  icon: const Icon(Icons.terminal_rounded, size: 15),
                  label: Text(t('终端', 'Terminal'), style: const TextStyle(fontSize: 12)),
                ),
              ],
              selected: {_inspectorTab},
              onSelectionChanged: (set) => setState(() => _inspectorTab = set.first),
            ),
          ),
          const Divider(height: 1),
          Expanded(
            child: switch (_inspectorTab) {
              0 => DiffReviewerView(
                files: diffs,
                initialPath: _selectedDiffPath,
                onRevertHunk: transport == null
                    ? null
                    : (path, hunkIndex) => transport.revertHunk(workspaceId, path: path, hunkIndex: hunkIndex),
                onRefresh: transport == null ? null : () => transport.gitDiff(workspaceId),
                onSendReviewFeedback: (prompt) => _sendReviewFeedback(work, prompt),
                onOpenGitWorkflow: isNoProject
                    ? null
                    : () => unawaited(showGitWorkflowSheet(context, work, workspaceId)),
              ),
              1 => FileTreePane(
                workspaceId: workspaceId,
                transport: transport,
                onMentionFile: (path) {
                  _composerKey.currentState?.appendSnippet('@$path ');
                  if (_inspectorOpen) setState(() => _inspectorOpen = false);
                },
              ),
              _ => _buildTerminalPane(context, controller, terminalOutput, isRunning, mew),
            },
          ),
        ],
      ),
    );
  }

  Widget _buildTerminalPane(
    BuildContext context,
    WorkSessionController? controller,
    String terminalOutput,
    bool isRunning,
    MewThemeColors mew,
  ) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 8, 8, 4),
          child: Row(
            children: [
              Text(
                t('远端终端流', 'Remote Terminal Log'),
                style: theme.textTheme.labelMedium?.copyWith(fontWeight: FontWeight.w700),
              ),
              const Spacer(),
              if (terminalOutput.isNotEmpty)
                IconButton(
                  tooltip: t('复制终端输出', 'Copy terminal output'),
                  visualDensity: VisualDensity.compact,
                  iconSize: 17,
                  onPressed: () => unawaited(copyText(context, terminalOutput)),
                  icon: const Icon(Icons.copy_rounded),
                ),
            ],
          ),
        ),
        Expanded(
          child: Container(
            margin: const EdgeInsets.fromLTRB(12, 0, 12, 10),
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: mew.codeSurface,
              borderRadius: MewRadius.rSm,
              border: Border.all(color: mew.cardBorder),
            ),
            child: terminalOutput.isEmpty
                ? Center(
                    child: Text(
                      t('暂无终端输出', 'No terminal output yet'),
                      style: theme.textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
                    ),
                  )
                : SingleChildScrollView(
                    child: SelectableText(
                      terminalOutput,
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
        if (controller != null && isRunning)
          Padding(
            padding: EdgeInsets.fromLTRB(12, 0, 12, 12 + MediaQuery.paddingOf(context).bottom),
            child: Row(
              children: [
                Expanded(
                  child: TextField(
                    controller: _terminalInputCtrl,
                    autofocus: false,
                    style: const TextStyle(fontFamily: 'monospace', fontSize: 12.5),
                    decoration: InputDecoration(
                      isDense: true,
                      hintText: t('向 PTY 发送标准输入…', 'Send stdin to remote PTY…'),
                      contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
                      border: OutlineInputBorder(borderRadius: MewRadius.rPill),
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                FilledButton.tonal(
                  onPressed: () async {
                    final raw = _terminalInputCtrl.text;
                    if (raw.isEmpty) return;
                    _terminalInputCtrl.clear();
                    await controller.sendTerminalInput('default', '$raw\n');
                  },
                  child: Text(t('发送', 'Send')),
                ),
              ],
            ),
          ),
      ],
    );
  }
}

const Color _kTelemetryBypassTint = Color(0xFFD9532F);

class _WorkTelemetryBar extends StatelessWidget {
  const _WorkTelemetryBar({
    required this.approvalPolicy,
    required this.executionTier,
    required this.activeAgentCount,
    required this.isRunning,
    required this.skillCount,
    required this.filesChanged,
    required this.additions,
    required this.deletions,
    required this.gitBranch,
    required this.showGitPill,
    required this.onPolicyChanged,
    required this.onOpenAgents,
    required this.onOpenSkills,
    required this.onOpenDiff,
    required this.onOpenGit,
  });

  final WorkApprovalPolicy approvalPolicy;
  final WorkExecutionTier executionTier;
  final int activeAgentCount;
  final bool isRunning;
  final int skillCount;
  final int filesChanged;
  final int additions;
  final int deletions;
  final String gitBranch;
  final bool showGitPill;
  final ValueChanged<WorkApprovalPolicy> onPolicyChanged;
  final VoidCallback onOpenAgents;
  final VoidCallback onOpenSkills;
  final VoidCallback onOpenDiff;
  final VoidCallback onOpenGit;

  Future<void> _handlePolicySelected(BuildContext context, WorkApprovalPolicy policy) async {
    if (policy == approvalPolicy) return;
    if (policy == WorkApprovalPolicy.fullBypass) {
      FocusManager.instance.primaryFocus?.unfocus();
      final ok = await confirm(
        context,
        t('启用「完全放行」模式？', 'Enable Full Bypass mode?'),
        message: t(
          '警告：L0–L3 所有文件修改、Shell 命令和危险操作都将直接自动执行，不再弹窗审批。请仅在受信任的隔离环境中使用。',
          'Warning: All L0–L3 file edits and commands will execute automatically without asking for approval. Use only in trusted isolated environments.',
        ),
        ok: t('确认完全放行', 'Enable Full Bypass'),
        destructive: true,
      );
      if (!ok || !context.mounted) return;
    }
    onPolicyChanged(policy);
  }

  List<MewDropdownOption<WorkApprovalPolicy>> _policyOptions(ColorScheme scheme, MewThemeColors mew) => [
    MewDropdownOption(
      value: WorkApprovalPolicy.plan,
      label: t('规划', 'Plan'),
      subtitle: t('仅分析与生成计划，不改动文件', 'Plan only without editing files'),
      icon: Icons.architecture_rounded,
      accentColor: scheme.tertiary,
    ),
    MewDropdownOption(
      value: WorkApprovalPolicy.ask,
      label: t('审批', 'Ask'),
      subtitle: t('L0 只读放行，L1–L3 需确认（推荐）', 'Auto L0; confirm L1–L3'),
      icon: Icons.verified_user_outlined,
      accentColor: scheme.primary,
    ),
    MewDropdownOption(
      value: WorkApprovalPolicy.sandboxAuto,
      label: t('自动', 'Auto'),
      subtitle: t('沙盒放行 L0–L1，高危仍审批', 'Auto L0–L1 inside sandbox'),
      icon: Icons.bolt_rounded,
      accentColor: mew.success,
    ),
    MewDropdownOption(
      value: WorkApprovalPolicy.fullBypass,
      label: t('完全放行', 'Full Bypass'),
      subtitle: t('L0–L3 全部自动执行，不弹窗审批', 'Auto-run L0–L3 without prompting'),
      icon: Icons.gpp_maybe_rounded,
      badge: t('高危', 'Risk'),
      accentColor: _kTelemetryBypassTint,
      dividerBefore: true,
    ),
  ];

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);
    final dark = theme.brightness == Brightness.dark;
    final isUltra = executionTier == WorkExecutionTier.ultra;
    const ultraAccent = Color(0xFFB35F2C);
    final policyTint = switch (approvalPolicy) {
      WorkApprovalPolicy.plan => scheme.tertiary,
      WorkApprovalPolicy.ask => scheme.primary,
      WorkApprovalPolicy.sandboxAuto => mew.success,
      WorkApprovalPolicy.fullBypass => _kTelemetryBypassTint,
    };
    final agentLabel = isUltra
        ? (activeAgentCount > 0 ? t('✦ $activeAgentCount 智能体', '✦ $activeAgentCount agents') : t('✦ 智能体', '✦ Agents'))
        : (activeAgentCount > 0 ? t('智能体 ($activeAgentCount)', 'Agents ($activeAgentCount)') : t('智能体', 'Agents'));
    final showPulse = activeAgentCount > 0 || (isRunning && isUltra);

    return SizedBox(
      key: const ValueKey('work-telemetry-bar'),
      height: 38,
      child: SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.fromLTRB(12, 0, 12, 6),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            // 1. Approval Policy Pill
            MewDropdownButton<WorkApprovalPolicy>(
              key: const ValueKey('work-policy-pill'),
              value: approvalPolicy,
              options: _policyOptions(scheme, mew),
              compact: true,
              tint: policyTint,
              title: t('审批策略', 'Approval policy'),
              maxPopoverWidth: 268,
              onChanged: (policy) => unawaited(_handlePolicySelected(context, policy)),
            ),
            const SizedBox(width: 6),
            // 2. Subagents Count Pill
            Material(
              color: isUltra ? ultraAccent.withValues(alpha: dark ? 0.22 : 0.13) : mew.glassSurface,
              shape: StadiumBorder(
                side: BorderSide(color: isUltra ? ultraAccent.withValues(alpha: 0.50) : mew.cardBorder, width: 0.8),
              ),
              clipBehavior: Clip.antiAlias,
              child: InkWell(
                key: const ValueKey('work-agents-pill'),
                onTap: onOpenAgents,
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      if (showPulse) ...[
                        _PulsingDot(color: isUltra ? ultraAccent : mew.success),
                        const SizedBox(width: 5),
                      ] else ...[
                        Icon(Icons.hub_outlined, size: 13.5, color: isUltra ? ultraAccent : scheme.onSurfaceVariant),
                        const SizedBox(width: 4),
                      ],
                      Text(
                        agentLabel,
                        style: theme.textTheme.labelSmall?.copyWith(
                          fontWeight: FontWeight.w700,
                          color: isUltra ? (dark ? const Color(0xFFF0AD7A) : ultraAccent) : scheme.onSurface,
                          fontFeatures: const [FontFeature.tabularFigures()],
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
            const SizedBox(width: 6),
            // 3. Skills Pill
            Material(
              color: mew.glassSurface,
              shape: StadiumBorder(side: BorderSide(color: mew.cardBorder, width: 0.8)),
              clipBehavior: Clip.antiAlias,
              child: InkWell(
                key: const ValueKey('work-skills-pill'),
                onTap: onOpenSkills,
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(Icons.auto_fix_high_rounded, size: 13.5, color: scheme.primary),
                      const SizedBox(width: 4),
                      Text(
                        t('技能 ($skillCount)', 'Skills ($skillCount)'),
                        style: theme.textTheme.labelSmall?.copyWith(
                          fontWeight: FontWeight.w600,
                          color: scheme.onSurface,
                          fontFeatures: const [FontFeature.tabularFigures()],
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
            const SizedBox(width: 6),
            // 4. Modified Files & Lines Pill
            Material(
              color: filesChanged > 0 || additions > 0 || deletions > 0
                  ? scheme.primary.withValues(alpha: 0.09)
                  : mew.glassSurface,
              shape: StadiumBorder(
                side: BorderSide(
                  color: filesChanged > 0 || additions > 0 || deletions > 0
                      ? scheme.primary.withValues(alpha: 0.32)
                      : mew.cardBorder,
                  width: 0.8,
                ),
              ),
              clipBehavior: Clip.antiAlias,
              child: InkWell(
                key: const ValueKey('work-diff-stats-pill'),
                onTap: onOpenDiff,
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(Icons.difference_outlined, size: 13.5, color: scheme.primary),
                      const SizedBox(width: 4),
                      Text(
                        t('$filesChanged 文件', '$filesChanged files'),
                        style: theme.textTheme.labelSmall?.copyWith(
                          fontWeight: FontWeight.w600,
                          color: scheme.onSurface,
                          fontFeatures: const [FontFeature.tabularFigures()],
                        ),
                      ),
                      const SizedBox(width: 5),
                      Text(
                        '+$additions',
                        style: theme.textTheme.labelSmall?.copyWith(
                          color: mew.success,
                          fontWeight: FontWeight.w800,
                          fontFeatures: const [FontFeature.tabularFigures()],
                        ),
                      ),
                      const SizedBox(width: 3),
                      Text(
                        '-$deletions',
                        style: theme.textTheme.labelSmall?.copyWith(
                          color: scheme.error,
                          fontWeight: FontWeight.w800,
                          fontFeatures: const [FontFeature.tabularFigures()],
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
            if (showGitPill) ...[
              const SizedBox(width: 6),
              // 5. Git / GitHub Pill
              Material(
                color: mew.glassSurface,
                shape: StadiumBorder(side: BorderSide(color: mew.cardBorder, width: 0.8)),
                clipBehavior: Clip.antiAlias,
                child: InkWell(
                  key: const ValueKey('work-git-pill'),
                  onTap: onOpenGit,
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          '⎇ ${gitBranch.isNotEmpty ? gitBranch : 'main'} · ${t('提交/PR', 'Commit/PR')}',
                          style: theme.textTheme.labelSmall?.copyWith(
                            fontWeight: FontWeight.w600,
                            color: scheme.onSurface,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _PulsingDot extends StatefulWidget {
  const _PulsingDot({required this.color});

  final Color color;

  @override
  State<_PulsingDot> createState() => _PulsingDotState();
}

class _PulsingDotState extends State<_PulsingDot> with SingleTickerProviderStateMixin {
  late final AnimationController _ctrl = AnimationController(vsync: this, duration: const Duration(milliseconds: 1100));

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (MewMotion.reduceMotion(context)) {
      _ctrl.stop();
      _ctrl.value = 1;
    } else if (!_ctrl.isAnimating) {
      unawaited(_ctrl.repeat(reverse: true));
    }
  }

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => FadeTransition(
    opacity: _ctrl.drive(Tween<double>(begin: 0.35, end: 1.0)),
    child: Container(
      width: 7,
      height: 7,
      decoration: BoxDecoration(color: widget.color, shape: BoxShape.circle),
    ),
  );
}

class _HydratingHistoryCard extends StatelessWidget {
  const _HydratingHistoryCard({required this.nodeName});

  final String nodeName;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: MewCard(
          key: const ValueKey('work-hydrating-card'),
          borderRadius: MewRadius.rLg,
          padding: const EdgeInsets.symmetric(horizontal: 22, vertical: 20),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              SizedBox(
                width: 18,
                height: 18,
                child: CircularProgressIndicator(strokeWidth: 2.2, color: scheme.primary),
              ),
              const SizedBox(width: 12),
              Flexible(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      t('正在从云电脑同步完整历史记录…', 'Syncing full history from remote node…'),
                      style: theme.textTheme.bodyMedium?.copyWith(fontWeight: FontWeight.w600),
                    ),
                    if (nodeName.isNotEmpty)
                      Text(nodeName, style: theme.textTheme.labelSmall?.copyWith(color: scheme.onSurfaceVariant)),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _LiveUpdateBanner extends StatelessWidget {
  const _LiveUpdateBanner({required this.progress, required this.onDismiss});

  final WorkUpdateProgress progress;
  final VoidCallback onDismiss;

  String _stageLabel(String stage) => switch (stage.trim().toLowerCase()) {
    'checking' => t('检查中', 'Checking'),
    'downloading' => t('下载中', 'Downloading'),
    'verifying' => t('校验中', 'Verifying'),
    'extracting' => t('解压中', 'Extracting'),
    'draining' => t('排空任务', 'Draining'),
    'switching' => t('切换版本', 'Switching'),
    'restarting' => t('正在重启', 'Restarting'),
    'uploading_from_phone' => t('上传中', 'Uploading'),
    'completed' || 'updated' || 'confirmed' => t('已完成', 'Completed'),
    'failed' || 'error' => t('失败', 'Failed'),
    'rolled_back' => t('已回滚', 'Rolled back'),
    _ => stage.trim(),
  };

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);
    final pct = (progress.progress.clamp(0.0, 1.0) * 100).round();
    final cleanVer = formatCleanWorkVersion(progress.version);
    final verSuffix = cleanVer.isNotEmpty ? ' $cleanVer' : '';

    final isSuccess = progress.isSuccess;
    final isFailure = progress.isFailure;
    final accent = isSuccess ? mew.success : (isFailure ? scheme.error : scheme.primary);
    final label = isSuccess
        ? t('已更新至$verSuffix', 'Updated to$verSuffix')
        : isFailure
        ? (progress.error.trim().isNotEmpty ? progress.error.trim() : t('服务器更新失败', 'Server update failed'))
        : t('正在更新服务器$verSuffix · $pct%', 'Updating server$verSuffix · $pct%');

    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 0, 12, 6),
      child: Container(
        key: const ValueKey('work-live-update-banner'),
        padding: const EdgeInsets.fromLTRB(12, 8, 6, 8),
        decoration: BoxDecoration(
          color: accent.withValues(alpha: 0.11),
          borderRadius: MewRadius.rMd,
          border: Border.all(color: accent.withValues(alpha: 0.34), width: 0.8),
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              crossAxisAlignment: isFailure ? CrossAxisAlignment.start : CrossAxisAlignment.center,
              children: [
                if (isSuccess)
                  Icon(Icons.check_circle_rounded, size: 16, color: accent)
                else if (isFailure)
                  Padding(
                    padding: const EdgeInsets.only(top: 1),
                    child: Icon(Icons.error_outline_rounded, size: 16, color: accent),
                  )
                else
                  SizedBox(width: 13, height: 13, child: CircularProgressIndicator(strokeWidth: 2, color: accent)),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    label,
                    maxLines: isFailure ? 3 : 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.labelSmall?.copyWith(
                      fontWeight: FontWeight.w700,
                      color: scheme.onSurface,
                      height: isFailure ? 1.3 : null,
                      fontFeatures: const [FontFeature.tabularFigures()],
                    ),
                  ),
                ),
                if (!isSuccess && !isFailure && progress.stage.trim().isNotEmpty) ...[
                  const SizedBox(width: 6),
                  Text(
                    _stageLabel(progress.stage),
                    style: theme.textTheme.labelSmall?.copyWith(color: scheme.onSurfaceVariant, fontSize: 10.2),
                  ),
                ],
                IconButton(
                  key: const ValueKey('work-live-update-dismiss'),
                  tooltip: t('关闭提示', 'Dismiss'),
                  visualDensity: VisualDensity.compact,
                  constraints: const BoxConstraints.tightFor(width: 26, height: 26),
                  padding: EdgeInsets.zero,
                  iconSize: 15,
                  onPressed: onDismiss,
                  icon: Icon(Icons.close_rounded, color: scheme.onSurfaceVariant),
                ),
              ],
            ),
            if (!isSuccess && !isFailure) ...[
              const SizedBox(height: 6),
              Padding(
                padding: const EdgeInsets.only(right: 6),
                child: ClipRRect(
                  borderRadius: MewRadius.rPill,
                  child: LinearProgressIndicator(
                    minHeight: 4,
                    value: progress.progress > 0 ? progress.progress.clamp(0.0, 1.0) : null,
                    backgroundColor: accent.withValues(alpha: 0.15),
                    color: accent,
                  ),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _VersionMismatchBanner extends StatelessWidget {
  const _VersionMismatchBanner({
    required this.assessment,
    required this.onUpgrade,
    required this.onOpenSettings,
    required this.onDownloadClient,
    required this.onDismiss,
  });

  final WorkVersionAssessment assessment;
  final VoidCallback onUpgrade;
  final VoidCallback onOpenSettings;
  final VoidCallback onDownloadClient;
  final VoidCallback onDismiss;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);
    final isServerUpgrade = assessment.canUpgradeServer;
    final accent = assessment.kind == WorkVersionMismatchKind.serverOutdatedForClient ? mew.warning : scheme.primary;
    final icon = assessment.kind == WorkVersionMismatchKind.serverOutdatedForClient
        ? Icons.system_update_alt_rounded
        : Icons.info_outline_rounded;

    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 0, 12, 6),
      child: Container(
        key: const ValueKey('work-version-mismatch-banner'),
        padding: const EdgeInsets.fromLTRB(12, 7, 6, 7),
        decoration: BoxDecoration(
          color: accent.withValues(alpha: 0.11),
          borderRadius: MewRadius.rMd,
          border: Border.all(color: accent.withValues(alpha: 0.34), width: 0.8),
        ),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(
              padding: const EdgeInsets.only(top: 2),
              child: Icon(icon, size: 16, color: accent),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    t(assessment.summaryZh, assessment.summaryEn),
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.labelSmall?.copyWith(
                      color: scheme.onSurface,
                      fontWeight: FontWeight.w600,
                      height: 1.3,
                    ),
                  ),
                  const SizedBox(height: 5),
                  Wrap(
                    spacing: 6,
                    runSpacing: 4,
                    children: [
                      if (isServerUpgrade) ...[
                        _BannerActionButton(
                          key: const ValueKey('work-version-upgrade-btn'),
                          label: t('立即更新', 'Update now'),
                          color: accent,
                          filled: true,
                          onTap: onUpgrade,
                        ),
                        _BannerActionButton(
                          key: const ValueKey('work-version-settings-btn'),
                          label: t('设置', 'Settings'),
                          color: accent,
                          onTap: onOpenSettings,
                        ),
                      ] else
                        _BannerActionButton(
                          key: const ValueKey('work-version-download-btn'),
                          label: t('前往下载', 'Download'),
                          color: accent,
                          filled: true,
                          onTap: onDownloadClient,
                        ),
                    ],
                  ),
                ],
              ),
            ),
            IconButton(
              key: const ValueKey('work-version-dismiss-btn'),
              tooltip: t('忽略提示', 'Dismiss'),
              visualDensity: VisualDensity.compact,
              constraints: const BoxConstraints.tightFor(width: 28, height: 28),
              padding: EdgeInsets.zero,
              iconSize: 16,
              onPressed: onDismiss,
              icon: Icon(Icons.close_rounded, color: scheme.onSurfaceVariant),
            ),
          ],
        ),
      ),
    );
  }
}

class _BannerActionButton extends StatelessWidget {
  const _BannerActionButton({
    super.key,
    required this.label,
    required this.color,
    required this.onTap,
    this.filled = false,
  });

  final String label;
  final Color color;
  final VoidCallback onTap;
  final bool filled;

  @override
  Widget build(BuildContext context) => Material(
    color: filled ? color.withValues(alpha: 0.18) : Colors.transparent,
    shape: StadiumBorder(
      side: BorderSide(color: color.withValues(alpha: filled ? 0.45 : 0.30), width: 0.8),
    ),
    clipBehavior: Clip.antiAlias,
    child: InkWell(
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 3),
        child: Text(
          label,
          style: Theme.of(context).textTheme.labelSmall
              ?.copyWith(fontSize: 10.8, fontWeight: FontWeight.w700, color: color, height: 1.2),
        ),
      ),
    ),
  );
}

class _ConnectionBanner extends StatelessWidget {
  const _ConnectionBanner({required this.state, this.error, required this.onReconnect});

  final WorkConnectionState state;
  final String? error;
  final VoidCallback onReconnect;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final mew = MewThemeColors.of(context);
    final isError = state == WorkConnectionState.error;
    final color = isError ? scheme.error : mew.warning;
    final label = switch (state) {
      WorkConnectionState.degradedSse => t('当前通过 SSE 降级通道连接，实时性略降', 'Connected via SSE fallback channel'),
      WorkConnectionState.connecting ||
      WorkConnectionState.handshaking ||
      WorkConnectionState.reconnecting => t('正在重连远端工作节点…', 'Reconnecting to remote node…'),
      WorkConnectionState.error => error?.isNotEmpty == true ? error! : t('连接异常，请重试', 'Connection error'),
      _ => t('节点当前离线，指令将暂存本地队列', 'Node offline; commands queue locally'),
    };

    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 0, 12, 6),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
        decoration: BoxDecoration(
          color: color.withValues(alpha: 0.11),
          borderRadius: MewRadius.rPill,
          border: Border.all(color: color.withValues(alpha: 0.32), width: 0.8),
        ),
        child: Row(
          children: [
            Icon(isError ? Icons.wifi_off_rounded : Icons.sync_problem_rounded, size: 15, color: color),
            const SizedBox(width: 7),
            Expanded(
              child: Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: Theme.of(context).textTheme.labelSmall?.copyWith(color: scheme.onSurface),
              ),
            ),
            if (state != WorkConnectionState.degradedSse)
              InkWell(
                onTap: onReconnect,
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                  child: Text(
                    t('重连', 'Reconnect'),
                    style: Theme.of(context).textTheme.labelSmall?.copyWith(color: color, fontWeight: FontWeight.w700),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

class _WorkEmptySessionStage extends StatelessWidget {
  const _WorkEmptySessionStage({required this.node, required this.workspacePath, required this.onPickStarter});

  final WorkNode node;
  final String workspacePath;
  final ValueChanged<String> onPickStarter;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final starters = [
      (Icons.architecture_rounded, t('梳理当前仓库核心架构并生成模块说明', 'Map the repository architecture and list core modules')),
      (Icons.science_outlined, t('运行测试套件并定位修复失败的测试用例', 'Run the test suite and fix failing tests')),
      (
        Icons.rate_review_outlined,
        t('审查最近提交的代码并指出潜在并发或安全隐患', 'Review recent commits for concurrency or security risks'),
      ),
    ];

    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.symmetric(horizontal: 22, vertical: 16),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 460),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              IconBadge(Icons.terminal_rounded, size: 62, iconSize: 28, color: scheme.primary),
              const SizedBox(height: 14),
              Text(node.name, style: theme.textTheme.titleLarge?.copyWith(fontWeight: FontWeight.w800)),
              const SizedBox(height: 4),
              Text(
                workspacePath.isEmpty ? '${node.address}:${node.port}' : workspacePath,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
              ),
              const SizedBox(height: 10),
              Wrap(
                spacing: 6,
                runSpacing: 6,
                alignment: WrapAlignment.center,
                children: [
                  MewPillBadge(label: node.securityTier.wire, icon: Icons.shield_outlined, compact: true),
                  if (node.codexVersion.isNotEmpty)
                    MewPillBadge(label: 'Codex ${node.codexVersion}', icon: Icons.code_rounded, compact: true),
                ],
              ),
              const SizedBox(height: 22),
              for (var i = 0; i < starters.length; i++)
                Padding(
                  padding: const EdgeInsets.only(bottom: 8),
                  child: MewCard(
                    borderRadius: MewRadius.rMd,
                    onTap: () => onPickStarter(starters[i].$2),
                    padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
                    child: Row(
                      children: [
                        Icon(starters[i].$1, size: 18, color: scheme.primary),
                        const SizedBox(width: 11),
                        Expanded(
                          child: Text(
                            starters[i].$2,
                            style: theme.textTheme.bodyMedium?.copyWith(fontWeight: FontWeight.w500),
                          ),
                        ),
                        Icon(Icons.arrow_forward_rounded, size: 16, color: scheme.onSurfaceVariant),
                      ],
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}
