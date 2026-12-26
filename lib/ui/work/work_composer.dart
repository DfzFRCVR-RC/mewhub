import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../core/i18n.dart';
import '../../core/util.dart';
import '../../work/work.dart';
import '../theme.dart';
import '../widgets/motion.dart';

/// Floating MewHub-styled work composer supporting multi-line task prompts,
/// approval policy switching, model switching, mid-turn Steer, red Kill Switch,
/// and dashed offline outbox queue cards (`work_outbox`).
class WorkComposer extends StatefulWidget {
  const WorkComposer({
    super.key,
    required this.isRunning,
    required this.isOnline,
    required this.approvalPolicy,
    required this.modelLabel,
    required this.onSend,
    required this.onSteer,
    required this.onKillSwitch,
    required this.onPolicyChanged,
    required this.onPickModel,
    this.pendingOutbox = const [],
    this.onFlushOutbox,
    this.onCancelOutbox,
    this.diffCount = 0,
    this.onOpenInspector,
    this.sendOnEnter = false,
  });

  final bool isRunning;
  final bool isOnline;
  final WorkApprovalPolicy approvalPolicy;
  final String modelLabel;
  final Future<void> Function(String text) onSend;
  final Future<void> Function(String instruction) onSteer;
  final VoidCallback onKillSwitch;
  final ValueChanged<WorkApprovalPolicy> onPolicyChanged;
  final VoidCallback onPickModel;
  final List<WorkOutboxItem> pendingOutbox;
  final VoidCallback? onFlushOutbox;
  final ValueChanged<String>? onCancelOutbox;
  final int diffCount;
  final VoidCallback? onOpenInspector;
  final bool sendOnEnter;

  @override
  State<WorkComposer> createState() => WorkComposerState();
}

class WorkComposerState extends State<WorkComposer> {
  final _text = TextEditingController();
  final _focus = FocusNode();
  bool _sending = false;

  @override
  void initState() {
    super.initState();
    _text.addListener(_onChanged);
    _focus.addListener(_onChanged);
  }

  @override
  void dispose() {
    _text.removeListener(_onChanged);
    _focus.removeListener(_onChanged);
    _text.dispose();
    _focus.dispose();
    super.dispose();
  }

  void _onChanged() {
    if (mounted) setState(() {});
  }

  /// Prefills the composer without programmatically requesting soft keyboard focus.
  void setText(String value) {
    _text.text = value;
    _text.selection = TextSelection.collapsed(offset: value.length);
  }

  /// Appends a file reference or snippet into the draft without stealing focus.
  void appendSnippet(String snippet) {
    final current = _text.text;
    final next = current.trim().isEmpty ? snippet : '$current\n$snippet';
    setText(next);
  }

  void unfocus() {
    _focus.unfocus();
    FocusManager.instance.primaryFocus?.unfocus();
  }

  bool get _hasText => _text.text.trim().isNotEmpty;

  Future<void> _submit() async {
    final trimmed = _text.text.trim();
    if (trimmed.isEmpty || _sending) return;
    setState(() => _sending = true);
    try {
      _text.clear();
      unawaited(HapticFeedback.lightImpact());
      if (widget.isRunning) {
        await widget.onSteer(trimmed);
      } else {
        await widget.onSend(trimmed);
      }
    } finally {
      if (mounted) setState(() => _sending = false);
    }
  }

  Future<void> _pickPolicy() async {
    unfocus();
    final selected = await showModalBottomSheet<WorkApprovalPolicy>(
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
              Padding(
                padding: const EdgeInsets.fromLTRB(6, 0, 6, 10),
                child: Text(
                  t('审批策略', 'Approval policy'),
                  style: Theme.of(ctx).textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w700),
                ),
              ),
              _policyTile(
                ctx,
                WorkApprovalPolicy.plan,
                Icons.architecture_rounded,
                t('仅规划 (Plan)', 'Plan only'),
                t('仅分析与生成修改计划，不直接改动文件或执行写入命令', 'Analyze and plan only without mutating files'),
              ),
              _policyTile(
                ctx,
                WorkApprovalPolicy.ask,
                Icons.verified_user_outlined,
                t('逐项审批 (Ask)', 'Ask before risky actions'),
                t('L0 只读探查自动放行，L1–L3 变更和命令均需你确认（推荐）', 'Auto-run L0 reads; prompt on L1–L3 actions (Recommended)'),
              ),
              _policyTile(
                ctx,
                WorkApprovalPolicy.sandboxAuto,
                Icons.bolt_rounded,
                t('沙盒自动 (Sandbox Auto)', 'Sandbox auto'),
                t('在隔离沙盒内自动放行 L0–L1；L2–L3 高危操作仍强制审批', 'Auto-allow L0–L1 inside sandbox; L2–L3 always ask'),
              ),
            ],
          ),
        ),
      ),
    );
    if (selected != null && mounted) {
      widget.onPolicyChanged(selected);
    }
  }

  Widget _policyTile(BuildContext ctx, WorkApprovalPolicy policy, IconData icon, String title, String subtitle) {
    final selected = widget.approvalPolicy == policy;
    final scheme = Theme.of(ctx).colorScheme;
    return ListTile(
      shape: RoundedRectangleBorder(borderRadius: MewRadius.rSm),
      selected: selected,
      selectedTileColor: scheme.secondaryContainer.withValues(alpha: 0.65),
      leading: Icon(icon, color: selected ? scheme.primary : scheme.onSurfaceVariant),
      title: Text(title, style: const TextStyle(fontWeight: FontWeight.w600)),
      subtitle: Text(subtitle),
      trailing: selected ? Icon(Icons.check_rounded, color: scheme.primary) : null,
      onTap: () => Navigator.of(ctx).pop(policy),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);
    final dark = theme.brightness == Brightness.dark;
    final focused = _focus.hasFocus;

    return SafeArea(
      top: false,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 4, 12, 10),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (widget.pendingOutbox.isNotEmpty)
              _OutboxQueueStrip(
                items: widget.pendingOutbox,
                isOnline: widget.isOnline,
                onFlush: widget.onFlushOutbox,
                onCancel: widget.onCancelOutbox,
              ),
            AnimatedContainer(
              key: const ValueKey('work-composer-card'),
              duration: MewMotion.duration(context, MewMotion.fast),
              curve: MewMotion.decelerate,
              decoration: BoxDecoration(
                color: mew.elevatedSurface.withValues(alpha: dark ? 0.96 : 0.98),
                borderRadius: MewRadius.rLg,
                border: Border.all(
                  color: focused
                      ? scheme.primary.withValues(alpha: 0.55)
                      : mew.cardBorder.withValues(alpha: dark ? 0.92 : 0.96),
                  width: focused ? 1.25 : 0.9,
                ),
                boxShadow: MewShadows.floating(context),
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 4, 12, 0),
                    child: TextField(
                      key: const ValueKey('work-composer-input'),
                      controller: _text,
                      focusNode: _focus,
                      autofocus: false,
                      minLines: 1,
                      maxLines: 6,
                      textInputAction: widget.sendOnEnter ? TextInputAction.send : TextInputAction.newline,
                      onSubmitted: widget.sendOnEnter ? (_) => _submit() : null,
                      style: theme.textTheme.bodyLarge?.copyWith(fontSize: 15, height: 1.45),
                      decoration: InputDecoration(
                        hintText: widget.isRunning
                            ? t('输入纠偏指令，实时引导当前任务…', 'Send a steering instruction mid-turn…')
                            : (widget.isOnline
                                  ? t('布置一个远端工作任务…', 'Assign a remote work task…')
                                  : t('离线中：发送后将自动加入待发队列…', 'Offline: messages queue automatically…')),
                        border: InputBorder.none,
                        enabledBorder: InputBorder.none,
                        focusedBorder: InputBorder.none,
                        filled: false,
                        contentPadding: const EdgeInsets.symmetric(vertical: 11),
                      ),
                    ),
                  ),
                  Padding(
                    padding: const EdgeInsets.fromLTRB(8, 0, 8, 8),
                    child: Row(
                      children: [
                        _PolicyChip(
                          key: const ValueKey('work-composer-policy'),
                          policy: widget.approvalPolicy,
                          onTap: _pickPolicy,
                        ),
                        const SizedBox(width: 6),
                        Flexible(
                          child: _CompactChip(
                            key: const ValueKey('work-composer-model'),
                            icon: Icons.auto_awesome_rounded,
                            label: widget.modelLabel.isEmpty ? t('默认模型', 'Default') : widget.modelLabel,
                            onTap: () {
                              unfocus();
                              widget.onPickModel();
                            },
                          ),
                        ),
                        if (widget.onOpenInspector != null) ...[
                          const SizedBox(width: 6),
                          _InspectorQuickButton(
                            diffCount: widget.diffCount,
                            onTap: () {
                              unfocus();
                              widget.onOpenInspector!();
                            },
                          ),
                        ],
                        const Spacer(),
                        if (widget.isRunning) ...[
                          if (_hasText) ...[
                            FilledButton.tonalIcon(
                              key: const ValueKey('work-composer-steer'),
                              style: FilledButton.styleFrom(
                                padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 8),
                                visualDensity: VisualDensity.compact,
                                shape: const StadiumBorder(),
                              ),
                              onPressed: _sending ? null : _submit,
                              icon: const Icon(Icons.alt_route_rounded, size: 15),
                              label: Text(t('纠偏', 'Steer')),
                            ),
                            const SizedBox(width: 6),
                          ],
                          Tooltip(
                            message: t('停止 / 紧急急停', 'Stop / Kill Switch'),
                            child: MewPressScale(
                              onTap: () {
                                unfocus();
                                widget.onKillSwitch();
                              },
                              scale: 0.9,
                              child: Container(
                                key: const ValueKey('work-composer-kill'),
                                width: 38,
                                height: 38,
                                decoration: BoxDecoration(
                                  color: scheme.error,
                                  shape: BoxShape.circle,
                                  boxShadow: MewShadows.soft(context),
                                ),
                                child: Icon(Icons.stop_rounded, size: 20, color: scheme.onError),
                              ),
                            ),
                          ),
                        ] else
                          Tooltip(
                            message: widget.isOnline ? t('发送任务', 'Send task') : t('加入离线待发队列', 'Queue offline'),
                            child: MewPressScale(
                              onTap: _hasText && !_sending ? _submit : null,
                              scale: 0.9,
                              child: AnimatedContainer(
                                key: const ValueKey('work-composer-send'),
                                duration: MewMotion.duration(context, MewMotion.fast),
                                width: 38,
                                height: 38,
                                decoration: BoxDecoration(
                                  color: _hasText ? scheme.primary : scheme.surfaceContainerHigh,
                                  shape: BoxShape.circle,
                                ),
                                child: Icon(
                                  widget.isOnline ? Icons.arrow_upward_rounded : Icons.schedule_send_rounded,
                                  size: 20,
                                  color: _hasText ? scheme.onPrimary : scheme.onSurfaceVariant.withValues(alpha: 0.55),
                                ),
                              ),
                            ),
                          ),
                      ],
                    ),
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

class _OutboxQueueStrip extends StatelessWidget {
  const _OutboxQueueStrip({required this.items, required this.isOnline, this.onFlush, this.onCancel});

  final List<WorkOutboxItem> items;
  final bool isOnline;
  final VoidCallback? onFlush;
  final ValueChanged<String>? onCancel;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);

    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (final item in items.take(3))
            Padding(
              padding: const EdgeInsets.only(bottom: 6),
              child: CustomPaint(
                painter: _DashedBorderPainter(color: mew.warning.withValues(alpha: 0.7), radius: MewRadius.sm),
                child: Container(
                  key: ValueKey('work-outbox-item-${item.clientMsgId}'),
                  padding: const EdgeInsets.fromLTRB(12, 8, 8, 8),
                  decoration: BoxDecoration(color: mew.warning.withValues(alpha: 0.08), borderRadius: MewRadius.rSm),
                  child: Row(
                    children: [
                      Icon(Icons.cloud_off_rounded, size: 16, color: mew.warning),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              _describeOutboxItem(item),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: theme.textTheme.bodySmall?.copyWith(fontWeight: FontWeight.w600),
                            ),
                            Text(
                              item.lastError != null && item.lastError!.isNotEmpty
                                  ? t(
                                      '待重试(${item.retryCount}) · ${truncate(item.lastError!, 36)}',
                                      'Retry (${item.retryCount}) · ${truncate(item.lastError!, 36)}',
                                    )
                                  : t('离线待发队列 · 联网后自动按序发送', 'Queued offline · auto-replays on reconnect'),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: theme.textTheme.labelSmall?.copyWith(color: scheme.onSurfaceVariant),
                            ),
                          ],
                        ),
                      ),
                      if (isOnline && onFlush != null)
                        TextButton(
                          key: ValueKey('work-outbox-flush-${item.clientMsgId}'),
                          style: TextButton.styleFrom(
                            visualDensity: VisualDensity.compact,
                            padding: const EdgeInsets.symmetric(horizontal: 8),
                          ),
                          onPressed: onFlush,
                          child: Text(t('重发', 'Retry')),
                        ),
                      if (onCancel != null)
                        IconButton(
                          key: ValueKey('work-outbox-cancel-${item.clientMsgId}'),
                          tooltip: t('撤回待发指令', 'Cancel queued item'),
                          visualDensity: VisualDensity.compact,
                          iconSize: 17,
                          onPressed: () => onCancel!(item.clientMsgId),
                          icon: Icon(Icons.close_rounded, color: scheme.onSurfaceVariant),
                        ),
                    ],
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }

  String _describeOutboxItem(WorkOutboxItem item) {
    final prompt = asStr(item.payload['prompt'] ?? item.payload['instruction'] ?? item.payload['text']);
    if (prompt.isNotEmpty) return truncate(prompt.replaceAll(RegExp(r'\s+'), ' '), 60);
    return switch (item.kind) {
      'approval.respond' => t(
        '审批回复 (${asStr(item.payload['decision'])})',
        'Approval (${asStr(item.payload['decision'])})',
      ),
      'turn.steer' => t('纠偏指令', 'Steer instruction'),
      _ => item.kind,
    };
  }
}

class _DashedBorderPainter extends CustomPainter {
  const _DashedBorderPainter({required this.color, required this.radius});

  final Color color;
  final double radius;

  @override
  void paint(Canvas canvas, Size size) {
    final rrect = RRect.fromRectAndRadius(Offset.zero & size, Radius.circular(radius));
    final path = Path()..addRRect(rrect);
    final paint = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.1;
    const dashWidth = 5.0;
    const dashGap = 4.0;
    for (final metric in path.computeMetrics()) {
      var dist = 0.0;
      while (dist < metric.length) {
        final end = (dist + dashWidth).clamp(0.0, metric.length);
        canvas.drawPath(metric.extractPath(dist, end), paint);
        dist += dashWidth + dashGap;
      }
    }
  }

  @override
  bool shouldRepaint(_DashedBorderPainter oldDelegate) => oldDelegate.color != color || oldDelegate.radius != radius;
}

class _PolicyChip extends StatelessWidget {
  const _PolicyChip({super.key, required this.policy, required this.onTap});

  final WorkApprovalPolicy policy;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final mew = MewThemeColors.of(context);
    final (label, icon, tint) = switch (policy) {
      WorkApprovalPolicy.plan => (t('规划', 'Plan'), Icons.architecture_rounded, scheme.tertiary),
      WorkApprovalPolicy.ask => (t('审批', 'Ask'), Icons.verified_user_outlined, scheme.primary),
      WorkApprovalPolicy.sandboxAuto => (t('自动', 'Auto'), Icons.bolt_rounded, mew.success),
    };
    return _CompactChip(icon: icon, label: label, tint: tint, onTap: onTap);
  }
}

class _CompactChip extends StatelessWidget {
  const _CompactChip({super.key, required this.icon, required this.label, this.tint, required this.onTap});

  final IconData icon;
  final String label;
  final Color? tint;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);
    final color = tint ?? scheme.onSurfaceVariant;
    return Material(
      color: tint != null ? color.withValues(alpha: 0.11) : mew.cardSurface,
      shape: StadiumBorder(
        side: BorderSide(color: tint != null ? color.withValues(alpha: 0.28) : mew.cardBorder, width: 0.8),
      ),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 6),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(icon, size: 14, color: color),
              const SizedBox(width: 4),
              Flexible(
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.labelSmall?.copyWith(color: color, fontWeight: FontWeight.w600),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _InspectorQuickButton extends StatelessWidget {
  const _InspectorQuickButton({required this.diffCount, required this.onTap});

  final int diffCount;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final mew = MewThemeColors.of(context);
    return Tooltip(
      message: t('检视器（文件 / Diff / 终端）', 'Inspector (Files / Diff / Terminal)'),
      child: Material(
        color: diffCount > 0 ? scheme.primary.withValues(alpha: 0.12) : mew.cardSurface,
        shape: StadiumBorder(
          side: BorderSide(color: diffCount > 0 ? scheme.primary.withValues(alpha: 0.35) : mew.cardBorder, width: 0.8),
        ),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          key: const ValueKey('work-composer-inspector'),
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 6),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(
                  Icons.difference_outlined,
                  size: 14,
                  color: diffCount > 0 ? scheme.primary : scheme.onSurfaceVariant,
                ),
                if (diffCount > 0) ...[
                  const SizedBox(width: 4),
                  Text(
                    '$diffCount',
                    style: Theme.of(context).textTheme.labelSmall
                        ?.copyWith(color: scheme.primary, fontWeight: FontWeight.w700),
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
