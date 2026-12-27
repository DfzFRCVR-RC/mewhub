import 'dart:convert';

import '../core/util.dart';
import 'work_models.dart';

/// Deterministic projection of a remote work session's event ledger.
class WorkReducedState {
  const WorkReducedState({
    this.entries = const [],
    this.planSteps = const [],
    this.pendingApprovals = const [],
    this.allApprovals = const [],
    this.diffs = const [],
    this.previewPorts = const [],
    this.artifacts = const [],
    this.checkpoints = const [],
    this.agents = const [],
    this.agentLogsById = const {},
    this.activeAgentCount = 0,
    this.totalFilesChanged = 0,
    this.totalAdditions = 0,
    this.totalDeletions = 0,
    this.activeReasoningEffort = '',
    this.sessionState = WorkSessionState.idle,
    this.totalInputTokens = 0,
    this.totalOutputTokens = 0,
    this.totalCachedTokens = 0,
    this.estimatedUsd = 0,
    this.lastSeq = 0,
    this.terminalOutput = '',
  });

  final List<WorkTimelineEntry> entries;
  final List<WorkPlanStep> planSteps;
  final List<WorkApprovalRequest> pendingApprovals;
  final List<WorkApprovalRequest> allApprovals;
  final List<WorkDiffFile> diffs;
  final List<WorkPreviewPort> previewPorts;
  final List<WorkArtifact> artifacts;
  final List<WorkCheckpoint> checkpoints;
  final List<WorkAgentInfo> agents;
  final Map<String, List<WorkAgentLogStep>> agentLogsById;
  final int activeAgentCount;
  final int totalFilesChanged;
  final int totalAdditions;
  final int totalDeletions;
  final String activeReasoningEffort;
  final WorkSessionState sessionState;
  final int totalInputTokens;
  final int totalOutputTokens;
  final int totalCachedTokens;
  final double estimatedUsd;
  final int lastSeq;
  final String terminalOutput;

  List<WorkPreviewPort> get openPreviewPorts => previewPorts.where((p) => p.open).toList();
}

/// Pure, deterministic reducer turning an ordered or unordered list of
/// [WorkEvent]s into a [WorkReducedState] suitable for direct UI rendering.
abstract final class WorkEventReducer {
  static WorkReducedState reduce(List<WorkEvent> events, {List<WorkOutboxItem> pendingOutbox = const []}) {
    if (events.isEmpty && pendingOutbox.isEmpty) {
      return const WorkReducedState();
    }

    // Deduplicate by seq and enforce deterministic ascending sequence order.
    final bySeq = <int, WorkEvent>{};
    for (final ev in events) {
      bySeq[ev.seq] = ev;
    }
    final ordered = bySeq.values.toList()..sort((a, b) => a.seq.compareTo(b.seq));

    // If a snapshot_reset exists, start cleanly from the latest snapshot_reset.
    var startIndex = 0;
    for (var i = ordered.length - 1; i >= 0; i--) {
      if (ordered[i].type == 'session.snapshot_reset') {
        startIndex = i;
        break;
      }
    }

    final entries = <WorkTimelineEntry>[];
    var planSteps = <WorkPlanStep>[];
    final approvalsById = <String, WorkApprovalRequest>{};
    final approvalEntryIndex = <String, int>{};
    final diffsByPath = <String, WorkDiffFile>{};
    final previewPortsById = <String, WorkPreviewPort>{};
    final previewEntryIndex = <String, int>{};
    final artifactsById = <String, WorkArtifact>{};
    final artifactEntryIndex = <String, int>{};
    final checkpoints = <WorkCheckpoint>[];
    final agentsById = <String, WorkAgentInfo>{};
    final agentLogsById = <String, List<WorkAgentLogStep>>{};

    final reasoningIndexByKey = <String, int>{};
    final messageIndexByKey = <String, int>{};
    final toolLocByCallId = <String, _ToolLocation>{};
    final seenClientMsgIds = <String>{};
    final retryingNoticeIndexByTurn = <String, int>{};
    final suppressedEntryIndices = <int>{};

    var sessionState = WorkSessionState.idle;
    var activeReasoningEffort = '';
    int? explicitFilesChanged;
    int? explicitAdditions;
    int? explicitDeletions;
    var totalInputTokens = 0;
    var totalOutputTokens = 0;
    var totalCachedTokens = 0;
    var estimatedUsd = 0.0;
    var lastSeq = 0;
    final terminalBuf = StringBuffer();

    void clearRetrying(String? turnId) {
      final key = turnId?.trim() ?? '';
      if (key.isNotEmpty) {
        final idx = retryingNoticeIndexByTurn.remove(key);
        if (idx != null) suppressedEntryIndices.add(idx);
        return;
      }
      final emptyIdx = retryingNoticeIndexByTurn.remove('');
      if (emptyIdx != null) {
        suppressedEntryIndices.add(emptyIdx);
      } else if (retryingNoticeIndexByTurn.isNotEmpty) {
        final lastKey = retryingNoticeIndexByTurn.keys.last;
        final idx = retryingNoticeIndexByTurn.remove(lastKey);
        if (idx != null) suppressedEntryIndices.add(idx);
      }
    }

    String normalizeNoticeText(String raw) => raw.trim().replaceAll(RegExp(r'\s+'), ' ').toLowerCase();

    bool isLegacyMultiAgentDeprecation(String msg) =>
        msg.contains('[features].multi_agent') && msg.toLowerCase().contains('deprecated');

    void addNotice(SystemNoticeEntry notice) {
      final msg = notice.message.trim();
      if (msg.isEmpty || isLegacyMultiAgentDeprecation(msg)) return;
      final normMsg = normalizeNoticeText(msg);
      final normSeverity = notice.severity.trim().toLowerCase();
      final normTurn = notice.turnId?.trim() ?? '';
      for (var i = entries.length - 1; i >= 0; i--) {
        if (suppressedEntryIndices.contains(i)) continue;
        final prev = entries[i];
        if (prev is SystemNoticeEntry &&
            (prev.turnId?.trim() ?? '') == normTurn &&
            prev.severity.trim().toLowerCase() == normSeverity &&
            normalizeNoticeText(prev.message) == normMsg) {
          return;
        }
        break;
      }
      entries.add(notice);
    }

    void applyToolCallUpdate(String callId, WorkToolCall Function(WorkToolCall existing) transform) {
      final loc = toolLocByCallId[callId];
      if (loc == null) return;
      final current = entries[loc.entryIndex];
      if (loc.groupCallIndex != null && current is ExplorationGroupEntry) {
        final calls = [...current.group.calls];
        final updatedCall = transform(calls[loc.groupCallIndex!]);
        calls[loc.groupCallIndex!] = updatedCall;
        final completedAt =
            updatedCall.completedAtMs != null &&
                (current.group.completedAtMs == null || updatedCall.completedAtMs! > current.group.completedAtMs!)
            ? updatedCall.completedAtMs
            : current.group.completedAtMs;
        entries[loc.entryIndex] = ExplorationGroupEntry(
          id: current.id,
          turnId: current.turnId,
          seq: current.seq,
          tsMs: current.tsMs,
          group: WorkExplorationGroup(
            id: current.group.id,
            turnId: current.group.turnId,
            calls: calls,
            startedAtMs: current.group.startedAtMs,
            completedAtMs: completedAt,
          ),
        );
      } else if (current is ToolCallEntry) {
        entries[loc.entryIndex] = ToolCallEntry(
          id: current.id,
          turnId: current.turnId,
          seq: current.seq,
          tsMs: current.tsMs,
          call: transform(current.call),
        );
      }
    }

    void processEvent(WorkEvent ev, {bool allowRecentEvents = true}) {
      if (ev.seq > lastSeq) lastSeq = ev.seq;
      final p = ev.payload;

      switch (ev.type) {
        case 'session.snapshot_reset':
          final snapSession = asMap(p['session']);
          final snapState = p['state'] ?? p['status'] ?? snapSession['state'] ?? snapSession['status'];
          if (snapState != null) {
            sessionState = WorkSessionState.fromWire(snapState, sessionState);
          }
          final snapSteps = p['plan_steps'] ?? p['steps'] ?? snapSession['plan_steps'] ?? snapSession['steps'];
          if (snapSteps != null) {
            planSteps = mapList(snapSteps, WorkPlanStep.fromJson);
          }
          for (final rawApproval in asList(p['pending_approvals'])) {
            if (rawApproval is! Map) continue;
            final req = WorkApprovalRequest.fromJson(asMap(rawApproval), sessionId: ev.sessionId, seq: ev.seq);
            approvalsById[req.approvalId] = req;
            final existingIdx = approvalEntryIndex[req.approvalId];
            final entry = ApprovalEntry(
              id: 'approval:${req.approvalId}',
              turnId: req.turnId,
              seq: ev.seq,
              tsMs: ev.tsMs,
              request: req,
            );
            if (existingIdx != null) {
              entries[existingIdx] = entry;
            } else {
              approvalEntryIndex[req.approvalId] = entries.length;
              entries.add(entry);
            }
          }
          final snapFiles = mapList(p['diffs'] ?? p['files'], WorkDiffFile.fromJson);
          for (final f in snapFiles) {
            diffsByPath[f.path] = f;
          }
          if (p.containsKey('files_changed') || p.containsKey('filesChanged')) {
            explicitFilesChanged = asIntOrNull(p['files_changed'] ?? p['filesChanged']);
          }
          if (p.containsKey('total_additions') || p.containsKey('additions')) {
            explicitAdditions = asIntOrNull(p['total_additions'] ?? p['additions']);
          }
          if (p.containsKey('total_deletions') || p.containsKey('deletions')) {
            explicitDeletions = asIntOrNull(p['total_deletions'] ?? p['deletions']);
          }
          final snapEffort = asStr(
            p['reasoning_effort'] ??
                p['reasoningEffort'] ??
                snapSession['reasoning_effort'] ??
                snapSession['reasoningEffort'],
          ).trim();
          if (snapEffort.isNotEmpty) {
            activeReasoningEffort = snapEffort;
          }
          for (final rawAgent in asList(p['agents'])) {
            if (rawAgent is! Map) continue;
            final agent = WorkAgentInfo.fromJson(asMap(rawAgent), sessionId: ev.sessionId);
            if (agent.agentId.isNotEmpty) {
              agentsById[agent.agentId] = agent;
            }
          }
          for (final rawPort in asList(p['preview_ports'])) {
            if (rawPort is! Map) continue;
            final port = WorkPreviewPort.fromJson(asMap(rawPort), openedAtMs: ev.tsMs);
            previewPortsById[port.previewId] = port;
          }
          final snapInput = asInt(
            p['total_input_tokens'] ??
                p['input_tokens'] ??
                snapSession['total_input_tokens'] ??
                snapSession['input_tokens'],
            totalInputTokens,
          );
          final snapOutput = asInt(
            p['total_output_tokens'] ??
                p['output_tokens'] ??
                snapSession['total_output_tokens'] ??
                snapSession['output_tokens'],
            totalOutputTokens,
          );
          final snapCached = asInt(
            p['total_cached_tokens'] ??
                p['cached_tokens'] ??
                snapSession['total_cached_tokens'] ??
                snapSession['cached_tokens'],
            totalCachedTokens,
          );
          final snapUsd = asDouble(p['estimated_usd'] ?? snapSession['estimated_usd'], estimatedUsd);

          if (allowRecentEvents) {
            final recentEvents = <WorkEvent>[];
            for (final rawEv in asList(p['recent_events'])) {
              if (rawEv is! Map) continue;
              final evMap = asMap(rawEv);
              if (asStr(evMap['type']).isEmpty) continue;
              recentEvents.add(
                WorkEvent.fromJson({
                  ...evMap,
                  if (asStr(evMap['session_id'] ?? evMap['sessionId']).isEmpty) 'session_id': ev.sessionId,
                  if (asStr(evMap['node_id'] ?? evMap['nodeId']).isEmpty && ev.nodeId.isNotEmpty) 'node_id': ev.nodeId,
                }),
              );
            }
            recentEvents.sort((a, b) => a.seq.compareTo(b.seq));
            for (final recEv in recentEvents) {
              if (recEv.type == 'session.snapshot_reset') continue;
              processEvent(recEv, allowRecentEvents: false);
            }
          }

          // Preserve cumulative snapshot counters without double-counting recent_events usage.
          if (snapInput > totalInputTokens) totalInputTokens = snapInput;
          if (snapOutput > totalOutputTokens) totalOutputTokens = snapOutput;
          if (snapCached > totalCachedTokens) totalCachedTokens = snapCached;
          if (snapUsd > estimatedUsd) estimatedUsd = snapUsd;

        case 'session.state_changed':
        case 'session.state':
          sessionState = WorkSessionState.fromWire(p['state'] ?? p['status'], sessionState);

        case 'turn.started':
          sessionState = WorkSessionState.running;
          final effort = asStr(p['reasoning_effort'] ?? p['reasoningEffort']).trim();
          if (effort.isNotEmpty) {
            activeReasoningEffort = effort;
          }
          final clientMsgId = asStrOrNull(p['client_msg_id'] ?? p['clientMsgId']);
          final hadClientMsgId =
              clientMsgId != null && clientMsgId.isNotEmpty && seenClientMsgIds.contains(clientMsgId);
          if (clientMsgId != null && clientMsgId.isNotEmpty) {
            seenClientMsgIds.add(clientMsgId);
          }
          final text = asStr(p['prompt'] ?? p['text']);
          if (text.trim().isNotEmpty && !hadClientMsgId) {
            final turnId = ev.turnId?.trim() ?? '';
            final isDupTurnPrompt =
                turnId.isNotEmpty &&
                entries.indexed.any((pair) {
                  if (suppressedEntryIndices.contains(pair.$1)) return false;
                  final e = pair.$2;
                  return e is UserPromptEntry && e.turnId == turnId && e.text == text;
                });
            if (!isDupTurnPrompt) {
              entries.add(
                UserPromptEntry(
                  id: 'prompt:${ev.turnId ?? ev.eventId}',
                  turnId: ev.turnId,
                  seq: ev.seq,
                  tsMs: ev.tsMs,
                  text: text,
                  attachments: asList(p['attachments']).map((e) => e.toString()).toList(),
                  clientMsgId: clientMsgId,
                ),
              );
            }
          }

        case 'turn.steered':
          final clientMsgId = asStrOrNull(p['client_msg_id'] ?? p['clientMsgId']);
          if (clientMsgId != null && clientMsgId.isNotEmpty) {
            seenClientMsgIds.add(clientMsgId);
          }
          final instruction = asStr(p['instruction'] ?? p['text']);
          if (instruction.isNotEmpty) {
            entries.add(
              UserPromptEntry(
                id: 'steer:${ev.eventId}',
                turnId: ev.turnId,
                seq: ev.seq,
                tsMs: ev.tsMs,
                text: instruction,
                clientMsgId: clientMsgId,
              ),
            );
          }

        case 'turn.completed':
          final turnMap = asMap(p['turn']);
          final status = asStr(turnMap['status'] ?? p['status']).trim().toLowerCase();
          var errMsg = _extractErrorMessage(turnMap['error']);
          if (errMsg.isEmpty) errMsg = _extractErrorMessage(p['error']);
          if (errMsg.isEmpty) errMsg = _extractErrorMessage(turnMap['message']);
          if (errMsg.isEmpty) errMsg = _extractErrorMessage(p['message']);
          final isFailed = status == 'failed' || status == 'error' || errMsg.isNotEmpty;
          clearRetrying(ev.turnId);
          if (isFailed) {
            sessionState = WorkSessionState.error;
            if (errMsg.isNotEmpty) {
              addNotice(
                SystemNoticeEntry(
                  id: 'notice:${ev.eventId}',
                  turnId: ev.turnId,
                  seq: ev.seq,
                  tsMs: ev.tsMs,
                  severity: 'error',
                  message: errMsg,
                  code: asStrOrNull(p['code'] ?? turnMap['code']),
                ),
              );
            }
          } else if (approvalsById.values.every((a) => a.resolved)) {
            sessionState = WorkSessionState.idle;
          }

        case 'turn.interrupted':
          clearRetrying(ev.turnId);
          if (sessionState == WorkSessionState.running || sessionState == WorkSessionState.waitingApproval) {
            sessionState = WorkSessionState.idle;
          }
          final reason = _extractErrorMessage(p['reason'] ?? p['message']);
          if (reason.isNotEmpty) {
            addNotice(
              SystemNoticeEntry(
                id: 'notice:${ev.eventId}',
                turnId: ev.turnId,
                seq: ev.seq,
                tsMs: ev.tsMs,
                severity: 'info',
                message: reason,
                code: 'turn_interrupted',
              ),
            );
          }

        case 'turn.failed':
          clearRetrying(ev.turnId);
          sessionState = WorkSessionState.error;
          final turnMap = asMap(p['turn']);
          var msg = _extractErrorMessage(p['error']);
          if (msg.isEmpty) msg = _extractErrorMessage(p['message']);
          if (msg.isEmpty) msg = _extractErrorMessage(turnMap['error']);
          if (msg.isEmpty) msg = _extractErrorMessage(turnMap['message']);
          if (msg.isEmpty) msg = 'Turn failed';
          addNotice(
            SystemNoticeEntry(
              id: 'notice:${ev.eventId}',
              turnId: ev.turnId,
              seq: ev.seq,
              tsMs: ev.tsMs,
              severity: 'error',
              message: msg,
              code: asStrOrNull(p['code'] ?? turnMap['code']),
            ),
          );

        case 'plan.updated':
          planSteps = mapList(p['steps'], WorkPlanStep.fromJson);

        case 'reasoning.delta':
        case 'thinking.delta':
          final key = ev.itemId ?? '${ev.turnId ?? ''}:reasoning';
          final delta = asStr(p['delta'] ?? p['text']);
          final effort = asStr(p['reasoning_effort'] ?? p['reasoningEffort']).trim();
          final resolvedEffort = effort.isNotEmpty ? effort : activeReasoningEffort;
          final existingIdx = reasoningIndexByKey[key];
          if (existingIdx != null && entries[existingIdx] is ReasoningEntry) {
            final prev = entries[existingIdx] as ReasoningEntry;
            entries[existingIdx] = ReasoningEntry(
              id: prev.id,
              turnId: prev.turnId,
              seq: ev.seq,
              tsMs: prev.tsMs,
              itemId: prev.itemId,
              text: '${prev.text}$delta',
              completed: prev.completed,
              durationMs: prev.durationMs,
              reasoningEffort: resolvedEffort.isNotEmpty ? resolvedEffort : prev.reasoningEffort,
            );
          } else {
            reasoningIndexByKey[key] = entries.length;
            entries.add(
              ReasoningEntry(
                id: 'reasoning:$key',
                turnId: ev.turnId,
                seq: ev.seq,
                tsMs: ev.tsMs,
                itemId: ev.itemId,
                text: delta,
                reasoningEffort: resolvedEffort,
              ),
            );
          }

        case 'reasoning.completed':
        case 'thinking.completed':
          final key = ev.itemId ?? '${ev.turnId ?? ''}:reasoning';
          final finalText = asStr(p['text']);
          final durationMs = asIntOrNull(p['duration_ms'] ?? p['durationMs']);
          final effort = asStr(p['reasoning_effort'] ?? p['reasoningEffort']).trim();
          final resolvedEffort = effort.isNotEmpty ? effort : activeReasoningEffort;
          final existingIdx = reasoningIndexByKey[key];
          if (existingIdx != null && entries[existingIdx] is ReasoningEntry) {
            final prev = entries[existingIdx] as ReasoningEntry;
            entries[existingIdx] = ReasoningEntry(
              id: prev.id,
              turnId: prev.turnId,
              seq: ev.seq,
              tsMs: prev.tsMs,
              itemId: prev.itemId,
              text: finalText.isNotEmpty ? finalText : prev.text,
              completed: true,
              durationMs: durationMs ?? (ev.tsMs - prev.tsMs).clamp(0, 1 << 30),
              reasoningEffort: resolvedEffort.isNotEmpty ? resolvedEffort : prev.reasoningEffort,
            );
          } else if (finalText.isNotEmpty) {
            reasoningIndexByKey[key] = entries.length;
            entries.add(
              ReasoningEntry(
                id: 'reasoning:$key',
                turnId: ev.turnId,
                seq: ev.seq,
                tsMs: ev.tsMs,
                itemId: ev.itemId,
                text: finalText,
                completed: true,
                durationMs: durationMs,
                reasoningEffort: resolvedEffort,
              ),
            );
          }

        case 'message.delta':
          final key = ev.itemId ?? '${ev.turnId ?? ''}:message';
          final delta = asStr(p['delta'] ?? p['text']);
          if (delta.isNotEmpty) clearRetrying(ev.turnId);
          final modelId = asStrOrNull(p['model_id'] ?? p['modelId']);
          final effort = asStr(p['reasoning_effort'] ?? p['reasoningEffort']).trim();
          final resolvedEffort = effort.isNotEmpty ? effort : activeReasoningEffort;
          final existingIdx = messageIndexByKey[key];
          if (existingIdx != null && entries[existingIdx] is AssistantMessageEntry) {
            final prev = entries[existingIdx] as AssistantMessageEntry;
            entries[existingIdx] = AssistantMessageEntry(
              id: prev.id,
              turnId: prev.turnId,
              seq: ev.seq,
              tsMs: prev.tsMs,
              itemId: prev.itemId,
              text: '${prev.text}$delta',
              completed: prev.completed,
              modelId: modelId ?? prev.modelId,
              reasoningEffort: resolvedEffort.isNotEmpty ? resolvedEffort : prev.reasoningEffort,
            );
          } else {
            messageIndexByKey[key] = entries.length;
            entries.add(
              AssistantMessageEntry(
                id: 'msg:$key',
                turnId: ev.turnId,
                seq: ev.seq,
                tsMs: ev.tsMs,
                itemId: ev.itemId,
                text: delta,
                modelId: modelId,
                reasoningEffort: resolvedEffort,
              ),
            );
          }

        case 'message.completed':
          final key = ev.itemId ?? '${ev.turnId ?? ''}:message';
          final finalText = asStr(p['text']);
          final modelId = asStrOrNull(p['model_id'] ?? p['modelId']);
          final effort = asStr(p['reasoning_effort'] ?? p['reasoningEffort']).trim();
          final resolvedEffort = effort.isNotEmpty ? effort : activeReasoningEffort;
          final existingIdx = messageIndexByKey[key];
          if (finalText.isNotEmpty || existingIdx != null) clearRetrying(ev.turnId);
          if (existingIdx != null && entries[existingIdx] is AssistantMessageEntry) {
            final prev = entries[existingIdx] as AssistantMessageEntry;
            entries[existingIdx] = AssistantMessageEntry(
              id: prev.id,
              turnId: prev.turnId,
              seq: ev.seq,
              tsMs: prev.tsMs,
              itemId: prev.itemId,
              text: finalText.isNotEmpty ? finalText : prev.text,
              completed: true,
              modelId: modelId ?? prev.modelId,
              reasoningEffort: resolvedEffort.isNotEmpty ? resolvedEffort : prev.reasoningEffort,
            );
          } else {
            messageIndexByKey[key] = entries.length;
            entries.add(
              AssistantMessageEntry(
                id: 'msg:$key',
                turnId: ev.turnId,
                seq: ev.seq,
                tsMs: ev.tsMs,
                itemId: ev.itemId,
                text: finalText,
                completed: true,
                modelId: modelId,
                reasoningEffort: resolvedEffort,
              ),
            );
          }

        case 'tool.started':
          final callId = asStr(p['call_id'] ?? p['callId'] ?? ev.itemId, ev.eventId);
          final kind = asStr(p['kind'] ?? p['category'], 'shell');
          final defaultRisk = _isReadOnlyKind(kind) ? WorkRiskLevel.l0 : WorkRiskLevel.l1;
          final riskLevel = p['risk_level'] != null || p['riskLevel'] != null
              ? WorkRiskLevel.fromWire(p['risk_level'] ?? p['riskLevel'], defaultRisk)
              : defaultRisk;
          final call = WorkToolCall(
            callId: callId,
            itemId: ev.itemId,
            turnId: ev.turnId,
            kind: kind,
            title: asStr(p['title'] ?? p['name'], kind),
            argsPreview: asStr(p['args_preview'] ?? p['argsPreview'] ?? p['command']),
            args: asMap(p['args']),
            riskLevel: riskLevel,
            startedAtMs: ev.tsMs,
            parentCallId: asStrOrNull(p['parent_call_id'] ?? p['parentCallId']),
            seq: ev.seq,
          );

          if (call.isReadOnlyExploration) {
            if (entries.isNotEmpty && entries.last is ExplorationGroupEntry) {
              final prevEntry = entries.last as ExplorationGroupEntry;
              if (prevEntry.turnId == null || ev.turnId == null || prevEntry.turnId == ev.turnId) {
                final updatedCalls = [...prevEntry.group.calls, call];
                entries[entries.length - 1] = ExplorationGroupEntry(
                  id: prevEntry.id,
                  turnId: prevEntry.turnId ?? ev.turnId,
                  seq: ev.seq,
                  tsMs: prevEntry.tsMs,
                  group: WorkExplorationGroup(
                    id: prevEntry.group.id,
                    turnId: prevEntry.group.turnId ?? ev.turnId,
                    calls: updatedCalls,
                    startedAtMs: prevEntry.group.startedAtMs,
                    completedAtMs: prevEntry.group.completedAtMs,
                  ),
                );
                toolLocByCallId[callId] = _ToolLocation(entries.length - 1, updatedCalls.length - 1);
                break;
              }
            }
            final groupId = 'explore:${ev.seq}:$callId';
            entries.add(
              ExplorationGroupEntry(
                id: groupId,
                turnId: ev.turnId,
                seq: ev.seq,
                tsMs: ev.tsMs,
                group: WorkExplorationGroup(id: groupId, turnId: ev.turnId, calls: [call], startedAtMs: ev.tsMs),
              ),
            );
            toolLocByCallId[callId] = _ToolLocation(entries.length - 1, 0);
          } else {
            entries.add(ToolCallEntry(id: 'tool:$callId', turnId: ev.turnId, seq: ev.seq, tsMs: ev.tsMs, call: call));
            toolLocByCallId[callId] = _ToolLocation(entries.length - 1, null);
          }

        case 'tool.output_delta':
        case 'tool.delta':
          final callId = asStr(p['call_id'] ?? p['callId'] ?? ev.itemId);
          final chunk = asStr(p['chunk'] ?? p['delta'] ?? p['text']);
          final stream = asStr(p['stream'], 'stdout');
          final truncated = asBool(p['truncated']);
          applyToolCallUpdate(callId, (existing) {
            if (stream == 'stderr') {
              return existing.copyWith(stderr: '${existing.stderr}$chunk', truncated: existing.truncated || truncated);
            }
            return existing.copyWith(output: '${existing.output}$chunk', truncated: existing.truncated || truncated);
          });

        case 'tool.completed':
        case 'tool.done':
          final itemType = asStr(asMap(p['item'])['type']).trim().toLowerCase();
          if (itemType == 'usermessage' || itemType == 'user_message') break;
          final callId = asStr(p['call_id'] ?? p['callId'] ?? ev.itemId);
          final exitCode = asIntOrNull(p['exit_code'] ?? p['exitCode']);
          final isError = asBool(p['is_error'] ?? p['isError']) || (exitCode != null && exitCode != 0);
          final status = asStr(p['status'], isError ? 'failed' : 'completed');
          final durationMs = asIntOrNull(p['duration_ms'] ?? p['durationMs']);
          final summary = asStrOrNull(p['summary']);
          final fullOutput = asStrOrNull(p['output']);
          applyToolCallUpdate(
            callId,
            (existing) => existing.copyWith(
              status: status,
              exitCode: exitCode ?? existing.exitCode,
              durationMs: durationMs ?? (ev.tsMs - existing.startedAtMs).clamp(0, 1 << 30),
              summary: summary ?? existing.summary,
              output: fullOutput != null && fullOutput.isNotEmpty ? fullOutput : existing.output,
              completedAtMs: ev.tsMs,
            ),
          );

        case 'approval.requested':
          final req = WorkApprovalRequest.fromJson(p, sessionId: ev.sessionId, seq: ev.seq);
          approvalsById[req.approvalId] = req;
          final existingIdx = approvalEntryIndex[req.approvalId];
          final entry = ApprovalEntry(
            id: 'approval:${req.approvalId}',
            turnId: ev.turnId ?? req.turnId,
            seq: ev.seq,
            tsMs: ev.tsMs,
            request: req,
          );
          if (existingIdx != null) {
            entries[existingIdx] = entry;
          } else {
            approvalEntryIndex[req.approvalId] = entries.length;
            entries.add(entry);
          }
          if (!req.resolved) {
            sessionState = req.isUserInput ? WorkSessionState.waitingInput : WorkSessionState.waitingApproval;
          }

        case 'approval.resolved':
          final approvalId = asStr(p['approval_id'] ?? p['approvalId']);
          final decision = WorkApprovalDecision.fromWire(p['decision']);
          final resolvedBy = asStrOrNull(p['resolved_by_device'] ?? p['resolved_by'] ?? p['resolvedByDevice']);
          final note = asStrOrNull(p['auto_reviewer_note'] ?? p['note'] ?? p['feedback']);
          final existing = approvalsById[approvalId];
          if (existing != null) {
            final updated = existing.copyWith(
              resolved: true,
              decision: decision,
              resolvedByDevice: resolvedBy,
              resolvedNote: note,
            );
            approvalsById[approvalId] = updated;
            final idx = approvalEntryIndex[approvalId];
            if (idx != null) {
              entries[idx] = ApprovalEntry(
                id: 'approval:$approvalId',
                turnId: updated.turnId,
                seq: ev.seq,
                tsMs: ev.tsMs,
                request: updated,
              );
            }
          }
          if ((sessionState == WorkSessionState.waitingApproval || sessionState == WorkSessionState.waitingInput) &&
              approvalsById.values.every((a) => a.resolved)) {
            sessionState = WorkSessionState.running;
          }

        case 'file.diff_updated':
        case 'file.diff':
          final files = <WorkDiffFile>[];
          if (p['files'] is List) {
            files.addAll(mapList(p['files'], WorkDiffFile.fromJson));
          } else if (p['path'] != null) {
            files.add(WorkDiffFile.fromJson(p));
          }
          for (final file in files) {
            diffsByPath[file.path] = file;
          }
          final hasExplicitSummary =
              p.containsKey('files_changed') ||
              p.containsKey('filesChanged') ||
              p.containsKey('total_additions') ||
              p.containsKey('additions') ||
              p.containsKey('total_deletions') ||
              p.containsKey('deletions');
          if (hasExplicitSummary) {
            if (p.containsKey('files_changed') || p.containsKey('filesChanged')) {
              explicitFilesChanged = asIntOrNull(p['files_changed'] ?? p['filesChanged']);
            }
            if (p.containsKey('total_additions') || p.containsKey('additions')) {
              explicitAdditions = asIntOrNull(p['total_additions'] ?? p['additions']);
            }
            if (p.containsKey('total_deletions') || p.containsKey('deletions')) {
              explicitDeletions = asIntOrNull(p['total_deletions'] ?? p['deletions']);
            }
          } else if (files.isNotEmpty) {
            explicitFilesChanged = null;
            explicitAdditions = null;
            explicitDeletions = null;
          }
          if (files.isNotEmpty) {
            final rawBlast = asMapOrNull(p['blast_radius'] ?? p['blastRadius']);
            final blast = rawBlast == null ? null : WorkBlastRadius.fromJson(rawBlast);
            final checkpointId = asStrOrNull(p['checkpoint_id'] ?? p['checkpointId']);
            entries.add(
              DiffSummaryEntry(
                id: 'diff:${ev.eventId}',
                turnId: ev.turnId,
                seq: ev.seq,
                tsMs: ev.tsMs,
                files: files,
                checkpointId: checkpointId,
                blastRadius: blast,
              ),
            );
          }

        case 'checkpoint.created':
          checkpoints.add(
            WorkCheckpoint.fromJson({...p, if (ev.turnId != null) 'turn_id': ev.turnId, 'created_at_ms': ev.tsMs}),
          );

        case 'artifact.updated':
        case 'artifact.created':
          final artifact = WorkArtifact.fromJson(p);
          artifactsById[artifact.artifactId] = artifact;
          final idx = artifactEntryIndex[artifact.artifactId];
          final entry = ArtifactEntry(
            id: 'artifact:${artifact.artifactId}',
            turnId: ev.turnId,
            seq: ev.seq,
            tsMs: ev.tsMs,
            artifact: artifact,
          );
          if (idx != null) {
            entries[idx] = entry;
          } else {
            artifactEntryIndex[artifact.artifactId] = entries.length;
            entries.add(entry);
          }

        case 'preview.port_detected':
        case 'preview.port_opened':
          final port = WorkPreviewPort.fromJson(p, openedAtMs: ev.tsMs);
          previewPortsById[port.previewId] = port;
          final idx = previewEntryIndex[port.previewId];
          final entry = PreviewPortEntry(
            id: 'preview:${port.previewId}',
            turnId: ev.turnId,
            seq: ev.seq,
            tsMs: ev.tsMs,
            preview: port,
          );
          if (idx != null) {
            entries[idx] = entry;
          } else {
            previewEntryIndex[port.previewId] = entries.length;
            entries.add(entry);
          }

        case 'preview.port_closed':
          final id = asStr(p['preview_id'] ?? p['previewId'], 'port-${asInt(p['port'])}');
          final existing = previewPortsById[id];
          if (existing != null) {
            final closed = existing.copyWith(open: false);
            previewPortsById[id] = closed;
            final idx = previewEntryIndex[id];
            if (idx != null) {
              entries[idx] = PreviewPortEntry(
                id: 'preview:$id',
                turnId: ev.turnId,
                seq: ev.seq,
                tsMs: ev.tsMs,
                preview: closed,
              );
            }
          }

        case 'terminal.chunk':
          final dataB64 = asStr(p['data_b64'] ?? p['dataB64']);
          if (dataB64.isNotEmpty) {
            try {
              terminalBuf.write(utf8.decode(base64Decode(dataB64), allowMalformed: true));
            } catch (_) {
              terminalBuf.write(dataB64);
            }
          } else {
            terminalBuf.write(asStr(p['data'] ?? p['chunk']));
          }

        case 'usage.metrics':
        case 'cost.metrics':
          totalInputTokens += asInt(p['input_tokens'] ?? p['inputTokens'] ?? p['input']);
          totalOutputTokens += asInt(p['output_tokens'] ?? p['outputTokens'] ?? p['output']);
          totalCachedTokens += asInt(p['cached_tokens'] ?? p['cachedTokens'] ?? p['cached']);
          estimatedUsd += asDouble(p['estimated_usd'] ?? p['estimatedUsd'] ?? p['estimated_cost_usd']);

        case 'system.notice':
          var msg = _extractErrorMessage(p['message']);
          if (msg.isEmpty) msg = _extractErrorMessage(p['error']);
          if (msg.trim().isEmpty) break;
          final code = asStrOrNull(p['code'])?.trim();
          if (code == 'worker_idle_sleep' ||
              msg.toLowerCase().contains('entered idle sleep to conserve memory') ||
              isLegacyMultiAgentDeprecation(msg)) {
            break;
          }
          final isRetrying = code == 'codex_retrying' || asBool(p['will_retry']);
          final severity = asStr(p['severity'], isRetrying ? 'warning' : 'info');
          if (isRetrying) {
            final turnKey = ev.turnId?.trim() ?? '';
            final existingIdx = retryingNoticeIndexByTurn[turnKey];
            final notice = SystemNoticeEntry(
              id: 'notice:retry:$turnKey',
              turnId: ev.turnId,
              seq: ev.seq,
              tsMs: ev.tsMs,
              severity: severity,
              message: msg,
              code: code ?? 'codex_retrying',
            );
            if (existingIdx != null && !suppressedEntryIndices.contains(existingIdx)) {
              entries[existingIdx] = notice;
              retryingNoticeIndexByTurn.remove(turnKey);
              retryingNoticeIndexByTurn[turnKey] = existingIdx;
            } else {
              retryingNoticeIndexByTurn[turnKey] = entries.length;
              entries.add(notice);
            }
            break;
          }
          addNotice(
            SystemNoticeEntry(
              id: 'notice:${ev.eventId}',
              turnId: ev.turnId,
              seq: ev.seq,
              tsMs: ev.tsMs,
              severity: severity,
              message: msg,
              code: code,
            ),
          );

        case 'agent.spawned':
        case 'agent.updated':
        case 'agent.output':
        case 'agent.completed':
        case 'agent.failed':
          final rawAgent = p['agent'] is Map ? asMap(p['agent']) : p;
          final parsed = WorkAgentInfo.fromJson(rawAgent, sessionId: ev.sessionId);
          final agentId = parsed.agentId.isNotEmpty
              ? parsed.agentId
              : asStr(p['agent_id'] ?? p['agentId'] ?? ev.itemId, ev.eventId);
          final existing = agentsById[agentId];
          final defaultStatus = switch (ev.type) {
            'agent.completed' => 'completed',
            'agent.failed' => 'failed',
            _ => existing?.status ?? 'running',
          };
          final incomingStatus = asStr(rawAgent['status']).trim();
          final resolvedStatus = (ev.type == 'agent.completed' || ev.type == 'agent.failed')
              ? (incomingStatus.isNotEmpty ? incomingStatus : defaultStatus)
              : (incomingStatus.isNotEmpty ? incomingStatus : defaultStatus);
          final previewChunk = asStr(
            rawAgent['output_preview'] ?? rawAgent['outputPreview'] ?? p['output'] ?? p['delta'],
          );
          final mergedOutput = ev.type == 'agent.output' && rawAgent['output_preview'] == null && p['delta'] != null
              ? '${existing?.outputPreview ?? ''}$previewChunk'
              : (previewChunk.isNotEmpty ? previewChunk : (existing?.outputPreview ?? ''));
          final mergedPrompt = parsed.prompt.isNotEmpty
              ? parsed.prompt
              : (existing?.prompt.isNotEmpty == true ? existing!.prompt : parsed.taskSummary);
          final stepAction = asStr(rawAgent['current_action'] ?? rawAgent['currentAction'] ?? p['action']);
          final mergedAgent = WorkAgentInfo(
            agentId: agentId,
            sessionId: parsed.sessionId.isNotEmpty ? parsed.sessionId : (existing?.sessionId ?? ev.sessionId),
            turnId: parsed.turnId.isNotEmpty ? parsed.turnId : (ev.turnId ?? existing?.turnId ?? ''),
            parentAgentId: parsed.parentAgentId.isNotEmpty ? parsed.parentAgentId : (existing?.parentAgentId ?? ''),
            name: rawAgent['name'] != null && parsed.name.isNotEmpty
                ? parsed.name
                : (existing?.name.isNotEmpty == true ? existing!.name : parsed.name),
            role: rawAgent['role'] != null && parsed.role.isNotEmpty
                ? parsed.role
                : (existing?.role.isNotEmpty == true ? existing!.role : parsed.role),
            status: resolvedStatus,
            modelRef: parsed.modelRef.isNotEmpty ? parsed.modelRef : (existing?.modelRef ?? ''),
            reasoningEffort: parsed.reasoningEffort.isNotEmpty
                ? parsed.reasoningEffort
                : (existing?.reasoningEffort ?? activeReasoningEffort),
            prompt: mergedPrompt,
            taskSummary: parsed.taskSummary.isNotEmpty ? parsed.taskSummary : (existing?.taskSummary ?? ''),
            currentAction: parsed.currentAction.isNotEmpty ? parsed.currentAction : (existing?.currentAction ?? ''),
            outputPreview: mergedOutput,
            tokensUsed: parsed.tokensUsed > 0 ? parsed.tokensUsed : (existing?.tokensUsed ?? 0),
            startedAtMs: parsed.startedAtMs > 0
                ? parsed.startedAtMs
                : (existing != null && existing.startedAtMs > 0 ? existing.startedAtMs : ev.tsMs),
            updatedAtMs: parsed.updatedAtMs > 0 ? parsed.updatedAtMs : ev.tsMs,
            completedAtMs: (ev.type == 'agent.completed' || ev.type == 'agent.failed')
                ? (parsed.completedAtMs ?? ev.tsMs)
                : (parsed.completedAtMs ?? existing?.completedAtMs),
          );
          agentsById[agentId] = mergedAgent;
          final logMessage = switch (ev.type) {
            'agent.spawned' => asStr(
              p['message'],
              mergedAgent.prompt.isNotEmpty ? mergedAgent.prompt : mergedAgent.taskSummary,
            ),
            'agent.failed' => asStr(p['error'] ?? p['message'], previewChunk),
            _ => asStr(p['message'] ?? p['error']),
          };
          agentLogsById
              .putIfAbsent(agentId, () => <WorkAgentLogStep>[])
              .add(
                WorkAgentLogStep(
                  eventId: ev.eventId,
                  seq: ev.seq,
                  tsMs: ev.tsMs,
                  eventType: ev.type,
                  status: resolvedStatus,
                  action: stepAction,
                  message: logMessage,
                  output: previewChunk,
                ),
              );
          if (ev.type == 'agent.spawned' || ev.type == 'agent.completed' || ev.type == 'agent.failed') {
            final msg = asStr(
              p['message'] ??
                  p['error'] ??
                  (ev.type == 'agent.spawned' ? mergedAgent.taskSummary : mergedAgent.outputPreview),
            );
            entries.add(
              AgentActivityEntry(
                id: 'agent:${ev.eventId}',
                turnId: ev.turnId ?? (mergedAgent.turnId.isEmpty ? null : mergedAgent.turnId),
                seq: ev.seq,
                tsMs: ev.tsMs,
                agent: mergedAgent,
                eventType: ev.type,
                message: msg,
              ),
            );
          }
      }
    }

    for (var i = startIndex; i < ordered.length; i++) {
      processEvent(ordered[i]);
    }

    final finalEntries = suppressedEntryIndices.isEmpty
        ? entries
        : [
            for (var i = 0; i < entries.length; i++)
              if (!suppressedEntryIndices.contains(i)) entries[i],
          ];

    // Overlay unconfirmed offline-queued prompts at the tail of the timeline.
    for (final item in pendingOutbox) {
      if ((item.kind == 'turn.start' || item.kind == 'turn.steer') && !seenClientMsgIds.contains(item.clientMsgId)) {
        final text = asStr(item.payload['prompt'] ?? item.payload['instruction'] ?? item.payload['text']);
        if (text.isNotEmpty) {
          finalEntries.add(
            UserPromptEntry(
              id: 'outbox:${item.clientMsgId}',
              seq: lastSeq,
              tsMs: item.createdAtMs,
              text: text,
              queuedOffline: true,
              clientMsgId: item.clientMsgId,
            ),
          );
        }
      }
    }

    final allApprovals = approvalsById.values.toList()..sort((a, b) => a.seq.compareTo(b.seq));
    final pendingApprovals = allApprovals.where((a) => a.isPending).toList();
    final diffs = diffsByPath.values.toList();
    final summedAdditions = diffs.fold<int>(0, (sum, f) => sum + f.additions);
    final summedDeletions = diffs.fold<int>(0, (sum, f) => sum + f.deletions);
    final totalFilesChanged = explicitFilesChanged ?? diffs.length;
    final totalAdditions = explicitAdditions ?? summedAdditions;
    final totalDeletions = explicitDeletions ?? summedDeletions;
    final agents = agentsById.values.toList()
      ..sort((a, b) {
        final cmp = a.startedAtMs.compareTo(b.startedAtMs);
        return cmp != 0 ? cmp : a.agentId.compareTo(b.agentId);
      });
    final activeAgentCount = agents.where((a) => a.isActive).length;

    return WorkReducedState(
      entries: finalEntries,
      planSteps: planSteps,
      pendingApprovals: pendingApprovals,
      allApprovals: allApprovals,
      diffs: diffs,
      previewPorts: previewPortsById.values.toList(),
      artifacts: artifactsById.values.toList(),
      checkpoints: checkpoints,
      agents: agents,
      agentLogsById: {
        for (final entry in agentLogsById.entries) entry.key: List<WorkAgentLogStep>.unmodifiable(entry.value),
      },
      activeAgentCount: activeAgentCount,
      totalFilesChanged: totalFilesChanged,
      totalAdditions: totalAdditions,
      totalDeletions: totalDeletions,
      activeReasoningEffort: activeReasoningEffort,
      sessionState: sessionState,
      totalInputTokens: totalInputTokens,
      totalOutputTokens: totalOutputTokens,
      totalCachedTokens: totalCachedTokens,
      estimatedUsd: estimatedUsd,
      lastSeq: lastSeq,
      terminalOutput: terminalBuf.toString(),
    );
  }

  static String _extractErrorMessage(Object? raw) {
    if (raw == null) return '';
    if (raw is String) return raw.trim();
    if (raw is Map) {
      final m = asMap(raw);
      final msg = _extractErrorMessage(m['message'] ?? m['error'] ?? m['reason'] ?? m['detail']);
      final extra = asStr(m['additionalDetails'] ?? m['additional_details'] ?? m['details']).trim();
      if (msg.isNotEmpty && extra.isNotEmpty && !msg.contains(extra)) {
        return '$msg ($extra)';
      }
      if (msg.isNotEmpty) return msg;
      if (extra.isNotEmpty) return extra;
      return '';
    }
    return asStr(raw).trim();
  }

  static bool _isReadOnlyKind(String kind) {
    final lower = kind.trim().toLowerCase();
    return lower == 'file_read' || lower == 'read' || lower == 'search' || lower == 'grep' || lower == 'list_files';
  }
}

class _ToolLocation {
  const _ToolLocation(this.entryIndex, this.groupCallIndex);

  final int entryIndex;
  final int? groupCallIndex;
}
