import 'dart:async';

import 'package:flutter/material.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../ai/message.dart';
import '../../core/i18n.dart';
import '../../core/util.dart';
import '../../work/work.dart';
import '../chat/reasoning_card.dart';
import '../theme.dart';
import '../widgets/code_block.dart';
import '../widgets/common.dart';
import '../widgets/markdown_view.dart';
import '../widgets/motion.dart';
import 'approval_dock.dart';

/// Renders a [UserPromptEntry] in the Antigravity work timeline.
class WorkUserPromptBubble extends StatelessWidget {
  const WorkUserPromptBubble({super.key, required this.entry, this.onCancelQueued});

  final UserPromptEntry entry;
  final VoidCallback? onCancelQueued;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);
    final dark = theme.brightness == Brightness.dark;
    final queued = entry.queuedOffline;

    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: Align(
        alignment: Alignment.centerRight,
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 560),
          child: Container(
            padding: const EdgeInsets.fromLTRB(15, 11, 15, 11),
            decoration: BoxDecoration(
              gradient: queued
                  ? null
                  : LinearGradient(
                      begin: Alignment.topLeft,
                      end: Alignment.bottomRight,
                      colors: [
                        scheme.primaryContainer,
                        Color.alphaBlend(mew.accentGlow.withValues(alpha: dark ? 0.14 : 0.24), scheme.primaryContainer),
                      ],
                    ),
              color: queued ? mew.warning.withValues(alpha: 0.10) : null,
              borderRadius: const BorderRadius.only(
                topLeft: Radius.circular(22),
                topRight: Radius.circular(22),
                bottomLeft: Radius.circular(22),
                bottomRight: Radius.circular(8),
              ),
              border: Border.all(
                color: queued
                    ? mew.warning.withValues(alpha: 0.55)
                    : scheme.primary.withValues(alpha: dark ? 0.25 : 0.18),
                width: 0.9,
              ),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (queued)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 6),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(Icons.schedule_send_rounded, size: 13, color: mew.warning),
                        const SizedBox(width: 5),
                        Text(
                          t('离线待发队列', 'Queued offline'),
                          style: theme.textTheme.labelSmall?.copyWith(color: mew.warning, fontWeight: FontWeight.w700),
                        ),
                        if (onCancelQueued != null) ...[
                          const SizedBox(width: 8),
                          InkWell(
                            onTap: onCancelQueued,
                            child: Text(
                              t('撤回', 'Cancel'),
                              style: theme.textTheme.labelSmall?.copyWith(
                                color: scheme.error,
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                SelectableText(
                  entry.text,
                  style: theme.textTheme.bodyMedium?.copyWith(
                    color: queued ? scheme.onSurface : scheme.onPrimaryContainer,
                    height: 1.48,
                  ),
                ),
                if (entry.attachments.isNotEmpty) ...[
                  const SizedBox(height: 6),
                  Wrap(
                    spacing: 6,
                    runSpacing: 4,
                    children: [
                      for (final att in entry.attachments)
                        MewPillBadge(label: att, icon: Icons.attach_file_rounded, compact: true),
                    ],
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

/// Adapts [ReasoningEntry] directly onto MewHub's native [ReasoningCard].
class WorkReasoningTile extends StatelessWidget {
  const WorkReasoningTile({super.key, required this.entry, this.autoCollapse = true});

  final ReasoningEntry entry;
  final bool autoCollapse;

  @override
  Widget build(BuildContext context) {
    final start = DateTime.fromMillisecondsSinceEpoch(entry.tsMs);
    final end = entry.completed ? DateTime.fromMillisecondsSinceEpoch(entry.tsMs + (entry.durationMs ?? 0)) : null;
    final card = ReasoningCard(
      part: ReasoningPart(entry.text, startedAt: start, finishedAt: end),
      streaming: !entry.completed,
      autoCollapse: autoCollapse,
    );
    final effortLabel = _effortBadgeLabel(entry.reasoningEffort);
    if (effortLabel == null) return card;
    final scheme = Theme.of(context).colorScheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.only(left: 4, bottom: 3),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              MewPillBadge(label: effortLabel, icon: Icons.psychology_outlined, color: scheme.tertiary, compact: true),
            ],
          ),
        ),
        card,
      ],
    );
  }
}

/// Renders an [AssistantMessageEntry] with MewHub's [MarkdownView] & syntax highlighting.
class WorkAssistantMessageCard extends StatelessWidget {
  const WorkAssistantMessageCard({
    super.key,
    required this.entry,
    this.nodeName = '',
    this.engineId = 'codex-appserver',
  });

  final AssistantMessageEntry entry;
  final String nodeName;
  final String engineId;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    if (entry.text.trim().isEmpty && entry.completed) return const SizedBox.shrink();
    final engine = WorkCodingEngine.resolve(engineId);
    final trimmedNode = nodeName.trim();
    final headerName = trimmedNode.isNotEmpty ? trimmedNode : engine.shortName;
    final modelId = entry.modelId?.trim() ?? '';
    final effortLabel = _effortBadgeLabel(entry.reasoningEffort);
    final isUltraEffort = entry.reasoningEffort.trim().toLowerCase() == 'ultra';
    final effortColor = isUltraEffort ? const Color(0xFFB35F2C) : scheme.tertiary;

    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Icon(Icons.auto_awesome_rounded, size: 15, color: scheme.primary),
              const SizedBox(width: 6),
              Flexible(
                child: Text(
                  headerName,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.labelMedium?.copyWith(color: scheme.onSurface, fontWeight: FontWeight.w700),
                ),
              ),
              const SizedBox(width: 6),
              MewPillBadge(label: engine.shortName, color: scheme.primary, compact: true),
              if (modelId.isNotEmpty) ...[
                const SizedBox(width: 6),
                Flexible(
                  child: Text(
                    modelId,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.labelSmall?.copyWith(
                      color: scheme.onSurfaceVariant.withValues(alpha: 0.78),
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                ),
              ],
              if (effortLabel != null) ...[
                const SizedBox(width: 6),
                MewPillBadge(
                  label: effortLabel,
                  icon: isUltraEffort ? Icons.auto_awesome_rounded : Icons.psychology_outlined,
                  color: effortColor,
                  compact: true,
                ),
              ],
              if (!entry.completed) ...[const SizedBox(width: 8), TypingDots(size: 4.5, color: scheme.primary)],
              const Spacer(),
              if (entry.text.trim().isNotEmpty)
                IconButton(
                  tooltip: t('复制内容', 'Copy'),
                  visualDensity: VisualDensity.compact,
                  iconSize: 16,
                  onPressed: () => unawaited(copyText(context, entry.text)),
                  icon: Icon(Icons.copy_rounded, color: scheme.onSurfaceVariant),
                ),
            ],
          ),
          if (entry.text.trim().isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(left: 2, right: 2),
              child: MarkdownView(data: entry.text, selectable: true, codeWrap: true),
            ),
        ],
      ),
    );
  }
}

/// Collapses consecutive L0 read-only exploration calls (`file_read`, `search`, `list_files`)
/// into one clean 22px pill card.
class ExplorationGroupCard extends StatefulWidget {
  const ExplorationGroupCard({super.key, required this.group});

  final WorkExplorationGroup group;

  @override
  State<ExplorationGroupCard> createState() => _ExplorationGroupCardState();
}

class _ExplorationGroupCardState extends State<ExplorationGroupCard> {
  bool _expanded = false;

  String _summaryText() {
    final g = widget.group;
    final reads = g.fileReadCount;
    final searches = g.searchCount;
    final others = g.calls.length - reads - searches;
    final parts = <String>[];
    if (reads > 0) parts.add(t('读 $reads 文件', '$reads reads'));
    if (searches > 0) parts.add(t('搜 $searches 次', '$searches searches'));
    if (others > 0) parts.add(t('$others 项只读', '$others ops'));
    final detail = parts.isEmpty ? t('${g.calls.length} 项探查', '${g.calls.length} ops') : parts.join(' · ');
    return g.isRunning ? t('正在探查 · $detail', 'Exploring · $detail') : t('已探查 · $detail', 'Explored · $detail');
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final g = widget.group;
    final durationMs = g.totalDurationMs;

    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: AnimatedContainer(
        key: ValueKey('exploration-group-${g.id}'),
        duration: MewMotion.duration(context, MewMotion.standard),
        curve: MewMotion.decelerate,
        decoration: BoxDecoration(
          color: scheme.primary.withValues(alpha: g.isRunning ? 0.085 : 0.05),
          borderRadius: BorderRadius.circular(22),
        ),
        clipBehavior: Clip.antiAlias,
        child: Material(
          type: MaterialType.transparency,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              InkWell(
                onTap: () => setState(() => _expanded = !_expanded),
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(12, 9, 10, 9),
                  child: Row(
                    children: [
                      if (g.isRunning)
                        SizedBox(
                          width: 16,
                          height: 16,
                          child: CircularProgressIndicator(strokeWidth: 2, color: scheme.primary),
                        )
                      else
                        Icon(Icons.travel_explore_rounded, size: 17, color: scheme.primary),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          _summaryText(),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.labelLarge?.copyWith(color: scheme.onSurface),
                        ),
                      ),
                      if (durationMs > 0) ...[
                        const SizedBox(width: 6),
                        Text(
                          _formatDuration(durationMs),
                          style: theme.textTheme.labelSmall?.copyWith(color: scheme.onSurfaceVariant),
                        ),
                      ],
                      const SizedBox(width: 4),
                      AnimatedRotation(
                        turns: _expanded ? 0.5 : 0,
                        duration: MewMotion.duration(context, MewMotion.fast),
                        curve: MewMotion.decelerate,
                        child: Icon(Icons.expand_more_rounded, size: 19, color: scheme.onSurfaceVariant),
                      ),
                    ],
                  ),
                ),
              ),
              () {
                final body = _expanded
                    ? Padding(
                        padding: const EdgeInsets.fromLTRB(12, 0, 12, 10),
                        child: Column(
                          children: [
                            for (final call in g.calls)
                              Padding(
                                padding: const EdgeInsets.symmetric(vertical: 3),
                                child: Row(
                                  children: [
                                    Icon(
                                      call.kind.contains('search') || call.kind == 'grep'
                                          ? Icons.search_rounded
                                          : Icons.description_outlined,
                                      size: 14,
                                      color: scheme.primary.withValues(alpha: 0.8),
                                    ),
                                    const SizedBox(width: 7),
                                    Expanded(
                                      child: Text(
                                        call.argsPreview.isNotEmpty
                                            ? '${call.title} · ${call.argsPreview}'
                                            : call.title,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: theme.textTheme.bodySmall?.copyWith(
                                          fontFamily: 'monospace',
                                          fontFamilyFallback: const ['Menlo', 'Courier'],
                                          fontSize: 11.5,
                                        ),
                                      ),
                                    ),
                                    if (call.durationMs != null)
                                      Text(
                                        _formatDuration(call.durationMs!),
                                        style: theme.textTheme.labelSmall?.copyWith(color: scheme.onSurfaceVariant),
                                      ),
                                  ],
                                ),
                              ),
                          ],
                        ),
                      )
                    : const SizedBox(width: double.infinity);
                if (MewMotion.reduceMotion(context)) return body;
                return AnimatedSize(
                  duration: MewMotion.standard,
                  curve: MewMotion.decelerate,
                  alignment: Alignment.topCenter,
                  child: body,
                );
              }(),
            ],
          ),
        ),
      ),
    );
  }
}

/// 22px Antigravity shell / tool execution card with live 3-line rolling tail,
/// exit code pill, risk badge, and expandable full output view.
class WorkShellCard extends StatefulWidget {
  const WorkShellCard({super.key, required this.call});

  final WorkToolCall call;

  @override
  State<WorkShellCard> createState() => _WorkShellCardState();
}

class _WorkShellCardState extends State<WorkShellCard> {
  bool _expanded = false;

  String _tailPreview(String raw) {
    final lines = raw.split('\n').where((l) => l.trim().isNotEmpty).toList();
    if (lines.isEmpty) return '';
    final tail = lines.length <= 3 ? lines : lines.sublist(lines.length - 3);
    return tail.join('\n');
  }

  IconData _iconForKind(String kind) => switch (kind.toLowerCase()) {
    'shell' => Icons.terminal_rounded,
    'file_edit' => Icons.edit_document,
    'file_read' || 'read' => Icons.description_outlined,
    'mcp' => Icons.extension_rounded,
    'web_search' => Icons.public_rounded,
    'subagent' => Icons.hub_outlined,
    _ => Icons.build_circle_outlined,
  };

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);
    final c = widget.call;
    final combinedOut = [if (c.output.isNotEmpty) c.output, if (c.stderr.isNotEmpty) c.stderr].join('\n').trim();
    final tail = _tailPreview(combinedOut);
    final accent = c.isError
        ? scheme.error
        : c.isRunning
        ? scheme.primary
        : mew.success;

    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: AnimatedContainer(
        key: ValueKey('work-shell-card-${c.callId}'),
        duration: MewMotion.duration(context, MewMotion.standard),
        curve: MewMotion.decelerate,
        decoration: BoxDecoration(
          color: mew.cardSurface,
          borderRadius: BorderRadius.circular(22),
          border: Border.all(
            color: c.isError ? scheme.error.withValues(alpha: 0.45) : mew.cardBorder.withValues(alpha: 0.9),
            width: 0.85,
          ),
          boxShadow: MewShadows.soft(context),
        ),
        clipBehavior: Clip.antiAlias,
        child: Material(
          type: MaterialType.transparency,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              InkWell(
                onTap: () => setState(() => _expanded = !_expanded),
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(12, 10, 10, 10),
                  child: Row(
                    children: [
                      if (c.isRunning)
                        SizedBox(
                          width: 17,
                          height: 17,
                          child: CircularProgressIndicator(strokeWidth: 2, color: scheme.primary),
                        )
                      else
                        Icon(_iconForKind(c.kind), size: 17, color: accent),
                      const SizedBox(width: 9),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              c.title.isNotEmpty ? c.title : c.kind,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: theme.textTheme.bodyMedium?.copyWith(fontWeight: FontWeight.w600),
                            ),
                            if (c.argsPreview.isNotEmpty)
                              Text(
                                c.argsPreview,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: theme.textTheme.labelSmall?.copyWith(
                                  fontFamily: 'monospace',
                                  fontFamilyFallback: const ['Menlo', 'Courier'],
                                  color: scheme.onSurfaceVariant,
                                ),
                              ),
                          ],
                        ),
                      ),
                      const SizedBox(width: 6),
                      if (c.exitCode != null)
                        MewPillBadge(
                          label: 'exit ${c.exitCode}',
                          color: c.exitCode == 0 ? mew.success : scheme.error,
                          compact: true,
                        )
                      else if (c.durationMs != null)
                        Text(
                          _formatDuration(c.durationMs!),
                          style: theme.textTheme.labelSmall?.copyWith(color: scheme.onSurfaceVariant),
                        ),
                      const SizedBox(width: 4),
                      AnimatedRotation(
                        turns: _expanded ? 0.5 : 0,
                        duration: MewMotion.duration(context, MewMotion.fast),
                        curve: MewMotion.decelerate,
                        child: Icon(Icons.expand_more_rounded, size: 19, color: scheme.onSurfaceVariant),
                      ),
                    ],
                  ),
                ),
              ),
              if (!_expanded && tail.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.fromLTRB(10, 0, 10, 10),
                  child: Container(
                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
                    decoration: BoxDecoration(color: mew.codeSurface, borderRadius: MewRadius.rXs),
                    child: Text(
                      tail,
                      maxLines: 3,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontFamily: 'monospace',
                        fontFamilyFallback: const ['Menlo', 'Courier'],
                        fontSize: 11.5,
                        height: 1.4,
                        color: c.isError ? scheme.error : scheme.onSurface.withValues(alpha: 0.88),
                      ),
                    ),
                  ),
                ),
              () {
                final body = _expanded
                    ? Padding(
                        padding: const EdgeInsets.fromLTRB(10, 0, 10, 10),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            if (combinedOut.isNotEmpty)
                              CodeBlock(code: combinedOut, language: c.kind == 'shell' ? 'bash' : null, wrap: true)
                            else
                              Padding(
                                padding: const EdgeInsets.all(8),
                                child: Text(
                                  c.summary?.isNotEmpty == true ? c.summary! : t('无终端输出', 'No output'),
                                  style: theme.textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
                                ),
                              ),
                            if (c.truncated)
                              Padding(
                                padding: const EdgeInsets.only(top: 4),
                                child: Text(
                                  t('输出已截断（超过单条上限，完整日志保留在远端节点）', 'Output truncated (full log kept on remote node)'),
                                  style: theme.textTheme.labelSmall?.copyWith(color: mew.warning),
                                ),
                              ),
                          ],
                        ),
                      )
                    : const SizedBox(width: double.infinity);
                if (MewMotion.reduceMotion(context)) return body;
                return AnimatedSize(
                  duration: MewMotion.standard,
                  curve: MewMotion.decelerate,
                  alignment: Alignment.topCenter,
                  child: body,
                );
              }(),
            ],
          ),
        ),
      ),
    );
  }
}

/// 22px code diff summary card displaying `+N -M` badges, blast radius, and
/// tapping through to the full [DiffReviewerSheet].
class WorkDiffSummaryCard extends StatelessWidget {
  const WorkDiffSummaryCard({super.key, required this.entry, required this.onReviewDiff, this.onRollbackCheckpoint});

  final DiffSummaryEntry entry;
  final void Function(List<WorkDiffFile> files, String? initialPath) onReviewDiff;
  final ValueChanged<String>? onRollbackCheckpoint;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);

    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: MewCard(
        key: ValueKey('work-diff-summary-${entry.id}'),
        borderRadius: BorderRadius.circular(22),
        onTap: () => onReviewDiff(entry.files, entry.files.isEmpty ? null : entry.files.first.path),
        padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                IconBadge(Icons.difference_outlined, size: 32, iconSize: 17, color: scheme.primary),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        t('代码变更 · ${entry.files.length} 个文件', 'Code changes · ${entry.files.length} files'),
                        style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w700),
                      ),
                      const SizedBox(height: 2),
                      Row(
                        children: [
                          Text(
                            '+${entry.totalAdditions}',
                            style: theme.textTheme.labelSmall?.copyWith(
                              color: mew.success,
                              fontWeight: FontWeight.w800,
                            ),
                          ),
                          const SizedBox(width: 6),
                          Text(
                            '-${entry.totalDeletions}',
                            style: theme.textTheme.labelSmall?.copyWith(
                              color: scheme.error,
                              fontWeight: FontWeight.w800,
                            ),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
                FilledButton.tonal(
                  style: FilledButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                    shape: const StadiumBorder(),
                    padding: const EdgeInsets.symmetric(horizontal: 12),
                  ),
                  onPressed: () => onReviewDiff(entry.files, entry.files.isEmpty ? null : entry.files.first.path),
                  child: Text(t('审阅 Diff', 'Review')),
                ),
              ],
            ),
            if (entry.blastRadius != null) ...[
              const SizedBox(height: 8),
              BlastRadiusPills(blastRadius: entry.blastRadius!),
            ],
            if (entry.files.isNotEmpty) ...[
              const SizedBox(height: 8),
              for (final file in entry.files.take(5))
                InkWell(
                  borderRadius: MewRadius.rXs,
                  onTap: () => onReviewDiff(entry.files, file.path),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(vertical: 4, horizontal: 4),
                    child: Row(
                      children: [
                        _StatusBadge(status: file.status),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            file.path,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: theme.textTheme.bodySmall?.copyWith(
                              fontFamily: 'monospace',
                              fontFamilyFallback: const ['Menlo', 'Courier'],
                              fontSize: 12,
                            ),
                          ),
                        ),
                        const SizedBox(width: 6),
                        Text(
                          '+${file.additions}',
                          style: theme.textTheme.labelSmall?.copyWith(color: mew.success, fontWeight: FontWeight.w600),
                        ),
                        const SizedBox(width: 4),
                        Text(
                          '-${file.deletions}',
                          style: theme.textTheme.labelSmall?.copyWith(color: scheme.error, fontWeight: FontWeight.w600),
                        ),
                      ],
                    ),
                  ),
                ),
              if (entry.files.length > 5)
                Padding(
                  padding: const EdgeInsets.only(top: 2, left: 4),
                  child: Text(
                    t('还有 ${entry.files.length - 5} 个文件…', '+${entry.files.length - 5} more files…'),
                    style: theme.textTheme.labelSmall?.copyWith(color: scheme.onSurfaceVariant),
                  ),
                ),
            ],
            if (entry.checkpointId != null && entry.checkpointId!.isNotEmpty && onRollbackCheckpoint != null) ...[
              const SizedBox(height: 8),
              Align(
                alignment: Alignment.centerRight,
                child: TextButton.icon(
                  style: TextButton.styleFrom(visualDensity: VisualDensity.compact),
                  onPressed: () => onRollbackCheckpoint!(entry.checkpointId!),
                  icon: const Icon(Icons.history_rounded, size: 16),
                  label: Text(t('回滚到此检查点', 'Rollback checkpoint')),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

/// 22px deliverable artifact card (reports, plans, patches, generated files).
class WorkArtifactCard extends StatelessWidget {
  const WorkArtifactCard({super.key, required this.artifact});

  final WorkArtifact artifact;

  void _openViewer(BuildContext context) {
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      showDragHandle: true,
      builder: (ctx) => DraggableScrollableSheet(
        expand: false,
        initialChildSize: 0.78,
        maxChildSize: 0.96,
        minChildSize: 0.4,
        builder: (ctx, scroll) => Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 0, 12, 8),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      artifact.title,
                      style: Theme.of(ctx).textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w700),
                    ),
                  ),
                  if (artifact.inlinePreview.isNotEmpty)
                    IconButton(
                      tooltip: t('复制', 'Copy'),
                      onPressed: () => unawaited(copyText(ctx, artifact.inlinePreview)),
                      icon: const Icon(Icons.copy_rounded, size: 19),
                    ),
                ],
              ),
            ),
            const Divider(height: 1),
            Expanded(
              child: SingleChildScrollView(
                controller: scroll,
                padding: const EdgeInsets.all(16),
                child: artifact.kind == 'markdown' || artifact.mime.contains('markdown')
                    ? MarkdownView(data: artifact.inlinePreview, selectable: true, codeWrap: true)
                    : CodeBlock(code: artifact.inlinePreview, wrap: true, lineNumbers: true),
              ),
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

    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: MewCard(
        key: ValueKey('work-artifact-${artifact.artifactId}'),
        borderRadius: BorderRadius.circular(22),
        onTap: artifact.inlinePreview.isNotEmpty ? () => _openViewer(context) : null,
        padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                IconBadge(Icons.inventory_rounded, size: 32, iconSize: 17, color: scheme.tertiary),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        artifact.title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w700),
                      ),
                      Text(
                        [artifact.kind, if (artifact.size > 0) formatBytes(artifact.size)].join(' · '),
                        style: theme.textTheme.labelSmall?.copyWith(color: scheme.onSurfaceVariant),
                      ),
                    ],
                  ),
                ),
                if (artifact.inlinePreview.isNotEmpty)
                  Icon(Icons.open_in_full_rounded, size: 17, color: scheme.onSurfaceVariant),
              ],
            ),
            if (artifact.inlinePreview.isNotEmpty) ...[
              const SizedBox(height: 8),
              Container(
                width: double.infinity,
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(color: mew.codeSurface, borderRadius: MewRadius.rXs),
                child: Text(
                  artifact.inlinePreview,
                  maxLines: 4,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.bodySmall?.copyWith(height: 1.4),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

/// 22px single-port ephemeral reverse-proxy preview card.
class WorkPreviewPortCard extends StatelessWidget {
  const WorkPreviewPortCard({super.key, required this.preview});

  final WorkPreviewPort preview;

  Future<void> _openPreview(BuildContext context) async {
    final uri = Uri.tryParse(preview.previewUrl);
    if (uri == null) return;
    try {
      await launchUrl(uri, mode: LaunchMode.externalApplication);
    } catch (_) {
      if (context.mounted) {
        toast(context, t('无法打开预览链接，已复制到剪贴板', 'Could not open URL; copied to clipboard'));
        await copyText(context, preview.previewUrl);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);
    final activeColor = preview.open ? mew.success : scheme.outline;

    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: MewCard(
        key: ValueKey('work-preview-port-${preview.previewId}'),
        borderRadius: BorderRadius.circular(22),
        borderColor: preview.open ? mew.success.withValues(alpha: 0.4) : null,
        padding: const EdgeInsets.fromLTRB(14, 11, 12, 11),
        child: Row(
          children: [
            IconBadge(Icons.language_rounded, size: 34, iconSize: 18, color: activeColor),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Flexible(
                        child: Text(
                          preview.label.isNotEmpty
                              ? preview.label
                              : t('实时预览 :${preview.port}', 'Live preview :${preview.port}'),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w700),
                        ),
                      ),
                      const SizedBox(width: 6),
                      MewPillBadge(
                        label: preview.open ? ':${preview.port}' : t('已关闭', 'Closed'),
                        color: activeColor,
                        dot: preview.open,
                        compact: true,
                      ),
                    ],
                  ),
                  const SizedBox(height: 2),
                  Text(
                    preview.previewUrl,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.labelSmall?.copyWith(
                      color: scheme.onSurfaceVariant,
                      fontFamily: 'monospace',
                      fontFamilyFallback: const ['Menlo', 'Courier'],
                    ),
                  ),
                ],
              ),
            ),
            IconButton(
              tooltip: t('复制链接', 'Copy URL'),
              visualDensity: VisualDensity.compact,
              iconSize: 17,
              onPressed: () => unawaited(copyText(context, preview.previewUrl)),
              icon: Icon(Icons.copy_rounded, color: scheme.onSurfaceVariant),
            ),
            FilledButton.tonal(
              style: FilledButton.styleFrom(
                visualDensity: VisualDensity.compact,
                shape: const StadiumBorder(),
                padding: const EdgeInsets.symmetric(horizontal: 12),
              ),
              onPressed: preview.open ? () => unawaited(_openPreview(context)) : null,
              child: Text(t('打开', 'Open')),
            ),
          ],
        ),
      ),
    );
  }
}

/// Compact system/error notice banner in the timeline.
class WorkSystemNoticeCard extends StatelessWidget {
  const WorkSystemNoticeCard({super.key, required this.entry});

  final SystemNoticeEntry entry;

  @override
  Widget build(BuildContext context) {
    final message = entry.message.trim();
    if (message.isEmpty) return const SizedBox.shrink();

    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);
    final severity = entry.severity.toLowerCase();
    final isRetrying = entry.code == 'codex_retrying';
    final (icon, color, badgeLabel) = isRetrying
        ? (Icons.refresh_rounded, mew.warning, t('正在重试', 'Retrying'))
        : switch (severity) {
            'error' || 'fatal' => (Icons.error_outline_rounded, scheme.error, t('错误', 'Error')),
            'warning' => (Icons.warning_amber_rounded, mew.warning, t('提示', 'Warning')),
            _ => (Icons.info_outline_rounded, scheme.primary, null),
          };

    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
        decoration: BoxDecoration(
          color: color.withValues(alpha: 0.09),
          borderRadius: MewRadius.rSm,
          border: Border.all(color: color.withValues(alpha: 0.3), width: 0.8),
        ),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(
              padding: const EdgeInsets.only(top: 1),
              child: Icon(icon, size: 16, color: color),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  if (badgeLabel != null) ...[
                    MewPillBadge(label: badgeLabel, color: color, compact: true),
                    const SizedBox(height: 5),
                  ],
                  SelectableText(
                    message,
                    style: theme.textTheme.bodySmall?.copyWith(color: scheme.onSurface, height: 1.4),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _StatusBadge extends StatelessWidget {
  const _StatusBadge({required this.status});

  final String status;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final mew = MewThemeColors.of(context);
    final s = status.toUpperCase();
    final color = switch (s) {
      'A' => mew.success,
      'D' => scheme.error,
      'R' => scheme.tertiary,
      _ => mew.warning,
    };
    return Container(
      width: 20,
      height: 20,
      alignment: Alignment.center,
      decoration: BoxDecoration(color: color.withValues(alpha: 0.14), borderRadius: BorderRadius.circular(6)),
      child: Text(
        s.isEmpty ? 'M' : s.substring(0, 1),
        style: TextStyle(fontSize: 10.5, fontWeight: FontWeight.w800, color: color),
      ),
    );
  }
}

/// Displays multi-agent spawn, progress, completion, or failure milestones cleanly.
class WorkAgentActivityCard extends StatelessWidget {
  const WorkAgentActivityCard({super.key, required this.entry, this.onTap});

  final AgentActivityEntry entry;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);
    final agent = entry.agent;
    final (roleLabel, roleIcon, roleColor) = switch (agent.role.trim().toLowerCase()) {
      'coordinator' => ('Coordinator', Icons.hub_rounded, const Color(0xFFB35F2C)),
      'researcher' => ('Researcher', Icons.travel_explore_rounded, scheme.tertiary),
      'planner' => ('Planner', Icons.architecture_rounded, scheme.primary),
      'coder' => ('Coder', Icons.code_rounded, mew.success),
      'verifier' => ('Verifier', Icons.verified_outlined, const Color(0xFF3E7CB1)),
      _ => ('Subagent', Icons.smart_toy_outlined, scheme.secondary),
    };
    final eventType = entry.eventType.trim().toLowerCase();
    final (statusLabel, statusColor) = switch (eventType) {
      'agent.spawned' => (t('已派发', 'Spawned'), scheme.primary),
      'agent.completed' => (t('已完成', 'Completed'), mew.success),
      'agent.failed' => (t('已失败', 'Failed'), scheme.error),
      'agent.cancelled' || 'agent.canceled' => (t('已取消', 'Cancelled'), mew.warning),
      _ when agent.isActive => (t('协作中', 'Active'), scheme.primary),
      _ => (t('已更新', 'Updated'), mew.warning),
    };
    final bodyText = entry.message.trim().isNotEmpty ? entry.message.trim() : agent.taskSummary.trim();
    final effortLabel = _effortBadgeLabel(agent.reasoningEffort);

    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: MewCard(
        key: ValueKey('agent-activity-${entry.id}'),
        borderRadius: BorderRadius.circular(20),
        borderColor: statusColor.withValues(alpha: 0.34),
        onTap: onTap,
        padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            IconBadge(roleIcon, size: 30, iconSize: 15.5, color: roleColor),
            const SizedBox(width: 9),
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
                        agent.name.isNotEmpty ? agent.name : roleLabel,
                        style: theme.textTheme.labelLarge?.copyWith(fontWeight: FontWeight.w700),
                      ),
                      MewPillBadge(label: roleLabel, color: roleColor, compact: true),
                      MewPillBadge(label: statusLabel, color: statusColor, dot: agent.isActive, compact: true),
                      if (effortLabel != null)
                        MewPillBadge(
                          label: effortLabel,
                          icon: Icons.psychology_outlined,
                          color: scheme.tertiary,
                          compact: true,
                        ),
                    ],
                  ),
                  if (bodyText.isNotEmpty) ...[
                    const SizedBox(height: 4),
                    Text(
                      bodyText,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant, height: 1.38),
                    ),
                  ],
                ],
              ),
            ),
            if (onTap != null) ...[
              const SizedBox(width: 4),
              Icon(Icons.chevron_right_rounded, size: 18, color: scheme.onSurfaceVariant),
            ],
          ],
        ),
      ),
    );
  }
}

String? _effortBadgeLabel(String raw) {
  final trimmed = raw.trim();
  if (trimmed.isEmpty) return null;
  return WorkReasoningEffort.fromWire(trimmed).label;
}

String _formatDuration(int ms) {
  if (ms < 1000) return '${ms}ms';
  return '${(ms / 1000).toStringAsFixed(1)}s';
}
