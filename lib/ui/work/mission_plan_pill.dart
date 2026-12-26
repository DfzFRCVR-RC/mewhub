import 'dart:async';
import 'dart:ui' show ImageFilter;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../core/i18n.dart';
import '../../work/work.dart';
import '../theme.dart';
import '../widgets/motion.dart';

/// Antigravity-style 38px frosted progress pill pinned below [WorkHeader].
///
/// Displays live step counts, active step summary, and an isolated elapsed timer.
/// Tapping expands the full interactive Mission Plan checklist with inline
/// mid-turn steering ("插入纠偏指令") while the remote agent is running.
class MissionPlanPill extends StatefulWidget {
  const MissionPlanPill({
    super.key,
    required this.steps,
    required this.sessionState,
    this.startedAt,
    this.onSteer,
    this.onJumpToSeq,
  });

  final List<WorkPlanStep> steps;
  final WorkSessionState sessionState;
  final DateTime? startedAt;
  final Future<void> Function(String instruction)? onSteer;
  final ValueChanged<int>? onJumpToSeq;

  @override
  State<MissionPlanPill> createState() => _MissionPlanPillState();
}

class _MissionPlanPillState extends State<MissionPlanPill> {
  bool _expanded = false;
  bool _sendingSteer = false;
  final _steerController = TextEditingController();
  final _steerFocus = FocusNode();

  @override
  void dispose() {
    _steerController.dispose();
    _steerFocus.dispose();
    super.dispose();
  }

  bool get _isActive => widget.sessionState.isActive;

  WorkPlanStep? get _currentStep {
    for (final step in widget.steps) {
      if (step.status == WorkPlanStepStatus.inProgress) return step;
    }
    for (final step in widget.steps) {
      if (step.status == WorkPlanStepStatus.pending) return step;
    }
    return widget.steps.isEmpty ? null : widget.steps.last;
  }

  Future<void> _submitSteer() async {
    final text = _steerController.text.trim();
    if (text.isEmpty || _sendingSteer || widget.onSteer == null) return;
    setState(() => _sendingSteer = true);
    try {
      await widget.onSteer!(text);
      if (mounted) {
        _steerController.clear();
        _steerFocus.unfocus();
        unawaited(HapticFeedback.lightImpact());
      }
    } finally {
      if (mounted) setState(() => _sendingSteer = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    if (widget.steps.isEmpty && !_isActive) {
      return const SizedBox.shrink();
    }

    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);
    final dark = theme.brightness == Brightness.dark;
    final total = widget.steps.length;
    final completed = widget.steps.where((s) => s.status == WorkPlanStepStatus.completed).length;
    final failed = widget.steps.where((s) => s.status == WorkPlanStepStatus.failed).length;
    final current = _currentStep;
    final progress = total == 0 ? null : (completed / total).clamp(0.0, 1.0);

    final statusColor = switch (widget.sessionState) {
      WorkSessionState.waitingApproval => mew.warning,
      WorkSessionState.error => scheme.error,
      WorkSessionState.running || WorkSessionState.draining => scheme.primary,
      _ => failed > 0 ? scheme.error : mew.success,
    };

    final headline = current != null
        ? current.title
        : switch (widget.sessionState) {
            WorkSessionState.waitingApproval => t('等待高危操作审批…', 'Awaiting approval…'),
            WorkSessionState.waitingInput => t('等待输入…', 'Waiting for input…'),
            WorkSessionState.draining => t('节点升级排空中…', 'Draining for upgrade…'),
            WorkSessionState.error => t('执行出现异常', 'Execution error'),
            WorkSessionState.running => t('远端代理正在分析与执行…', 'Agent analyzing & running…'),
            _ => t('任务计划已完成', 'Mission plan complete'),
          };

    final borderColor = _isActive
        ? statusColor.withValues(alpha: dark ? 0.36 : 0.28)
        : mew.cardBorder.withValues(alpha: dark ? 0.88 : 0.92);

    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 4, 12, 4),
      child: ClipRRect(
        borderRadius: _expanded ? MewRadius.rMd : MewRadius.rPill,
        child: BackdropFilter(
          filter: ImageFilter.blur(sigmaX: 12, sigmaY: 12),
          child: AnimatedContainer(
            duration: MewMotion.duration(context, MewMotion.fast),
            curve: MewMotion.decelerate,
            decoration: BoxDecoration(
              color: mew.glassSurface.withValues(alpha: dark ? 0.86 : 0.92),
              borderRadius: _expanded ? MewRadius.rMd : MewRadius.rPill,
              border: Border.all(color: borderColor, width: 0.9),
              boxShadow: MewShadows.soft(context),
            ),
            child: Material(
              type: MaterialType.transparency,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  InkWell(
                    key: const ValueKey('mission-plan-pill'),
                    borderRadius: _expanded ? MewRadius.rMd : MewRadius.rPill,
                    onTap: () {
                      FocusManager.instance.primaryFocus?.unfocus();
                      unawaited(HapticFeedback.selectionClick());
                      setState(() => _expanded = !_expanded);
                    },
                    child: SizedBox(
                      height: 38,
                      child: Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 12),
                        child: Row(
                          children: [
                            _LeadingIndicator(
                              active: _isActive,
                              waitingApproval: widget.sessionState == WorkSessionState.waitingApproval,
                              hasError: failed > 0 || widget.sessionState == WorkSessionState.error,
                              color: statusColor,
                            ),
                            const SizedBox(width: 8),
                            if (total > 0) ...[
                              Container(
                                padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                                decoration: BoxDecoration(
                                  color: statusColor.withValues(alpha: dark ? 0.20 : 0.12),
                                  borderRadius: MewRadius.rPill,
                                ),
                                child: Text(
                                  '$completed/$total',
                                  style: theme.textTheme.labelSmall?.copyWith(
                                    color: statusColor,
                                    fontWeight: FontWeight.w700,
                                    fontSize: 10.5,
                                  ),
                                ),
                              ),
                              const SizedBox(width: 8),
                            ],
                            Expanded(
                              child: Text(
                                headline,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: theme.textTheme.labelMedium?.copyWith(
                                  fontWeight: FontWeight.w600,
                                  color: scheme.onSurface,
                                ),
                              ),
                            ),
                            if (widget.startedAt != null) ...[
                              const SizedBox(width: 8),
                              _WorkElapsedClock(
                                start: widget.startedAt!,
                                running: _isActive,
                                style: theme.textTheme.labelSmall?.copyWith(
                                  color: scheme.onSurfaceVariant,
                                  fontFeatures: const [FontFeature.tabularFigures()],
                                ),
                              ),
                            ],
                            const SizedBox(width: 4),
                            AnimatedRotation(
                              turns: _expanded ? 0.5 : 0,
                              duration: MewMotion.duration(context, MewMotion.fast),
                              curve: MewMotion.decelerate,
                              child: Icon(Icons.expand_more_rounded, size: 18, color: scheme.onSurfaceVariant),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                  () {
                    final body = _expanded
                        ? _ExpandedPlanBody(
                            steps: widget.steps,
                            progress: progress,
                            isActive: _isActive,
                            statusColor: statusColor,
                            steerController: _steerController,
                            steerFocus: _steerFocus,
                            sendingSteer: _sendingSteer,
                            onSteerSubmit: widget.onSteer == null ? null : _submitSteer,
                            onJumpToSeq: widget.onJumpToSeq,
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
        ),
      ),
    );
  }
}

class _LeadingIndicator extends StatelessWidget {
  const _LeadingIndicator({
    required this.active,
    required this.waitingApproval,
    required this.hasError,
    required this.color,
  });

  final bool active;
  final bool waitingApproval;
  final bool hasError;
  final Color color;

  @override
  Widget build(BuildContext context) {
    if (waitingApproval) {
      return Icon(Icons.gpp_maybe_rounded, size: 16, color: color);
    }
    if (hasError) {
      return Icon(Icons.error_outline_rounded, size: 16, color: color);
    }
    if (active) {
      return SizedBox(width: 14, height: 14, child: CircularProgressIndicator(strokeWidth: 2, color: color));
    }
    return Icon(Icons.check_circle_rounded, size: 16, color: color);
  }
}

class _ExpandedPlanBody extends StatelessWidget {
  const _ExpandedPlanBody({
    required this.steps,
    required this.progress,
    required this.isActive,
    required this.statusColor,
    required this.steerController,
    required this.steerFocus,
    required this.sendingSteer,
    required this.onSteerSubmit,
    required this.onJumpToSeq,
  });

  final List<WorkPlanStep> steps;
  final double? progress;
  final bool isActive;
  final Color statusColor;
  final TextEditingController steerController;
  final FocusNode steerFocus;
  final bool sendingSteer;
  final VoidCallback? onSteerSubmit;
  final ValueChanged<int>? onJumpToSeq;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);

    return Container(
      key: const ValueKey('mission-plan-sheet'),
      padding: const EdgeInsets.fromLTRB(12, 2, 12, 12),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          MewAnimatedProgressBar(value: isActive ? progress : (progress ?? 1.0), height: 4.5, color: statusColor),
          const SizedBox(height: 10),
          if (steps.isEmpty)
            Text(
              t('代理正在动态规划步骤…', 'Agent is building an execution plan…'),
              style: theme.textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
            )
          else
            ConstrainedBox(
              constraints: const BoxConstraints(maxHeight: 220),
              child: ListView.separated(
                shrinkWrap: true,
                padding: EdgeInsets.zero,
                itemCount: steps.length,
                separatorBuilder: (_, _) => const SizedBox(height: 6),
                itemBuilder: (context, index) {
                  final step = steps[index];
                  final canJump = step.targetEventSeq != null && onJumpToSeq != null;
                  return InkWell(
                    borderRadius: MewRadius.rXs,
                    onTap: canJump ? () => onJumpToSeq!(step.targetEventSeq!) : null,
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 3),
                      child: Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Padding(padding: const EdgeInsets.only(top: 1.5), child: _stepIcon(step.status, scheme, mew)),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  step.title,
                                  style: theme.textTheme.bodySmall?.copyWith(
                                    fontWeight: step.status == WorkPlanStepStatus.inProgress
                                        ? FontWeight.w700
                                        : FontWeight.w500,
                                    color: step.status == WorkPlanStepStatus.skipped
                                        ? scheme.onSurfaceVariant
                                        : scheme.onSurface,
                                    decoration: step.status == WorkPlanStepStatus.skipped
                                        ? TextDecoration.lineThrough
                                        : null,
                                  ),
                                ),
                                if (step.detail != null && step.detail!.trim().isNotEmpty)
                                  Padding(
                                    padding: const EdgeInsets.only(top: 2),
                                    child: Text(
                                      step.detail!,
                                      maxLines: 2,
                                      overflow: TextOverflow.ellipsis,
                                      style: theme.textTheme.labelSmall?.copyWith(color: scheme.onSurfaceVariant),
                                    ),
                                  ),
                              ],
                            ),
                          ),
                          if (canJump) Icon(Icons.north_east_rounded, size: 14, color: scheme.onSurfaceVariant),
                        ],
                      ),
                    ),
                  );
                },
              ),
            ),
          if (isActive && onSteerSubmit != null) ...[
            const SizedBox(height: 10),
            Divider(height: 1, color: mew.cardBorder.withValues(alpha: 0.7)),
            const SizedBox(height: 8),
            Row(
              children: [
                Expanded(
                  child: TextField(
                    key: const ValueKey('mission-plan-steer-input'),
                    controller: steerController,
                    focusNode: steerFocus,
                    autofocus: false,
                    textInputAction: TextInputAction.send,
                    onSubmitted: (_) => onSteerSubmit!(),
                    style: theme.textTheme.bodySmall,
                    decoration: InputDecoration(
                      isDense: true,
                      hintText: t('插入纠偏指令（不中断当前上下文）…', 'Insert mid-turn steering instruction…'),
                      contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
                      border: OutlineInputBorder(
                        borderRadius: MewRadius.rPill,
                        borderSide: BorderSide(color: mew.cardBorder),
                      ),
                      enabledBorder: OutlineInputBorder(
                        borderRadius: MewRadius.rPill,
                        borderSide: BorderSide(color: mew.cardBorder),
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                FilledButton.tonalIcon(
                  key: const ValueKey('mission-plan-steer-send'),
                  style: FilledButton.styleFrom(
                    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                    visualDensity: VisualDensity.compact,
                    shape: const StadiumBorder(),
                  ),
                  onPressed: sendingSteer ? null : onSteerSubmit,
                  icon: const Icon(Icons.alt_route_rounded, size: 15),
                  label: Text(t('纠偏', 'Steer')),
                ),
              ],
            ),
          ],
        ],
      ),
    );
  }

  Widget _stepIcon(WorkPlanStepStatus status, ColorScheme scheme, MewThemeColors mew) => switch (status) {
    WorkPlanStepStatus.completed => Icon(Icons.check_circle_rounded, size: 15, color: mew.success),
    WorkPlanStepStatus.inProgress => Icon(Icons.play_circle_filled_rounded, size: 15, color: scheme.primary),
    WorkPlanStepStatus.failed => Icon(Icons.cancel_rounded, size: 15, color: scheme.error),
    WorkPlanStepStatus.skipped => Icon(Icons.remove_circle_outline_rounded, size: 15, color: scheme.outline),
    WorkPlanStepStatus.pending => Icon(Icons.radio_button_unchecked_rounded, size: 15, color: scheme.outline),
  };
}

/// Isolated elapsed-time label that ticks only while [running] is true.
class _WorkElapsedClock extends StatefulWidget {
  const _WorkElapsedClock({required this.start, required this.running, this.style});

  final DateTime start;
  final bool running;
  final TextStyle? style;

  @override
  State<_WorkElapsedClock> createState() => _WorkElapsedClockState();
}

class _WorkElapsedClockState extends State<_WorkElapsedClock> {
  Timer? _timer;
  DateTime? _stoppedAt;

  @override
  void initState() {
    super.initState();
    _sync();
  }

  @override
  void didUpdateWidget(_WorkElapsedClock oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.running && !widget.running) {
      _stoppedAt = DateTime.now();
    } else if (!oldWidget.running && widget.running) {
      _stoppedAt = null;
    }
    _sync();
  }

  void _sync() {
    if (widget.running) {
      _timer ??= Timer.periodic(const Duration(seconds: 1), (_) {
        if (mounted) setState(() {});
      });
    } else {
      _timer?.cancel();
      _timer = null;
    }
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final end = widget.running ? DateTime.now() : (_stoppedAt ?? DateTime.now());
    final diff = end.difference(widget.start);
    final totalSec = diff.inSeconds < 0 ? 0 : diff.inSeconds;
    final mins = totalSec ~/ 60;
    final secs = totalSec % 60;
    final label = mins > 0 ? '${mins}m${secs.toString().padLeft(2, '0')}s' : '${secs}s';
    return Text(label, style: widget.style);
  }
}
