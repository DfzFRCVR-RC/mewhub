import 'dart:async';

import 'package:flutter/foundation.dart';

import '../core/util.dart';
import '../data/database.dart';
import '../state/background_generation.dart';
import 'work_crypto.dart';
import 'work_event_reducer.dart';
import 'work_models.dart';
import 'work_transport.dart';

/// Reactive controller for a single remote Work Mode session.
///
/// Manages SQLite event persistence, deterministic projection through
/// [WorkEventReducer], offline [WorkOutboxItem] queueing with FIFO replay,
/// `usage.metrics` attribution into `usage_stats(source: 'work')`, and
/// mobile background-generation lifetime hooks.
class WorkSessionController extends ChangeNotifier {
  WorkSessionController({
    required this._session,
    required this._db,
    required this._transportProvider,
    this._onSessionChanged,
  });

  final AppDatabase _db;
  final WorkTransportClient? Function() _transportProvider;
  final void Function(WorkSession updated)? _onSessionChanged;

  WorkSession _session;
  final List<WorkEvent> _events = [];
  final Set<int> _seenSeqs = {};
  final Set<String> _recordedUsageEventIds = {};
  List<WorkOutboxItem> _pendingOutbox = const [];
  WorkReducedState _state = const WorkReducedState();
  String? _lastError;
  bool _loaded = false;
  bool _backgroundActive = false;
  bool _disposed = false;
  bool _flushingOutbox = false;

  WorkSession get session => _session;
  List<WorkEvent> get events => List<WorkEvent>.unmodifiable(_events);
  List<WorkOutboxItem> get pendingOutbox => List<WorkOutboxItem>.unmodifiable(_pendingOutbox);
  WorkReducedState get state => _state;
  String? get lastError => _lastError;
  bool get isLoaded => _loaded;

  List<WorkTimelineEntry> get entries => _state.entries;
  List<WorkPlanStep> get planSteps => _state.planSteps;
  List<WorkApprovalRequest> get pendingApprovals => _state.pendingApprovals;
  List<WorkDiffFile> get diffs => _state.diffs;
  List<WorkPreviewPort> get previewPorts => _state.previewPorts;
  List<WorkArtifact> get artifacts => _state.artifacts;
  List<WorkCheckpoint> get checkpoints => _state.checkpoints;
  WorkSessionState get sessionState => _state.sessionState;
  int get totalInputTokens => _state.totalInputTokens;
  int get totalOutputTokens => _state.totalOutputTokens;
  double get estimatedUsd => _state.estimatedUsd;
  int get lastSeq => _state.lastSeq > _session.lastAckedSeq ? _state.lastSeq : _session.lastAckedSeq;
  String get terminalOutput => _state.terminalOutput;

  bool get isRunning => sessionState.isActive;
  bool get hasPendingApprovals => pendingApprovals.isNotEmpty;
  bool get hasQueuedOffline => _pendingOutbox.isNotEmpty;

  /// Loads persisted events and pending outbox entries from SQLite.
  Future<void> loadFromDb() async {
    final storedEvents = await _db.listWorkEvents(_session.id);
    final storedOutbox = await _db.listWorkOutbox(sessionId: _session.id);
    if (_disposed) return;

    _events
      ..clear()
      ..addAll(storedEvents);
    _seenSeqs
      ..clear()
      ..addAll(storedEvents.map((e) => e.seq));
    for (final ev in storedEvents) {
      if (ev.type == 'usage.metrics' || ev.type == 'cost.metrics') {
        _recordedUsageEventIds.add(ev.eventId);
      }
    }
    _pendingOutbox = storedOutbox;
    _loaded = true;
    _recomputeState();
    notifyListeners();
  }

  /// Applies a live or replayed [WorkEvent] from the remote daemon.
  Future<void> applyIncomingEvent(WorkEvent event) async {
    if (_disposed || event.sessionId != _session.id) return;

    if (event.type == 'session.snapshot_reset') {
      _events
        ..clear()
        ..add(event);
      _seenSeqs
        ..clear()
        ..add(event.seq);
      await _db.replaceWorkEvents(_session.id, [event]);
    } else {
      if (_seenSeqs.contains(event.seq)) return;
      _seenSeqs.add(event.seq);
      _events.add(event);
      await _db.insertWorkEvent(event);
    }

    // Clear confirmed offline outbox item when echoed back by the daemon.
    final echoedClientMsgId = asStrOrNull(event.payload['client_msg_id'] ?? event.payload['clientMsgId']);
    if (echoedClientMsgId != null && echoedClientMsgId.isNotEmpty) {
      final hadItem = _pendingOutbox.any((item) => item.clientMsgId == echoedClientMsgId);
      if (hadItem) {
        await _db.deleteWorkOutboxByClientMsgId(echoedClientMsgId);
        _pendingOutbox = _pendingOutbox.where((item) => item.clientMsgId != echoedClientMsgId).toList();
      }
    }

    // Attribute remote token usage into MewHub's unified usage_stats table with source='work'.
    if ((event.type == 'usage.metrics' || event.type == 'cost.metrics') &&
        !_recordedUsageEventIds.contains(event.eventId)) {
      _recordedUsageEventIds.add(event.eventId);
      final input = asInt(event.payload['input_tokens'] ?? event.payload['inputTokens'] ?? event.payload['input']);
      final output = asInt(event.payload['output_tokens'] ?? event.payload['outputTokens'] ?? event.payload['output']);
      final cached = asInt(event.payload['cached_tokens'] ?? event.payload['cachedTokens'] ?? event.payload['cached']);
      if (input > 0 || output > 0 || cached > 0) {
        final modelId = asStr(
          event.payload['model_id'] ?? event.payload['modelId'],
          _session.modelRef.isEmpty ? 'work-remote' : _session.modelRef,
        );
        final modelName = asStr(event.payload['model_name'] ?? event.payload['modelName'], modelId);
        await _db.recordUsage(modelId, modelName, input, output, cached, source: 'work');
      }
    }

    if (_disposed) return;
    _recomputeState();

    final nextSeq = event.seq > _session.lastAckedSeq ? event.seq : _session.lastAckedSeq;
    _session = _session.copyWith(
      state: _state.sessionState,
      lastAckedSeq: nextSeq,
      unreadApprovals: _state.pendingApprovals.length,
      totalInputTokens: _state.totalInputTokens,
      totalOutputTokens: _state.totalOutputTokens,
      estimatedUsd: _state.estimatedUsd,
      updatedAt: DateTime.fromMillisecondsSinceEpoch(event.tsMs),
    );
    await _db.saveWorkSession(_session);
    _syncBackgroundTask();
    _onSessionChanged?.call(_session);
    notifyListeners();

    final transport = _transportProvider();
    if (transport != null && transport.isConnected && event.seq > 0) {
      unawaited(transport.sendAck(_session.id, event.seq));
    }
  }

  /// Sends a new user prompt turn, queueing idempotently in SQLite `work_outbox`
  /// with a UUIDv7 `client_msg_id` whenever the node is offline or unreachable.
  Future<void> sendTurn(
    String prompt, {
    List<String> attachments = const [],
    String? modelRef,
    String? reasoningEffort,
    WorkApprovalPolicy? approvalPolicy,
  }) async {
    final trimmed = prompt.trim();
    if (trimmed.isEmpty) return;
    _lastError = null;

    final clientMsgId = newUuidV7();
    final effectiveModel = modelRef ?? _session.modelRef;
    final effectivePolicy = approvalPolicy ?? _session.approvalPolicy;
    final params = <String, dynamic>{
      'session_id': _session.id,
      'client_msg_id': clientMsgId,
      'prompt': trimmed,
      if (attachments.isNotEmpty) 'attachments': attachments,
      if (effectiveModel.isNotEmpty) 'model_ref': effectiveModel,
      if (reasoningEffort != null && reasoningEffort.isNotEmpty) 'reasoning_effort': reasoningEffort,
      'approval_policy': effectivePolicy.wire,
    };

    if (_session.title.trim().isEmpty) {
      final derived = trimmed.replaceAll(RegExp(r'\s+'), ' ');
      _session = _session.copyWith(
        title: derived.length > 48 ? '${derived.substring(0, 48).trimRight()}…' : derived,
        updatedAt: DateTime.now(),
      );
      await _db.saveWorkSession(_session);
      _onSessionChanged?.call(_session);
    }

    await _sendOrEnqueue(kind: 'turn.start', clientMsgId: clientMsgId, params: params);
  }

  /// Sends a mid-turn steering instruction to redirect an active turn.
  Future<void> steerTurn(String instruction) async {
    final trimmed = instruction.trim();
    if (trimmed.isEmpty) return;
    _lastError = null;
    final clientMsgId = newUuidV7();
    await _sendOrEnqueue(
      kind: 'turn.steer',
      clientMsgId: clientMsgId,
      params: {'session_id': _session.id, 'client_msg_id': clientMsgId, 'text': trimmed, 'instruction': trimmed},
    );
  }

  /// Requests graceful interruption of the currently running turn.
  Future<void> interruptTurn() async {
    final transport = _transportProvider();
    if (transport == null) return;
    try {
      await transport.sendRpc('turn.interrupt', {'session_id': _session.id});
    } catch (e) {
      _lastError = e.toString();
      notifyListeners();
    }
  }

  /// Responds to a pending approval request. Enforces the red-team invariant
  /// that L3 critical operations can never be approved via `allow_rule`.
  Future<void> respondApproval(
    String approvalId,
    WorkApprovalDecision decision, {
    String? rulePattern,
    String? feedback,
  }) async {
    final target = pendingApprovals.where((a) => a.approvalId == approvalId).firstOrNull;
    if (target != null && target.riskLevel == WorkRiskLevel.l3 && decision == WorkApprovalDecision.allowRule) {
      throw ArgumentError('L3 high-risk approvals do not permit allow_rule');
    }

    _lastError = null;
    final clientMsgId = newUuidV7();
    final cleanFeedback = feedback?.trim() ?? '';
    final params = <String, dynamic>{
      'session_id': _session.id,
      'approval_id': approvalId,
      'decision': decision.wire,
      if (rulePattern != null && rulePattern.trim().isNotEmpty) 'rule_pattern': rulePattern.trim(),
      if (cleanFeedback.isNotEmpty) 'steer_text': cleanFeedback,
      if (cleanFeedback.isNotEmpty) 'feedback': cleanFeedback,
    };
    await _sendOrEnqueue(kind: 'approval.respond', clientMsgId: clientMsgId, params: params);
  }

  /// Triggers the three-level Kill Switch (`soft`, `hard`, or `panic`).
  Future<void> killSwitch({WorkKillSwitchLevel level = WorkKillSwitchLevel.soft}) async {
    final transport = _transportProvider();
    if (transport == null) return;
    await transport.sendRpc('control.kill_switch', {'session_id': _session.id, 'level': level.wire});
  }

  /// Sends input bytes/text to an attached remote PTY terminal.
  Future<void> sendTerminalInput(String ptyId, String data) async {
    final transport = _transportProvider();
    if (transport == null) return;
    await transport.sendRpc('terminal.input', {'session_id': _session.id, 'pty_id': ptyId, 'data': data});
  }

  /// Resizes an attached remote PTY terminal window.
  Future<void> resizeTerminal(String ptyId, int cols, int rows) async {
    final transport = _transportProvider();
    if (transport == null) return;
    await transport.sendRpc('terminal.resize', {
      'session_id': _session.id,
      'pty_id': ptyId,
      'cols': cols,
      'rows': rows,
    });
  }

  /// Updates the session's default approval policy and persists it.
  Future<void> updateApprovalPolicy(WorkApprovalPolicy policy) async {
    _session = _session.copyWith(approvalPolicy: policy, updatedAt: DateTime.now());
    await _db.saveWorkSession(_session);
    _onSessionChanged?.call(_session);
    notifyListeners();
  }

  /// Updates the session's model reference and persists it.
  Future<void> updateModelRef(String modelRef) async {
    _session = _session.copyWith(modelRef: modelRef, updatedAt: DateTime.now());
    await _db.saveWorkSession(_session);
    _onSessionChanged?.call(_session);
    notifyListeners();
  }

  /// Renames this session locally and persists it.
  Future<void> rename(String title) async {
    _session = _session.copyWith(title: title.trim(), updatedAt: DateTime.now());
    await _db.saveWorkSession(_session);
    _onSessionChanged?.call(_session);
    notifyListeners();
  }

  /// Replays all queued offline commands in strict FIFO order once online.
  Future<int> flushOutbox() async {
    if (_disposed || _flushingOutbox) return 0;
    final transport = _transportProvider();
    if (transport == null || !transport.isConnected) return 0;

    _flushingOutbox = true;
    var flushed = 0;
    try {
      final items = await _db.listWorkOutbox(sessionId: _session.id);
      for (final item in items) {
        if (_disposed) break;
        if (!transport.isConnected) break;
        await _db.updateWorkOutboxStatus(item.id, status: 'sending');
        try {
          await transport.sendRpc(item.kind, item.payload, clientMsgId: item.clientMsgId);
          await _db.deleteWorkOutboxItem(item.id);
          flushed++;
        } catch (e) {
          await _db.incrementWorkOutboxRetry(item.id, lastError: e.toString(), status: 'pending');
          _lastError = e.toString();
          break;
        }
      }
      _pendingOutbox = await _db.listWorkOutbox(sessionId: _session.id);
      if (!_disposed) {
        _recomputeState();
        notifyListeners();
      }
    } finally {
      _flushingOutbox = false;
    }
    return flushed;
  }

  /// Removes a queued offline command before it is sent.
  Future<void> cancelQueuedCommand(String clientMsgId) async {
    await _db.deleteWorkOutboxByClientMsgId(clientMsgId);
    _pendingOutbox = _pendingOutbox.where((item) => item.clientMsgId != clientMsgId).toList();
    if (!_disposed) {
      _recomputeState();
      notifyListeners();
    }
  }

  Future<void> _sendOrEnqueue({
    required String kind,
    required String clientMsgId,
    required Map<String, dynamic> params,
  }) async {
    final transport = _transportProvider();
    if (transport != null && transport.isConnected) {
      try {
        await transport.sendRpc(kind, params, clientMsgId: clientMsgId);
        return;
      } catch (e) {
        _lastError = e.toString();
      }
    }

    final item = WorkOutboxItem(
      id: newId(),
      sessionId: _session.id,
      nodeId: _session.nodeId,
      clientMsgId: clientMsgId,
      kind: kind,
      payload: params,
      status: 'pending',
      createdAtMs: DateTime.now().millisecondsSinceEpoch,
    );
    await _db.enqueueWorkOutbox(item);
    _pendingOutbox = await _db.listWorkOutbox(sessionId: _session.id);
    if (!_disposed) {
      _recomputeState();
      notifyListeners();
    }
  }

  void _recomputeState() {
    _state = WorkEventReducer.reduce(_events, pendingOutbox: _pendingOutbox);
  }

  void _syncBackgroundTask() {
    final shouldBeActive = _state.sessionState.isActive;
    if (shouldBeActive && !_backgroundActive) {
      _backgroundActive = true;
      unawaited(BackgroundGeneration.start('work:${_session.id}'));
    } else if (!shouldBeActive && _backgroundActive) {
      _backgroundActive = false;
      unawaited(BackgroundGeneration.stop('work:${_session.id}'));
    }
  }

  @override
  void dispose() {
    _disposed = true;
    if (_backgroundActive) {
      _backgroundActive = false;
      unawaited(BackgroundGeneration.stop('work:${_session.id}'));
    }
    super.dispose();
  }
}
