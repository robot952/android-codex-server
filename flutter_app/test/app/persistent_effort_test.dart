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
      efforts: ['high', 'medium', 'persistent'],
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
  test('a saved thread opt-out overrides a persistent model default', () async {
    final agent = _EffortAgent();
    final h = QueueHarness(clientFactory: (_) => agent);
    addTearDown(h.close);
    final key = threadPreferenceKey(
      h.profile.id,
      AgentKind.codex,
      'queue-thread',
    );
    h.store.value = h.store.value.copyWith(
      profiles: [
        h.profile.withModelSettings(
          AgentKind.codex,
          const AgentModelSettings(
            preferredModel: 'capable',
            preferredEffort: 'persistent',
          ),
        ),
      ],
      threadModelPreferences: {
        key: const ThreadModelPreference(
          model: 'capable',
          effort: 'high',
          persistent: false,
        ),
      },
    );
    await h.open(running: false);
    await queueWait(() => h.controller.state.models.length == 2);
    expect(h.controller.state.selectedModel, 'capable');
    expect(h.controller.state.selectedEffort, 'high');
    expect(h.controller.state.persistentMode, isFalse);

    h.controller.setModelHidden('legacy', true);
    expect(h.controller.state.persistentMode, isFalse);
  });

  test('persistent is independent from the selected standard effort', () async {
    final agent = _EffortAgent();
    final h = QueueHarness(clientFactory: (_) => agent);
    addTearDown(h.close);
    await h.open(running: false);
    await queueWait(() => h.controller.state.models.length == 2);
    final controller = h.controller;
    controller.selectThreadModel('capable', effort: 'high');
    controller.selectThreadPersistentMode(true);
    expect(controller.state.selectedEffort, 'high');
    expect(controller.state.persistentMode, isTrue);
    await h.send('first');
    expect(agent.efforts, ['persistent']);
    expect(controller.state.turnTiming?.effort, 'persistent');
    controller.selectThreadEffort('medium');
    expect(controller.state.selectedEffort, 'medium');
    expect(controller.state.persistentMode, isTrue);
    expect(controller.state.turnTiming?.effort, 'persistent');
    agent.complete('turn-1');
    await queueWait(() => !controller.state.running);
    await queueWait(
      () => h.store.value.threadModelPreferences.values.any(
        (p) => p.model == 'capable' && p.effort == 'medium' && p.persistent,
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
    expect(controller.state.persistentMode, isFalse);
    controller.selectThreadModel('legacy', effort: 'medium');
    controller.selectThreadPersistentMode(true);
    expect(controller.state.persistentMode, isFalse);

    await open('queue-thread');
    expect(controller.state.selectedModel, 'capable');
    expect(controller.state.persistentMode, isTrue);
    expect(controller.state.selectedEffort, 'medium');
    controller.selectThreadPersistentMode(false);
    expect(controller.state.selectedEffort, 'medium');
    expect(controller.state.persistentMode, isFalse);
    await h.send('second');
    await queueWait(() => agent.efforts.length == 2);
    expect(agent.efforts, ['persistent', 'medium']);
    expect(controller.state.turnTiming?.effort, 'medium');
  });

  test(
    'queued persistent rechecks the current catalog before dispatch',
    () async {
      final agent = _EffortAgent();
      final h = QueueHarness(clientFactory: (_) => agent);
      addTearDown(h.close);
      await h.open();
      await queueWait(() => h.controller.state.models.length == 2);
      h.controller.selectThreadModel('capable', effort: 'high');
      h.controller.selectThreadPersistentMode(true);
      await h.send('queued');
      expect(agent.efforts, isEmpty);
      h.controller.setModelHidden('capable', true);
      expect(h.controller.state.selectedEffort, 'medium');
      agent.complete('turn-0');
      await queueWait(() => agent.efforts.isNotEmpty);
      expect(agent.efforts, ['high']);
    },
  );

  test('queued choice is independent of the next composer selection', () async {
    final agent = _EffortAgent();
    final h = QueueHarness(clientFactory: (_) => agent);
    addTearDown(h.close);
    await h.open();
    await queueWait(() => h.controller.state.models.length == 2);
    h.controller.selectThreadModel('capable', effort: 'high');
    h.controller.selectThreadPersistentMode(true);
    await h.send('queued');
    h.controller.selectThreadEffort('medium');
    agent.complete('turn-0');
    await queueWait(
      () => h.controller.state.turnTiming?.effort == 'persistent',
    );
    expect(agent.efforts, ['persistent']);
    expect(h.controller.state.selectedEffort, 'medium');
    expect(h.controller.state.persistentMode, isTrue);
  });
}
