import 'dart:async';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../core/i18n.dart';
import '../../state/settings_store.dart';
import '../../work/work.dart';
import '../chat/chat_drawer.dart';
import '../chat/map_swipe.dart';
import '../chat/model_picker.dart';
import '../theme.dart';
import '../widgets/common.dart';
import '../widgets/motion.dart';
import 'approval_dock.dart';
import 'diff_reviewer_sheet.dart';
import 'file_tree_pane.dart';
import 'mission_plan_pill.dart';
import 'work_composer.dart';
import 'work_header.dart';
import 'work_node_detail_page.dart';
import 'work_onboarding_card.dart';
import 'work_tool_cards.dart';

/// Main Antigravity ("哈基米") agentic workspace stage for MewHub v2.0.0.
///
/// Adapts across three responsive form factors:
/// - Phone portrait (`<600dp`): single-column timeline + sticky [MissionPlanPill]
///   + floating [ApprovalDock]/[WorkComposer], with [MapSwipe] left-swipe
///   revealing the full-screen Work Inspector (Diff / Files / Terminal).
/// - Landscape / foldable (`600–899dp`): 55/45 split Timeline + Inspector.
/// - Tablet / desktop (`>=900dp`): embedded dual-mode [ChatDrawer] + Timeline
///   + permanent right-side Inspector.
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
    final controller = await _ensureActiveController(work);
    if (controller == null) {
      if (mounted) toast(context, t('请先连接一个远端工作节点', 'Please connect a remote work node first'), error: true);
      return;
    }
    await controller.sendTurn(prompt);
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
    final workspaceId = controller?.session.workspacePath ?? node?.defaultWorkspace ?? '.';
    await showDiffReviewerSheet(
      context,
      files: files,
      initialPath: initialPath,
      onRevertHunk: transport == null
          ? null
          : (path, hunkIndex) => transport.revertHunk(workspaceId, path: path, hunkIndex: hunkIndex),
      onRefresh: transport == null ? null : () => transport.gitDiff(workspaceId),
      onSendReviewFeedback: (prompt) => _sendReviewFeedback(work, prompt),
    );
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
                  t('按风险级别立即停止远端代理任务：', 'Choose termination severity for the remote agent:'),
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
    List<WorkWorkspaceInfo> workspaces = const [];
    if (transport != null && transport.isConnected) {
      try {
        workspaces = await transport.listWorkspaces();
      } catch (_) {}
    }
    if (!mounted) return;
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
              Text(
                t('远端节点', 'Remote Node'),
                style: Theme.of(ctx).textTheme.labelMedium?.copyWith(color: Theme.of(ctx).colorScheme.primary),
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
                    avatar: const Icon(Icons.add_rounded, size: 16),
                    label: Text(t('管理节点', 'Manage')),
                    onPressed: () {
                      Navigator.pop(ctx);
                      unawaited(Navigator.of(context).pushNamed('/work/nodes'));
                    },
                  ),
                ],
              ),
              if (workspaces.isNotEmpty) ...[
                const SizedBox(height: 14),
                Text(
                  t('工作目录（点击新建任务）', 'Workspaces (tap to start task)'),
                  style: Theme.of(ctx).textTheme.labelMedium?.copyWith(color: Theme.of(ctx).colorScheme.primary),
                ),
                const SizedBox(height: 6),
                for (final ws in workspaces)
                  ListTile(
                    dense: true,
                    shape: RoundedRectangleBorder(borderRadius: MewRadius.rSm),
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
              ],
              const SizedBox(height: 12),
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
    switch (action) {
      case 'inspector':
        if (!wideSplit) {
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

  @override
  Widget build(BuildContext context) {
    final work = context.watch<WorkAppState>();
    final settings = context.watch<SettingsStore>().value;
    _consumeHandoffIfAny(work);

    final width = MediaQuery.sizeOf(context).width;
    final isTablet = width >= 900;
    final isLandscapeSplit = width >= 600 && width < 900;
    final hasPermanentInspector = isTablet || isLandscapeSplit;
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
          onContextTap: () => unawaited(Navigator.of(context).pushNamed('/work/pair')),
          onSwitchToChat: () => work.setMode(AppWorkspaceMode.chat),
          onNewSession: () => unawaited(Navigator.of(context).pushNamed('/work/pair')),
          onMenu: (a) => unawaited(_handleHeaderMenu(work, null, a, hasPermanentInspector)),
        ),
        body: const WorkOnboardingCard(),
      );
      final wrapped = AmbientBackground(child: emptyScaffold);
      if (!isTablet) return wrapped;
      return Row(
        children: [
          const SizedBox(width: 320, child: ChatDrawer(embedded: true)),
          VerticalDivider(width: 1, color: Theme.of(context).colorScheme.outlineVariant),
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
        final workspacePath = session?.workspacePath ?? activeNode?.defaultWorkspace ?? '.';
        final workspaceLabel = workspacePath.split('/').where((s) => s.isNotEmpty).lastOrNull ?? workspacePath;
        final approvalPolicy = session?.approvalPolicy ?? activeNode?.defaultApprovalPolicy ?? WorkApprovalPolicy.ask;

        final header = WorkHeader(
          title: session?.title ?? '',
          nodeName: activeNode?.name ?? '',
          workspaceLabel: workspaceLabel,
          gitBranch: session?.gitBranch ?? '',
          connectionState: connState,
          hasSession: session != null,
          inInspector: !hasPermanentInspector && _inspectorOpen,
          diffCount: diffs.length,
          isRunning: isRunning,
          onDrawer: isTablet
              ? null
              : () {
                  _dismissFocus();
                  _scaffoldKey.currentState?.openDrawer();
                },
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
          onSwitchToChat: () {
            _dismissFocus();
            work.setMode(AppWorkspaceMode.chat);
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
          sessionState: sessionState,
          isRunning: isRunning,
          approvalPolicy: approvalPolicy,
          hasPermanentInspector: hasPermanentInspector,
          sendOnEnter: settings.display.sendOnEnter,
        );

        final inspectorPane = _buildInspectorPane(
          context: context,
          work: work,
          controller: controller,
          node: activeNode,
          workspaceId: workspacePath,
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
              VerticalDivider(width: 1, color: Theme.of(context).colorScheme.outlineVariant),
              Expanded(flex: 42, child: inspectorPane),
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
            const SizedBox(width: 320, child: ChatDrawer(embedded: true)),
            VerticalDivider(width: 1, color: Theme.of(context).colorScheme.outlineVariant),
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
    required WorkSessionState sessionState,
    required bool isRunning,
    required WorkApprovalPolicy approvalPolicy,
    required bool hasPermanentInspector,
    required bool sendOnEnter,
  }) {
    final topInset = MediaQuery.paddingOf(context).top + kToolbarHeight + 8;

    return GestureDetector(
      behavior: HitTestBehavior.translucent,
      onTap: _dismissFocus,
      child: Column(
        children: [
          SizedBox(height: topInset),
          if (!isOnline || connState == WorkConnectionState.degradedSse)
            _ConnectionBanner(
              state: connState,
              error: work.connectionErrorFor(activeNode.id),
              onReconnect: () => unawaited(work.connectNode(activeNode.id)),
            ),
          MissionPlanPill(
            steps: planSteps,
            sessionState: sessionState,
            startedAt: controller?.session.updatedAt,
            onSteer: isRunning ? (text) => _steerTurn(work, text) : null,
          ),
          Expanded(
            child: entries.isEmpty
                ? _WorkEmptySessionStage(
                    node: activeNode,
                    workspacePath: controller?.session.workspacePath ?? activeNode.defaultWorkspace,
                    onPickStarter: (prompt) => _composerKey.currentState?.setText(prompt),
                  )
                : ListView.builder(
                    key: ValueKey('work-timeline-${controller?.session.id ?? 'none'}'),
                    controller: _timelineScroll,
                    keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
                    padding: const EdgeInsets.fromLTRB(14, 6, 14, 14),
                    itemCount: entries.length,
                    itemBuilder: (context, index) =>
                        _buildTimelineEntry(context, work, controller, entries[index], hasPermanentInspector),
                  ),
          ),
          if (pendingApprovals.isNotEmpty && controller != null)
            ApprovalDock(approvals: pendingApprovals, onRespond: controller.respondApproval),
          WorkComposer(
            key: _composerKey,
            isRunning: isRunning,
            isOnline: isOnline,
            approvalPolicy: approvalPolicy,
            modelLabel: _resolveModelDisplay(context, controller, activeNode),
            pendingOutbox: outbox,
            diffCount: diffs.length,
            sendOnEnter: sendOnEnter,
            onSend: (text) => _sendPrompt(work, text),
            onSteer: (text) => _steerTurn(work, text),
            onKillSwitch: () => unawaited(_showKillSwitchSheet(work, controller)),
            onPolicyChanged: (policy) {
              if (controller != null) {
                unawaited(controller.updateApprovalPolicy(policy));
              } else {
                unawaited(work.saveNode(activeNode.copyWith(defaultApprovalPolicy: policy)));
              }
            },
            onPickModel: () => unawaited(_pickModel(work, controller)),
            onFlushOutbox: controller == null ? null : () => unawaited(controller.flushOutbox()),
            onCancelOutbox: controller == null ? null : (id) => unawaited(controller.cancelQueuedCommand(id)),
            onOpenInspector: hasPermanentInspector ? null : () => setState(() => _inspectorOpen = true),
          ),
        ],
      ),
    );
  }

  Widget _buildTimelineEntry(
    BuildContext context,
    WorkAppState work,
    WorkSessionController? controller,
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
    AssistantMessageEntry() => WorkAssistantMessageCard(entry: entry),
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
  };

  Widget _buildInspectorPane({
    required BuildContext context,
    required WorkAppState work,
    required WorkSessionController? controller,
    required WorkNode node,
    required String workspaceId,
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
