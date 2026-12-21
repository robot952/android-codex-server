import 'package:codex_remote/src/agent/remote_agent_client.dart';
import 'package:codex_remote/src/domain/models.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/message_queue_harness.dart';

class _EffortAgent extends QueueAgent {
  _EffortAgent() : super(AgentKind.codex);

  final efforts = <String?>[];
  int? serverStartedAt;

  @override
  AgentCapabilities get capabilities =>
      const AgentCapabilities(reasoningEffort: true, steerTurn: true);

  @override
  Future<List<AgentModel>> listModels() async => const [
    AgentModel(
      id: 'capable',
      defaultEffort: 'high',
      efforts: ['high', 'persistent'],
    ),
    AgentModel(id: 'legacy', defaultEffort: 'medium', efforts: ['medium']),
  ];

  @override
  Future<AgentSession> resumeThread(
    String threadId, {
    ApprovalMode approvalMode = ApprovalMode.requestApproval,
  }) async => AgentSession(
    thread: threads[threadId]!,
    timeline: const [],
    activeTurnStartedAtMillis: serverStartedAt,
  );

  @override
  Future<String> startTurn({
    required String threadId,
    required String text,
    List<PendingAttachment> attachments = const [],
    String? model,
    String? effort,
    String? subagentModel,
    ApprovalMode approvalMode = ApprovalMode.requestApproval,
    SandboxChoice? sandbox,
    String? cwd,
  }) {
    efforts.add(effort);
    return super.startTurn(threadId: threadId, text: text);
  }
}

void main() {
  test(
    'persistent follows the accepted turn across selection and resume',
    () async {
      final agent = _EffortAgent();
      final h = QueueHarness(clientFactory: (_) => agent);
      addTearDown(h.close);
      await h.open(running: false);
      await queueWait(() => h.controller.state.models.length == 2);
      final controller = h.controller;
      controller.selectThreadModel('capable', effort: 'persistent');
      expect(controller.state.selectedEffort, 'persistent');
      await h.send('first');
      expect(agent.efforts, ['persistent']);
      expect(controller.state.turnTiming?.effort, 'persistent');
      controller.selectThreadModel('legacy');
      controller.selectThreadEffort('persistent');
      expect(controller.state.selectedEffort, 'medium');
      expect(controller.state.turnTiming?.effort, 'persistent');
      await queueWait(
        () => h.store.value.completedTurnTimings.values.any(
          (t) => t.effort == 'persistent',
        ),
      );

      Future<void> open(String id) async {
        controller.openThread(agent.threads[id]!);
        await queueWait(
          () =>
              controller.state.activeThread?.id == id &&
              !controller.state.loading,
        );
      }

      await open('other-thread');
      expect(controller.state.turnTiming?.effort, isNot('persistent'));
      agent.serverStartedAt = DateTime.now().millisecondsSinceEpoch - 10000;
      await open('queue-thread');
      expect(
        controller.state.turnTiming?.startedAtMillis,
        agent.serverStartedAt,
      );
      expect(controller.state.turnTiming?.effort, 'persistent');
      expect(controller.state.selectedEffort, 'medium');
      await h.send('next');
      agent.complete('turn-1');
      await queueWait(
        () =>
            controller.state.turnTiming?.turnId == 'turn-2' &&
            !controller.state.messageSending,
      );
      expect(agent.efforts, ['persistent', 'medium']);
      expect(controller.state.turnTiming?.effort, 'medium');
    },
  );

  test(
    'queued persistent rechecks the current catalog before dispatch',
    () async {
      final agent = _EffortAgent();
      final h = QueueHarness(clientFactory: (_) => agent);
      addTearDown(h.close);
      await h.open();
      await queueWait(() => h.controller.state.models.length == 2);
      h.controller.selectThreadModel('capable', effort: 'persistent');
      await h.send('queued');
      expect(agent.efforts, isEmpty);
      h.controller.setModelHidden('capable', true);
      expect(h.controller.state.selectedEffort, 'medium');
      agent.complete('turn-0');
      await queueWait(() => agent.efforts.isNotEmpty);
      expect(agent.efforts, [null]);
    },
  );

  test('queued choice is independent of the next composer selection', () async {
    final agent = _EffortAgent();
    final h = QueueHarness(clientFactory: (_) => agent);
    addTearDown(h.close);
    await h.open();
    await queueWait(() => h.controller.state.models.length == 2);
    h.controller.selectThreadModel('capable', effort: 'persistent');
    await h.send('queued');
    h.controller.selectThreadEffort('high');
    agent.complete('turn-0');
    await queueWait(
      () => h.controller.state.turnTiming?.effort == 'persistent',
    );
    expect(agent.efforts, ['persistent']);
    expect(h.controller.state.selectedEffort, 'high');
  });
}
