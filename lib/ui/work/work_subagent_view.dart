import 'dart:async';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../core/i18n.dart';
import '../../state/settings_store.dart';
import '../../work/work.dart';
import '../theme.dart';
import '../widgets/common.dart';
import '../widgets/markdown_view.dart';
import '../widgets/motion.dart';
import 'work_tool_cards.dart';

/// Dedicated read-only view displaying a single sub-agent's assigned prompt,
/// timestamped progress milestones, fetched execution events, and final output.
class WorkSubagentChatPage extends StatefulWidget {
  const WorkSubagentChatPage({super.key, required this.work, required this.controller, required this.initialAgent});

  final WorkAppState work;
  final WorkSessionController? controller;
  final WorkAgentInfo initialAgent;

  @override
  State<WorkSubagentChatPage> createState() => _WorkSubagentChatPageState();
}

class _WorkSubagentChatPageState extends State<WorkSubagentChatPage> {
  final _scrollCtrl = ScrollController();
  late String _activeAgentId = widget.initialAgent.agentId;
  WorkAgentInfo? _fetchedAgent;
  List<WorkEvent> _fetchedEvents = const [];
  bool _loading = false;
  String? _loadError;
  int _fetchToken = 0;
  final Set<String> _expandedCardIds = <String>{};

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) unawaited(_fetchEvents());
    });
  }

  @override
  void dispose() {
    _scrollCtrl.dispose();
    super.dispose();
  }

  String get _sessionId {
    final fromCtrl = widget.controller?.session.id ?? '';
    if (fromCtrl.isNotEmpty) return fromCtrl;
    return widget.initialAgent.sessionId;
  }

  WorkTransportClient? get _connectedTransport {
    final nodeId = widget.controller?.session.nodeId ?? widget.work.activeNode?.id;
    if (nodeId == null || nodeId.isEmpty) return null;
    final transport = widget.work.transportForNode(nodeId);
    if (transport == null || !transport.isConnected) return null;
    return transport;
  }

  Future<void> _fetchEvents() async {
    final transport = _connectedTransport;
    final sid = _sessionId;
    if (transport == null || sid.isEmpty || _activeAgentId.isEmpty) {
      if (mounted && _loading) setState(() => _loading = false);
      return;
    }
    final token = ++_fetchToken;
    setState(() {
      _loading = true;
      _loadError = null;
    });
    try {
      final result = await transport.fetchAgentEvents(sid, _activeAgentId);
      if (!mounted || token != _fetchToken) return;
      setState(() {
        _fetchedAgent = result.agent;
        _fetchedEvents = result.events;
        _loading = false;
      });
    } catch (e) {
      if (!mounted || token != _fetchToken) return;
      setState(() {
        _loadError = '$e';
        _loading = false;
      });
    }
  }

  void _selectAgent(WorkAgentInfo agent) {
    if (agent.agentId == _activeAgentId) return;
    setState(() {
      _activeAgentId = agent.agentId;
      _fetchedAgent = null;
      _fetchedEvents = const [];
      _loadError = null;
      _expandedCardIds.clear();
    });
    unawaited(_fetchEvents());
  }

  List<WorkAgentInfo> _resolveSiblings() {
    final all = <WorkAgentInfo>[...(widget.controller?.agents ?? const <WorkAgentInfo>[]), widget.initialAgent];
    final fetched = _fetchedAgent;
    if (fetched != null) all.add(fetched);
    final deduped = dedupeWorkAgents(all);
    final running = deduped.where((a) => a.isActive).toList();
    final ended = deduped.where((a) => !a.isActive).toList();
    return [...running, ...ended];
  }

  WorkAgentInfo _resolveActiveAgent(List<WorkAgentInfo> siblings) {
    final candidates = <WorkAgentInfo>[];
    for (final a in siblings) {
      if (a.agentId == _activeAgentId) candidates.add(a);
    }
    final fetched = _fetchedAgent;
    if (fetched != null && fetched.agentId == _activeAgentId) {
      candidates.add(fetched);
    }
    if (candidates.isEmpty) return widget.initialAgent;
    return dedupeWorkAgents(candidates).first;
  }

  List<WorkAgentLogStep> _mergeLogs(List<WorkAgentLogStep> local, List<WorkAgentLogStep> remote) {
    final byId = <String, WorkAgentLogStep>{};
    for (final step in local) {
      final key = step.eventId.isNotEmpty ? step.eventId : '${step.seq}:${step.tsMs}:${step.eventType}';
      byId[key] = step;
    }
    for (final step in remote) {
      final key = step.eventId.isNotEmpty ? step.eventId : '${step.seq}:${step.tsMs}:${step.eventType}';
      byId[key] = step;
    }
    final merged = byId.values.toList()
      ..sort((a, b) {
        final cmp = a.seq.compareTo(b.seq);
        return cmp != 0 ? cmp : a.tsMs.compareTo(b.tsMs);
      });
    return merged;
  }

  void _toggleCard(String id) {
    setState(() {
      if (!_expandedCardIds.add(id)) {
        _expandedCardIds.remove(id);
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final listenable = Listenable.merge([widget.work, ?widget.controller]);

    return ListenableBuilder(
      listenable: listenable,
      builder: (context, _) {
        final theme = Theme.of(context);
        final scheme = theme.colorScheme;
        final mew = MewThemeColors.of(context);
        final dark = theme.brightness == Brightness.dark;
        final settings = context.watch<SettingsStore>().value;
        final siblings = _resolveSiblings();
        final agent = _resolveActiveAgent(siblings);
        final (roleLabel, roleIcon, roleColor) = workAgentRoleMeta(agent.role, scheme, mew);
        final (statusLabel, statusColor) = workAgentStatusMeta(agent.status, agent.isActive, scheme, mew);
        final modelLabel = agent.modelRef.trim().isEmpty ? '' : formatWorkModelLabel(settings, agent.modelRef);
        final effortLabel = agent.reasoningEffort.trim().isEmpty
            ? ''
            : WorkReasoningEffort.fromWire(agent.reasoningEffort).label;
        final canRefresh = _connectedTransport != null && _sessionId.isNotEmpty;

        final reduced = _fetchedEvents.isEmpty ? const WorkReducedState() : WorkEventReducer.reduce(_fetchedEvents);
        final localLogs = widget.controller?.agentLogsFor(_activeAgentId) ?? const <WorkAgentLogStep>[];
        final remoteLogs = reduced.agentLogsById[_activeAgentId] ?? const <WorkAgentLogStep>[];
        final mergedLogs = _mergeLogs(localLogs, remoteLogs);

        final detailEntries = reduced.entries
            .where(
              (e) =>
                  e is ReasoningEntry || e is ExplorationGroupEntry || e is ToolCallEntry || e is AssistantMessageEntry,
            )
            .toList();

        final assignedPrompt = agent.prompt.trim().isNotEmpty ? agent.prompt.trim() : agent.taskSummary.trim();
        final outputPreview = agent.outputPreview.trim();
        final lastAssistantText = detailEntries.whereType<AssistantMessageEntry>().map((e) => e.text.trim()).lastOrNull;
        final showOutputBubble = outputPreview.isNotEmpty && outputPreview != (lastAssistantText ?? '');

        return AmbientBackground(
          child: Scaffold(
            backgroundColor: Colors.transparent,
            appBar: AppBar(
              backgroundColor: Colors.transparent,
              surfaceTintColor: Colors.transparent,
              leading: IconButton(
                key: const ValueKey('subagent-back-btn'),
                tooltip: t('返回', 'Back'),
                onPressed: () => Navigator.of(context).maybePop(),
                icon: const Icon(Icons.arrow_back_rounded),
              ),
              titleSpacing: 0,
              title: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    agent.name.trim().isNotEmpty ? agent.name.trim() : roleLabel,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w700, fontSize: 15.5),
                  ),
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      if (agent.isActive) ...[
                        SizedBox(
                          width: 9.5,
                          height: 9.5,
                          child: CircularProgressIndicator(strokeWidth: 1.5, color: statusColor),
                        ),
                        const SizedBox(width: 5),
                      ] else ...[
                        Container(
                          width: 6,
                          height: 6,
                          decoration: BoxDecoration(color: statusColor, shape: BoxShape.circle),
                        ),
                        const SizedBox(width: 5),
                      ],
                      Flexible(
                        child: Text(
                          '$roleLabel · $statusLabel',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.labelSmall?.copyWith(color: statusColor, fontWeight: FontWeight.w600),
                        ),
                      ),
                    ],
                  ),
                ],
              ),
              actions: [
                if (canRefresh)
                  IconButton(
                    key: const ValueKey('subagent-refresh-btn'),
                    tooltip: t('刷新对话记录', 'Refresh transcript'),
                    onPressed: _loading ? null : () => unawaited(_fetchEvents()),
                    icon: _loading
                        ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2))
                        : const Icon(Icons.refresh_rounded, size: 20),
                  ),
              ],
            ),
            body: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (siblings.length > 1)
                  SizedBox(
                    height: 44,
                    child: ListView.separated(
                      scrollDirection: Axis.horizontal,
                      padding: const EdgeInsets.fromLTRB(14, 4, 14, 8),
                      itemCount: siblings.length,
                      separatorBuilder: (_, _) => const SizedBox(width: 6),
                      itemBuilder: (context, index) {
                        final sib = siblings[index];
                        final selected = sib.agentId == _activeAgentId;
                        final (_, sibIcon, sibColor) = workAgentRoleMeta(sib.role, scheme, mew);
                        final (_, sibStatusColor) = workAgentStatusMeta(sib.status, sib.isActive, scheme, mew);
                        return Material(
                          key: ValueKey('subagent-chip-${sib.agentId}'),
                          color: selected
                              ? scheme.primary.withValues(alpha: dark ? 0.24 : 0.14)
                              : mew.cardSurface.withValues(alpha: dark ? 0.72 : 0.85),
                          shape: StadiumBorder(
                            side: BorderSide(
                              color: selected ? scheme.primary.withValues(alpha: 0.55) : mew.cardBorder,
                              width: selected ? 1.0 : 0.75,
                            ),
                          ),
                          clipBehavior: Clip.antiAlias,
                          child: InkWell(
                            onTap: () => _selectAgent(sib),
                            child: Padding(
                              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  if (sib.isActive)
                                    SizedBox(
                                      width: 10,
                                      height: 10,
                                      child: CircularProgressIndicator(strokeWidth: 1.5, color: sibStatusColor),
                                    )
                                  else
                                    Icon(sibIcon, size: 13.5, color: selected ? scheme.primary : sibColor),
                                  const SizedBox(width: 5),
                                  Text(
                                    sib.name.trim().isNotEmpty ? sib.name.trim() : sib.role,
                                    style: theme.textTheme.labelSmall?.copyWith(
                                      fontWeight: selected ? FontWeight.w700 : FontWeight.w600,
                                      color: selected ? scheme.primary : scheme.onSurface,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                        );
                      },
                    ),
                  ),
                const Divider(height: 1),
                Expanded(
                  child: ListView(
                    key: ValueKey('subagent-timeline-$_activeAgentId'),
                    controller: _scrollCtrl,
                    padding: const EdgeInsets.fromLTRB(14, 12, 14, 24),
                    children: [
                      // Identity & telemetry metadata strip.
                      Container(
                        padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
                        decoration: BoxDecoration(
                          color: mew.cardSurface.withValues(alpha: dark ? 0.78 : 0.90),
                          borderRadius: BorderRadius.circular(16),
                          border: Border.all(color: mew.cardBorder, width: 0.75),
                        ),
                        child: Row(
                          children: [
                            Container(
                              width: 34,
                              height: 34,
                              decoration: BoxDecoration(
                                color: roleColor.withValues(alpha: 0.13),
                                borderRadius: BorderRadius.circular(10),
                              ),
                              child: Icon(roleIcon, size: 18, color: roleColor),
                            ),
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
                                      MewPillBadge(label: roleLabel, color: roleColor, compact: true),
                                      MewPillBadge(
                                        label: statusLabel,
                                        color: statusColor,
                                        dot: agent.isActive,
                                        compact: true,
                                      ),
                                      if (modelLabel.isNotEmpty)
                                        MewPillBadge(
                                          label: modelLabel,
                                          icon: Icons.auto_awesome_rounded,
                                          compact: true,
                                        ),
                                      if (effortLabel.isNotEmpty)
                                        MewPillBadge(
                                          label: effortLabel,
                                          icon: Icons.psychology_outlined,
                                          color: scheme.tertiary,
                                          compact: true,
                                        ),
                                    ],
                                  ),
                                  if (agent.tokensUsed > 0 || agent.currentAction.trim().isNotEmpty) ...[
                                    const SizedBox(height: 5),
                                    Text(
                                      [
                                        if (agent.currentAction.trim().isNotEmpty) agent.currentAction.trim(),
                                        if (agent.tokensUsed > 0) '${agent.tokensUsed} tok',
                                      ].join(' · '),
                                      maxLines: 2,
                                      overflow: TextOverflow.ellipsis,
                                      style: theme.textTheme.labelSmall?.copyWith(
                                        color: scheme.onSurfaceVariant,
                                        fontFeatures: const [FontFeature.tabularFigures()],
                                      ),
                                    ),
                                  ],
                                ],
                              ),
                            ),
                          ],
                        ),
                      ),
                      if (_loading) ...[
                        const SizedBox(height: 8),
                        Row(
                          mainAxisAlignment: MainAxisAlignment.center,
                          children: [
                            SizedBox(
                              width: 12,
                              height: 12,
                              child: CircularProgressIndicator(strokeWidth: 1.7, color: scheme.primary),
                            ),
                            const SizedBox(width: 7),
                            Text(
                              t('正在同步子智能体完整记录…', 'Syncing sub-agent transcript…'),
                              style: theme.textTheme.labelSmall?.copyWith(color: scheme.onSurfaceVariant),
                            ),
                          ],
                        ),
                      ] else if (_loadError != null && canRefresh) ...[
                        const SizedBox(height: 8),
                        Container(
                          padding: const EdgeInsets.fromLTRB(12, 7, 8, 7),
                          decoration: BoxDecoration(
                            color: mew.warning.withValues(alpha: 0.09),
                            borderRadius: BorderRadius.circular(14),
                            border: Border.all(color: mew.warning.withValues(alpha: 0.3), width: 0.75),
                          ),
                          child: Row(
                            children: [
                              Icon(Icons.info_outline_rounded, size: 15, color: mew.warning),
                              const SizedBox(width: 7),
                              Expanded(
                                child: Text(
                                  t('远端记录拉取失败，当前显示本地实时日志', 'Remote history unavailable; showing live local steps'),
                                  style: theme.textTheme.labelSmall?.copyWith(color: scheme.onSurfaceVariant),
                                ),
                              ),
                              TextButton(
                                style: TextButton.styleFrom(visualDensity: VisualDensity.compact),
                                onPressed: () => unawaited(_fetchEvents()),
                                child: Text(t('重试', 'Retry')),
                              ),
                            ],
                          ),
                        ),
                      ],
                      // Assigned prompt bubble.
                      if (assignedPrompt.isNotEmpty) ...[
                        const SizedBox(height: 14),
                        Align(
                          alignment: Alignment.centerRight,
                          child: ConstrainedBox(
                            constraints: const BoxConstraints(maxWidth: 540),
                            child: Container(
                              padding: const EdgeInsets.fromLTRB(14, 10, 14, 11),
                              decoration: BoxDecoration(
                                gradient: LinearGradient(
                                  begin: Alignment.topLeft,
                                  end: Alignment.bottomRight,
                                  colors: [
                                    scheme.primaryContainer,
                                    Color.alphaBlend(
                                      mew.accentGlow.withValues(alpha: dark ? 0.14 : 0.24),
                                      scheme.primaryContainer,
                                    ),
                                  ],
                                ),
                                borderRadius: const BorderRadius.only(
                                  topLeft: Radius.circular(18),
                                  topRight: Radius.circular(18),
                                  bottomLeft: Radius.circular(18),
                                  bottomRight: Radius.circular(6),
                                ),
                                border: Border.all(
                                  color: scheme.primary.withValues(alpha: dark ? 0.25 : 0.18),
                                  width: 0.85,
                                ),
                              ),
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    t('任务指令', 'Assigned prompt'),
                                    style: theme.textTheme.labelSmall?.copyWith(
                                      color: scheme.primary,
                                      fontWeight: FontWeight.w700,
                                      fontSize: 10.5,
                                    ),
                                  ),
                                  const SizedBox(height: 4),
                                  SelectableText(
                                    assignedPrompt,
                                    style: theme.textTheme.bodyMedium?.copyWith(
                                      color: scheme.onPrimaryContainer,
                                      height: 1.45,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                        ),
                      ],
                      // Timestamped progress milestones.
                      if (mergedLogs.isNotEmpty) ...[
                        const SizedBox(height: 16),
                        _SectionCaption(label: t('执行进度 (${mergedLogs.length})', 'Progress (${mergedLogs.length})')),
                        const SizedBox(height: 6),
                        Container(
                          padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
                          decoration: BoxDecoration(
                            color: mew.cardSurface.withValues(alpha: dark ? 0.72 : 0.84),
                            borderRadius: BorderRadius.circular(16),
                            border: Border.all(color: mew.cardBorder, width: 0.75),
                          ),
                          child: Column(
                            children: [
                              for (var i = 0; i < mergedLogs.length; i++)
                                _LogMilestoneRow(step: mergedLogs[i], isLast: i == mergedLogs.length - 1),
                            ],
                          ),
                        ),
                      ],
                      // Rich fetched events for primary/coder/collab agents.
                      if (detailEntries.isNotEmpty) ...[
                        const SizedBox(height: 16),
                        _SectionCaption(label: t('执行详情', 'Execution trace')),
                        const SizedBox(height: 6),
                        for (final entry in detailEntries)
                          switch (entry) {
                            ReasoningEntry() => WorkReasoningTile(
                              entry: entry,
                              expanded: _expandedCardIds.contains(entry.id),
                              onToggleExpanded: () => _toggleCard(entry.id),
                            ),
                            ExplorationGroupEntry() => ExplorationGroupCard(
                              group: entry.group,
                              expanded: _expandedCardIds.contains(entry.id),
                              onToggleExpanded: () => _toggleCard(entry.id),
                            ),
                            ToolCallEntry() => WorkShellCard(
                              call: entry.call,
                              expanded: _expandedCardIds.contains(entry.id),
                              onToggleExpanded: () => _toggleCard(entry.id),
                            ),
                            AssistantMessageEntry() => WorkAssistantMessageCard(
                              entry: entry,
                              nodeName: agent.name.trim().isNotEmpty ? agent.name.trim() : roleLabel,
                              engineId: widget.work.activeNode?.defaultEngineId ?? 'codex-appserver',
                            ),
                            _ => const SizedBox.shrink(),
                          },
                      ],
                      // Final / live output bubble.
                      if (showOutputBubble) ...[
                        const SizedBox(height: 16),
                        _SectionCaption(label: t('输出内容', 'Output')),
                        const SizedBox(height: 6),
                        Container(
                          padding: const EdgeInsets.fromLTRB(13, 10, 10, 12),
                          decoration: BoxDecoration(
                            color: mew.cardSurface,
                            borderRadius: BorderRadius.circular(18),
                            border: Border.all(color: mew.cardBorder, width: 0.8),
                          ),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              Row(
                                children: [
                                  Icon(roleIcon, size: 15, color: roleColor),
                                  const SizedBox(width: 6),
                                  Expanded(
                                    child: Text(
                                      agent.name.trim().isNotEmpty ? agent.name.trim() : roleLabel,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: theme.textTheme.labelMedium?.copyWith(fontWeight: FontWeight.w700),
                                    ),
                                  ),
                                  IconButton(
                                    tooltip: t('复制输出', 'Copy output'),
                                    visualDensity: VisualDensity.compact,
                                    constraints: const BoxConstraints.tightFor(width: 30, height: 30),
                                    padding: EdgeInsets.zero,
                                    iconSize: 15.5,
                                    onPressed: () => unawaited(copyText(context, outputPreview)),
                                    icon: Icon(Icons.copy_rounded, color: scheme.onSurfaceVariant),
                                  ),
                                ],
                              ),
                              const SizedBox(height: 4),
                              MarkdownView(data: outputPreview, selectable: true, codeWrap: true),
                            ],
                          ),
                        ),
                      ],
                      if (assignedPrompt.isEmpty &&
                          mergedLogs.isEmpty &&
                          detailEntries.isEmpty &&
                          !showOutputBubble &&
                          !_loading)
                        Padding(
                          padding: const EdgeInsets.symmetric(vertical: 36),
                          child: EmptyState(
                            icon: Icons.chat_bubble_outline_rounded,
                            title: t('暂无更多对话内容', 'No detailed messages yet'),
                            subtitle: t(
                              '子智能体启动并产生步骤后，将在此实时显示。',
                              'Progress steps and output appear here live as the sub-agent runs.',
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
                // Pinned read-only footer bar.
                Container(
                  key: const ValueKey('subagent-readonly-bar'),
                  decoration: BoxDecoration(
                    color: mew.glassSurface.withValues(alpha: dark ? 0.90 : 0.94),
                    border: Border(top: BorderSide(color: mew.cardBorder, width: 0.8)),
                  ),
                  child: SafeArea(
                    top: false,
                    child: Padding(
                      padding: const EdgeInsets.fromLTRB(14, 9, 12, 9),
                      child: Row(
                        children: [
                          Icon(Icons.visibility_outlined, size: 16, color: scheme.onSurfaceVariant),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Text(
                              t('只读视图 · 实时查看子智能体执行过程', 'Read-only · Live sub-agent execution'),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: theme.textTheme.labelSmall?.copyWith(
                                color: scheme.onSurfaceVariant,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ),
                          const SizedBox(width: 8),
                          FilledButton.tonal(
                            key: const ValueKey('subagent-readonly-back'),
                            style: FilledButton.styleFrom(
                              visualDensity: VisualDensity.compact,
                              shape: const StadiumBorder(),
                              padding: const EdgeInsets.symmetric(horizontal: 14),
                            ),
                            onPressed: () => Navigator.of(context).maybePop(),
                            child: Text(t('返回', 'Back')),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }
}

class _SectionCaption extends StatelessWidget {
  const _SectionCaption({required this.label});

  final String label;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.only(left: 2),
    child: Text(
      label,
      style: Theme.of(context).textTheme.labelSmall?.copyWith(
        color: Theme.of(context).colorScheme.onSurfaceVariant,
        fontWeight: FontWeight.w700,
        fontFeatures: const [FontFeature.tabularFigures()],
      ),
    ),
  );
}

class _LogMilestoneRow extends StatelessWidget {
  const _LogMilestoneRow({required this.step, required this.isLast});

  final WorkAgentLogStep step;
  final bool isLast;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);
    final typeLower = step.eventType.trim().toLowerCase();
    final (label, color) = switch (typeLower) {
      'agent.spawned' => (t('已派发', 'Spawned'), scheme.primary),
      'agent.completed' => (t('已完成', 'Completed'), mew.success),
      'agent.failed' => (t('已失败', 'Failed'), scheme.error),
      'agent.output' => (t('输出更新', 'Output'), scheme.tertiary),
      _ => (t('进度更新', 'Updated'), mew.warning),
    };
    final detail = [
      if (step.action.trim().isNotEmpty) step.action.trim(),
      if (step.message.trim().isNotEmpty && step.message.trim() != step.action.trim()) step.message.trim(),
      if (step.message.trim().isEmpty && step.output.trim().isNotEmpty) step.output.trim(),
    ].join('\n');

    return IntrinsicHeight(
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SizedBox(
            width: 14,
            child: Column(
              children: [
                const SizedBox(height: 5),
                Container(
                  width: 7,
                  height: 7,
                  decoration: BoxDecoration(color: color, shape: BoxShape.circle),
                ),
                if (!isLast)
                  Expanded(
                    child: Container(
                      width: 1.2,
                      margin: const EdgeInsets.symmetric(vertical: 3),
                      color: mew.cardBorder,
                    ),
                  ),
              ],
            ),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Padding(
              padding: EdgeInsets.only(bottom: isLast ? 0 : 10),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Text(
                        label,
                        style: theme.textTheme.labelSmall?.copyWith(color: color, fontWeight: FontWeight.w700),
                      ),
                      if (step.tsMs > 0) ...[
                        const SizedBox(width: 8),
                        Text(
                          _formatClock(step.tsMs),
                          style: theme.textTheme.labelSmall?.copyWith(
                            color: scheme.onSurfaceVariant.withValues(alpha: 0.72),
                            fontSize: 10.2,
                            fontFeatures: const [FontFeature.tabularFigures()],
                          ),
                        ),
                      ],
                    ],
                  ),
                  if (detail.isNotEmpty) ...[
                    const SizedBox(height: 2),
                    SelectableText(
                      detail,
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: scheme.onSurface.withValues(alpha: 0.86),
                        height: 1.38,
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

String _formatClock(int tsMs) {
  final dt = DateTime.fromMillisecondsSinceEpoch(tsMs).toLocal();
  final h = dt.hour.toString().padLeft(2, '0');
  final m = dt.minute.toString().padLeft(2, '0');
  final s = dt.second.toString().padLeft(2, '0');
  return '$h:$m:$s';
}
