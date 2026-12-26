import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:mewhub/work/work_event_reducer.dart';
import 'package:mewhub/work/work_models.dart';

void main() {
  group('WorkEventReducer', () {
    test('merges consecutive L0 read-only exploration tools into ExplorationGroupEntry and separates non-L0 tools', () {
      final events = <WorkEvent>[
        const WorkEvent(
          eventId: 'e1',
          sessionId: 's1',
          turnId: 't1',
          seq: 1,
          tsMs: 1000,
          type: 'turn.started',
          payload: {'prompt': 'Inspect repo and run tests', 'client_msg_id': 'cmsg-1'},
        ),
        const WorkEvent(
          eventId: 'e2',
          sessionId: 's1',
          turnId: 't1',
          seq: 2,
          tsMs: 1100,
          type: 'tool.started',
          payload: {'call_id': 'c1', 'kind': 'file_read', 'title': 'Read pubspec.yaml', 'risk_level': 'L0'},
        ),
        const WorkEvent(
          eventId: 'e3',
          sessionId: 's1',
          turnId: 't1',
          seq: 3,
          tsMs: 1200,
          type: 'tool.completed',
          payload: {'call_id': 'c1', 'status': 'completed', 'duration_ms': 40},
        ),
        const WorkEvent(
          eventId: 'e4',
          sessionId: 's1',
          turnId: 't1',
          seq: 4,
          tsMs: 1300,
          type: 'tool.started',
          payload: {'call_id': 'c2', 'kind': 'search', 'title': 'rg WorkNode', 'risk_level': 'L0'},
        ),
        const WorkEvent(
          eventId: 'e5',
          sessionId: 's1',
          turnId: 't1',
          seq: 5,
          tsMs: 1400,
          type: 'tool.completed',
          payload: {'call_id': 'c2', 'status': 'completed', 'duration_ms': 60},
        ),
        // Non-L0 shell command breaks the exploration group.
        const WorkEvent(
          eventId: 'e6',
          sessionId: 's1',
          turnId: 't1',
          seq: 6,
          tsMs: 1500,
          type: 'tool.started',
          payload: {'call_id': 'c3', 'kind': 'shell', 'title': 'flutter test', 'risk_level': 'L1'},
        ),
        const WorkEvent(
          eventId: 'e7',
          sessionId: 's1',
          turnId: 't1',
          seq: 7,
          tsMs: 1600,
          type: 'tool.output_delta',
          payload: {'call_id': 'c3', 'stream': 'stdout', 'chunk': 'All tests passed!\n'},
        ),
        const WorkEvent(
          eventId: 'e8',
          sessionId: 's1',
          turnId: 't1',
          seq: 8,
          tsMs: 1700,
          type: 'tool.completed',
          payload: {'call_id': 'c3', 'status': 'completed', 'exit_code': 0},
        ),
        // Another L0 read starts a second exploration group.
        const WorkEvent(
          eventId: 'e9',
          sessionId: 's1',
          turnId: 't1',
          seq: 9,
          tsMs: 1800,
          type: 'tool.started',
          payload: {'call_id': 'c4', 'kind': 'file_read', 'title': 'Read README.md', 'risk_level': 'L0'},
        ),
      ];

      // Shuffle order to verify deterministic reduction.
      final reversed = events.reversed.toList();
      final state = WorkEventReducer.reduce(reversed);

      expect(state.entries.length, 4);
      expect(state.entries[0], isA<UserPromptEntry>());
      expect(state.entries[1], isA<ExplorationGroupEntry>());
      expect(state.entries[2], isA<ToolCallEntry>());
      expect(state.entries[3], isA<ExplorationGroupEntry>());

      final firstGroup = (state.entries[1] as ExplorationGroupEntry).group;
      expect(firstGroup.calls.length, 2);
      expect(firstGroup.fileReadCount, 1);
      expect(firstGroup.searchCount, 1);
      expect(firstGroup.isRunning, isFalse);

      final shellCall = (state.entries[2] as ToolCallEntry).call;
      expect(shellCall.output, 'All tests passed!\n');
      expect(shellCall.exitCode, 0);

      final secondGroup = (state.entries[3] as ExplorationGroupEntry).group;
      expect(secondGroup.calls.length, 1);
      expect(secondGroup.isRunning, isTrue);
    });

    test('reduces plan, reasoning, message, approvals, diffs, preview ports, usage, terminal, and outbox', () {
      final events = <WorkEvent>[
        const WorkEvent(
          eventId: 'e1',
          sessionId: 's1',
          turnId: 't1',
          itemId: 'r1',
          seq: 1,
          tsMs: 1000,
          type: 'reasoning.delta',
          payload: {'delta': 'Step 1 '},
        ),
        const WorkEvent(
          eventId: 'e2',
          sessionId: 's1',
          turnId: 't1',
          itemId: 'r1',
          seq: 2,
          tsMs: 1100,
          type: 'reasoning.completed',
          payload: {'text': 'Authoritative reasoning', 'duration_ms': 100},
        ),
        const WorkEvent(
          eventId: 'e3',
          sessionId: 's1',
          turnId: 't1',
          seq: 3,
          tsMs: 1200,
          type: 'plan.updated',
          payload: {
            'steps': [
              {'id': 'p1', 'title': 'Edit file', 'status': 'completed'},
              {'id': 'p2', 'title': 'Run tests', 'status': 'in_progress'},
            ],
          },
        ),
        const WorkEvent(
          eventId: 'e4',
          sessionId: 's1',
          turnId: 't1',
          seq: 4,
          tsMs: 1300,
          type: 'approval.requested',
          payload: {
            'approval_id': 'apr-1',
            'kind': 'command',
            'risk_level': 'L3',
            'command': 'rm -rf /tmp/foo',
            'allowed_decisions': ['allow_once', 'allow_rule', 'deny'],
          },
        ),
        const WorkEvent(
          eventId: 'e5',
          sessionId: 's1',
          turnId: 't1',
          seq: 5,
          tsMs: 1400,
          type: 'file.diff_updated',
          payload: {
            'files': [
              {'path': 'lib/main.dart', 'status': 'M', 'additions': 12, 'deletions': 3},
            ],
            'blast_radius': {'touches_sensitive_paths': true, 'public_symbols_changed': 2, 'test_status': 'passing'},
          },
        ),
        const WorkEvent(
          eventId: 'e6',
          sessionId: 's1',
          turnId: 't1',
          seq: 6,
          tsMs: 1500,
          type: 'preview.port_detected',
          payload: {'preview_id': 'pv-1', 'port': 3000, 'framework_hint': 'vite', 'preview_url': '/p/tok123/'},
        ),
        WorkEvent(
          eventId: 'e7',
          sessionId: 's1',
          turnId: 't1',
          seq: 7,
          tsMs: 1600,
          type: 'terminal.chunk',
          payload: {'data_b64': base64Encode(utf8.encode('listening on :3000\n'))},
        ),
        const WorkEvent(
          eventId: 'e8',
          sessionId: 's1',
          turnId: 't1',
          seq: 8,
          tsMs: 1700,
          type: 'usage.metrics',
          payload: {'input_tokens': 500, 'output_tokens': 250, 'cached_tokens': 100, 'estimated_usd': 0.042},
        ),
        const WorkEvent(
          eventId: 'e9',
          sessionId: 's1',
          turnId: 't1',
          itemId: 'm1',
          seq: 9,
          tsMs: 1800,
          type: 'message.delta',
          payload: {'delta': 'Done!'},
        ),
      ];

      final outbox = [
        const WorkOutboxItem(
          id: 'ob-1',
          sessionId: 's1',
          nodeId: 'n1',
          clientMsgId: 'offline-msg-1',
          kind: 'turn.start',
          payload: {'prompt': 'Follow up queued offline'},
          createdAtMs: 1900,
        ),
      ];

      final state = WorkEventReducer.reduce(events, pendingOutbox: outbox);

      expect(state.sessionState, WorkSessionState.waitingApproval);
      expect(state.planSteps.length, 2);
      expect(state.planSteps[1].status, WorkPlanStepStatus.inProgress);
      expect(state.pendingApprovals.length, 1);
      expect(state.pendingApprovals.single.requiresSlideToApprove, isTrue);
      // L3 invariant: allowRule is stripped even if server sent it.
      expect(state.pendingApprovals.single.allowedDecisions, isNot(contains(WorkApprovalDecision.allowRule)));
      expect(state.diffs.single.path, 'lib/main.dart');
      expect(state.openPreviewPorts.single.port, 3000);
      expect(state.totalInputTokens, 500);
      expect(state.totalOutputTokens, 250);
      expect(state.estimatedUsd, closeTo(0.042, 0.0001));
      expect(state.terminalOutput, 'listening on :3000\n');

      final reasoning = state.entries.whereType<ReasoningEntry>().single;
      expect(reasoning.text, 'Authoritative reasoning');
      expect(reasoning.completed, isTrue);

      final queued = state.entries.whereType<UserPromptEntry>().single;
      expect(queued.queuedOffline, isTrue);
      expect(queued.text, 'Follow up queued offline');

      // Resolving approval transitions state back to running.
      final afterResolve = WorkEventReducer.reduce([
        ...events,
        const WorkEvent(
          eventId: 'e10',
          sessionId: 's1',
          turnId: 't1',
          seq: 10,
          tsMs: 2000,
          type: 'approval.resolved',
          payload: {'approval_id': 'apr-1', 'decision': 'allow_once'},
        ),
      ]);
      expect(afterResolve.pendingApprovals, isEmpty);
      expect(afterResolve.sessionState, WorkSessionState.running);
    });

    test('session.snapshot_reset discards stale events prior to reset', () {
      final state = WorkEventReducer.reduce([
        const WorkEvent(
          eventId: 'old-1',
          sessionId: 's1',
          seq: 1,
          tsMs: 100,
          type: 'message.completed',
          payload: {'text': 'Old history before compaction'},
        ),
        const WorkEvent(
          eventId: 'reset-1',
          sessionId: 's1',
          seq: 50,
          tsMs: 500,
          type: 'session.snapshot_reset',
          payload: {
            'state': 'idle',
            'total_input_tokens': 999,
            'plan_steps': [
              {'id': 's1', 'title': 'Reset step', 'status': 'completed'},
            ],
          },
        ),
        const WorkEvent(
          eventId: 'new-1',
          sessionId: 's1',
          seq: 51,
          tsMs: 600,
          type: 'message.completed',
          payload: {'text': 'Fresh message after reset'},
        ),
      ]);

      expect(state.entries.whereType<AssistantMessageEntry>().length, 1);
      expect(state.entries.whereType<AssistantMessageEntry>().single.text, 'Fresh message after reset');
      expect(state.totalInputTokens, 999);
      expect(state.planSteps.single.title, 'Reset step');
    });
  });
}
