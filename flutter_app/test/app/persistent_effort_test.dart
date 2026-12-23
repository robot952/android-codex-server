import 'dart:async';

import 'package:codex_remote/src/agent/remote_agent_client.dart';
import 'package:codex_remote/src/domain/models.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/message_queue_harness.dart';

class _EffortAgent extends QueueAgent
    implements RemoteAgentNativeModelClient, RemoteAgentThreadCreateClient {
  _EffortAgent() : super(AgentKind.codex);

  final efforts = <String?>[];
  final modelsSent = <String?>[];
  final createdWith = <String?>[];
  Completer<void>? modelsReady;
  int? serverStartedAt;

  @override
  bool isNativeModel(String modelId) =>
      const {'capable', 'legacy'}.contains(modelId);

  @override
  Future<AgentSession> startThread({
    String? cwd,
    String? model,
    ApprovalMode approvalMode = ApprovalMode.requestApproval,
    SandboxChoice? sandbox,
  }) async {
    createdWith.add(model);
    return AgentSession(thread: threads['other-thread']!, timeline: const []);
  }

  @override
  AgentCapabilities get capabilities =>
      const AgentCapabilities(reasoningEffort: true, steerTurn: true);

  @override
  Future<List<AgentModel>> listModels() async {
    await modelsReady?.future;
    return const [
      AgentModel(
        id: 'capable',
        defaultEffort: 'high',
        efforts: ['high', 'ultra', 'persistent'],
      ),
      AgentModel(id: 'legacy', defaultEffort: 'medium', efforts: ['medium']),
    ];
  }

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
    modelsSent.add(model);
    return super.startTurn(threadId: threadId, text: text);
  }
}

void main() {
  test('both legacy formats restore one effort and omit the old flag', () {
    for (final json in [
      {'model': 'capable', 'effort': 'high', 'persistent': true},
      {'model': 'capable', 'effort': 'persistent'},
    ]) {
      final saved = ThreadModelPreference.fromJson(json);
      expect(saved.effort, 'persistent');
      expect(saved.toJson(), {'model': 'capable', 'effort': 'persistent'});
    }
  });

  test(
    'a thread opt-out overrides a persistent default only in that thread',
    () async {
      final agent = _EffortAgent();
      final h = QueueHarness(
        clientFactory: (_) => agent,
        initialSettings: (stored) {
          final profile = stored.profiles.single;
          return stored.copyWith(
            profiles: [
              profile.withModelSettings(
                AgentKind.codex,
                const AgentModelSettings(
                  preferredModel: 'capable',
                  preferredEffort: 'persistent',
                ),
              ),
            ],
            threadModelPreferences: {
              threadPreferenceKey(
                profile.id,
                AgentKind.codex,
                'queue-thread',
              ): ThreadModelPreference.fromJson({
                'model': 'capable',
                'effort': 'ultra',
                'persistent': false,
              }),
            },
          );
        },
      );
      addTearDown(h.close);
      await h.open(running: false);
      await queueWait(() => h.controller.state.models.length == 2);
      expect(h.controller.state.selectedEffort, 'ultra');
      h.controller.setModelHidden('legacy', true);
      expect(h.controller.state.selectedEffort, 'ultra');
      await h.send('explicit');
      expect(agent.efforts, ['ultra']);
      h.controller.openThread(agent.threads['other-thread']!);
      await queueWait(
        () =>
            h.controller.state.activeThread?.id == 'other-thread' &&
            !h.controller.state.loading,
      );
      expect(h.controller.state.selectedEffort, 'persistent');
      await h.send('default');
      expect(agent.efforts, ['ultra', 'persistent']);
    },
  );

  test(
    'a late Codex catalog drops stale automatic selections but preserves manual ones',
    () async {
      for (final manual in [false, true]) {
        final agent = _EffortAgent()..modelsReady = Completer<void>();
        const extra = 'proxy/external';
        final h = QueueHarness(
          clientFactory: (_) => agent,
          initialSettings: (stored) {
            final profile = stored.profiles.single;
            return stored.copyWith(
              profiles: [
                profile.withModelSettings(
                  AgentKind.codex,
                  AgentModelSettings(
                    preferredModel: 'legacy',
                    customModels: [
                      if (manual) const CustomModelDefinition(modelId: extra),
                    ],
                  ),
                ),
              ],
              threadModelPreferences: {
                threadPreferenceKey(
                  profile.id,
                  AgentKind.codex,
                  'queue-thread',
                ): const ThreadModelPreference(
                  model: extra,
                  effort: 'low',
                ),
              },
            );
          },
        );
        addTearDown(h.close);
        await h.open(running: false);
        expect(h.controller.state.selectedModel, manual ? extra : 'legacy');
        await h.send('before catalog');
        expect(agent.modelsSent, [manual ? extra : 'legacy']);
        agent.complete('turn-1');
        await queueWait(() => !h.controller.state.running);
        agent.modelsReady!.complete();
        await queueWait(() => h.controller.state.models.length >= 2);
        expect(h.controller.state.selectedModel, manual ? extra : 'legacy');
        expect(h.controller.state.selectedEffort, manual ? 'low' : 'medium');
        expect(h.controller.state.models.any((m) => m.isCustom), manual);
        expect(h.store.value.threadModelPreferences.values.single.model, extra);
        await h.send('after catalog');
        expect(agent.modelsSent.last, manual ? extra : 'legacy');
        expect(agent.efforts.last, manual ? 'low' : 'medium');
      }
    },
  );

  test(
    'new Codex threads cannot use a stale automatic provider default',
    () async {
      for (final manual in [false, true]) {
        final agent = _EffortAgent();
        const extra = 'provider/extra';
        final h = QueueHarness(
          clientFactory: (_) => agent,
          initialSettings: (stored) => stored.copyWith(
            profiles: [
              stored.profiles.single.withModelSettings(
                AgentKind.codex,
                AgentModelSettings(
                  preferredModel: extra,
                  customModels: [
                    if (manual) const CustomModelDefinition(modelId: extra),
                  ],
                ),
              ),
            ],
          ),
        );
        addTearDown(h.close);
        await h.open(running: false);
        await queueWait(() => h.controller.state.models.isNotEmpty);
        await h.controller.createThread();
        expect(agent.createdWith, [manual ? extra : 'capable']);
      }
    },
  );

  test(
    'a deleted manual model pauses its queued message before dispatch',
    () async {
      final agent = _EffortAgent();
      final h = QueueHarness(clientFactory: (_) => agent);
      addTearDown(h.close);
      await h.open();
      await queueWait(() => h.controller.state.models.length == 2);
      const extra = 'user-added';
      h.controller.saveCustomModel(
        null,
        const CustomModelDefinition(modelId: extra),
      );
      h.controller.selectThreadModel(extra);
      await h.send('keep me');
      h.controller.deleteCustomModel(extra);
      agent.complete('turn-0');
      await queueWait(
        () =>
            h.controller.state.queuedMessages.firstOrNull?.error != null ||
            agent.modelsSent.isNotEmpty,
      );
      expect(agent.modelsSent, isEmpty);
      final retained = h.controller.state.queuedMessages.single;
      expect(retained.text, 'keep me');
      expect(retained.error, contains('模型已删除'));
    },
  );

  test(
    'a migrated preference waits for the catalog, then Ultra replaces it',
    () async {
      final agent = _EffortAgent()..modelsReady = Completer<void>();
      final h = QueueHarness(
        clientFactory: (_) => agent,
        initialSettings: (stored) => stored.copyWith(
          threadModelPreferences: {
            threadPreferenceKey(
              stored.profiles.single.id,
              AgentKind.codex,
              'queue-thread',
            ): ThreadModelPreference.fromJson({
              'model': 'capable',
              'effort': 'high',
              'persistent': true,
            }),
          },
        ),
      );
      addTearDown(h.close);
      await h.open(running: false);
      expect(h.controller.state.selectedModel, 'capable');
      expect(h.controller.state.selectedEffort, isNull);
      await h.send('no metadata');
      expect(agent.efforts, [null]);
      agent.modelsReady!.complete();
      await queueWait(() => h.controller.state.models.length == 2);
      expect(h.controller.state.selectedEffort, 'persistent');
      agent.complete('turn-1');
      await queueWait(() => !h.controller.state.running);
      await h.send('restored');
      expect(agent.efforts, [null, 'persistent']);
      h.controller.selectThreadEffort('ultra');
      expect(h.controller.state.selectedEffort, 'ultra');
      expect(h.controller.state.turnTiming?.effort, 'persistent');
      await h.send('ultra');
      agent.complete('turn-2');
      await queueWait(
        () =>
            h.controller.state.turnTiming?.turnId == 'turn-3' &&
            !h.controller.state.messageSending,
      );
      expect(agent.efforts, [null, 'persistent', 'ultra']);
      expect(h.controller.state.turnTiming?.effort, 'ultra');
      await queueWait(
        () =>
            h.store.value.threadModelPreferences.values.single.effort ==
            'ultra',
      );
      h.controller.selectThreadEffort('persistent');
      expect(h.controller.state.selectedEffort, 'persistent');
      await queueWait(
        () =>
            h.store.value.threadModelPreferences.values.single.effort ==
            'persistent',
      );
      expect(h.store.value.threadModelPreferences.values.single.toJson(), {
        'model': 'capable',
        'effort': 'persistent',
      });
    },
  );

  test(
    'persistent follows the accepted turn across selection and resume',
    () async {
      final agent = _EffortAgent();
      final h = QueueHarness(clientFactory: (_) => agent);
      addTearDown(h.close);
      await h.open(running: false);
      await queueWait(() => h.controller.state.models.length == 2);
      final controller = h.controller;
      controller.selectThreadModel('capable', effort: 'high');
      controller.selectThreadEffort('persistent');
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
      expect(controller.state.selectedEffort, 'high');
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
      h.controller.setModelHidden('legacy', true);
      expect(h.controller.state.models, isEmpty);
      expect(h.controller.state.selectedEffort, isNull);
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
