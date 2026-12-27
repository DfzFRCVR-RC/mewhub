import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../core/i18n.dart';
import '../../work/work.dart';
import '../theme.dart';
import '../widgets/common.dart';
import '../widgets/motion.dart';

typedef WorkApprovalResponder = Future<void> Function(
  String approvalId,
  WorkApprovalDecision decision, {
  String? rulePattern,
  String? feedback,
  Map<String, List<String>>? answers,
});

/// Zero-token static Blast-Radius impact capsules attached to approvals and diffs.
class BlastRadiusPills extends StatelessWidget {
  const BlastRadiusPills({super.key, required this.blastRadius});

  final WorkBlastRadius blastRadius;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final mew = MewThemeColors.of(context);
    final pills = <Widget>[];

    if (blastRadius.touchesSensitivePaths) {
      final preview = blastRadius.sensitivePaths.isEmpty
          ? ''
          : ': ${blastRadius.sensitivePaths.take(2).join(', ')}${blastRadius.sensitivePaths.length > 2 ? '…' : ''}';
      pills.add(
        MewPillBadge(
          key: const ValueKey('blast-pill-sensitive'),
          label: t('高敏路径$preview', 'Sensitive paths$preview'),
          icon: Icons.gpp_bad_outlined,
          color: scheme.error,
          compact: true,
        ),
      );
    }

    if (blastRadius.addsDependencies) {
      final count = blastRadius.addedDependencies.length;
      final suffix = count > 0 ? ' +$count' : '';
      pills.add(
        MewPillBadge(
          key: const ValueKey('blast-pill-deps'),
          label: t('新增依赖$suffix', 'New deps$suffix'),
          icon: Icons.inventory_2_outlined,
          color: mew.warning,
          compact: true,
        ),
      );
    }

    if (blastRadius.publicSymbolsChanged > 0) {
      pills.add(
        MewPillBadge(
          key: const ValueKey('blast-pill-symbols'),
          label: t('公开符号 ${blastRadius.publicSymbolsChanged}', 'Public API ${blastRadius.publicSymbolsChanged}'),
          icon: Icons.hub_outlined,
          color: scheme.primary,
          compact: true,
        ),
      );
    }

    final testStatus = blastRadius.testStatus.trim().toLowerCase();
    if (testStatus.isNotEmpty && testStatus != 'unknown') {
      final (label, icon, color) = switch (testStatus) {
        'passing' => (t('测试通过', 'Tests passing'), Icons.verified_rounded, mew.success),
        'failing' => (t('测试失败', 'Tests failing'), Icons.bug_report_outlined, scheme.error),
        'not_run' => (t('尚未跑测试', 'Tests not run'), Icons.science_outlined, mew.warning),
        _ => (testStatus, Icons.science_outlined, scheme.onSurfaceVariant),
      };
      pills.add(
        MewPillBadge(key: const ValueKey('blast-pill-tests'), label: label, icon: icon, color: color, compact: true),
      );
    }

    if (pills.isEmpty) return const SizedBox.shrink();
    return Wrap(spacing: 6, runSpacing: 6, children: pills);
  }
}

/// Interactive human-in-the-loop approval dock rendered above [WorkComposer].
///
/// - L1 / L2: amber/orange one-handed card with Allow Once / Allow Session / Deny & Steer.
/// - L3: pulsing crimson alert banner that opens [showL3ApprovalSheet] with a
///   mandatory [SlideToApproveControl] (plain click can never approve L3!).
class ApprovalDock extends StatefulWidget {
  const ApprovalDock({super.key, required this.approvals, required this.onRespond});

  final List<WorkApprovalRequest> approvals;
  final WorkApprovalResponder onRespond;

  @override
  State<ApprovalDock> createState() => _ApprovalDockState();
}

class _ApprovalDockState extends State<ApprovalDock> {
  bool _submitting = false;
  bool _showSteerInput = false;
  final _steerCtrl = TextEditingController();
  String? _activeQuestionApprovalId;
  final Map<String, String> _selectedOptions = <String, String>{};
  final Map<String, TextEditingController> _customAnswerCtrls = <String, TextEditingController>{};

  @override
  void dispose() {
    _steerCtrl.dispose();
    _disposeQuestionControllers();
    super.dispose();
  }

  void _disposeQuestionControllers() {
    for (final ctrl in _customAnswerCtrls.values) {
      ctrl.dispose();
    }
    _customAnswerCtrls.clear();
  }

  void _syncQuestionState(WorkApprovalRequest req) {
    if (_activeQuestionApprovalId == req.approvalId) return;
    _activeQuestionApprovalId = req.approvalId;
    _selectedOptions.clear();
    _disposeQuestionControllers();
    if (req.isUserInput) {
      for (final q in req.questions) {
        if (q.isOther || q.options.isEmpty) {
          _customAnswerCtrls[q.id] = TextEditingController();
        }
      }
    }
  }

  Map<String, List<String>> _collectAnswers(WorkApprovalRequest req) {
    final answers = <String, List<String>>{};
    for (final q in req.questions) {
      final custom = _customAnswerCtrls[q.id]?.text.trim() ?? '';
      if (custom.isNotEmpty) {
        answers[q.id] = [custom];
      } else {
        final chosen = _selectedOptions[q.id]?.trim() ?? '';
        if (chosen.isNotEmpty) {
          answers[q.id] = [chosen];
        }
      }
    }
    return answers;
  }

  Future<void> _respond(
    WorkApprovalRequest req,
    WorkApprovalDecision decision, {
    String? feedback,
    Map<String, List<String>>? answers,
  }) async {
    if (_submitting) return;
    setState(() => _submitting = true);
    try {
      await widget.onRespond(req.approvalId, decision, feedback: feedback, answers: answers);
      if (mounted) {
        _steerCtrl.clear();
        setState(() {
          _showSteerInput = false;
          if (req.isUserInput) {
            _activeQuestionApprovalId = null;
            _selectedOptions.clear();
            _disposeQuestionControllers();
          }
        });
      }
    } finally {
      if (mounted) setState(() => _submitting = false);
    }
  }

  Future<void> _openL3Modal(WorkApprovalRequest req) async {
    FocusManager.instance.primaryFocus?.unfocus();
    await showL3ApprovalSheet(context, request: req, onRespond: widget.onRespond);
  }

  Widget _buildUserInputCard(BuildContext context, WorkApprovalRequest req) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);
    final dark = theme.brightness == Brightness.dark;
    final accent = scheme.primary;

    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 0, 12, 8),
      child: Container(
        key: const ValueKey('approval-user-input-card'),
        decoration: BoxDecoration(
          color: Color.alphaBlend(accent.withValues(alpha: dark ? 0.14 : 0.06), mew.elevatedSurface),
          borderRadius: MewRadius.rMd,
          border: Border.all(color: accent.withValues(alpha: dark ? 0.55 : 0.42), width: 1.0),
          boxShadow: MewShadows.floating(context),
        ),
        padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                MewPillBadge(label: t('等待回答', 'Input needed'), icon: Icons.quiz_outlined, color: accent, compact: true),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    req.title.isNotEmpty ? req.title : t('Codex 请求你的输入', 'Codex requested input'),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w700, color: scheme.onSurface),
                  ),
                ),
                if (widget.approvals.length > 1)
                  MewPillBadge(label: '1/${widget.approvals.length}', color: accent, compact: true),
              ],
            ),
            const SizedBox(height: 10),
            ConstrainedBox(
              constraints: const BoxConstraints(maxHeight: 280),
              child: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    for (var i = 0; i < req.questions.length; i++) ...[
                      if (i > 0) const SizedBox(height: 12),
                      _buildQuestionBlock(context, req.questions[i]),
                    ],
                  ],
                ),
              ),
            ),
            const SizedBox(height: 12),
            Row(
              mainAxisAlignment: MainAxisAlignment.end,
              children: [
                OutlinedButton(
                  key: const ValueKey('approval-user-input-skip'),
                  style: OutlinedButton.styleFrom(shape: const StadiumBorder(), visualDensity: VisualDensity.compact),
                  onPressed: _submitting ? null : () => _respond(req, WorkApprovalDecision.deny),
                  child: Text(t('跳过', 'Skip')),
                ),
                const SizedBox(width: 8),
                FilledButton.icon(
                  key: const ValueKey('approval-user-input-submit'),
                  style: FilledButton.styleFrom(shape: const StadiumBorder(), visualDensity: VisualDensity.compact),
                  onPressed: _submitting
                      ? null
                      : () => _respond(req, WorkApprovalDecision.allowOnce, answers: _collectAnswers(req)),
                  icon: const Icon(Icons.send_rounded, size: 15),
                  label: Text(t('提交回答', 'Submit')),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildQuestionBlock(BuildContext context, WorkUserInputQuestion q) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final selected = _selectedOptions[q.id];
    final customCtrl = _customAnswerCtrls[q.id];

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        if (q.header.trim().isNotEmpty) ...[
          MewPillBadge(label: q.header.trim(), color: scheme.primary, compact: true),
          const SizedBox(height: 5),
        ],
        Text(
          q.question,
          style: theme.textTheme.bodyMedium?.copyWith(fontWeight: FontWeight.w600, color: scheme.onSurface),
        ),
        if (q.options.isNotEmpty) ...[
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            runSpacing: 6,
            children: [
              for (final opt in q.options)
                ChoiceChip(
                  selected: selected == opt.label,
                  label: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(opt.label, style: theme.textTheme.labelMedium?.copyWith(fontWeight: FontWeight.w700)),
                      if (opt.description.trim().isNotEmpty)
                        Text(
                          opt.description.trim(),
                          style: theme.textTheme.labelSmall?.copyWith(color: scheme.onSurfaceVariant, fontSize: 10.5),
                        ),
                    ],
                  ),
                  onSelected: _submitting
                      ? null
                      : (val) => setState(() {
                          if (val) {
                            _selectedOptions[q.id] = opt.label;
                            customCtrl?.clear();
                          } else if (_selectedOptions[q.id] == opt.label) {
                            _selectedOptions.remove(q.id);
                          }
                        }),
                ),
            ],
          ),
        ],
        if (customCtrl != null) ...[
          const SizedBox(height: 8),
          TextField(
            key: ValueKey('approval-user-input-field-${q.id}'),
            controller: customCtrl,
            autofocus: false,
            obscureText: q.isSecret,
            autocorrect: !q.isSecret,
            enableSuggestions: !q.isSecret,
            onChanged: (val) {
              if (val.trim().isNotEmpty && _selectedOptions.containsKey(q.id)) {
                setState(() => _selectedOptions.remove(q.id));
              }
            },
            style: theme.textTheme.bodySmall,
            decoration: InputDecoration(
              isDense: true,
              hintText: q.options.isEmpty
                  ? (q.isSecret ? t('输入敏感内容…', 'Enter secret value…') : t('输入你的回答…', 'Enter your answer…'))
                  : t('或输入其他自定义回答…', 'Or type a custom answer…'),
              contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
              border: OutlineInputBorder(borderRadius: MewRadius.rSm),
            ),
          ),
        ],
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    if (widget.approvals.isEmpty) return const SizedBox.shrink();
    final req = widget.approvals.first;
    _syncQuestionState(req);
    if (req.isUserInput) {
      return _buildUserInputCard(context, req);
    }
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);
    final dark = theme.brightness == Brightness.dark;
    final isL3 = req.requiresSlideToApprove;
    final isL2 = req.riskLevel == WorkRiskLevel.l2;

    final accent = isL3
        ? scheme.error
        : isL2
        ? const Color(0xFFD96B27)
        : mew.warning;

    final preview = req.command.trim().isNotEmpty ? req.command.trim() : req.diffPreview.trim();

    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 0, 12, 8),
      child: Container(
        key: ValueKey(isL3 ? 'approval-l3-banner' : 'approval-dock-card'),
        decoration: BoxDecoration(
          color: Color.alphaBlend(accent.withValues(alpha: dark ? 0.16 : 0.09), mew.elevatedSurface),
          borderRadius: MewRadius.rMd,
          border: Border.all(
            color: accent.withValues(alpha: dark ? 0.65 : 0.55),
            width: isL3 ? 1.4 : 1.0,
          ),
          boxShadow: MewShadows.floating(context),
        ),
        padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                _RiskBadge(level: req.riskLevel, pulsing: isL3),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    req.title.isNotEmpty
                        ? req.title
                        : (isL3 ? t('高危操作待确认', 'Critical action approval') : t('操作审批请求', 'Action approval')),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w700, color: scheme.onSurface),
                  ),
                ),
                if (widget.approvals.length > 1)
                  MewPillBadge(label: '1/${widget.approvals.length}', color: accent, compact: true),
              ],
            ),
            if (req.rationale.trim().isNotEmpty) ...[
              const SizedBox(height: 6),
              Text(
                req.rationale.trim(),
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
              ),
            ],
            if (preview.isNotEmpty) ...[
              const SizedBox(height: 8),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
                decoration: BoxDecoration(
                  color: mew.codeSurface,
                  borderRadius: MewRadius.rXs,
                  border: Border.all(color: mew.cardBorder.withValues(alpha: 0.7), width: 0.7),
                ),
                child: Text(
                  preview,
                  maxLines: 3,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontFamily: 'monospace',
                    fontFamilyFallback: const ['Menlo', 'Courier'],
                    fontSize: 12,
                    height: 1.4,
                    color: scheme.onSurface,
                  ),
                ),
              ),
            ],
            if (req.blastRadius != null) ...[
              const SizedBox(height: 8),
              BlastRadiusPills(blastRadius: req.blastRadius!),
            ],
            if (req.riskReasons.isNotEmpty) ...[
              const SizedBox(height: 6),
              Text(
                req.riskReasons.join(' · '),
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.labelSmall?.copyWith(color: accent, fontWeight: FontWeight.w600),
              ),
            ],
            const SizedBox(height: 10),
            if (isL3)
              Row(
                children: [
                  OutlinedButton(
                    key: const ValueKey('approval-deny'),
                    style: OutlinedButton.styleFrom(
                      foregroundColor: scheme.error,
                      side: BorderSide(color: scheme.error.withValues(alpha: 0.5)),
                      shape: const StadiumBorder(),
                      visualDensity: VisualDensity.compact,
                    ),
                    onPressed: _submitting ? null : () => _respond(req, WorkApprovalDecision.deny),
                    child: Text(t('直接拒绝', 'Deny')),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: FilledButton.icon(
                      key: const ValueKey('approval-l3-open-sheet'),
                      style: FilledButton.styleFrom(
                        backgroundColor: scheme.error,
                        foregroundColor: scheme.onError,
                        shape: const StadiumBorder(),
                      ),
                      onPressed: _submitting ? null : () => _openL3Modal(req),
                      icon: const Icon(Icons.swipe_right_alt_rounded, size: 18),
                      label: Text(t('高危滑块核验…', 'Review & Slide to Approve…')),
                    ),
                  ),
                ],
              )
            else ...[
              Wrap(
                spacing: 8,
                runSpacing: 8,
                alignment: WrapAlignment.end,
                children: [
                  OutlinedButton(
                    key: const ValueKey('approval-deny'),
                    style: OutlinedButton.styleFrom(
                      foregroundColor: scheme.error,
                      side: BorderSide(color: scheme.error.withValues(alpha: 0.45)),
                      shape: const StadiumBorder(),
                      visualDensity: VisualDensity.compact,
                    ),
                    onPressed: _submitting ? null : () => _respond(req, WorkApprovalDecision.deny),
                    child: Text(t('拒绝', 'Deny')),
                  ),
                  if (req.allowedDecisions.contains(WorkApprovalDecision.denyAndSteer))
                    OutlinedButton(
                      key: const ValueKey('approval-deny-steer'),
                      style: OutlinedButton.styleFrom(
                        shape: const StadiumBorder(),
                        visualDensity: VisualDensity.compact,
                      ),
                      onPressed: _submitting ? null : () => setState(() => _showSteerInput = !_showSteerInput),
                      child: Text(t('拒绝并纠偏', 'Deny & steer')),
                    ),
                  if (req.allowedDecisions.contains(WorkApprovalDecision.allowSession))
                    FilledButton.tonal(
                      key: const ValueKey('approval-allow-session'),
                      style: FilledButton.styleFrom(shape: const StadiumBorder(), visualDensity: VisualDensity.compact),
                      onPressed: _submitting ? null : () => _respond(req, WorkApprovalDecision.allowSession),
                      child: Text(t('本会话放行', 'Allow session')),
                    ),
                  FilledButton(
                    key: const ValueKey('approval-allow-once'),
                    style: FilledButton.styleFrom(
                      backgroundColor: accent,
                      foregroundColor: Colors.white,
                      shape: const StadiumBorder(),
                      visualDensity: VisualDensity.compact,
                    ),
                    onPressed: _submitting ? null : () => _respond(req, WorkApprovalDecision.allowOnce),
                    child: Text(t('允许一次', 'Allow once')),
                  ),
                ],
              ),
              if (_showSteerInput) ...[
                const SizedBox(height: 8),
                Row(
                  children: [
                    Expanded(
                      child: TextField(
                        key: const ValueKey('approval-steer-field'),
                        controller: _steerCtrl,
                        autofocus: false,
                        style: theme.textTheme.bodySmall,
                        decoration: InputDecoration(
                          isDense: true,
                          hintText: t('告诉代理应该改用什么方案…', 'Tell the agent what to do instead…'),
                          contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
                          border: OutlineInputBorder(borderRadius: MewRadius.rPill),
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    FilledButton(
                      key: const ValueKey('approval-steer-submit'),
                      style: FilledButton.styleFrom(shape: const StadiumBorder(), visualDensity: VisualDensity.compact),
                      onPressed: _submitting
                          ? null
                          : () => _respond(req, WorkApprovalDecision.denyAndSteer, feedback: _steerCtrl.text.trim()),
                      child: Text(t('发送', 'Send')),
                    ),
                  ],
                ),
              ],
            ],
          ],
        ),
      ),
    );
  }
}

/// Opens the mandatory L3 critical approval modal sheet featuring [SlideToApproveControl].
Future<void> showL3ApprovalSheet(
  BuildContext context, {
  required WorkApprovalRequest request,
  required WorkApprovalResponder onRespond,
}) => showModalBottomSheet<void>(
  context: context,
  isScrollControlled: true,
  useSafeArea: true,
  showDragHandle: true,
  builder: (sheetCtx) => L3ApprovalModalSheet(
    request: request,
    onRespond: (id, decision, {rulePattern, feedback, answers}) async {
      await onRespond(id, decision, rulePattern: rulePattern, feedback: feedback, answers: answers);
      if (sheetCtx.mounted) Navigator.of(sheetCtx).pop();
    },
  ),
);

/// Modal sheet body for L3 critical operations. Enforces slide-to-approve with zero
/// tap-to-approve shortcut, plus deny-with-steering feedback.
class L3ApprovalModalSheet extends StatefulWidget {
  const L3ApprovalModalSheet({super.key, required this.request, required this.onRespond});

  final WorkApprovalRequest request;
  final WorkApprovalResponder onRespond;

  @override
  State<L3ApprovalModalSheet> createState() => _L3ApprovalModalSheetState();
}

class _L3ApprovalModalSheetState extends State<L3ApprovalModalSheet> {
  final _feedbackCtrl = TextEditingController();
  bool _submitting = false;

  @override
  void dispose() {
    _feedbackCtrl.dispose();
    super.dispose();
  }

  Future<void> _submit(WorkApprovalDecision decision, {String? feedback, Map<String, List<String>>? answers}) async {
    if (_submitting) return;
    setState(() => _submitting = true);
    try {
      await widget.onRespond(widget.request.approvalId, decision, feedback: feedback, answers: answers);
    } finally {
      if (mounted) setState(() => _submitting = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final req = widget.request;
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);
    final preview = req.command.trim().isNotEmpty ? req.command.trim() : req.diffPreview.trim();

    return Padding(
      key: const ValueKey('approval-l3-modal'),
      padding: EdgeInsets.fromLTRB(20, 4, 20, 20 + MediaQuery.viewInsetsOf(context).bottom),
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                _RiskBadge(level: WorkRiskLevel.l3, pulsing: true),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    t('L3 高危操作强制确认', 'L3 Critical Risk Confirmation'),
                    style: theme.textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w800, color: scheme.error),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),
            Text(
              req.title.isNotEmpty
                  ? req.title
                  : t('此操作可能造成不可逆影响，请仔细核对命令与影响面。', 'This action may be irreversible. Inspect carefully.'),
              style: theme.textTheme.bodyMedium?.copyWith(fontWeight: FontWeight.w600),
            ),
            if (req.rationale.trim().isNotEmpty) ...[
              const SizedBox(height: 6),
              Text(req.rationale.trim(), style: theme.textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant)),
            ],
            if (req.blastRadius != null) ...[
              const SizedBox(height: 12),
              BlastRadiusPills(blastRadius: req.blastRadius!),
            ],
            if (req.riskReasons.isNotEmpty) ...[
              const SizedBox(height: 10),
              Container(
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: scheme.error.withValues(alpha: 0.09),
                  borderRadius: MewRadius.rSm,
                  border: Border.all(color: scheme.error.withValues(alpha: 0.35)),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    for (final reason in req.riskReasons)
                      Padding(
                        padding: const EdgeInsets.symmetric(vertical: 2),
                        child: Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Icon(Icons.warning_amber_rounded, size: 15, color: scheme.error),
                            const SizedBox(width: 6),
                            Expanded(
                              child: Text(
                                reason,
                                style: theme.textTheme.bodySmall?.copyWith(
                                  color: scheme.error,
                                  fontWeight: FontWeight.w600,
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
            if (preview.isNotEmpty) ...[
              const SizedBox(height: 12),
              Container(
                constraints: const BoxConstraints(maxHeight: 160),
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: mew.codeSurface,
                  borderRadius: MewRadius.rSm,
                  border: Border.all(color: mew.cardBorder),
                ),
                child: SingleChildScrollView(
                  child: SelectableText(
                    preview,
                    style: TextStyle(
                      fontFamily: 'monospace',
                      fontFamilyFallback: const ['Menlo', 'Courier'],
                      fontSize: 12.5,
                      height: 1.45,
                      color: scheme.onSurface,
                    ),
                  ),
                ),
              ),
            ],
            const SizedBox(height: 16),
            SlideToApproveControl(
              key: const ValueKey('approval-l3-slide'),
              enabled: !_submitting,
              label: t('向右滑动确认放行一次', 'Slide right to allow once'),
              onApproved: () => _submit(WorkApprovalDecision.allowOnce),
            ),
            const SizedBox(height: 14),
            TextField(
              key: const ValueKey('approval-l3-steer-input'),
              controller: _feedbackCtrl,
              autofocus: false,
              maxLines: 2,
              minLines: 1,
              decoration: InputDecoration(
                hintText: t('拒绝并附带纠偏建议（可选）…', 'Optional steering guidance if denying…'),
                border: OutlineInputBorder(borderRadius: MewRadius.rSm),
              ),
            ),
            const SizedBox(height: 10),
            Row(
              children: [
                Expanded(
                  child: OutlinedButton(
                    key: const ValueKey('approval-l3-deny'),
                    style: OutlinedButton.styleFrom(
                      foregroundColor: scheme.error,
                      side: BorderSide(color: scheme.error.withValues(alpha: 0.5)),
                      shape: const StadiumBorder(),
                    ),
                    onPressed: _submitting ? null : () => _submit(WorkApprovalDecision.deny),
                    child: Text(t('拒绝', 'Deny')),
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: FilledButton.tonal(
                    key: const ValueKey('approval-l3-deny-steer'),
                    style: FilledButton.styleFrom(shape: const StadiumBorder()),
                    onPressed: _submitting
                        ? null
                        : () => _submit(
                            WorkApprovalDecision.denyAndSteer,
                            feedback: _feedbackCtrl.text.trim().isEmpty
                                ? t('不要执行该高危命令，请采用更安全的替代方案。', 'Do not run this risky command; use a safer alternative.')
                                : _feedbackCtrl.text.trim(),
                          ),
                    child: Text(t('拒绝并纠偏', 'Deny & steer')),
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

/// Mandatory slide-to-approve gesture slider preventing accidental tap approval of L3 actions.
class SlideToApproveControl extends StatefulWidget {
  const SlideToApproveControl({super.key, required this.label, required this.onApproved, this.enabled = true});

  final String label;
  final VoidCallback onApproved;
  final bool enabled;

  @override
  State<SlideToApproveControl> createState() => _SlideToApproveControlState();
}

class _SlideToApproveControlState extends State<SlideToApproveControl> {
  double _progress = 0;
  bool _completed = false;
  bool _tappedHint = false;

  static const _trackHeight = 56.0;
  static const _thumbSize = 48.0;
  static const _pad = 4.0;
  static const _threshold = 0.85;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final dark = Theme.of(context).brightness == Brightness.dark;

    return LayoutBuilder(
      builder: (context, constraints) {
        final maxTravel = (constraints.maxWidth - _thumbSize - _pad * 2).clamp(1.0, double.infinity);

        void handleUpdate(DragUpdateDetails details) {
          if (!widget.enabled || _completed) return;
          setState(() {
            _tappedHint = false;
            _progress = (_progress + details.delta.dx / maxTravel).clamp(0.0, 1.0);
          });
        }

        void handleEnd(DragEndDetails _) {
          if (!widget.enabled || _completed) return;
          if (_progress >= _threshold) {
            setState(() {
              _progress = 1.0;
              _completed = true;
            });
            unawaited(HapticFeedback.heavyImpact());
            widget.onApproved();
          } else {
            setState(() => _progress = 0.0);
          }
        }

        return GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: () {
            if (!widget.enabled || _completed) return;
            unawaited(HapticFeedback.selectionClick());
            setState(() => _tappedHint = true);
          },
          onHorizontalDragUpdate: handleUpdate,
          onHorizontalDragEnd: handleEnd,
          onHorizontalDragCancel: () {
            if (!_completed) setState(() => _progress = 0.0);
          },
          child: Container(
            height: _trackHeight,
            decoration: BoxDecoration(
              color: scheme.error.withValues(alpha: dark ? 0.22 : 0.12),
              borderRadius: MewRadius.rPill,
              border: Border.all(color: scheme.error.withValues(alpha: 0.55), width: 1.2),
            ),
            clipBehavior: Clip.antiAlias,
            child: Stack(
              alignment: Alignment.centerLeft,
              children: [
                FractionallySizedBox(
                  widthFactor: (_progress * 0.85 + 0.15).clamp(0.0, 1.0),
                  heightFactor: 1,
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      color: scheme.error.withValues(alpha: _completed ? 0.92 : (0.14 + _progress * 0.45)),
                    ),
                  ),
                ),
                Center(
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 54),
                    child: Text(
                      _completed
                          ? t('已确认执行', 'Approved')
                          : _tappedHint
                          ? t('请按住滑块向右滑到底', 'Drag slider all the way right')
                          : widget.label,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: Theme.of(context).textTheme.labelLarge
                          ?.copyWith(fontWeight: FontWeight.w700, color: _completed ? scheme.onError : scheme.error),
                    ),
                  ),
                ),
                Positioned(
                  left: _pad + _progress * maxTravel,
                  top: _pad,
                  child: Container(
                    key: const ValueKey('approval-l3-slide-thumb'),
                    width: _thumbSize,
                    height: _thumbSize,
                    decoration: BoxDecoration(
                      color: scheme.error,
                      shape: BoxShape.circle,
                      boxShadow: MewShadows.soft(context),
                    ),
                    child: Icon(
                      _completed ? Icons.check_rounded : Icons.keyboard_double_arrow_right_rounded,
                      color: scheme.onError,
                      size: 22,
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

/// Compact inline timeline card representing an approval event (resolved or pending).
class ApprovalInlineCard extends StatelessWidget {
  const ApprovalInlineCard({super.key, required this.request, this.onOpenL3});

  final WorkApprovalRequest request;
  final VoidCallback? onOpenL3;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);
    final resolved = request.resolved;
    final approved =
        request.decision == WorkApprovalDecision.allowOnce ||
        request.decision == WorkApprovalDecision.allowSession ||
        request.decision == WorkApprovalDecision.allowRule;
    final tint = resolved
        ? (approved ? mew.success : scheme.error)
        : (request.requiresSlideToApprove ? scheme.error : mew.warning);

    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: MewCard(
        borderRadius: BorderRadius.circular(22),
        borderColor: tint.withValues(alpha: 0.45),
        onTap: !resolved && request.requiresSlideToApprove ? onOpenL3 : null,
        padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                _RiskBadge(level: request.riskLevel, pulsing: !resolved && request.requiresSlideToApprove),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    request.title.isNotEmpty ? request.title : request.command,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.bodyMedium?.copyWith(fontWeight: FontWeight.w600),
                  ),
                ),
                const SizedBox(width: 6),
                MewPillBadge(
                  label: resolved ? (approved ? t('已允许', 'Allowed') : t('已拒绝', 'Denied')) : t('待审批', 'Pending'),
                  color: tint,
                  compact: true,
                ),
              ],
            ),
            if (request.blastRadius != null) ...[
              const SizedBox(height: 6),
              BlastRadiusPills(blastRadius: request.blastRadius!),
            ],
            if (request.resolvedNote != null && request.resolvedNote!.trim().isNotEmpty) ...[
              const SizedBox(height: 6),
              Text(
                request.resolvedNote!.trim(),
                style: theme.textTheme.labelSmall?.copyWith(color: scheme.onSurfaceVariant),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _RiskBadge extends StatefulWidget {
  const _RiskBadge({required this.level, this.pulsing = false});

  final WorkRiskLevel level;
  final bool pulsing;

  @override
  State<_RiskBadge> createState() => _RiskBadgeState();
}

class _RiskBadgeState extends State<_RiskBadge> with SingleTickerProviderStateMixin {
  AnimationController? _pulse;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _sync();
  }

  @override
  void didUpdateWidget(_RiskBadge oldWidget) {
    super.didUpdateWidget(oldWidget);
    _sync();
  }

  void _sync() {
    final shouldPulse = widget.pulsing && !MewMotion.reduceMotion(context);
    if (shouldPulse) {
      _pulse ??= AnimationController(vsync: this, duration: const Duration(milliseconds: 1100));
      if (!_pulse!.isAnimating) _pulse!.repeat(reverse: true);
    } else {
      _pulse?.stop();
    }
  }

  @override
  void dispose() {
    _pulse?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final mew = MewThemeColors.of(context);
    final color = switch (widget.level) {
      WorkRiskLevel.l0 => mew.success,
      WorkRiskLevel.l1 => mew.warning,
      WorkRiskLevel.l2 => const Color(0xFFD96B27),
      WorkRiskLevel.l3 => scheme.error,
    };

    Widget badge(double alpha) => Container(
      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
      decoration: BoxDecoration(
        color: color.withValues(alpha: alpha),
        borderRadius: MewRadius.rPill,
        border: Border.all(color: color.withValues(alpha: 0.75), width: 0.9),
      ),
      child: Text(
        widget.level.wire,
        style: Theme.of(context).textTheme.labelSmall?.copyWith(
          color: widget.level == WorkRiskLevel.l3 ? Colors.white : color,
          fontWeight: FontWeight.w800,
          fontSize: 10.5,
          height: 1.0,
        ),
      ),
    );

    if (_pulse == null || !widget.pulsing || MewMotion.reduceMotion(context)) {
      return badge(widget.level == WorkRiskLevel.l3 ? 0.92 : 0.14);
    }
    return AnimatedBuilder(animation: _pulse!, builder: (_, _) => badge(0.68 + 0.30 * _pulse!.value));
  }
}
