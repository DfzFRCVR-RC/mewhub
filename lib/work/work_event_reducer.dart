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

    final reasoningIndexByKey = <String, int>{};
    final messageIndexByKey = <String, int>{};
    final toolLocByCallId = <String, _ToolLocation>{};
    final seenClientMsgIds = <String>{};

    var sessionState = WorkSessionState.idle;
    var totalInputTokens = 0;
    var totalOutputTokens = 0;
    var totalCachedTokens = 0;
    var estimatedUsd = 0.0;
    var lastSeq = 0;
    final terminalBuf = StringBuffer();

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

    for (var i = startIndex; i < ordered.length; i++) {
      final ev = ordered[i];
      if (ev.seq > lastSeq) lastSeq = ev.seq;
      final p = ev.payload;

      switch (ev.type) {
        case 'session.snapshot_reset':
          if (p['state'] != null || p['status'] != null) {
            sessionState = WorkSessionState.fromWire(p['state'] ?? p['status'], sessionState);
          }
          if (p['plan_steps'] != null || p['steps'] != null) {
            planSteps = mapList(p['plan_steps'] ?? p['steps'], WorkPlanStep.fromJson);
          }
          for (final rawApproval in asList(p['pending_approvals'])) {
            if (rawApproval is! Map) continue;
            final req = WorkApprovalRequest.fromJson(asMap(rawApproval), sessionId: ev.sessionId, seq: ev.seq);
            approvalsById[req.approvalId] = req;
            approvalEntryIndex[req.approvalId] = entries.length;
            entries.add(
              ApprovalEntry(
                id: 'approval:${req.approvalId}',
                turnId: req.turnId,
                seq: ev.seq,
                tsMs: ev.tsMs,
                request: req,
              ),
            );
          }
          final snapFiles = mapList(p['diffs'] ?? p['files'], WorkDiffFile.fromJson);
          for (final f in snapFiles) {
            diffsByPath[f.path] = f;
          }
          for (final rawPort in asList(p['preview_ports'])) {
            if (rawPort is! Map) continue;
            final port = WorkPreviewPort.fromJson(asMap(rawPort), openedAtMs: ev.tsMs);
            previewPortsById[port.previewId] = port;
          }
          totalInputTokens = asInt(p['total_input_tokens'] ?? p['input_tokens'], totalInputTokens);
          totalOutputTokens = asInt(p['total_output_tokens'] ?? p['output_tokens'], totalOutputTokens);
          totalCachedTokens = asInt(p['total_cached_tokens'] ?? p['cached_tokens'], totalCachedTokens);
          estimatedUsd = asDouble(p['estimated_usd'], estimatedUsd);

        case 'session.state_changed':
        case 'session.state':
          sessionState = WorkSessionState.fromWire(p['state'] ?? p['status'], sessionState);

        case 'turn.started':
          sessionState = WorkSessionState.running;
          final clientMsgId = asStrOrNull(p['client_msg_id'] ?? p['clientMsgId']);
          if (clientMsgId != null && clientMsgId.isNotEmpty) {
            seenClientMsgIds.add(clientMsgId);
          }
          final text = asStr(p['prompt'] ?? p['text']);
          if (text.isNotEmpty) {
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
          if (approvalsById.values.every((a) => a.resolved)) {
            sessionState = WorkSessionState.idle;
          }

        case 'turn.interrupted':
          if (sessionState == WorkSessionState.running || sessionState == WorkSessionState.waitingApproval) {
            sessionState = WorkSessionState.idle;
          }
          final reason = asStr(p['reason'] ?? p['message']);
          if (reason.isNotEmpty) {
            entries.add(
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
          sessionState = WorkSessionState.error;
          final msg = asStr(p['error'] ?? p['message'], 'Turn failed');
          entries.add(
            SystemNoticeEntry(
              id: 'notice:${ev.eventId}',
              turnId: ev.turnId,
              seq: ev.seq,
              tsMs: ev.tsMs,
              severity: 'error',
              message: msg,
              code: asStrOrNull(p['code']),
            ),
          );

        case 'plan.updated':
          planSteps = mapList(p['steps'], WorkPlanStep.fromJson);

        case 'reasoning.delta':
        case 'thinking.delta':
          final key = ev.itemId ?? '${ev.turnId ?? ''}:reasoning';
          final delta = asStr(p['delta'] ?? p['text']);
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
              ),
            );
          }

        case 'reasoning.completed':
        case 'thinking.completed':
          final key = ev.itemId ?? '${ev.turnId ?? ''}:reasoning';
          final finalText = asStr(p['text']);
          final durationMs = asIntOrNull(p['duration_ms'] ?? p['durationMs']);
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
              ),
            );
          }

        case 'message.delta':
          final key = ev.itemId ?? '${ev.turnId ?? ''}:message';
          final delta = asStr(p['delta'] ?? p['text']);
          final modelId = asStrOrNull(p['model_id'] ?? p['modelId']);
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
              ),
            );
          }

        case 'message.completed':
          final key = ev.itemId ?? '${ev.turnId ?? ''}:message';
          final finalText = asStr(p['text']);
          final modelId = asStrOrNull(p['model_id'] ?? p['modelId']);
          final existingIdx = messageIndexByKey[key];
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
            sessionState = WorkSessionState.waitingApproval;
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
          if (sessionState == WorkSessionState.waitingApproval && approvalsById.values.every((a) => a.resolved)) {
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
          entries.add(
            SystemNoticeEntry(
              id: 'notice:${ev.eventId}',
              turnId: ev.turnId,
              seq: ev.seq,
              tsMs: ev.tsMs,
              severity: asStr(p['severity'], 'info'),
              message: asStr(p['message']),
              code: asStrOrNull(p['code']),
            ),
          );
      }
    }

    // Overlay unconfirmed offline-queued prompts at the tail of the timeline.
    for (final item in pendingOutbox) {
      if ((item.kind == 'turn.start' || item.kind == 'turn.steer') && !seenClientMsgIds.contains(item.clientMsgId)) {
        final text = asStr(item.payload['prompt'] ?? item.payload['instruction'] ?? item.payload['text']);
        if (text.isNotEmpty) {
          entries.add(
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

    return WorkReducedState(
      entries: entries,
      planSteps: planSteps,
      pendingApprovals: pendingApprovals,
      allApprovals: allApprovals,
      diffs: diffsByPath.values.toList(),
      previewPorts: previewPortsById.values.toList(),
      artifacts: artifactsById.values.toList(),
      checkpoints: checkpoints,
      sessionState: sessionState,
      totalInputTokens: totalInputTokens,
      totalOutputTokens: totalOutputTokens,
      totalCachedTokens: totalCachedTokens,
      estimatedUsd: estimatedUsd,
      lastSeq: lastSeq,
      terminalOutput: terminalBuf.toString(),
    );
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
