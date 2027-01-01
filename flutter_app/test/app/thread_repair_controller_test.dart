import 'dart:async';

import 'package:codex_remote/src/agent/codex_protocol.dart';
import 'package:codex_remote/src/agent/codex_turn_notice.dart';
import 'package:codex_remote/src/agent/remote_agent_client.dart';
import 'package:codex_remote/src/domain/models.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/message_queue_harness.dart';

const _question = TimelineEntry(
  id: 'question',
  kind: TimelineKind.userMessage,
  turnId: 'one',
  turnStatus: 'completed',
  text: '保留的背景',
);
const _answer = TimelineEntry(
  id: 'answer',
  kind: TimelineKind.agentMessage,
  turnId: 'one',
  turnStatus: 'completed',
  text: '<think>hidden</think>原回复',
);
const _pending = TimelineEntry(
  id: 'pending',
  kind: TimelineKind.userMessage,
  turnId: 'two',
  turnStatus: 'failed',
  text: '请继续',
);

class _RepairAgent extends QueueAgent
    implements
        RemoteAgentThreadRepairClient,
        RemoteAgentThreadInspectionClient,
        RemoteAgentHistoryDetailsClient,
        RemoteAgentThreadMutationClient {
  _RepairAgent(super.kind);
  List<TimelineEntry> rows = [
    _question,
    _answer,
    _pending,
    codexTurnNotice('two', 'HTTP 502', retry: false),
  ];
  List<TimelineEntry>? older;
  List<({bool assistant, String text})>? injected;
  final renamed = <String>[];
  int creates = 0;
  int reads = 0;
  int details = 0;
  String? directory;
  String? from;
  String? selected;
  bool failCreate = false;
  bool failRename = false;
  Completer<void>? gate;
  String? suppliedId;
  @override
  Future<AgentSession> resumeThread(
    String threadId, {
    ApprovalMode approvalMode = ApprovalMode.requestApproval,
  }) async => AgentSession(thread: threads[threadId]!, timeline: rows);
  @override
  Future<AgentSession> readThread(String threadId) async {
    reads++;
    await gate?.future;
    return AgentSession(
      thread: threads[threadId]!,
      timeline: rows,
      itemsView: 'items',
      nextTurnsCursor: older == null ? null : 'older',
    );
  }

  @override
  Future<AgentTurnsPage> loadOlderTurns({
    required String threadId,
    required String cursor,
    int? subAgentCreatedAt,
  }) async => AgentTurnsPage(timeline: older!);
  @override
  Future<AgentHistoryDetails> readHistoryItem({
    required String threadId,
    required String turnId,
    required String itemId,
  }) async {
    details++;
    return const AgentHistoryDetails([_answer]);
  }

  @override
  Future<AgentSession> createRepairedThread({
    required String sourceThreadId,
    required String cwd,
    required List<({bool assistant, String text})> messages,
    String? model,
    ApprovalMode approvalMode = ApprovalMode.requestApproval,
    SandboxChoice? sandbox,
  }) async {
    creates++;
    from = sourceThreadId;
    injected = messages;
    directory = cwd;
    selected = model;
    if (failCreate) throw StateError('fixture sensitive error');
    final target = AgentThread(id: suppliedId ?? 'fresh', cwd: cwd);
    threads.putIfAbsent(target.id, () => target);
    return AgentSession(thread: target, timeline: const []);
  }

  @override
  Future<void> setThreadName(String threadId, String name) async {
    renamed.add(threadId);
    if (failRename) throw StateError('failed');
  }
}

void main() {
  Future<QueueHarness> setup({
    void Function(_RepairAgent)? configure,
    bool running = false,
  }) async {
    final h = QueueHarness(
      clientFactory: (kind) {
        final client = _RepairAgent(kind);
        configure?.call(client);
        return client;
      },
    );
    addTearDown(h.close);
    await h.open(running: running);
    return h;
  }

  test(
    'fresh session imports visible prose, stages the failed input and preserves the source',
    () async {
      final h = await setup(
        configure: (agent) {
          agent.rows = [
            _answer.copyWith(text: 'preview', detailsItemId: 'answer'),
            _pending.copyWith(
              attachments: const [
                MessageAttachment(
                  name: 'a.png',
                  remotePath: '/old/image',
                  mimeType: 'image/png',
                ),
              ],
            ),
            codexTurnNotice('two', 'HTTP 502', retry: false),
          ];
          agent.older = [
            _question,
            const TimelineEntry(
              id: 'cmd',
              kind: TimelineKind.command,
              text: 'shell',
            ),
            const TimelineEntry(
              id: 'tool',
              kind: TimelineKind.tool,
              output: 'private',
            ),
            const TimelineEntry(
              id: 'summary',
              kind: TimelineKind.reasoning,
              text: 'hidden',
            ),
            _answer,
          ];
        },
      );
      final c = h.controller;
      final agent = h.agent as _RepairAgent;
      c.setComposerDraft('原会话草稿');
      expect(c.canRepairActiveThread, isTrue);
      await c.repairActiveThread();
      expect(c.state.error, isNull);
      expect(c.state.activeThread?.id, 'fresh');
      expect(c.state.activeThread?.title, 'Queue（修复）');
      expect(c.state.threads.map((t) => t.id), contains('queue-thread'));
      expect(c.state.composerDraft, '请继续');
      expect(c.state.attachments, isEmpty);
      expect(c.state.running, isFalse);
      expect(c.state.submitting, isFalse);
      expect(c.state.timeline.single.text, contains('2 条文字消息'));
      expect(c.state.timeline.single.text, contains('重新添加'));
      expect(agent.from, 'queue-thread');
      expect(agent.directory, '/fixture');
      expect(agent.renamed, ['fresh']);
      expect(agent.details, 1);
      expect(agent.injected, [
        (assistant: false, text: '保留的背景'),
        (assistant: true, text: '原回复'),
      ]);
      expect(agent.starts, isEmpty);
      expect(agent.steers, isEmpty);
      c.backToThreadList();
      c.openThread(agent.threads['queue-thread']!);
      await queueWait(
        () => c.state.activeThread?.id == 'queue-thread' && !c.state.loading,
      );
      expect(c.state.composerDraft, '原会话草稿');
      expect(c.state.timeline.last.text, 'HTTP 502');
    },
  );

  test(
    'first question failure creates only a draft, no implicit turn',
    () async {
      final h = await setup(configure: (agent) => agent.rows = [_pending]);
      h.controller.selectThreadModel('gpt-6.3-astra');
      await h.controller.repairActiveThread();
      expect((h.agent as _RepairAgent).injected, isEmpty);
      expect((h.agent as _RepairAgent).selected, 'gpt-6.3-astra');
      expect(h.controller.state.selectedModel, 'gpt-6.3-astra');
      expect(h.controller.state.composerDraft, _pending.text);
      expect(h.agent.starts, isEmpty);
      await h.controller.sendMessage();
      expect(h.agent.starts.single.threadId, 'fresh');
      expect(h.agent.starts.single.text, _pending.text);
      expect(h.agent.threads['queue-thread']!.status, 'idle');
    },
  );

  test(
    'a healthy conversation carries its last answer and never creates a new task',
    () async {
      final h = await setup(
        configure: (agent) {
          agent.rows = [_question, _answer];
          agent.failRename = true;
        },
      );
      await h.controller.repairActiveThread();
      final agent = h.agent as _RepairAgent;
      expect(h.controller.state.activeThread?.id, 'fresh');
      expect(h.controller.state.composerDraft, isEmpty);
      expect(h.controller.state.timeline.single.text, contains('未能自动命名'));
      expect(agent.injected!.last.text, '原回复');
      expect(agent.creates, 1);
      expect(agent.starts, isEmpty);
    },
  );

  test(
    'server activity discovered after confirmation cancels the import',
    () async {
      final h = await setup();
      final agent = h.agent as _RepairAgent;
      agent.threads['queue-thread'] = agent.threads['queue-thread']!.copyWith(
        status: 'active',
        activeTurnId: 'active-now',
      );
      await h.controller.repairActiveThread();
      expect(agent.creates, 0);
      expect(h.controller.state.error, contains('状态已变化'));
      expect(h.controller.state.activeThread?.id, 'queue-thread');
    },
  );

  test('a later restriction wins over a duplicate visible body', () async {
    final restricted = CodexPayloadParser.parseItem({
      'id': 'answer',
      'type': 'agentMessage',
      'text': 'secret',
      'moderation': {
        'moderated': true,
        'display': {'version': 1, 'mode': 'hide'},
      },
    }, turnId: 'one')!;
    expect(isCodexRestrictedAnswer(restricted), isTrue);
    final h = await setup(
      configure: (agent) {
        agent.rows = [_answer, _pending];
        agent.older = [_question, restricted];
      },
    );
    await h.controller.repairActiveThread();
    expect((h.agent as _RepairAgent).injected, [
      (assistant: false, text: _question.text),
    ]);
  });

  test('limits history from the old end without cutting messages', () async {
    final h = await setup(
      configure: (agent) {
        agent.rows = [_question.copyWith(text: 'x' * 60000), _answer, _pending];
      },
    );
    await h.controller.repairActiveThread();
    expect((h.agent as _RepairAgent).injected, [
      (assistant: true, text: '原回复'),
    ]);
    expect(h.controller.state.timeline.single.text, contains('最近'));
  });

  test(
    'busy thread, duplicate taps and leaving the source prevent stray creation',
    () async {
      final busy = await setup(running: true);
      expect(busy.controller.canRepairActiveThread, isFalse);
      await busy.controller.repairActiveThread();
      expect((busy.agent as _RepairAgent).reads, 0);
      final h = await setup();
      final agent = h.agent as _RepairAgent;
      agent.gate = Completer<void>();
      final pending = h.controller.repairActiveThread();
      await h.controller.repairActiveThread();
      expect(agent.reads, 1);
      h.controller.backToThreadList();
      agent.gate!.complete();
      await pending;
      expect(h.controller.state.screen, AppScreen.threads);
      expect(agent.creates, 0);
    },
  );

  test(
    'invalid target or failed import keeps the original with no rename or raw error',
    () async {
      for (final fail in [true, false]) {
        final h = await setup(
          configure: (agent) {
            agent.suppliedId = 'queue-thread';
            agent.failCreate = fail;
          },
        );
        h.controller.setComposerDraft('draft');
        await h.controller.repairActiveThread();
        expect(h.controller.state.activeThread?.id, 'queue-thread');
        expect(h.controller.state.composerDraft, 'draft');
        expect(h.controller.state.error, contains('原对话保持不变'));
        expect(h.controller.state.error, isNot(contains('sensitive')));
        expect(h.controller.state.submitting, isFalse);
        expect((h.agent as _RepairAgent).renamed, isEmpty);
        expect(h.agent.starts, isEmpty);
      }
    },
  );
}
