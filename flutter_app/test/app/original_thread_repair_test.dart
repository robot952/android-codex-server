import 'dart:async';

import 'package:codex_remote/src/agent/remote_agent_client.dart';
import 'package:codex_remote/src/domain/models.dart';
import 'package:codex_remote/src/ssh/ssh_server_client.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/message_queue_harness.dart';

const _id = '00000000-0000-7000-9000-000000000001';
const _thread = AgentThread(
  id: _id,
  title: '原对话',
  cwd: '/fixture',
  status: 'active',
  activeTurnId: 'turn',
);
const _message = TimelineEntry(
  kind: TimelineKind.userMessage,
  id: 'msg',
  turnId: 'turn',
  turnStatus: 'failed',
  text: '未发送的测试内容',
  attachments: [
    MessageAttachment(
      name: 'old.png',
      remotePath: '/fixture/old.png',
      mimeType: 'image/png',
    ),
  ],
);

class _Host extends QueueHost implements RemoteServerScriptClient {
  final scripts = <String>[];
  String result = 'repaired\n';
  bool fail = false;
  Completer<void>? wait;

  @override
  Future<String> runShellScript(
    String script, {
    Duration timeout = const Duration(seconds: 1),
    int maxOutputBytes = 1,
  }) async {
    scripts.add(script);
    await wait?.future;
    if (fail) throw StateError('remote-private-history');
    return result;
  }
}

class _Agent extends QueueAgent
    implements RemoteAgentThreadRepairClient, RemoteAgentOriginalRepairClient {
  _Agent(super.kind) {
    threads.remove('queue-thread');
    threads[_id] = _thread;
  }
  int stops = 0, checks = 0, resumes = 0;
  bool failResume = false;
  bool busy = false;
  String path = "/a'b/rollout-sample-$_id.jsonl";
  String cwd = '/fixture';
  Completer<void>? wait;

  @override
  bool supportsOriginalRepair = true;

  @override
  Future<({String path, String cwd})> inspectRepairThread(
    String threadId,
  ) async {
    expect(threadId, _id);
    checks++;
    await wait?.future;
    if (busy) throw StateError('此 Codex 连接还有任务或待处理请求，请等待结束后重试');
    return (path: path, cwd: cwd);
  }

  @override
  Future<void> disconnect() async {
    stops++;
    await super.disconnect();
  }

  @override
  Future<AgentSession> resumeThread(
    String threadId, {
    ApprovalMode approvalMode = ApprovalMode.requestApproval,
  }) async {
    resumes++;
    if (failResume) throw StateError('remote-private-history');
    return AgentSession(
      thread: threads[threadId]!,
      timeline: threadId == _id ? const [_message] : const [],
    );
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late _Host host;
  late _Agent agent;
  Future<QueueHarness> setup({
    bool running = false,
    bool scripts = true,
  }) async {
    host = _Host();
    final h = QueueHarness(
      server: scripts ? host : null,
      clientFactory: (kind) => agent = _Agent(kind),
    );
    addTearDown(h.close);
    await h.open(threadId: _id, running: running);
    return h;
  }

  test(
    'reconnect resumes the same ID, messages, image and draft without a script or turn',
    () async {
      final h = await setup(scripts: false);
      final c = h.controller;
      expect(c.originalRepairBlockReason, isNull);
      expect(c.historyRepairBlockReason, isNotNull);
      c.setComposerDraft('草稿');
      expect(await c.reconnectActiveThread(), contains('已重新连接'));
      expect(c.state.activeThread?.id, _id);
      expect(c.state.timeline.single.attachments.single.name, 'old.png');
      expect(c.state.composerDraft, '草稿');
      expect(c.state.loading || c.state.submitting, isFalse);
      expect(agent.resumes, 2);
      expect(agent.stops, 1);
      expect(agent.starts, isEmpty);
      expect(agent.connected, isTrue);
    },
  );

  test(
    'repair and restore use separate commands, a quoted path and never transmit the displayed text',
    () async {
      final h = await setup();
      final c = h.controller;
      expect(c.historyRepairBlockReason, isNull);
      expect(await c.rebuildActiveThread(), contains('已备份'));
      expect(
        host.scripts.single,
        contains("python3 -I - '$_id' 'repair' '/a'\"'\"'b/"),
      );
      expect(host.scripts.single, contains('def rebuild('));
      expect(host.scripts.single, contains('def _repair_run('));
      expect(host.scripts.single, isNot(contains(_message.text)));
      host.result = 'restored';
      expect(await c.rebuildActiveThread(restore: true), contains('已恢复'));
      expect(host.scripts.last, contains("'restore'"));
      expect(agent.stops, 2);
      expect(agent.resumes, 3);
      expect(agent.starts, isEmpty);
      expect(c.state.activeThread?.id, _id);
    },
  );

  for (final (code, message) in [
    ('conflict', '避免覆盖'),
    ('busy', '写入'),
    ('no_backup', '备份'),
    ('no_checkpoint', '压缩'),
    ('unsupported', 'Linux'),
    ('repaired\nremote-private-history', '核对'),
    ('timeout', '核对'),
  ]) {
    test(
      'refusal or uncertain write $code reattaches and never retries',
      () async {
        final h = await setup();
        host.result = code;
        host.fail = code == 'timeout';
        final c = h.controller;
        expect(
          await c.rebuildActiveThread(restore: code == 'no_backup'),
          isNull,
        );
        expect(c.state.error, contains(message));
        expect(c.state.error, isNot(contains('private')));
        expect(agent.connected, isTrue);
        expect(agent.resumes, 2);
        expect(c.state.activeThread?.id, _id);
        expect(c.state.loading || c.state.submitting, isFalse);
        expect(host.scripts, hasLength(1));
      },
    );
  }

  test('failed reopen never reports success or leaks remote details', () async {
    final h = await setup();
    agent.failResume = true;
    final c = h.controller;
    expect(await c.rebuildActiveThread(), isNull);
    expect(c.state.error, contains('未能重新打开'));
    expect(c.state.error, isNot(contains('private')));
    expect(c.state.loading || c.state.submitting, isFalse);
    expect(c.state.timeline.single.id, 'msg');
    expect(host.scripts, hasLength(1));
  });

  test('running thread cannot be restarted', () async {
    final h = await setup(running: true);
    expect(h.controller.originalRepairBlockReason, isNotNull);
    expect(await h.controller.rebuildActiveThread(), isNull);
    expect(agent.checks, 0);
    expect(agent.stops, 0);
  });

  test(
    'other running lane work and ownership, path and directory failures prevent disconnect',
    () async {
      final h = await setup();
      final c = h.controller;
      agent.supportsOriginalRepair = false;
      expect(c.originalRepairBlockReason, isNotNull);
      expect(await c.reconnectActiveThread(), isNull);
      agent.supportsOriginalRepair = true;
      agent.busy = true;
      expect(await c.reconnectActiveThread(), isNull);
      expect(c.state.error, contains('任务'));
      agent.busy = false;
      agent.cwd = '/other';
      expect(await c.rebuildActiveThread(), isNull);
      agent.cwd = '/fixture';
      agent.path = '/wrong\npath-$_id.jsonl';
      expect(await c.rebuildActiveThread(), isNull);
      expect(agent.stops, 0);
      expect(host.scripts, isEmpty);
    },
  );

  test(
    'duplicate commands and navigation during inspection cannot modify a different conversation',
    () async {
      final h = await setup();
      agent.wait = Completer<void>();
      final c = h.controller;
      final first = c.rebuildActiveThread();
      await queueWait(() => agent.checks == 1);
      expect(await c.reconnectActiveThread(), isNull);
      c.openThread(agent.threads['other-thread']!);
      await queueWait(() => c.state.activeThread?.id == 'other-thread');
      agent.wait!.complete();
      expect(await first, isNull);
      expect(c.state.activeThread?.id, 'other-thread');
      expect(agent.stops, 0);
      expect(host.scripts, isEmpty);
    },
  );

  test(
    'navigation during write does not pull the user back or send a message',
    () async {
      final h = await setup();
      host.wait = Completer<void>();
      final c = h.controller;
      final first = c.rebuildActiveThread();
      await queueWait(() => host.scripts.isNotEmpty);
      expect(await c.rebuildActiveThread(), isNull);
      await c.sendMessage(text: 'do not send');
      c.backToServers();
      host.wait!.complete();
      expect(await first, isNull);
      expect(c.state.screen, AppScreen.servers);
      expect(c.state.loading || c.state.submitting, isFalse);
      expect(agent.connected, isTrue);
      expect(agent.starts, isEmpty);
      expect(host.scripts, hasLength(1));
    },
  );
}
