import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../core/i18n.dart';
import '../../core/util.dart';
import '../../work/work.dart';
import '../theme.dart';
import '../widgets/common.dart';
import '../widgets/desktop_layout.dart';
import '../widgets/mew_dropdown.dart';
import '../widgets/motion.dart';
import 'work_slash_palette.dart';

/// Floating MewHub-styled work composer supporting multi-line task prompts,
/// Codex native slash command palette (`Actions`), anchored [MewDropdownButton]
/// approval policy & unified 6-level reasoning effort (`Low`..`✦ Ultra`),
/// skills picker, live diff stats chip, mid-turn Steer, red Kill Switch,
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
    this.engineLabel = 'Codex',
    this.pendingOutbox = const [],
    this.onFlushOutbox,
    this.onCancelOutbox,
    this.diffCount = 0,
    this.onOpenInspector,
    this.sendOnEnter = false,
    this.reasoningEffort = WorkReasoningEffort.high,
    this.onReasoningChanged,
    this.executionTier = WorkExecutionTier.standard,
    this.onExecutionTierChanged,
    this.onOpenSkills,
    this.filesChanged = 0,
    this.additions = 0,
    this.deletions = 0,
  });

  final bool isRunning;
  final bool isOnline;
  final WorkApprovalPolicy approvalPolicy;
  final String modelLabel;
  final String engineLabel;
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
  final WorkReasoningEffort reasoningEffort;
  final ValueChanged<WorkReasoningEffort>? onReasoningChanged;
  final WorkExecutionTier executionTier;
  final ValueChanged<WorkExecutionTier>? onExecutionTierChanged;
  final VoidCallback? onOpenSkills;
  final int filesChanged;
  final int additions;
  final int deletions;

  @override
  State<WorkComposer> createState() => WorkComposerState();
}

class WorkComposerState extends State<WorkComposer> {
  final _text = TextEditingController();
  late final FocusNode _focus = FocusNode(onKeyEvent: _handleKeyEvent);
  bool _sending = false;
  bool _paletteDismissed = false;
  bool _paletteManualOpen = false;
  int _activeSlashIndex = 0;
  String _lastText = '';

  @override
  void initState() {
    super.initState();
    _text.addListener(_onChanged);
    _focus.addListener(_onFocusChanged);
  }

  @override
  void dispose() {
    _text.removeListener(_onChanged);
    _focus.removeListener(_onFocusChanged);
    _text.dispose();
    _focus.dispose();
    super.dispose();
  }

  void _onFocusChanged() {
    if (mounted) setState(() {});
  }

  void _onChanged() {
    final next = _text.text;
    if (next != _lastText) {
      _lastText = next;
      _paletteDismissed = false;
      _activeSlashIndex = 0;
      if (_paletteManualOpen && next.isNotEmpty) {
        _paletteManualOpen = false;
      }
    }
    if (mounted) setState(() {});
  }

  /// Prefills the composer without programmatically requesting soft keyboard focus.
  void setText(String value) {
    _text.text = value;
    _text.selection = TextSelection.collapsed(offset: value.length);
  }

  /// Appends a file reference or snippet onto a new line without stealing focus.
  void appendSnippet(String snippet) {
    final current = _text.text;
    final next = current.trim().isEmpty ? snippet : '$current\n$snippet';
    setText(next);
  }

  /// Inserts an inline token (such as `/skill-slug `) without stealing focus.
  void insertInline(String token) {
    final current = _text.text;
    final needsSpace = current.isNotEmpty && !current.endsWith(' ') && !current.endsWith('\n');
    setText(needsSpace ? '$current $token' : '$current$token');
  }

  void unfocus() {
    _focus.unfocus();
    FocusManager.instance.primaryFocus?.unfocus();
  }

  bool get _hasText => _text.text.trim().isNotEmpty;

  String? get _activeSlashQuery {
    if (_paletteDismissed) return null;
    final raw = _text.text;
    if (raw.startsWith('/') && !raw.contains('\n') && !RegExp(r'\s').hasMatch(raw)) {
      return raw.substring(1);
    }
    if (_paletteManualOpen) {
      return '';
    }
    return null;
  }

  List<WorkSlashCommand> get _slashCommands {
    final query = _activeSlashQuery;
    if (query == null) return const [];
    return filterWorkSlashCommands(query);
  }

  void _toggleSlashPalette() {
    final visible = _slashCommands.isNotEmpty;
    setState(() {
      if (visible) {
        _paletteManualOpen = false;
        _paletteDismissed = true;
      } else {
        _paletteManualOpen = true;
        _paletteDismissed = false;
        _activeSlashIndex = 0;
      }
    });
  }

  void _acceptSlashCommand(WorkSlashCommand cmd, {required bool allowImmediateExecute}) {
    setState(() {
      _paletteManualOpen = false;
      _paletteDismissed = true;
      _activeSlashIndex = 0;
    });
    if (allowImmediateExecute && cmd.immediate && cmd.argHint.isEmpty && !_sending) {
      _text.clear();
      unawaited(HapticFeedback.lightImpact());
      unawaited(_dispatchSlashDirect('/${cmd.name}'));
      return;
    }
    setText('/${cmd.name} ');
  }

  Future<void> _dispatchSlashDirect(String command) async {
    setState(() => _sending = true);
    try {
      await widget.onSend(command);
    } finally {
      if (mounted) setState(() => _sending = false);
    }
  }

  KeyEventResult _handleKeyEvent(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) {
      return KeyEventResult.ignored;
    }

    final cmds = _slashCommands;
    final key = event.logicalKey;
    if (cmds.isNotEmpty) {
      if (key == LogicalKeyboardKey.arrowDown) {
        setState(() => _activeSlashIndex = (_activeSlashIndex + 1) % cmds.length);
        return KeyEventResult.handled;
      }
      if (key == LogicalKeyboardKey.arrowUp) {
        setState(() => _activeSlashIndex = (_activeSlashIndex - 1 + cmds.length) % cmds.length);
        return KeyEventResult.handled;
      }
      if (event is KeyDownEvent && key == LogicalKeyboardKey.escape) {
        setState(() {
          _paletteManualOpen = false;
          _paletteDismissed = true;
        });
        return KeyEventResult.handled;
      }
      if (event is KeyDownEvent && key == LogicalKeyboardKey.tab) {
        _acceptSlashCommand(cmds[_activeSlashIndex.clamp(0, cmds.length - 1)], allowImmediateExecute: false);
        return KeyEventResult.handled;
      }
      if (event is KeyDownEvent && (key == LogicalKeyboardKey.enter || key == LogicalKeyboardKey.numpadEnter)) {
        final composing = _text.value.composing;
        final isComposing = composing.isValid && !composing.isCollapsed;
        final kb = HardwareKeyboard.instance;
        final hasMod = kb.isShiftPressed || kb.isAltPressed || kb.isControlPressed || kb.isMetaPressed;
        if (!isComposing && !hasMod) {
          _acceptSlashCommand(cmds[_activeSlashIndex.clamp(0, cmds.length - 1)], allowImmediateExecute: true);
          return KeyEventResult.handled;
        }
      }
    }

    if (MewDesktop.isDesktop || widget.sendOnEnter) {
      return handleDesktopComposerKeyEvent(_text, event, () => unawaited(_submit()));
    }
    return KeyEventResult.ignored;
  }

  Future<void> _submit() async {
    final trimmed = _text.text.trim();
    if (trimmed.isEmpty || _sending) return;
    setState(() {
      _sending = true;
      _paletteManualOpen = false;
      _paletteDismissed = false;
    });
    try {
      _text.clear();
      unawaited(HapticFeedback.lightImpact());
      if (widget.isRunning && !trimmed.startsWith('/')) {
        await widget.onSteer(trimmed);
      } else {
        await widget.onSend(trimmed);
      }
    } finally {
      if (mounted) setState(() => _sending = false);
    }
  }

  Future<void> _handlePolicySelected(WorkApprovalPolicy policy) async {
    if (policy == widget.approvalPolicy) return;
    if (policy == WorkApprovalPolicy.fullBypass) {
      unfocus();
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
      if (!ok || !mounted) return;
    }
    widget.onPolicyChanged(policy);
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
      accentColor: _kBypassTint,
      dividerBefore: true,
    ),
  ];

  List<MewDropdownOption<WorkReasoningEffort>> _reasoningOptions() => [
    for (final effort in WorkReasoningEffort.values)
      MewDropdownOption(
        value: effort,
        label: effort.label,
        subtitle: t(effort.descZh, effort.descEn),
        icon: effort.isUltra ? Icons.auto_awesome_rounded : Icons.psychology_outlined,
        accentColor: effort.isUltra ? _kUltraAccent : null,
      ),
  ];

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);
    final dark = theme.brightness == Brightness.dark;
    final focused = _focus.hasFocus;
    final effectiveEffort = WorkReasoningEffort.effective(widget.reasoningEffort, widget.executionTier);
    final isUltra = effectiveEffort.isUltra;
    final slashCommands = _slashCommands;
    final paletteOpen = slashCommands.isNotEmpty;
    final policyTint = switch (widget.approvalPolicy) {
      WorkApprovalPolicy.plan => scheme.tertiary,
      WorkApprovalPolicy.ask => scheme.primary,
      WorkApprovalPolicy.sandboxAuto => mew.success,
      WorkApprovalPolicy.fullBypass => _kBypassTint,
    };

    return SafeArea(
      top: false,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 4, 12, 10),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (paletteOpen)
              WorkSlashPalette(
                commands: slashCommands,
                activeIndex: _activeSlashIndex,
                engineLabel: widget.engineLabel,
                onHoverIndex: (idx) {
                  if (_activeSlashIndex != idx) setState(() => _activeSlashIndex = idx);
                },
                onSelect: (cmd) => _acceptSlashCommand(cmd, allowImmediateExecute: true),
              ),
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
                      : widget.approvalPolicy == WorkApprovalPolicy.fullBypass
                      ? _kBypassTint.withValues(alpha: 0.48)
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
                      textInputAction: (widget.sendOnEnter && !MewDesktop.isDesktop)
                          ? TextInputAction.send
                          : TextInputAction.newline,
                      onSubmitted: (widget.sendOnEnter && !MewDesktop.isDesktop) ? (_) => _submit() : null,
                      style: theme.textTheme.bodyLarge?.copyWith(fontSize: 15, height: 1.45),
                      decoration: InputDecoration(
                        hintText: widget.isRunning
                            ? t('输入纠偏指令，或 / 调用命令…', 'Steer mid-turn, or type / for actions…')
                            : (widget.isOnline
                                  ? t('布置任务，或输入 / 查看命令…', 'Assign a task, or type / for actions…')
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
                        Expanded(
                          child: SingleChildScrollView(
                            scrollDirection: Axis.horizontal,
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                _SlashToggleButton(
                                  key: const ValueKey('work-composer-slash'),
                                  active: paletteOpen,
                                  onTap: _toggleSlashPalette,
                                ),
                                const SizedBox(width: 6),
                                MewDropdownButton<WorkApprovalPolicy>(
                                  key: const ValueKey('work-composer-policy'),
                                  value: widget.approvalPolicy,
                                  options: _policyOptions(scheme, mew),
                                  compact: true,
                                  tint: policyTint,
                                  title: t('审批策略', 'Approval policy'),
                                  maxPopoverWidth: 268,
                                  onChanged: (policy) => unawaited(_handlePolicySelected(policy)),
                                ),
                                const SizedBox(width: 6),
                                MewDropdownButton<WorkReasoningEffort>(
                                  key: const ValueKey('work-composer-reasoning'),
                                  value: effectiveEffort,
                                  options: _reasoningOptions(),
                                  compact: true,
                                  leadingIcon: isUltra ? Icons.auto_awesome_rounded : Icons.psychology_outlined,
                                  tint: isUltra ? _kUltraAccent : scheme.tertiary,
                                  title: null,
                                  maxPopoverWidth: 268,
                                  onChanged:
                                      (widget.onReasoningChanged == null && widget.onExecutionTierChanged == null)
                                      ? null
                                      : (effort) {
                                          widget.onReasoningChanged?.call(effort);
                                          widget.onExecutionTierChanged?.call(effort.impliedExecutionTier);
                                        },
                                ),
                                const SizedBox(width: 6),
                                ConstrainedBox(
                                  constraints: const BoxConstraints(maxWidth: 164),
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
                                if (widget.onOpenSkills != null) ...[
                                  const SizedBox(width: 6),
                                  _CompactChip(
                                    key: const ValueKey('work-composer-skills'),
                                    icon: Icons.auto_fix_high_rounded,
                                    label: t('技能', 'Skills'),
                                    onTap: () {
                                      unfocus();
                                      widget.onOpenSkills!();
                                    },
                                  ),
                                ],
                                if (widget.onOpenInspector != null) ...[
                                  const SizedBox(width: 6),
                                  _InspectorQuickButton(
                                    diffCount: widget.filesChanged > 0 ? widget.filesChanged : widget.diffCount,
                                    additions: widget.additions,
                                    deletions: widget.deletions,
                                    onTap: () {
                                      unfocus();
                                      widget.onOpenInspector!();
                                    },
                                  ),
                                ],
                              ],
                            ),
                          ),
                        ),
                        const SizedBox(width: 6),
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

const Color _kBypassTint = Color(0xFFD9532F);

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

const Color _kUltraAccent = Color(0xFFB35F2C);

class _SlashToggleButton extends StatelessWidget {
  const _SlashToggleButton({super.key, required this.active, required this.onTap});

  final bool active;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);
    final dark = theme.brightness == Brightness.dark;

    return Tooltip(
      message: t('命令面板 (/)', 'Actions palette (/)'),
      child: Material(
        color: active ? scheme.primary.withValues(alpha: dark ? 0.24 : 0.14) : mew.cardSurface,
        shape: StadiumBorder(
          side: BorderSide(
            color: active ? scheme.primary.withValues(alpha: 0.56) : mew.cardBorder,
            width: active ? 1.0 : 0.8,
          ),
        ),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onTap,
          child: SizedBox(
            width: 30,
            height: 29,
            child: Center(
              child: Text(
                '/',
                style: theme.textTheme.labelLarge?.copyWith(
                  color: active ? scheme.primary : scheme.onSurfaceVariant,
                  fontWeight: FontWeight.w800,
                  fontSize: 13.5,
                  height: 1.0,
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _CompactChip extends StatelessWidget {
  const _CompactChip({super.key, required this.icon, required this.label, required this.onTap});

  final IconData icon;
  final String label;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);
    return Material(
      color: mew.cardSurface,
      shape: StadiumBorder(side: BorderSide(color: mew.cardBorder, width: 0.8)),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 6),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(icon, size: 14, color: scheme.onSurfaceVariant),
              const SizedBox(width: 4),
              Flexible(
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.labelSmall?.copyWith(
                    color: scheme.onSurfaceVariant,
                    fontWeight: FontWeight.w600,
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

class _InspectorQuickButton extends StatelessWidget {
  const _InspectorQuickButton({
    required this.diffCount,
    required this.additions,
    required this.deletions,
    required this.onTap,
  });

  final int diffCount;
  final int additions;
  final int deletions;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final mew = MewThemeColors.of(context);
    final hasLineStats = additions > 0 || deletions > 0;
    final hasChanges = diffCount > 0 || hasLineStats;
    return Tooltip(
      message: t('检视器（文件 / Diff / 终端）', 'Inspector (Files / Diff / Terminal)'),
      child: Material(
        color: hasChanges ? scheme.primary.withValues(alpha: 0.12) : mew.cardSurface,
        shape: StadiumBorder(
          side: BorderSide(color: hasChanges ? scheme.primary.withValues(alpha: 0.35) : mew.cardBorder, width: 0.8),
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
                Icon(Icons.difference_outlined, size: 14, color: hasChanges ? scheme.primary : scheme.onSurfaceVariant),
                if (hasLineStats) ...[
                  const SizedBox(width: 4),
                  Text(
                    '+$additions',
                    style: Theme.of(context).textTheme.labelSmall?.copyWith(
                      color: mew.success,
                      fontWeight: FontWeight.w800,
                      fontFeatures: const [FontFeature.tabularFigures()],
                    ),
                  ),
                  const SizedBox(width: 3),
                  Text(
                    '-$deletions',
                    style: Theme.of(context).textTheme.labelSmall?.copyWith(
                      color: scheme.error,
                      fontWeight: FontWeight.w800,
                      fontFeatures: const [FontFeature.tabularFigures()],
                    ),
                  ),
                ] else if (diffCount > 0) ...[
                  const SizedBox(width: 4),
                  Text(
                    '$diffCount',
                    style: Theme.of(context).textTheme.labelSmall?.copyWith(
                      color: scheme.primary,
                      fontWeight: FontWeight.w700,
                      fontFeatures: const [FontFeature.tabularFigures()],
                    ),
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
