import 'dart:async';

import 'package:codex_remote/src/agent/agent_connection_manager.dart';
import 'package:codex_remote/src/agent/codex_protocol.dart';
import 'package:codex_remote/src/agent/remote_agent_client.dart';
import 'package:codex_remote/src/agent/remote_bootstrap.dart';
import 'package:codex_remote/src/agent/thread_session_cache.dart';
import 'package:codex_remote/src/app/app_controller.dart';
import 'package:codex_remote/src/app/request_usage_controller.dart';
import 'package:codex_remote/src/domain/models.dart';
import 'package:codex_remote/src/persistence/profile_store.dart';
import 'package:codex_remote/src/persistence/thread_snapshot_store.dart';
import 'package:codex_remote/src/platform/diagnostic_logger.dart';
import 'package:codex_remote/src/platform/turn_completion_notifications.dart';
import 'package:codex_remote/src/ssh/server_connection_manager.dart';
import 'package:codex_remote/src/ssh/ssh_server_client.dart';
import 'package:dartssh2/dartssh2.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/request_usage_fixture.dart';

const _profile = ServerProfile(
  id: 'server',
  name: 'Server',
  host: 'server.example',
  username: 'root',
  authMode: AuthMode.password,
  password: 'secret',
  hostFingerprint: 'SHA256:test',
  workspacePromptShown: true,
);

const _threadA = AgentThread(
  id: 'thread-a',
  title: 'Thread A',
  source: 'appServer',
  status: 'idle',
  updatedAt: 10,
);
const _threadAActive = AgentThread(
  id: 'thread-a',
  title: 'Thread A',
  source: 'appServer',
  status: 'active',
  activeTurnId: 'turn-a',
  updatedAt: 10,
);
const _threadB = AgentThread(
  id: 'thread-b',
  title: 'Thread B',
  source: 'appServer',
  status: 'idle',
  updatedAt: 20,
);

void main() {
  test(
    'Markdown export reads the complete thread without resuming or changing the visible page',
    () async {
      final agent = _ResumeAgent(threads: const [_threadA]);
      final controller = (await _createHarness(agent)).controller;
      final resume = agent.gateNextResume(_threadA.id);
      controller.openThread(_threadA);
      await _waitUntil(() => agent.resumeCalls.isNotEmpty);
      const recent = TimelineEntry(
        id: 'reply',
        kind: TimelineKind.agentMessage,
        text: '## 正文',
        turnId: 'two',
      );
      resume.complete(const AgentSession(thread: _threadA, timeline: [recent]));
      await _waitUntil(
        () =>
            !controller.state.loading &&
            controller.state.timeline.contains(recent),
      );
      agent.readSessions[_threadA.id] = const AgentSession(
        thread: _threadA,
        timeline: [recent],
        nextTurnsCursor: 'export-older',
      );
      final older = agent.gateNextOlderTurns(_threadA.id);
      final exported = controller.exportActiveThreadMarkdown();
      await _waitUntil(() => agent.olderCalls.isNotEmpty);
      expect(agent.olderCalls.single, (
        threadId: _threadA.id,
        cursor: 'export-older',
      ));
      older.complete(
        const AgentTurnsPage(
          timeline: [
            TimelineEntry(
              id: 'prompt',
              kind: TimelineKind.userMessage,
              text: '第一问',
              turnId: 'one',
            ),
          ],
        ),
      );
      expect(await exported, '# Thread A\n\n## 用户\n\n第一问\n\n## 助手\n\n## 正文');
      expect(agent.readCalls, [_threadA.id]);
      expect(agent.resumeCalls, [_threadA.id]);
      expect(controller.state.timeline, [recent]);
      expect(controller.state.olderTurnsCursor, isNull);
    },
  );

  test(
    'total is independent of the loaded page and ignores stale searches',
    () async {
      final agent = _CountedResumeAgent(threads: const [_threadA]);
      final controller = (await _createHarness(agent)).controller;
      await _waitUntil(() => agent.counts.length == 1);
      expect(controller.state.threads, hasLength(1));
      expect(controller.activeThreadListTotal, isNull);
      expect(controller.activeThreadListHasMore, isTrue);
      agent.counts[0].complete(47);
      await _waitUntil(() => controller.activeThreadListTotal == 47);
      await controller.refreshThreads(silent: true);
      await _waitUntil(() => agent.counts.length == 2);
      controller.setThreadSearch(' Thread ');
      await Future<void>.delayed(const Duration(milliseconds: 400));
      await _waitUntil(() => agent.counts.length == 3);
      agent.counts[2].complete(12);
      await _waitUntil(() => controller.activeThreadListTotal == 12);
      agent.counts[1].complete(99);
      await Future<void>.delayed(Duration.zero);
      expect(controller.activeThreadListTotal, 12);
      expect(agent.searches.last, 'Thread');
      expect(controller.activeThreadListHasMore, isTrue);
      await controller.loadMoreThreads();
      expect(agent.pageSearch, 'Thread');
      expect(controller.state.threads, hasLength(2));
      expect(controller.activeThreadListTotal, 12);
    },
  );

  test('a delayed total cannot survive a disconnected lane', () async {
    final agent = _CountedResumeAgent(threads: const [_threadA]);
    final controller = (await _createHarness(agent)).controller;
    await _waitUntil(() => agent.counts.isNotEmpty);
    await controller.disconnectProfile(_profile.id);
    agent.counts.single.complete(47);
    await Future<void>.delayed(Duration.zero);
    expect(controller.activeThreadListTotal, isNull);
    expect(controller.activeThreadListHasMore, isFalse);
  });

  test(
    'failed refresh retains pagination for the visible server list',
    () async {
      final agent = _CountedResumeAgent(threads: const [_threadA]);
      final controller = (await _createHarness(agent)).controller;
      await _waitUntil(() => agent.counts.isNotEmpty);
      agent.counts.single.complete(47);
      agent.failRefresh = true;
      await controller.refreshThreads();
      expect(controller.state.threads, [_threadA]);
      expect(controller.activeThreadListHasMore, isTrue);
      await controller.loadMoreThreads();
      expect(controller.state.threads.map((t) => t.id), contains(_threadB.id));
    },
  );

  test(
    'a refreshed list rejects an old page even with the same cursor',
    () async {
      final agent = _CountedResumeAgent(threads: const [_threadA]);
      final controller = (await _createHarness(agent)).controller;
      await _waitUntil(() => agent.counts.length == 1);
      agent.counts[0].complete(47);
      agent.pageGate = Completer<AgentThreadPage>();
      final pendingPage = controller.loadMoreThreads();
      await _waitUntil(() => agent.pageSearch != null);
      await controller.refreshThreads(silent: true);
      await _waitUntil(() => agent.counts.length == 2);
      agent.counts[1].complete(12);
      await _waitUntil(() => controller.activeThreadListTotal == 12);
      agent.pageGate!.complete(
        const AgentThreadPage(threads: [_threadB], totalCount: 99),
      );
      await pendingPage;
      expect(controller.state.threads.map((thread) => thread.id), [
        _threadA.id,
      ]);
      expect(controller.activeThreadListTotal, 12);
      expect(controller.activeThreadListHasMore, isTrue);
    },
  );

  test(
    'cold open requests history once without a duplicate remote preview',
    () async {
      final diagnostics = _TimingLogger();
      final agent = _ResumeAgent(threads: const [_threadA]);
      agent.readSessions[_threadA.id] = const AgentSession(
        thread: _threadA,
        timeline: [
          TimelineEntry(
            id: 'preview',
            kind: TimelineKind.agentMessage,
            text: 'Recent answer',
          ),
        ],
        nextTurnsCursor: 'older',
      );
      final harness = await _createHarness(agent, diagnostics: diagnostics);
      final pending = agent.gateNextResume(_threadA.id);
      harness.controller.openThread(_threadA);
      await _waitUntil(() => agent.resumeCalls.isNotEmpty);
      expect(harness.controller.state.timeline, isEmpty);
      expect(agent.readCalls, isEmpty);
      expect(harness.controller.state.loading, isTrue);
      expect(diagnostics.finished('thread_remote_preview'), isEmpty);
      pending.complete(
        const AgentSession(
          thread: _threadA,
          timeline: [
            TimelineEntry(
              id: 'fresh',
              kind: TimelineKind.agentMessage,
              text: 'Authoritative answer',
            ),
          ],
        ),
      );
      await _waitUntil(() => !harness.controller.state.loading);
      expect(
        harness.controller.state.timeline.single.text,
        'Authoritative answer',
      );
    },
  );

  test('preview cannot unlock an externally owned conversation', () async {
    final agent = _ResumeAgent(threads: const [_threadA]);
    agent.readSessions[_threadA.id] = const AgentSession(
      thread: _threadA,
      timeline: [
        TimelineEntry(
          id: 'preview',
          kind: TimelineKind.agentMessage,
          text: 'Recent answer',
        ),
      ],
    );
    final harness = await _createHarness(agent);
    final pending = agent.gateNextResume(_threadA.id);
    harness.controller.openThread(_threadA);
    await _waitUntil(() => agent.resumeCalls.isNotEmpty);
    expect(harness.controller.state.loading, isTrue);
    pending.complete(
      AgentSession(
        thread: _threadA.copyWith(isExternallyOwned: true),
        timeline: const [
          TimelineEntry(
            id: 'owned',
            kind: TimelineKind.agentMessage,
            text: 'Read only',
          ),
        ],
      ),
    );
    await _waitUntil(() => !harness.controller.state.loading);
    expect(harness.controller.state.isThreadReadOnly, isTrue);
  });

  test('late cold resume never overwrites a newer route', () async {
    final agent = _ResumeAgent(threads: const [_threadA, _threadB]);
    final harness = await _createHarness(agent);
    final pending = agent.gateNextResume(_threadA.id);
    harness.controller.openThread(_threadA);
    await _waitUntil(() => agent.resumeCalls.contains(_threadA.id));
    harness.controller.backToThreadList();
    harness.controller.openThread(_threadB);
    await _waitUntil(
      () =>
          harness.controller.state.activeThread?.id == _threadB.id &&
          !harness.controller.state.loading,
    );
    pending.complete(
      const AgentSession(
        thread: _threadA,
        timeline: [
          TimelineEntry(
            id: 'stale',
            kind: TimelineKind.agentMessage,
            text: 'Stale preview',
          ),
        ],
      ),
    );
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(harness.controller.state.activeThread?.id, _threadB.id);
    expect(harness.controller.state.timeline, isEmpty);
    expect(agent.readCalls, isEmpty);
  });

  test(
    'performance timings preserve parallel list loads and cached lanes',
    () async {
      final diagnostics = _TimingLogger();
      final agent = _TimedLoadAgent(threads: const [_threadA, _threadB]);
      agent.inspectGate = Completer<void>();
      agent.listGate = Completer<AgentThreadPage>();
      final harness = await _createHarness(
        agent,
        waitForAgent: false,
        diagnostics: diagnostics,
      );
      await _waitUntil(() => agent.inspectCalls == 1);
      expect(diagnostics.finished('runtime_probe'), isEmpty);
      agent.inspectGate!.complete();
      await _waitUntil(
        () => agent.listThreadsCount == 1 && agent.modelCalls == 1,
      );
      expect(diagnostics.finished('thread_list'), isEmpty);
      expect(diagnostics.finished('model_list'), isEmpty);
      agent.models.complete(const []);
      await _waitUntil(() => diagnostics.finished('model_list').isNotEmpty);
      expect(diagnostics.finished('thread_list'), isEmpty);
      expect(diagnostics.finished('agent_load'), isEmpty);
      agent.listGate!.complete(AgentThreadPage(threads: agent.threads));
      await _waitUntil(() => diagnostics.finished('agent_load').isNotEmpty);

      for (final stage in [
        'runtime_probe',
        'agent_connect_wait',
        'thread_list',
        'model_list',
        'agent_load_apply',
        'agent_load',
      ]) {
        expect(diagnostics.finished(stage), hasLength(1));
        expect(diagnostics.finished(stage).single, contains('status=success'));
        expect(diagnostics.finished(stage).single, contains('profile=server'));
        expect(diagnostics.finished(stage).single, contains('agent=codex'));
        expect(diagnostics.finished(stage).single, matches(r'elapsedMs=\d+'));
      }
      expect(diagnostics.finished('thread_list').single, contains('count=2'));
      expect(
        diagnostics.finished('thread_list').single,
        contains('hasMore=false'),
      );
      await harness.controller.ensureActiveAgent();
      expect(
        diagnostics.finished('agent_load_cache').single,
        contains('cacheHit=true'),
      );
      expect(agent.listThreadsCount, 1);
      expect(agent.modelCalls, 1);
      expect(agent.inspectCalls, 1);
    },
  );

  test(
    'performance timings cover disk preview, resume, replay and cached history',
    () async {
      final diagnostics = _TimingLogger();
      final snapshots = _SnapshotStore();
      final agent = _ReusableResumeAgent(threads: const [_threadA]);
      final harness = await _createHarness(
        agent,
        snapshots: snapshots,
        diagnostics: diagnostics,
      );
      final pending = agent.gateNextResume(_threadA.id);
      harness.controller.openThread(_threadA);
      await _waitUntil(
        () => snapshots.reads.isNotEmpty && agent.resumeCalls.isNotEmpty,
      );
      const timeline = [
        TimelineEntry(
          id: 'answer',
          kind: TimelineKind.agentMessage,
          text: 'private body never logged',
        ),
      ];
      snapshots.reads.single.complete(
        ThreadSessionSnapshot(
          thread: _threadA,
          timeline: timeline,
          savedAtEpochMillis: DateTime.now().millisecondsSinceEpoch,
        ),
      );
      await _waitUntil(
        () => diagnostics.finished('thread_disk_cache').isNotEmpty,
      );
      expect(
        harness.controller.state.timeline.single.text,
        timeline.single.text,
      );
      expect(
        diagnostics.finished('thread_disk_cache').single,
        contains('cacheHit=true'),
      );
      expect(diagnostics.finished('thread_open'), isEmpty);
      pending.complete(
        const AgentSession(thread: _threadA, timeline: timeline),
      );
      await _waitUntil(() => diagnostics.finished('thread_open').isNotEmpty);
      for (final stage in [
        'thread_preview_apply',
        'thread_connect_wait',
        'thread_resume',
        'thread_reconcile',
        'thread_apply',
        'thread_notifications_replay',
        'thread_open',
      ]) {
        expect(diagnostics.finished(stage), hasLength(1));
        expect(diagnostics.finished(stage).single, contains('status=success'));
        expect(diagnostics.finished(stage).single, contains('thread=thread-a'));
      }
      harness.controller.backToThreadList();
      harness.controller.openThread(_threadA);
      await _waitUntil(() => diagnostics.finished('thread_open').length == 2);
      expect(diagnostics.finished('thread_cached_resume'), hasLength(1));
      expect(
        diagnostics.finished('thread_open').last,
        contains('cacheHit=true'),
      );
      expect(agent.resumeCalls, [_threadA.id]);
      expect(diagnostics.records.join('\n'), isNot(contains('private body')));
      expect(
        diagnostics.records.join('\n'),
        isNot(contains(_profile.password)),
      );
    },
  );

  test(
    'performance timings mark superseded thread and late disk results stale',
    () async {
      final diagnostics = _TimingLogger();
      final snapshots = _SnapshotStore();
      final agent = _ResumeAgent(threads: const [_threadA, _threadB]);
      final harness = await _createHarness(
        agent,
        snapshots: snapshots,
        diagnostics: diagnostics,
      );
      final first = agent.gateNextResume(_threadA.id);
      harness.controller.openThread(_threadA);
      await _waitUntil(
        () => agent.resumeCalls.length == 1 && snapshots.reads.length == 1,
      );
      harness.controller.backToThreadList();
      harness.controller.openThread(_threadB);
      await _waitUntil(
        () => agent.resumeCalls.length == 2 && snapshots.reads.length == 2,
      );
      await _waitUntil(() => !harness.controller.state.loading);
      snapshots.reads.first.complete(null);
      snapshots.reads.last.complete(null);
      first.complete(const AgentSession(thread: _threadA, timeline: []));
      await _waitUntil(
        () =>
            diagnostics.finished('thread_open').length == 2 &&
            diagnostics.finished('thread_disk_cache').length == 2,
      );
      expect(harness.controller.state.activeThread?.id, _threadB.id);
      expect(
        diagnostics
            .finished('thread_open')
            .singleWhere((record) => record.contains('thread=thread-a ')),
        contains('status=stale'),
      );
      expect(
        diagnostics
            .finished('thread_disk_cache')
            .singleWhere((record) => record.contains('thread=thread-a ')),
        contains('status=stale'),
      );
    },
  );

  test(
    'performance timings report swallowed list timeout without error payload',
    () async {
      final diagnostics = _TimingLogger();
      final agent = _ResumeAgent(threads: const [_threadA]);
      final harness = await _createHarness(agent, diagnostics: diagnostics);
      diagnostics.records.clear();
      agent.listGate = Completer<AgentThreadPage>();
      final refresh = harness.controller.refreshThreads();
      await _waitUntil(() => agent.listThreadsCount == 2);
      agent.listGate!.completeError(
        TimeoutException('private transport details'),
      );
      await refresh;
      expect(
        diagnostics.finished('thread_list').single,
        contains('status=timeout'),
      );
      expect(
        diagnostics.finished('agent_load').single,
        contains('status=timeout'),
      );
      expect(
        harness.controller.state.error,
        contains('private transport details'),
      );
      expect(
        diagnostics.records.join('\n'),
        isNot(contains('private transport details')),
      );
    },
  );

  test('performance timings mark canceled runtime load stale', () async {
    final diagnostics = _TimingLogger();
    final agent = _RuntimeResumeAgent(threads: const [_threadA]);
    agent.inspectGate = Completer<void>();
    final harness = await _createHarness(
      agent,
      waitForAgent: false,
      diagnostics: diagnostics,
    );
    await _waitUntil(() => agent.inspectCalls == 1);
    await harness.controller.disconnectProfile(_profile.id);
    agent.inspectGate!.complete();
    await _waitUntil(() => diagnostics.finished('agent_load').isNotEmpty);
    expect(diagnostics.finished('agent_load').single, contains('status=stale'));
    expect(agent.listThreadsCount, 0);
    expect(diagnostics.finished('agent_load_apply'), isEmpty);
  });

  test(
    'performance timings report resume timeout without changing error handling',
    () async {
      final diagnostics = _TimingLogger();
      final agent = _ResumeAgent(threads: const [_threadA]);
      final harness = await _createHarness(agent, diagnostics: diagnostics);
      final pending = agent.gateNextResume(_threadA.id);
      harness.controller.openThread(_threadA);
      await _waitUntil(() => agent.resumeCalls.isNotEmpty);
      pending.completeError(TimeoutException('private resume details'));
      await _waitUntil(() => diagnostics.finished('thread_open').isNotEmpty);
      expect(
        diagnostics.finished('thread_resume').single,
        contains('status=timeout'),
      );
      expect(
        diagnostics.finished('thread_open').single,
        contains('status=timeout'),
      );
      expect(harness.controller.state.loading, isFalse);
      expect(
        harness.controller.state.error,
        contains('private resume details'),
      );
      expect(
        diagnostics.records.join('\n'),
        isNot(contains('private resume details')),
      );
    },
  );

  test(
    'usage counts live notifications once during resume and in the background',
    () async {
      final usage = RequestUsageController(MemoryRequestUsageStore());
      addTearDown(usage.dispose);
      await usage.ready;
      final agent = _ResumeAgent(threads: const [_threadAActive, _threadB]);
      final harness = await _createHarness(
        agent,
        usage: usage,
        storedProfiles: StoredProfiles(
          profiles: [_profile.copyWith(preferredModel: 'gpt-6.1-sol')],
          selectedProfileId: 'server',
        ),
      );
      final pending = agent.gateNextResume(_threadA.id);
      harness.controller.openThread(_threadAActive);
      await _waitUntil(() => agent.resumeCalls.length == 1);
      Map<String, dynamic> params(String id, {String? model}) => {
        ...usageParams(requestId: id, metrics: {'model': ?model}),
        'threadId': _threadA.id,
        'turnId': 'turn-a',
      };
      agent.emit(
        _notificationWithParams('turn/started', {
          'threadId': _threadA.id,
          'turnId': 'turn-a',
          'turn': {'id': 'turn-a'},
        }),
      );
      agent.emit(
        _notificationWithParams('thread/tokenUsage/updated', params('first')),
      );
      await _waitUntil(() => usage.state.records.length == 1);
      expect(usage.state.records.single.model, isNull);
      pending.complete(
        const AgentSession(thread: _threadAActive, timeline: []),
      );
      await _waitUntil(() => !harness.controller.state.loading);
      expect(usage.state.records, hasLength(1));

      final beforeMetrics = harness.controller.state;
      final late = params('first', model: 'actual-fixture-model');
      late['requestMetrics'] = {
        ...(late['requestMetrics'] as Map<String, dynamic>),
        'source': 'server',
        'startedAtMillis': DateTime.now()
            .subtract(const Duration(hours: 1))
            .millisecondsSinceEpoch,
        'firstTokenMillis': 350,
        'durationMillis': 650,
      };
      agent.emit(
        _notificationWithParams('thread/requestMetrics/updated', late),
      );
      await _waitUntil(
        () => usage.state.records.single.firstTokenMillis == 350,
      );
      expect(usage.state.records, hasLength(1));
      expect(usage.state.records.single.model, 'actual-fixture-model');
      expect(harness.controller.state.timeline, beforeMetrics.timeline);
      expect(harness.controller.state.tokenUsage, beforeMetrics.tokenUsage);
      expect(harness.controller.state.running, beforeMetrics.running);

      harness.controller.backToThreadList();
      agent.emit(
        _notificationWithParams('thread/tokenUsage/updated', params('second')),
      );
      await _waitUntil(() => usage.state.records.length == 2);
      harness.controller.openThread(_threadB);
      await _waitUntil(() => !harness.controller.state.loading);
      final foregroundUsage = harness.controller.state.tokenUsage;
      agent.emit(
        _notificationWithParams('thread/tokenUsage/updated', params('third')),
      );
      await _waitUntil(() => usage.state.records.length == 3);
      expect(harness.controller.state.activeThread?.id, _threadB.id);
      expect(harness.controller.state.tokenUsage, foregroundUsage);
      agent.emit(
        _notificationWithParams('thread/requestMetrics/updated', late),
      );
      await Future<void>.delayed(const Duration(milliseconds: 10));
      expect(usage.state.records, hasLength(3));
      expect(harness.controller.state.activeThread?.id, _threadB.id);
      expect(harness.controller.state.tokenUsage, foregroundUsage);
      expect(
        usage.state.records.every((r) => r.threadId == _threadA.id),
        isTrue,
      );
      await usage.flush();
    },
  );
  test(
    'updated latest user-only page retains overlapping older context',
    () async {
      final agent = _ResumeAgent(threads: const [_threadA]);
      final harness = await _createHarness(agent);
      final first = agent.gateNextResume(_threadA.id);
      harness.controller.openThread(_threadA);
      await _waitUntil(() => agent.resumeCalls.length == 1);
      first.complete(
        const AgentSession(
          thread: _threadA,
          timeline: [
            TimelineEntry(
              id: 'earlier-answer',
              kind: TimelineKind.agentMessage,
              text: 'earlier context',
              turnId: 'turn-earlier',
            ),
            TimelineEntry(
              id: 'latest-question',
              kind: TimelineKind.userMessage,
              text: 'latest question',
              turnId: 'turn-a',
            ),
          ],
          nextTurnsCursor: 'before-earlier',
          turnIds: ['turn-earlier', 'turn-a'],
        ),
      );
      await _waitUntil(() => !harness.controller.state.loading);
      harness.controller.backToThreadList();

      final updated = _threadAActive.copyWith(updatedAt: 11);
      final latest = agent.gateNextResume(_threadA.id);
      harness.controller.openThread(updated);
      await _waitUntil(() => agent.resumeCalls.length == 2);
      latest.complete(
        AgentSession(
          thread: updated,
          timeline: const [
            TimelineEntry(
              id: 'latest-question',
              kind: TimelineKind.userMessage,
              text: 'latest question',
              turnId: 'turn-a',
            ),
          ],
          nextTurnsCursor: 'fresh-before-a',
          turnIds: const ['turn-a'],
        ),
      );
      await _waitUntil(() => !harness.controller.state.loading);
      await _drainAsyncWork();

      expect(harness.controller.state.timeline.map((entry) => entry.text), [
        'earlier context',
        'latest question',
      ]);
      expect(harness.controller.state.olderTurnsCursor, 'fresh-before-a');
      expect(harness.controller.state.running, isTrue);
      expect(agent.olderCalls, isEmpty);
    },
  );

  test(
    'cold user-only history opens before one automatic older page',
    () async {
      final agent = _ResumeAgent(threads: const [_threadAActive]);
      final harness = await _createHarness(agent);
      final first = agent.gateNextResume(_threadA.id);
      final older = agent.gateNextOlderTurns(_threadA.id);
      harness.controller.openThread(_threadAActive);
      await _waitUntil(() => agent.resumeCalls.length == 1);
      first.complete(
        const AgentSession(
          thread: _threadAActive,
          timeline: [
            TimelineEntry(
              id: 'latest-question',
              kind: TimelineKind.userMessage,
              text: 'latest question',
              turnId: 'turn-a',
            ),
          ],
          nextTurnsCursor: 'before-a',
          turnIds: ['turn-a'],
        ),
      );
      await _waitUntil(
        () => !harness.controller.state.loading && agent.olderCalls.length == 1,
      );

      expect(harness.controller.state.screen, AppScreen.work);
      expect(harness.controller.state.timeline.single.text, 'latest question');
      expect(harness.controller.state.olderTurnsLoading, isTrue);
      expect(harness.controller.state.running, isTrue);
      expect(agent.olderCalls.single, (
        threadId: _threadA.id,
        cursor: 'before-a',
      ));
      older.complete(
        const AgentTurnsPage(
          timeline: [
            TimelineEntry(
              id: 'earlier-question',
              kind: TimelineKind.userMessage,
              text: 'earlier question',
              turnId: 'turn-earlier',
            ),
          ],
          nextCursor: 'before-earlier',
          turnIds: ['turn-earlier'],
        ),
      );
      await _waitUntil(() => !harness.controller.state.olderTurnsLoading);
      await _drainAsyncWork();

      expect(harness.controller.state.timeline.map((entry) => entry.text), [
        'earlier question',
        'latest question',
      ]);
      expect(harness.controller.state.olderTurnsCursor, 'before-earlier');
      expect(
        agent.olderCalls,
        hasLength(1),
        reason:
            'automatic backfill must remain bounded even if all rows are users',
      );
    },
  );

  test(
    'automatic older-page failure keeps history and permits manual retry',
    () async {
      final agent = _ResumeAgent(threads: const [_threadAActive]);
      final harness = await _createHarness(agent);
      final first = agent.gateNextResume(_threadA.id);
      final older = agent.gateNextOlderTurns(_threadA.id);
      harness.controller.openThread(_threadAActive);
      await _waitUntil(() => agent.resumeCalls.length == 1);
      first.complete(
        const AgentSession(
          thread: _threadAActive,
          timeline: [
            TimelineEntry(
              id: 'latest-question',
              kind: TimelineKind.userMessage,
              text: 'latest question',
              turnId: 'turn-a',
            ),
          ],
          nextTurnsCursor: 'before-a',
          turnIds: ['turn-a'],
        ),
      );
      await _waitUntil(() => agent.olderCalls.length == 1);
      older.completeError(StateError('temporary history failure'));
      await _waitUntil(() => !harness.controller.state.olderTurnsLoading);
      await _drainAsyncWork();

      expect(harness.controller.state.loading, isFalse);
      expect(harness.controller.state.timeline.single.text, 'latest question');
      expect(harness.controller.state.olderTurnsCursor, 'before-a');
      expect(harness.controller.state.error, isNull);
      expect(agent.olderCalls, hasLength(1));

      final retry = agent.gateNextOlderTurns(_threadA.id);
      final retryFuture = harness.controller.loadOlderTurns();
      await _waitUntil(() => agent.olderCalls.length == 2);
      expect(agent.olderCalls.last, (
        threadId: _threadA.id,
        cursor: 'before-a',
      ));
      retry.complete(
        const AgentTurnsPage(
          timeline: [
            TimelineEntry(
              id: 'earlier-answer',
              kind: TimelineKind.agentMessage,
              text: 'earlier context',
              turnId: 'turn-earlier',
            ),
          ],
          turnIds: ['turn-earlier'],
        ),
      );
      await retryFuture;
      expect(harness.controller.state.timeline.map((entry) => entry.text), [
        'earlier context',
        'latest question',
      ]);
      expect(harness.controller.state.olderTurnsCursor, isNull);
      expect(harness.controller.state.olderTurnsLoading, isFalse);
    },
  );

  test(
    'same-thread reentry discards an earlier pending history backfill',
    () async {
      final agent = _ResumeAgent(threads: const [_threadAActive]);
      final harness = await _createHarness(agent);
      final first = agent.gateNextResume(_threadA.id);
      final oldPage = agent.gateNextOlderTurns(_threadA.id);
      harness.controller.openThread(_threadAActive);
      await _waitUntil(() => agent.resumeCalls.length == 1);
      first.complete(
        const AgentSession(
          thread: _threadAActive,
          timeline: [
            TimelineEntry(
              id: 'latest-question',
              kind: TimelineKind.userMessage,
              text: 'latest question',
              turnId: 'turn-a',
            ),
          ],
          nextTurnsCursor: 'before-a',
          turnIds: ['turn-a'],
        ),
      );
      await _waitUntil(() => agent.olderCalls.length == 1);
      harness.controller.backToThreadList();

      final second = agent.gateNextResume(_threadA.id);
      harness.controller.openThread(_threadAActive);
      await _waitUntil(() => agent.resumeCalls.length == 2);
      second.complete(
        AgentSession(
          thread: _threadAActive.copyWith(updatedAt: 11),
          timeline: const [
            TimelineEntry(
              id: 'latest-question',
              kind: TimelineKind.userMessage,
              text: 'latest question',
              turnId: 'turn-a',
            ),
            TimelineEntry(
              id: 'new-answer',
              kind: TimelineKind.agentMessage,
              text: 'new answer',
              turnId: 'turn-a',
            ),
          ],
          nextTurnsCursor: 'before-a',
          turnIds: const ['turn-a'],
        ),
      );
      await _waitUntil(() => !harness.controller.state.loading);
      expect(harness.controller.state.olderTurnsLoading, isFalse);
      final currentTimeline = harness.controller.state.timeline;

      oldPage.complete(
        const AgentTurnsPage(
          timeline: [
            TimelineEntry(
              id: 'obsolete-answer',
              kind: TimelineKind.agentMessage,
              text: 'obsolete history',
              turnId: 'turn-obsolete',
            ),
          ],
          nextCursor: 'obsolete-cursor',
          turnIds: ['turn-obsolete'],
        ),
      );
      await _drainAsyncWork();
      expect(harness.controller.state.timeline, currentTimeline);
      expect(harness.controller.state.olderTurnsCursor, 'before-a');
      expect(harness.controller.state.olderTurnsLoading, isFalse);

      harness.controller.backToThreadList();
      final inspectCache = agent.gateNextResume(_threadA.id);
      harness.controller.openThread(_threadAActive);
      await _waitUntil(() => agent.resumeCalls.length == 3);
      expect(harness.controller.state.timeline, currentTimeline);
      inspectCache.complete(
        AgentSession(
          thread: _threadAActive,
          timeline: currentTimeline,
          nextTurnsCursor: 'before-a',
          turnIds: const ['turn-a'],
        ),
      );
      await _waitUntil(() => !harness.controller.state.loading);
    },
  );

  test(
    'reconnect replaces pending history loading without stale completion',
    () async {
      final agent = _ResumeAgent(threads: const [_threadAActive]);
      final harness = await _createHarness(agent);
      final first = agent.gateNextResume(_threadA.id);
      final obsoletePage = agent.gateNextOlderTurns(_threadA.id);
      const latestSession = AgentSession(
        thread: _threadAActive,
        timeline: [
          TimelineEntry(
            id: 'latest-question',
            kind: TimelineKind.userMessage,
            text: 'latest question',
            turnId: 'turn-a',
          ),
        ],
        nextTurnsCursor: 'before-a',
        turnIds: ['turn-a'],
      );
      harness.controller.openThread(_threadAActive);
      await _waitUntil(() => agent.resumeCalls.length == 1);
      first.complete(latestSession);
      await _waitUntil(() => agent.olderCalls.length == 1);
      expect(harness.controller.state.olderTurnsLoading, isTrue);

      final reconnectResume = agent.gateNextResume(_threadA.id);
      final currentPage = agent.gateNextOlderTurns(_threadA.id);
      agent.emitLoss('Codex channel closed');
      await _waitUntil(() => agent.resumeCalls.length == 2);
      expect(harness.controller.state.screen, AppScreen.work);
      expect(harness.controller.state.loading, isTrue);
      expect(harness.controller.state.olderTurnsLoading, isFalse);
      reconnectResume.complete(latestSession);
      await _waitUntil(() => agent.olderCalls.length == 2);
      expect(harness.controller.state.loading, isFalse);
      expect(harness.controller.state.olderTurnsLoading, isTrue);

      obsoletePage.complete(
        const AgentTurnsPage(
          timeline: [
            TimelineEntry(
              id: 'obsolete-history',
              kind: TimelineKind.agentMessage,
              text: 'must not be applied',
              turnId: 'turn-obsolete',
            ),
          ],
          nextCursor: 'obsolete-cursor',
          turnIds: ['turn-obsolete'],
        ),
      );
      await _drainAsyncWork();
      expect(harness.controller.state.timeline, latestSession.timeline);
      expect(harness.controller.state.olderTurnsCursor, 'before-a');
      expect(harness.controller.state.olderTurnsLoading, isTrue);
      expect(harness.controller.state.error, isNull);

      currentPage.complete(
        const AgentTurnsPage(
          timeline: [
            TimelineEntry(
              id: 'earlier-answer',
              kind: TimelineKind.agentMessage,
              text: 'earlier context',
              turnId: 'turn-earlier',
            ),
          ],
          nextCursor: 'before-earlier',
          turnIds: ['turn-earlier'],
        ),
      );
      await _waitUntil(() => !harness.controller.state.olderTurnsLoading);
      expect(harness.controller.state.timeline.map((entry) => entry.text), [
        'earlier context',
        'latest question',
      ]);
      expect(harness.controller.state.olderTurnsCursor, 'before-earlier');
      expect(harness.controller.state.running, isTrue);
    },
  );

  test('background-only cache cannot swallow a server history cursor', () async {
    final agent = _ReusableResumeAgent(threads: const [_threadAActive]);
    final diagnostics = _TimingLogger();
    final controller = (await _createHarness(
      agent,
      diagnostics: diagnostics,
    )).controller;
    // Simulate the first notification after the previous transcript was evicted.
    for (var i = 0; i < 49; i++) {
      agent.emit(
        _notificationWithParams('item/completed', {
          'threadId': _threadA.id,
          'turnId': 'turn-a',
          'item': {'type': 'agentMessage', 'id': 'row-$i', 'text': 'body-$i'},
        }),
      );
    }
    await _drainAsyncWork();
    final resume = agent.gateNextResume(_threadA.id);
    controller.openThread(_threadAActive);
    await _waitUntil(() => agent.resumeCalls.isNotEmpty);
    expect(controller.state.timeline, hasLength(49));
    final rows = controller.state.timeline;
    resume.complete(
      AgentSession(
        thread: _threadAActive,
        timeline: rows.sublist(29),
        itemsView: 'items',
        nextTurnsCursor: 'mobile-items-v1:private-boundary',
      ),
    );
    await _waitUntil(() => !controller.state.loading);
    expect(
      controller.state.olderTurnsCursor,
      'mobile-items-v1:private-boundary',
    );
    expect(diagnostics.finished('thread_cached_resume'), isEmpty);
    expect(
      diagnostics.finished('thread_reconcile').single,
      contains('hasMore=true'),
    );
    expect(
      diagnostics.finished('thread_open').single,
      contains('hasMore=true'),
    );
    final older = agent.gateNextOlderTurns(_threadA.id);
    final load = controller.loadOlderTurns();
    await _waitUntil(() => agent.olderCalls.isNotEmpty);
    older.complete(
      AgentTurnsPage(
        timeline: rows.sublist(9, 29),
        nextCursor: 'mobile-items-v1:next',
        itemsView: 'items',
      ),
    );
    await load;
    expect(controller.state.timeline, rows.sublist(9));
    expect(controller.state.olderTurnsCursor, 'mobile-items-v1:next');
    expect(controller.state.running, isTrue);
    expect(
      diagnostics.finished('thread_older_page').single,
      contains('count=20 hasMore=true'),
    );
    expect(diagnostics.records.join('\n'), isNot(contains('private-boundary')));
    expect(diagnostics.records.join('\n'), isNot(contains('body-')));
  });

  test('one pull skips already visible and empty pages', () async {
    final agent = _ResumeAgent(threads: const [_threadAActive]);
    final controller = (await _createHarness(agent)).controller;
    const recent = TimelineEntry(
      id: 'latest',
      turnId: 'turn-a',
      kind: TimelineKind.agentMessage,
      text: 'live',
    );
    final resume = agent.gateNextResume(_threadA.id);
    controller.openThread(_threadAActive);
    await _waitUntil(() => agent.resumeCalls.isNotEmpty);
    resume.complete(
      const AgentSession(
        thread: _threadAActive,
        timeline: [recent],
        nextTurnsCursor: 'overlap',
      ),
    );
    await _waitUntil(() => !controller.state.loading);
    final overlap = agent.gateNextOlderTurns(_threadA.id);
    final empty = agent.gateNextOlderTurns(_threadA.id);
    final older = agent.gateNextOlderTurns(_threadA.id);
    final load = controller.loadOlderTurns();
    await _waitUntil(() => agent.olderCalls.isNotEmpty);
    overlap.complete(
      AgentTurnsPage(
        timeline: [recent.copyWith(text: 'stale')],
        nextCursor: 'empty',
      ),
    );
    await _waitUntil(() => agent.olderCalls.length == 2);
    empty.complete(const AgentTurnsPage(timeline: [], nextCursor: 'earlier'));
    await _waitUntil(() => agent.olderCalls.length == 3);
    expect(controller.state.olderTurnsLoading, isTrue);
    older.complete(
      const AgentTurnsPage(
        timeline: [
          TimelineEntry(
            id: 'old',
            turnId: 'turn-a',
            kind: TimelineKind.agentMessage,
            text: 'earlier',
          ),
        ],
      ),
    );
    await load;
    expect(agent.olderCalls.map((call) => call.cursor), [
      'overlap',
      'empty',
      'earlier',
    ]);
    expect(controller.state.timeline.map((e) => e.text), ['earlier', 'live']);
    expect(controller.state.olderTurnsCursor, isNull);
    expect(controller.state.olderTurnsLoading, isFalse);
  });

  test(
    'pull bounds skipped pages, retains progress and retries a stuck cursor',
    () async {
      final agent = _ResumeAgent(threads: const [_threadAActive]);
      final controller = (await _createHarness(agent)).controller;
      final initial = agent.gateNextResume(_threadA.id);
      controller.openThread(_threadAActive);
      await _waitUntil(() => agent.resumeCalls.isNotEmpty);
      initial.complete(
        const AgentSession(
          thread: _threadAActive,
          timeline: [
            TimelineEntry(
              id: 'live',
              kind: TimelineKind.agentMessage,
              text: 'latest',
            ),
            TimelineEntry(
              id: 'notice-123',
              kind: TimelineKind.notice,
              text: 'Codex is ignoring 1 unrecognized configuration setting.',
            ),
          ],
          nextTurnsCursor: 'page-1',
        ),
      );
      await _waitUntil(() => !controller.state.loading);
      expect(controller.state.timeline.single.id, 'live');
      expect(controller.state.olderTurnsCursor, 'page-1');
      for (var i = 2; i <= 5; i++) {
        agent
            .gateNextOlderTurns(_threadA.id)
            .complete(
              AgentTurnsPage(timeline: const [], nextCursor: 'page-$i'),
            );
      }
      await controller.loadOlderTurns();
      expect(agent.olderCalls, hasLength(4));
      expect(controller.state.olderTurnsLoading, isFalse);
      expect(controller.state.olderTurnsCursor, 'page-5');
      agent
          .gateNextOlderTurns(_threadA.id)
          .complete(const AgentTurnsPage(timeline: [], nextCursor: 'page-5'));
      await controller.loadOlderTurns();
      expect(controller.state.error, contains('历史分页位置未前进'));
      expect(controller.state.olderTurnsLoading, isFalse);
      expect(controller.state.olderTurnsCursor, 'page-5');
      agent
          .gateNextOlderTurns(_threadA.id)
          .complete(
            const AgentTurnsPage(
              timeline: [
                TimelineEntry(
                  id: 'start',
                  kind: TimelineKind.userMessage,
                  text: 'first',
                ),
              ],
            ),
          );
      await controller.loadOlderTurns();
      expect(agent.olderCalls.last.cursor, 'page-5');
      expect(controller.state.olderTurnsCursor, isNull);
      expect(controller.state.timeline.map((row) => row.id), ['start', 'live']);
    },
  );

  test('live newer item wins an overlapping delayed older page', () async {
    final agent = _ResumeAgent(threads: const [_threadAActive]);
    final harness = await _createHarness(agent);
    final first = agent.gateNextResume(_threadA.id);
    harness.controller.openThread(_threadAActive);
    await _waitUntil(() => agent.resumeCalls.length == 1);
    first.complete(
      const AgentSession(
        thread: _threadAActive,
        timeline: [
          TimelineEntry(
            id: 'answer',
            kind: TimelineKind.agentMessage,
            text: 'initial',
            turnId: 'turn-a',
          ),
        ],
        nextTurnsCursor: 'before-a',
        turnIds: ['turn-a'],
      ),
    );
    await _waitUntil(() => !harness.controller.state.loading);
    final older = agent.gateNextOlderTurns(_threadA.id);
    final loading = harness.controller.loadOlderTurns();
    await _waitUntil(() => agent.olderCalls.length == 1);
    agent.emit(
      _notification(
        'item/agentMessage/delta',
        threadId: _threadA.id,
        turnId: 'turn-a',
        itemId: 'answer',
        delta: ' latest',
        sequence: 1,
      ),
    );
    await _waitUntil(
      () => harness.controller.state.timeline.single.text == 'initial latest',
    );
    older.complete(
      const AgentTurnsPage(
        timeline: [
          TimelineEntry(
            id: 'older-answer',
            kind: TimelineKind.agentMessage,
            text: 'older context',
            turnId: 'turn-earlier',
          ),
          TimelineEntry(
            id: 'answer',
            kind: TimelineKind.agentMessage,
            text: 'initial',
            turnId: 'turn-a',
          ),
        ],
        nextCursor: 'before-earlier',
        turnIds: ['turn-earlier', 'turn-a'],
      ),
    );
    await loading;
    expect(harness.controller.state.timeline.map((entry) => entry.text), [
      'older context',
      'initial latest',
    ]);
    expect(harness.controller.state.olderTurnsCursor, 'before-earlier');
    expect(harness.controller.state.running, isTrue);
  });

  test(
    'warm history preserves start time across another conversation',
    () async {
      final agent = _ReusableResumeAgent(
        threads: const [_threadAActive, _threadB],
      );
      final harness = await _createHarness(agent);
      final startedAt = DateTime.now().millisecondsSinceEpoch - 60000;
      final first = agent.gateNextResume(_threadA.id);
      harness.controller.openThread(_threadAActive);
      await _waitUntil(() => agent.resumeCalls.isNotEmpty);
      first.complete(
        AgentSession(
          thread: _threadAActive,
          timeline: const [
            TimelineEntry(
              id: 'm',
              kind: TimelineKind.agentMessage,
              text: 'running',
              turnId: 'turn-a',
            ),
          ],
          activeTurnStartedAtMillis: startedAt,
        ),
      );
      await _waitUntil(() => !harness.controller.state.loading);
      harness.controller.backToThreadList();
      harness.controller.openThread(_threadB);
      await _waitUntil(
        () =>
            harness.controller.state.activeThread?.id == _threadB.id &&
            !harness.controller.state.loading,
      );
      harness.controller.backToThreadList();
      harness.controller.openThread(_threadAActive);
      await _waitUntil(
        () =>
            harness.controller.state.activeThread?.id == _threadA.id &&
            !harness.controller.state.loading,
      );
      expect(harness.controller.state.turnTiming?.startedAtMillis, startedAt);
      expect(harness.controller.state.running, isTrue);
      expect(agent.resumeCalls.where((id) => id == _threadA.id).length, 1);
    },
  );

  test(
    'revalidation left mid-flight cannot revive an older reuse proof',
    () async {
      final agent = _ReusableResumeAgent(threads: const [_threadA]);
      final harness = await _createHarness(agent);
      final first = agent.gateNextResume(_threadA.id);
      harness.controller.openThread(_threadA);
      await _waitUntil(() => agent.resumeCalls.isNotEmpty);
      first.complete(
        const AgentSession(
          thread: _threadA,
          timeline: [
            TimelineEntry(
              id: 'm',
              kind: TimelineKind.agentMessage,
              text: 'old history',
            ),
          ],
        ),
      );
      await _waitUntil(() => !harness.controller.state.loading);
      harness.controller.backToThreadList();
      agent.reusable = false;
      final revalidation = agent.gateNextResume(_threadA.id);
      harness.controller.openThread(_threadA);
      await _waitUntil(() => agent.resumeCalls.length == 2);
      harness.controller.backToThreadList();
      agent.reusable = true;
      revalidation.complete(
        const AgentSession(
          thread: _threadA,
          timeline: [
            TimelineEntry(
              id: 'm',
              kind: TimelineKind.agentMessage,
              text: 'new history',
            ),
          ],
        ),
      );
      await _drainAsyncWork();
      final last = agent.gateNextResume(_threadA.id);
      harness.controller.openThread(_threadA);
      await _waitUntil(() => agent.resumeCalls.length == 3);
      last.complete(const AgentSession(thread: _threadA, timeline: []));
      await _waitUntil(() => !harness.controller.state.loading);
    },
  );

  for (final wrongThread in [false, true]) {
    test(
      'disk preview rejects ${wrongThread ? 'another thread' : 'another provider'}',
      () async {
        final snapshots = _SnapshotStore();
        final agent = _ResumeAgent(threads: const [_threadA]);
        final harness = await _createHarness(agent, snapshots: snapshots);
        final resume = agent.gateNextResume(_threadA.id);
        harness.controller.openThread(_threadA);
        await _waitUntil(() => snapshots.reads.isNotEmpty);
        snapshots.reads.first.complete(
          ThreadSessionSnapshot(
            thread: wrongThread
                ? _threadB
                : _threadA.copyWith(modelProvider: 'different'),
            timeline: const [
              TimelineEntry(
                id: 'old',
                kind: TimelineKind.agentMessage,
                text: 'must not leak',
              ),
            ],
            savedAtEpochMillis: DateTime.now().millisecondsSinceEpoch,
          ),
        );
        await _drainAsyncWork();
        expect(harness.controller.state.timeline, isEmpty);
        expect(harness.controller.state.loading, isTrue);
        resume.complete(const AgentSession(thread: _threadA, timeline: []));
        await _waitUntil(() => !harness.controller.state.loading);
      },
    );
  }

  test(
    'memory snapshot after connection generation changes must resume',
    () async {
      final agent = _ReusableResumeAgent(threads: const [_threadA]);
      final harness = await _createHarness(agent);
      final first = agent.gateNextResume(_threadA.id);
      harness.controller.openThread(_threadA);
      await _waitUntil(() => agent.resumeCalls.isNotEmpty);
      first.complete(
        const AgentSession(
          thread: _threadA,
          timeline: [
            TimelineEntry(
              id: 'm',
              kind: TimelineKind.agentMessage,
              text: 'before reconnect',
            ),
          ],
        ),
      );
      await _waitUntil(() => !harness.controller.state.loading);
      harness.controller.backToThreadList();
      agent.remoteGeneration++;
      final second = agent.gateNextResume(_threadA.id);
      harness.controller.openThread(_threadA);
      await _waitUntil(() => agent.resumeCalls.length == 2);
      expect(harness.controller.state.loading, isTrue);
      expect(harness.controller.state.timeline.single.text, 'before reconnect');
      second.complete(const AgentSession(thread: _threadA, timeline: []));
      await _waitUntil(() => !harness.controller.state.loading);
    },
  );

  test(
    'rapid leave and reopen shares pending fetch and keeps latest route',
    () async {
      final agent = _ResumeAgent(threads: const [_threadA, _threadB]);
      final harness = await _createHarness(agent);
      final resume = agent.gateNextResume(_threadA.id);
      harness.controller.openThread(_threadA);
      await _waitUntil(() => agent.resumeCalls.length == 1);
      for (var i = 0; i < 3; i++) {
        harness.controller.backToThreadList();
        harness.controller.openThread(_threadA);
        await _drainAsyncWork();
      }
      expect(agent.resumeCalls, [_threadA.id]);
      resume.complete(
        const AgentSession(
          thread: _threadA,
          timeline: [
            TimelineEntry(
              id: 'answer',
              kind: TimelineKind.agentMessage,
              text: 'latest',
            ),
          ],
        ),
      );
      await _waitUntil(() => !harness.controller.state.loading);
      expect(harness.controller.state.screen, AppScreen.work);
      expect(harness.controller.state.timeline.single.text, 'latest');
    },
  );

  test(
    'reopening an active turn does not restart its completed compaction notice',
    () async {
      final agent = _ResumeAgent(threads: const [_threadAActive]);
      final harness = await _createHarness(agent);
      final first = agent.gateNextResume(_threadA.id);
      harness.controller.openThread(_threadAActive);
      await _waitUntil(() => agent.resumeCalls.length == 1);
      first.complete(const AgentSession(thread: _threadAActive, timeline: []));
      await _waitUntil(() => !harness.controller.state.loading);
      for (final method in ['item/started', 'item/completed']) {
        agent.emit(
          _notificationWithParams(method, {
            'threadId': _threadA.id,
            'turnId': 'turn-a',
            'item': {'id': 'compact-a', 'type': 'contextCompaction'},
          }),
        );
      }
      await _drainAsyncWork();
      expect(harness.controller.state.timeline.single.status, 'completed');
      expect(harness.controller.state.running, isTrue);
      for (var reopen = 0; reopen < 2; reopen++) {
        harness.controller.backToThreadList();
        final resume = agent.gateNextResume(_threadA.id);
        harness.controller.openThread(_threadAActive);
        await _waitUntil(() => agent.resumeCalls.length == reopen + 2);
        resume.complete(
          AgentSession(
            thread: _threadAActive,
            timeline: CodexPayloadParser.parseTimeline({
              'turns': [
                {
                  'id': 'turn-a',
                  'status': 'inProgress',
                  'items': [
                    {'id': 'compact-a', 'type': 'contextCompaction'},
                  ],
                },
              ],
            }),
          ),
        );
        await _waitUntil(() => !harness.controller.state.loading);
        expect(harness.controller.state.running, isTrue);
        expect(harness.controller.state.timeline.single.status, 'completed');
        expect(harness.controller.state.timeline.single.text, '历史：上下文已压缩');
      }
    },
  );

  test(
    'projected item cache avoids another fetch and includes background output',
    () async {
      final agent = _ReusableResumeAgent(threads: const [_threadAActive]);
      final harness = await _createHarness(agent);
      final resume = agent.gateNextResume(_threadA.id);
      harness.controller.openThread(_threadAActive);
      await _waitUntil(() => agent.resumeCalls.isNotEmpty);
      resume.complete(
        const AgentSession(
          thread: _threadAActive,
          itemsView: 'items',
          nextTurnsCursor: 'mobile-items-v1:older',
          timeline: [
            TimelineEntry(
              id: 'answer',
              kind: TimelineKind.agentMessage,
              text: 'hello',
              turnId: 'turn-a',
            ),
          ],
        ),
      );
      await _waitUntil(() => !harness.controller.state.loading);
      harness.controller.backToThreadList();
      agent.emit(
        _notificationWithParams('item/agentMessage/delta', {
          'threadId': _threadA.id,
          'turnId': 'turn-a',
          'itemId': 'answer',
          'delta': ' world',
        }),
      );
      await _drainAsyncWork();
      harness.controller.openThread(_threadAActive);
      await _waitUntil(() => harness.controller.state.screen == AppScreen.work);
      await _waitUntil(() => !harness.controller.state.loading);
      expect(harness.controller.state.loading, isFalse);
      expect(agent.resumeCalls, [_threadA.id]);
      expect(harness.controller.state.timeline.single.text, 'hello world');
      expect(
        harness.controller.state.olderTurnsCursor,
        'mobile-items-v1:older',
      );
      expect(harness.controller.state.running, isTrue);
      // Loss of the actual subscription forces verification even with a snapshot.
      harness.controller.backToThreadList();
      agent.reusable = false;
      final recheck = agent.gateNextResume(_threadA.id);
      harness.controller.openThread(_threadAActive);
      await _waitUntil(() => agent.resumeCalls.length == 2);
      expect(harness.controller.state.loading, isTrue);
      recheck.complete(
        AgentSession(
          thread: _threadA.copyWith(isExternallyOwned: true),
          timeline: const [],
        ),
      );
      await _waitUntil(() => !harness.controller.state.loading);
      expect(harness.controller.state.isThreadReadOnly, isTrue);
    },
  );

  test(
    'pre-upgrade disk tail recovers a cursor and remembers the true start',
    () async {
      final snapshots = _SnapshotStore();
      final agent = _ReusableResumeAgent(threads: const [_threadA]);
      final controller = (await _createHarness(
        agent,
        snapshots: snapshots,
      )).controller;
      final rows = [
        for (var i = 0; i < 5; i++)
          TimelineEntry(
            id: 'row-$i',
            turnId: 'same-turn',
            kind: TimelineKind.agentMessage,
            text: 'row $i',
          ),
      ];
      final resume = agent.gateNextResume(_threadA.id);
      controller.openThread(_threadA);
      await _waitUntil(
        () => snapshots.reads.isNotEmpty && agent.resumeCalls.isNotEmpty,
      );
      snapshots.reads.single.complete(
        ThreadSessionSnapshot(
          thread: _threadA,
          timeline: rows.sublist(1),
          savedAtEpochMillis: DateTime.now().millisecondsSinceEpoch,
        ),
      );
      await _waitUntil(() => controller.state.timeline.length == 4);
      expect(controller.state.loading, isTrue);
      resume.complete(
        AgentSession(
          thread: _threadA,
          timeline: rows.sublist(3),
          itemsView: 'items',
          nextTurnsCursor: 'mobile-items-v1:before-3',
        ),
      );
      await _waitUntil(() => !controller.state.loading);
      expect(controller.state.olderTurnsCursor, 'mobile-items-v1:before-3');
      agent
          .gateNextOlderTurns(_threadA.id)
          .complete(
            AgentTurnsPage(timeline: rows.take(3).toList(), itemsView: 'items'),
          );
      await controller.loadOlderTurns();
      expect(controller.state.timeline, rows);
      controller.backToThreadList();
      expect(snapshots.writes.last.reachedHistoryStart, isTrue);
      controller.openThread(_threadA);
      await _waitUntil(
        () =>
            controller.state.activeThread != null && !controller.state.loading,
      );
      expect(controller.state.timeline, rows);
      expect(controller.state.olderTurnsCursor, isNull);
      expect(agent.resumeCalls, hasLength(1));
      expect(agent.olderCalls, hasLength(1));
    },
  );

  test(
    'disk snapshot paints before server but cannot unlock or replace fresh reply',
    () async {
      final snapshots = _SnapshotStore();
      final agent = _ResumeAgent(threads: const [_threadA, _threadB]);
      final harness = await _createHarness(agent, snapshots: snapshots);
      final resume = agent.gateNextResume(_threadA.id);
      harness.controller.openThread(_threadA);
      await _waitUntil(() => snapshots.reads.length == 1);
      snapshots.reads.single.complete(
        ThreadSessionSnapshot(
          thread: _threadA,
          timeline: const [
            TimelineEntry(
              id: 'saved-compaction',
              kind: TimelineKind.notice,
              text: '上下文已压缩',
            ),
            TimelineEntry(
              id: 'saved',
              kind: TimelineKind.agentMessage,
              text: 'cached',
            ),
          ],
          savedAtEpochMillis: DateTime.now().millisecondsSinceEpoch,
        ),
      );
      await _waitUntil(() => harness.controller.state.timeline.isNotEmpty);
      expect(harness.controller.state.loading, isTrue);
      expect(harness.controller.state.timeline.first.text, '历史：上下文已压缩');
      expect(harness.controller.state.approvalQueue, isEmpty);
      resume.complete(
        AgentSession(
          thread: _threadA.copyWith(isExternallyOwned: true),
          timeline: const [
            TimelineEntry(
              id: 'saved',
              kind: TimelineKind.agentMessage,
              text: 'fresh',
            ),
          ],
        ),
      );
      await _waitUntil(() => !harness.controller.state.loading);
      expect(harness.controller.state.isThreadReadOnly, isTrue);
      expect(harness.controller.state.timeline.single.text, 'fresh');

      harness.controller.backToThreadList();
      final next = agent.gateNextResume(_threadB.id);
      harness.controller.openThread(_threadB);
      await _waitUntil(() => snapshots.reads.length == 2);
      next.complete(
        const AgentSession(
          thread: _threadB,
          timeline: [
            TimelineEntry(
              id: 'new',
              kind: TimelineKind.agentMessage,
              text: 'new server data',
            ),
          ],
        ),
      );
      await _waitUntil(() => !harness.controller.state.loading);
      snapshots.reads.last.complete(
        ThreadSessionSnapshot(
          thread: _threadB,
          timeline: const [
            TimelineEntry(
              id: 'old',
              kind: TimelineKind.agentMessage,
              text: 'old disk',
            ),
          ],
          savedAtEpochMillis: DateTime.now().millisecondsSinceEpoch,
        ),
      );
      await _drainAsyncWork();
      expect(harness.controller.state.timeline.single.text, 'new server data');
    },
  );

  test(
    'disk read finishing after navigation cannot paint another thread',
    () async {
      final snapshots = _SnapshotStore();
      final agent = _ResumeAgent(threads: const [_threadA, _threadB]);
      final harness = await _createHarness(agent, snapshots: snapshots);
      final resume = agent.gateNextResume(_threadA.id);
      harness.controller.openThread(_threadA);
      await _waitUntil(() => snapshots.reads.isNotEmpty);
      harness.controller.backToThreadList();
      harness.controller.openThread(_threadB);
      await _waitUntil(
        () => harness.controller.state.activeThread?.id == _threadB.id,
      );
      snapshots.reads.first.complete(
        ThreadSessionSnapshot(
          thread: _threadA,
          timeline: const [
            TimelineEntry(
              id: 'old',
              kind: TimelineKind.agentMessage,
              text: 'wrong thread',
            ),
          ],
          savedAtEpochMillis: 0,
        ),
      );
      resume.complete(const AgentSession(thread: _threadA, timeline: []));
      await _drainAsyncWork();
      expect(harness.controller.state.activeThread?.id, _threadB.id);
      expect(
        harness.controller.state.timeline.any((e) => e.text == 'wrong thread'),
        isFalse,
      );
      for (final read in snapshots.reads) {
        if (!read.isCompleted) read.complete(null);
      }
    },
  );
  test('double tapping a conversation starts only one resume', () async {
    final agent = _ResumeAgent(threads: const [_threadA, _threadB]);
    final harness = await _createHarness(agent);
    final resume = agent.gateNextResume(_threadA.id);
    harness.controller.openThread(_threadA);
    harness.controller.openThread(_threadA);
    await _waitUntil(() => agent.resumeCalls.isNotEmpty);
    harness.controller.openThread(_threadA);
    await Future<void>.delayed(Duration.zero);
    expect(agent.resumeCalls, [_threadA.id]);
    expect(harness.controller.state.loading, isTrue);
    resume.complete(const AgentSession(thread: _threadA, timeline: []));
    await _waitUntil(() => !harness.controller.state.loading);
    expect(harness.controller.state.screen, AppScreen.work);
    expect(harness.controller.state.activeThread?.id, _threadA.id);
  });

  test(
    'opening during initial runtime preparation waits without failing',
    () async {
      final diagnostics = _TimingLogger();
      final agent = _RuntimeResumeAgent(threads: const [_threadA, _threadB]);
      agent.inspectGate = Completer<void>();
      final harness = await _createHarness(
        agent,
        waitForAgent: false,
        diagnostics: diagnostics,
      );
      await _waitUntil(() => agent.inspectCalls == 1);
      harness.controller.openThread(_threadA);
      await _waitUntil(() => harness.controller.state.screen == AppScreen.work);
      expect(harness.controller.state.loading, isTrue);
      expect(harness.controller.state.error, isNull);
      expect(agent.resumeCalls, isEmpty);
      agent.inspectGate!.complete();
      await _waitUntil(() => !harness.controller.state.loading);
      expect(harness.controller.state.screen, AppScreen.work);
      expect(harness.controller.state.activeThread?.id, _threadA.id);
      expect(harness.controller.state.error, isNull);
      expect(agent.resumeCalls, [_threadA.id]);
      expect(
        diagnostics.finished('thread_lane_wait').single,
        contains('status=success'),
      );
    },
  );

  test('rapid selection keeps only the latest navigation target', () async {
    final agent = _ResumeAgent(threads: const [_threadA, _threadB]);
    final harness = await _createHarness(agent);
    final resume = agent.gateNextResume(_threadB.id);
    harness.controller.openThread(_threadA);
    harness.controller.openThread(_threadB);
    await _waitUntil(() => agent.resumeCalls.isNotEmpty);
    expect(agent.resumeCalls, [_threadB.id]);
    expect(harness.controller.state.activeThread?.id, _threadB.id);
    expect(harness.controller.state.screen, AppScreen.work);
    resume.complete(const AgentSession(thread: _threadB, timeline: []));
    await _waitUntil(() => !harness.controller.state.loading);
    expect(harness.controller.state.screen, AppScreen.work);
    expect(harness.controller.state.activeThread?.id, _threadB.id);
  });

  test(
    'leaving before an open starts never reopens the conversation',
    () async {
      final agent = _ResumeAgent(threads: const [_threadA, _threadB]);
      final harness = await _createHarness(agent);
      harness.controller.openThread(_threadA);
      harness.controller.backToThreadList();
      await Future<void>.delayed(Duration.zero);
      expect(agent.resumeCalls, isEmpty);
      expect(harness.controller.state.screen, AppScreen.threads);
    },
  );

  for (final failList in [false, true]) {
    test(
      'list refresh does not block or unlock a pending resume; fail=$failList',
      () async {
        final agent = _RuntimeResumeAgent(threads: const [_threadA, _threadB]);
        final harness = await _createHarness(agent);
        expect(agent.inspectCalls, 1);
        harness.controller.openThread(_threadA);
        await _waitUntil(
          () =>
              harness.controller.state.screen == AppScreen.work &&
              !harness.controller.state.loading,
        );
        harness.controller.backToThreadList();
        if (failList) {
          await harness.controller.refreshThreads(silent: true);
        }
        agent.listGate = Completer<AgentThreadPage>();
        final refresh = harness.controller.refreshThreads();
        if (failList) {
          await _waitUntil(() => harness.controller.state.loading);
        }
        final resume = agent.gateNextResume(_threadB.id);
        harness.controller.openThread(_threadB);
        await _waitUntil(() => agent.resumeCalls.contains(_threadB.id));
        expect(
          agent.inspectCalls,
          1,
          reason: 'refresh must reuse the live runtime',
        );
        expect(harness.controller.state.loading, isTrue);
        if (failList) {
          agent.listGate!.completeError(StateError('list failed'));
        } else {
          agent.listGate!.complete(AgentThreadPage(threads: agent.threads));
        }
        await refresh;
        expect(
          harness.controller.state.loading,
          isTrue,
          reason: 'list completion must not enable the composer before resume',
        );
        expect(harness.controller.state.activeThread?.id, _threadB.id);
        expect(harness.controller.state.diagnostic, isNull);
        expect(harness.controller.state.error, isNull);
        resume.complete(const AgentSession(thread: _threadB, timeline: []));
        await _waitUntil(() => !harness.controller.state.loading);
        expect(harness.controller.state.screen, AppScreen.work);
        expect(harness.controller.state.error, isNull);
      },
    );
  }

  test(
    'confirmed ownership remains read only when history cannot be read',
    () async {
      final agent = _ResumeAgent(threads: const [_threadA, _threadB]);
      final harness = await _createHarness(agent);
      final first = agent.gateNextResume(_threadA.id);
      harness.controller.openThread(_threadA);
      await _waitUntil(() => harness.controller.state.loading);
      first.complete(
        const AgentSession(
          thread: _threadA,
          timeline: [
            TimelineEntry(
              id: 'cached',
              kind: TimelineKind.agentMessage,
              text: 'Cached history',
            ),
          ],
        ),
      );
      await _waitUntil(() => !harness.controller.state.loading);
      harness.controller.backToThreadList();
      final blocked = agent.gateNextResume(_threadA.id);
      harness.controller.openThread(_threadA);
      await _waitUntil(() => harness.controller.state.loading);
      blocked.completeError(
        CodexThreadOwnedException(
          threadId: _threadA.id,
          ownershipError: const CodexRpcException(
            id: CodexRequestId.number(42),
            generation: 1,
            error: CodexRpcError(
              code: -32600,
              message: 'thread thread-a already has an active writer',
            ),
          ),
          readError: StateError('history unavailable'),
        ),
      );
      await _waitUntil(() => !harness.controller.state.loading);
      expect(harness.controller.state.isThreadReadOnly, isTrue);
      expect(harness.controller.state.timeline.single.text, 'Cached history');
      expect(harness.controller.state.error, isNull);
      expect(harness.controller.state.diagnostic, contains('无法读取最新内容'));
    },
  );

  test(
    'occupied threads preserve history and reject all work mutations',
    () async {
      final occupied = _threadAActive.copyWith(isExternallyOwned: true);
      final agent = _ResumeAgent(threads: [occupied, _threadB]);
      final draftKey = threadPreferenceKey(
        _profile.id,
        AgentKind.codex,
        occupied.id,
      );
      final harness = await _createHarness(
        agent,
        storedProfiles: StoredProfiles(
          profiles: const [_profile],
          selectedProfileId: _profile.id,
          composerDrafts: {draftKey: 'Keep my draft'},
        ),
      );
      final resume = agent.gateNextResume(occupied.id);
      harness.controller.openThread(_threadA);
      await _waitUntil(() => harness.controller.state.loading);
      resume.complete(
        AgentSession(
          thread: occupied,
          timeline: const [
            TimelineEntry(
              id: 'answer',
              kind: TimelineKind.agentMessage,
              text: 'History from the other app',
              turnId: 'turn-a',
            ),
          ],
        ),
      );
      await _waitUntil(() => !harness.controller.state.loading);

      final controller = harness.controller;
      expect(controller.state.screen, AppScreen.work);
      expect(controller.state.isThreadReadOnly, isTrue);
      expect(controller.state.running, isTrue);
      expect(
        controller.state.timeline.single.text,
        'History from the other app',
      );
      controller.setComposerDraft('must not replace draft');
      controller.selectThreadModel('must-not-select');
      await controller.selectApprovalMode(ApprovalMode.fullAccess);
      await controller.sendMessage(text: 'must not send');
      await controller.stopMessage();
      await controller.compactActiveThread();
      await controller.rollbackActiveThread();
      await controller.archiveActiveThread();
      await controller.renameActiveThread('must not rename');
      await controller.reviewChanges();
      await controller.setActiveGoal('must not set goal');
      await controller.answerApproval(true);
      expect(controller.state.composerDraft, 'Keep my draft');
      expect(
        controller.state.timeline.single.text,
        'History from the other app',
      );
      expect(controller.state.selectedModel, isNull);
      expect(controller.state.approvalMode, ApprovalMode.requestApproval);
      expect(controller.state.error, isNull);
      expect(controller.state.running, isTrue);
      expect(controller.state.activeThread!.title, _threadA.title);
      expect(controller.state.submitting, isFalse);
    },
  );

  test(
    'occupied retry stays locked until a successful resume and preserves draft',
    () async {
      final occupied = _threadA.copyWith(isExternallyOwned: true);
      final agent = _ResumeAgent(threads: [occupied, _threadB]);
      final draftKey = threadPreferenceKey(
        _profile.id,
        AgentKind.codex,
        occupied.id,
      );
      final harness = await _createHarness(
        agent,
        storedProfiles: StoredProfiles(
          profiles: const [_profile],
          selectedProfileId: _profile.id,
          composerDrafts: {draftKey: 'Unsent draft'},
        ),
      );
      final controller = harness.controller;
      controller.openThread(_threadA);
      await _waitUntil(
        () =>
            controller.state.screen == AppScreen.work &&
            !controller.state.loading,
      );
      expect(controller.state.isThreadReadOnly, isTrue);
      final blocked = agent.gateNextResume(occupied.id);
      await controller.retryActiveThread();
      expect(controller.state.loading, isTrue);
      expect(controller.state.isThreadReadOnly, isTrue);
      blocked.complete(AgentSession(thread: occupied, timeline: const []));
      await _waitUntil(() => !controller.state.loading);
      expect(controller.state.isThreadReadOnly, isTrue);

      final released = agent.gateNextResume(occupied.id);
      await controller.retryActiveThread();
      await controller.retryActiveThread();
      expect(controller.state.isThreadReadOnly, isTrue);
      released.complete(const AgentSession(thread: _threadA, timeline: []));
      await _waitUntil(() => !controller.state.loading);
      expect(controller.state.isThreadReadOnly, isFalse);
      expect(controller.state.composerDraft, 'Unsent draft');
      controller.backToThreadList();
      final inspect = agent.gateNextResume(occupied.id);
      controller.openThread(_threadA);
      await _waitUntil(() => controller.state.loading);
      expect(controller.state.isThreadReadOnly, isFalse);
      inspect.complete(const AgentSession(thread: _threadA, timeline: []));
      await _waitUntil(() => !controller.state.loading);
    },
  );

  test(
    'occupied thread waits for periodic refresh and stops reading after leaving',
    () async {
      final occupied = _threadAActive.copyWith(isExternallyOwned: true);
      final agent = _ResumeAgent(threads: [occupied, _threadB]);
      final harness = await _createHarness(agent);
      final resume = agent.gateNextResume(occupied.id);
      harness.controller.openThread(_threadA);
      await _waitUntil(() => harness.controller.state.loading);
      resume.complete(
        AgentSession(
          thread: occupied,
          timeline: [
            TimelineEntry(
              id: 'before-refresh',
              kind: TimelineKind.agentMessage,
              text: '旧进度',
            ),
          ],
        ),
      );
      await _waitUntil(() => !harness.controller.state.loading);
      expect(harness.controller.state.isThreadReadOnly, isTrue);
      await _drainAsyncWork();
      // No duplicate cold preview. Periodic refresh still waits.
      expect(agent.readCalls, isEmpty);
      agent.readCalls.clear();
      expect(harness.controller.state.timeline.single.text, '旧进度');

      agent.readSessions[occupied.id] = AgentSession(
        thread: occupied.copyWith(updatedAt: 11),
        timeline: [
          TimelineEntry(
            id: 'after-refresh',
            kind: TimelineKind.agentMessage,
            text: '新进度',
          ),
        ],
      );
      await Future<void>.delayed(const Duration(milliseconds: 2200));
      expect(agent.readCalls, [occupied.id]);
      expect(harness.controller.state.timeline.single.text, '新进度');

      await Future<void>.delayed(const Duration(milliseconds: 2200));
      expect(agent.readCalls, [occupied.id, occupied.id]);
      harness.controller.backToThreadList();
      await Future<void>.delayed(const Duration(milliseconds: 2200));
      expect(agent.readCalls, [occupied.id, occupied.id]);
      expect(harness.controller.state.screen, AppScreen.threads);
    },
  );

  test('late occupied retry never locks the next conversation', () async {
    final occupied = _threadA.copyWith(isExternallyOwned: true);
    final agent = _ResumeAgent(threads: [occupied, _threadB]);
    final harness = await _createHarness(agent);
    final controller = harness.controller;
    controller.openThread(occupied);
    await _waitUntil(
      () =>
          controller.state.screen == AppScreen.work &&
          !controller.state.loading,
    );
    final retry = agent.gateNextResume(occupied.id);
    await controller.retryActiveThread();
    controller.backToThreadList();
    controller.openThread(_threadB);
    await _waitUntil(
      () =>
          controller.state.activeThread?.id == _threadB.id &&
          !controller.state.loading,
    );
    retry.complete(AgentSession(thread: occupied, timeline: const []));
    await _drainAsyncWork();
    expect(controller.state.activeThread!.id, _threadB.id);
    expect(controller.state.isThreadReadOnly, isFalse);
  });

  test(
    'list appears before slow models and repeated entry shares models',
    () async {
      final agent = _TimedLoadAgent(threads: const [_threadA, _threadB]);
      final harness = await _createHarness(agent, waitForAgent: false);
      await _waitUntil(
        () =>
            harness.controller.state.threads.length == 2 &&
            !harness.controller.state.loading &&
            agent.modelCalls == 1,
      );
      expect(agent.models.isCompleted, isFalse);
      await harness.controller.ensureActiveAgent();
      expect(agent.listThreadsCount, 1);
      expect(agent.modelCalls, 1);
      harness.controller.openThread(_threadA);
      await _waitUntil(() => harness.controller.state.screen == AppScreen.work);
      agent.models.complete(const []);
      await _waitUntil(
        () => harness.controller.state.agentModelLists.isNotEmpty,
      );
      expect(harness.controller.state.screen, AppScreen.work);
    },
  );

  test('returning to the list silently refreshes thread recency', () async {
    final agent = _ResumeAgent(threads: const [_threadA, _threadB]);
    final harness = await _createHarness(agent);
    expect(agent.listThreadsCount, 1);
    expect(harness.controller.state.threads.map((thread) => thread.id), [
      'thread-b',
      'thread-a',
    ]);

    harness.controller.openThread(_threadA);
    await _waitUntil(
      () =>
          harness.controller.state.screen == AppScreen.work &&
          !harness.controller.state.loading,
    );
    agent.threads = const [
      AgentThread(
        id: 'thread-a',
        title: 'Thread A',
        preview: 'Updated preview',
        source: 'appServer',
        status: 'idle',
        updatedAt: 30,
      ),
      _threadB,
    ];

    harness.controller.backToThreadList();

    expect(harness.controller.state.screen, AppScreen.threads);
    expect(harness.controller.state.loading, isFalse);
    expect(harness.controller.state.threads, isNotEmpty);
    await _waitUntil(
      () =>
          agent.listThreadsCount == 2 &&
          harness.controller.state.threads.first.updatedAt == 30,
    );
    expect(harness.controller.state.threads.first.preview, 'Updated preview');
    harness.controller.openThread(_threadA);
    await _waitUntil(
      () =>
          harness.controller.state.screen == AppScreen.work &&
          !harness.controller.state.loading,
    );
    harness.controller.backToThreadList();
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(agent.listThreadsCount, 2);
    await harness.controller.refreshThreads(silent: true);
    expect(
      agent.listThreadsCount,
      3,
      reason: 'manual refresh bypasses return throttle',
    );
  });

  test('connection loss replays a buffered terminal event', () async {
    final agent = _ResumeAgent(threads: const [_threadAActive, _threadB]);
    final harness = await _createHarness(agent);
    final resume = agent.gateNextResume(_threadA.id);

    harness.controller.openThread(_threadAActive);
    await _waitUntil(
      () =>
          harness.controller.state.activeThread?.id == _threadA.id &&
          harness.controller.state.loading,
    );
    agent.emit(
      _notification(
        'turn/completed',
        threadId: _threadA.id,
        turnId: 'turn-a',
        sequence: 11,
      ),
    );

    final reconnectResume = agent.gateNextResume(_threadA.id);
    resume.completeError(StateError('channel closed'));
    agent.emitLoss('Codex channel closed');
    await _waitUntil(
      () =>
          harness.controller.state.loading &&
          harness.controller.state.activeThread?.status == 'idle',
    );

    expect(harness.controller.state.running, isFalse);
    expect(harness.controller.state.activeTurnId, isNull);
    expect(harness.controller.state.activeThread?.status, 'idle');

    reconnectResume.complete(
      const AgentSession(
        thread: _threadA,
        timeline: <TimelineEntry>[],
        responseSequence: 11,
      ),
    );
    await _waitUntil(() => !harness.controller.state.loading);
    expect(harness.controller.state.running, isFalse);
  });

  test(
    'returning to the list replays and caches buffered completion',
    () async {
      final agent = _ResumeAgent(threads: const [_threadAActive, _threadB]);
      final harness = await _createHarness(agent);
      final firstResume = agent.gateNextResume(_threadA.id);

      harness.controller.openThread(_threadAActive);
      await _waitUntil(() => harness.controller.state.loading);
      agent.emit(
        _notification(
          'turn/completed',
          threadId: _threadA.id,
          turnId: 'turn-a',
          sequence: 8,
        ),
      );
      harness.controller.backToThreadList();

      expect(harness.controller.state.screen, AppScreen.threads);
      expect(
        harness.controller.state.threads
            .singleWhere((thread) => thread.id == _threadA.id)
            .status,
        'idle',
      );

      firstResume.complete(
        const AgentSession(
          thread: _threadAActive,
          timeline: <TimelineEntry>[],
          responseSequence: 7,
        ),
      );
      await _drainAsyncWork();

      final nextResume = agent.gateNextResume(_threadA.id);
      harness.controller.openThread(_threadA);
      await _waitUntil(
        () =>
            harness.controller.state.activeThread?.id == _threadA.id &&
            harness.controller.state.loading,
      );

      expect(harness.controller.state.activeThread?.status, 'idle');
      expect(harness.controller.state.running, isFalse);
      nextResume.complete(const AgentSession(thread: _threadA, timeline: []));
    },
  );

  test('an older A resume cannot overwrite a newer A cache entry', () async {
    final agent = _ResumeAgent(threads: const [_threadA, _threadB]);
    final harness = await _createHarness(agent);
    final oldA = agent.gateNextResume(_threadA.id);
    harness.controller.openThread(_threadA);
    await _waitUntil(() => harness.controller.state.loading);

    final pendingB = agent.gateNextResume(_threadB.id);
    harness.controller.openThread(_threadB);
    await _waitUntil(
      () =>
          harness.controller.state.activeThread?.id == _threadB.id &&
          harness.controller.state.loading,
    );

    final newA = agent.gateNextResume(_threadA.id);
    // Same-generation A requests are now shared. Simulate a replacement
    // transport to retain coverage for a truly obsolete A response.
    agent.remoteGeneration++;
    harness.controller.openThread(_threadA);
    await _waitUntil(
      () =>
          harness.controller.state.activeThread?.id == _threadA.id &&
          harness.controller.state.loading,
    );
    newA.complete(
      const AgentSession(
        thread: _threadA,
        timeline: <TimelineEntry>[
          TimelineEntry(
            id: 'new',
            kind: TimelineKind.agentMessage,
            text: 'new A response',
            turnId: 'turn-new',
          ),
        ],
      ),
    );
    await _waitUntil(() => !harness.controller.state.loading);

    oldA.complete(
      const AgentSession(
        thread: _threadA,
        timeline: <TimelineEntry>[
          TimelineEntry(
            id: 'old',
            kind: TimelineKind.agentMessage,
            text: 'old A response',
            turnId: 'turn-old',
          ),
        ],
      ),
    );
    pendingB.complete(const AgentSession(thread: _threadB, timeline: []));
    await _drainAsyncWork();

    harness.controller.backToThreadList();
    final inspectCache = agent.gateNextResume(_threadA.id);
    harness.controller.openThread(_threadA);
    await _waitUntil(
      () =>
          harness.controller.state.activeThread?.id == _threadA.id &&
          harness.controller.state.loading,
    );

    expect(harness.controller.state.timeline.single.text, 'new A response');
    inspectCache.complete(const AgentSession(thread: _threadA, timeline: []));
  });

  test('completion after a snapshot sequence is retained in cache', () async {
    final agent = _ResumeAgent(threads: const [_threadAActive, _threadB]);
    final harness = await _createHarness(agent);
    final resume = agent.gateNextResume(_threadA.id);
    harness.controller.openThread(_threadAActive);
    await _waitUntil(() => harness.controller.state.loading);

    agent.emit(
      _notification(
        'turn/completed',
        threadId: _threadA.id,
        turnId: 'turn-a',
        sequence: 11,
      ),
    );
    resume.complete(
      const AgentSession(
        thread: _threadAActive,
        timeline: <TimelineEntry>[],
        responseSequence: 10,
      ),
    );
    await _waitUntil(() => !harness.controller.state.loading);
    expect(harness.controller.state.running, isFalse);
    final completedTiming = harness.controller.state.turnTiming;
    expect(completedTiming?.completedAtMillis, isNotNull);

    harness.controller.backToThreadList();
    final inspectCache = agent.gateNextResume(_threadA.id);
    harness.controller.openThread(_threadA);
    await _waitUntil(() => harness.controller.state.loading);

    expect(harness.controller.state.activeThread?.status, 'idle');
    expect(harness.controller.state.running, isFalse);
    expect(harness.controller.state.turnTiming, completedTiming);
    inspectCache.complete(const AgentSession(thread: _threadA, timeline: []));
  });

  test('restores a completed stopped timing after a cold start', () async {
    final storageKey = threadPreferenceKey(
      _profile.id,
      AgentKind.codex,
      _threadA.id,
    );
    const stoppedTiming = TurnTiming(
      threadId: 'thread-a',
      turnId: 'turn-stopped',
      startedAtMillis: 100,
      completedAtMillis: 200,
      stopped: true,
    );
    final agent = _ResumeAgent(threads: const [_threadA, _threadB]);
    final harness = await _createHarness(
      agent,
      storedProfiles: StoredProfiles(
        profiles: const [_profile],
        selectedProfileId: _profile.id,
        completedTurnTimings: {storageKey: stoppedTiming},
      ),
    );
    final resume = agent.gateNextResume(_threadA.id);

    harness.controller.openThread(_threadA);
    await _waitUntil(
      () =>
          harness.controller.state.activeThread?.id == _threadA.id &&
          harness.controller.state.loading,
    );

    expect(harness.controller.state.running, isFalse);
    expect(harness.controller.state.turnTiming, stoppedTiming);
    resume.complete(const AgentSession(thread: _threadA, timeline: []));
  });

  test('active resume rejects completed retained turn timing', () async {
    final agent = _ResumeAgent(threads: const [_threadAActive, _threadB]);
    final harness = await _createHarness(agent);
    final firstResume = agent.gateNextResume(_threadA.id);
    harness.controller.openThread(_threadAActive);
    await _waitUntil(() => harness.controller.state.loading);
    firstResume.complete(
      const AgentSession(thread: _threadAActive, timeline: []),
    );
    await _waitUntil(() => !harness.controller.state.loading);

    agent.emit(
      _notification('turn/completed', threadId: _threadA.id, turnId: 'turn-a'),
    );
    await _waitUntil(
      () => harness.controller.state.turnTiming?.completedAtMillis != null,
    );
    final completedTiming = harness.controller.state.turnTiming!;
    harness.controller.backToThreadList();

    const newTurnThread = AgentThread(
      id: 'thread-a',
      title: 'Thread A',
      source: 'appServer',
      status: 'active',
      activeTurnId: 'turn-new',
      updatedAt: 11,
    );
    final secondResume = agent.gateNextResume(_threadA.id);
    harness.controller.openThread(newTurnThread);
    await _waitUntil(() => harness.controller.state.loading);
    secondResume.complete(
      const AgentSession(thread: newTurnThread, timeline: []),
    );
    await _waitUntil(() => !harness.controller.state.loading);

    final resumedTiming = harness.controller.state.turnTiming;
    expect(resumedTiming, isNotNull);
    expect(resumedTiming!.turnId, 'turn-new');
    expect(resumedTiming.completedAtMillis, isNull);
    expect(resumedTiming, isNot(completedTiming));
  });

  test(
    'active resume overrides a non-stopped completed timing for the same turn',
    () async {
      final storageKey = threadPreferenceKey(
        _profile.id,
        AgentKind.codex,
        _threadA.id,
      );
      const staleTiming = TurnTiming(
        threadId: 'thread-a',
        turnId: 'turn-a',
        startedAtMillis: 100,
        completedAtMillis: 200,
      );
      final agent = _ResumeAgent(threads: const [_threadAActive, _threadB]);
      final harness = await _createHarness(
        agent,
        storedProfiles: StoredProfiles(
          profiles: const [_profile],
          selectedProfileId: _profile.id,
          completedTurnTimings: {storageKey: staleTiming},
        ),
      );
      final resume = agent.gateNextResume(_threadA.id);

      harness.controller.openThread(_threadAActive);
      await _waitUntil(() => harness.controller.state.loading);
      resume.complete(
        const AgentSession(thread: _threadAActive, timeline: <TimelineEntry>[]),
      );
      await _waitUntil(() => !harness.controller.state.loading);

      expect(harness.controller.state.running, isTrue);
      expect(harness.controller.state.activeTurnId, 'turn-a');
      expect(harness.controller.state.turnTiming?.completedAtMillis, isNull);
      expect(harness.controller.state.turnTiming?.stopped, isFalse);
    },
  );

  test(
    'active resume keeps an explicitly stopped timing settled for the same turn',
    () async {
      final storageKey = threadPreferenceKey(
        _profile.id,
        AgentKind.codex,
        _threadA.id,
      );
      const stoppedTiming = TurnTiming(
        threadId: 'thread-a',
        turnId: 'turn-a',
        startedAtMillis: 100,
        completedAtMillis: 200,
        stopped: true,
      );
      final agent = _ResumeAgent(threads: const [_threadAActive, _threadB]);
      final harness = await _createHarness(
        agent,
        storedProfiles: StoredProfiles(
          profiles: const [_profile],
          selectedProfileId: _profile.id,
          completedTurnTimings: {storageKey: stoppedTiming},
        ),
      );
      final resume = agent.gateNextResume(_threadA.id);

      harness.controller.openThread(_threadAActive);
      await _waitUntil(() => harness.controller.state.loading);
      resume.complete(
        const AgentSession(thread: _threadAActive, timeline: <TimelineEntry>[]),
      );
      await _waitUntil(() => !harness.controller.state.loading);

      expect(harness.controller.state.running, isFalse);
      expect(harness.controller.state.activeTurnId, isNull);
      expect(harness.controller.state.activeThread?.status, 'idle');
      expect(harness.controller.state.turnTiming, stoppedTiming);
    },
  );

  test('active resume rejects mismatched incomplete turn timing', () async {
    final agent = _ResumeAgent(threads: const [_threadAActive, _threadB]);
    final harness = await _createHarness(agent);
    final firstResume = agent.gateNextResume(_threadA.id);
    harness.controller.openThread(_threadAActive);
    await _waitUntil(() => harness.controller.state.loading);
    firstResume.complete(
      const AgentSession(thread: _threadAActive, timeline: []),
    );
    await _waitUntil(() => !harness.controller.state.loading);
    expect(harness.controller.state.turnTiming?.turnId, 'turn-a');
    expect(harness.controller.state.turnTiming?.completedAtMillis, isNull);
    harness.controller.backToThreadList();

    const newTurnThread = AgentThread(
      id: 'thread-a',
      title: 'Thread A',
      source: 'appServer',
      status: 'active',
      activeTurnId: 'turn-new',
      updatedAt: 11,
    );
    final secondResume = agent.gateNextResume(_threadA.id);
    harness.controller.openThread(newTurnThread);
    await _waitUntil(() => harness.controller.state.loading);
    secondResume.complete(
      const AgentSession(thread: newTurnThread, timeline: []),
    );
    await _waitUntil(() => !harness.controller.state.loading);

    expect(harness.controller.state.turnTiming?.turnId, 'turn-new');
    expect(harness.controller.state.turnTiming?.completedAtMillis, isNull);
  });

  test(
    'notLoaded resume replays a plan delta against the raw snapshot',
    () async {
      final agent = _ResumeAgent(threads: const [_threadA, _threadB]);
      final harness = await _createHarness(agent);
      final seed = agent.gateNextResume(_threadA.id);
      harness.controller.openThread(_threadA);
      await _waitUntil(() => harness.controller.state.loading);
      seed.complete(
        const AgentSession(
          thread: _threadA,
          timeline: <TimelineEntry>[
            TimelineEntry(
              id: 'plan',
              kind: TimelineKind.plan,
              text: 'cached ',
              turnId: 'turn-plan',
            ),
          ],
        ),
      );
      await _waitUntil(() => !harness.controller.state.loading);
      harness.controller.backToThreadList();

      final resume = agent.gateNextResume(_threadA.id);
      harness.controller.openThread(_threadA);
      await _waitUntil(() => harness.controller.state.loading);
      agent.emit(
        _notification(
          'item/plan/delta',
          threadId: _threadA.id,
          turnId: 'turn-plan',
          itemId: 'plan',
          delta: 'live',
          sequence: 9,
        ),
      );
      resume.complete(
        const AgentSession(
          thread: _threadA,
          timeline: <TimelineEntry>[],
          responseSequence: 10,
          turnIds: <String>['turn-plan'],
          itemsView: 'notLoaded',
        ),
      );
      await _waitUntil(() => !harness.controller.state.loading);

      expect(harness.controller.state.timeline.single.text, 'cached live');
    },
  );

  test('buffered completion without a turn id is published once', () async {
    final agent = _ResumeAgent(
      threads: const [
        AgentThread(
          id: 'thread-a',
          title: 'Thread A',
          source: 'appServer',
          status: 'active',
          updatedAt: 10,
        ),
        _threadB,
      ],
    );
    final harness = await _createHarness(agent);
    final completions = <TurnCompletion>[];
    final subscription = harness.controller.turnCompletions.listen(
      completions.add,
    );
    addTearDown(subscription.cancel);
    final resume = agent.gateNextResume(_threadA.id);
    harness.controller.openThread(agent.threads.first);
    await _waitUntil(() => harness.controller.state.loading);

    agent.emit(
      _notification('turn/completed', threadId: _threadA.id, sequence: 2),
    );
    resume.complete(
      AgentSession(
        thread: agent.threads.first,
        timeline: const <TimelineEntry>[],
        responseSequence: 1,
      ),
    );
    await _waitUntil(() => !harness.controller.state.loading);
    await _drainAsyncWork();

    expect(completions, hasLength(1));
    expect(completions.single.turnId, isEmpty);
  });

  test(
    'unlisted Codex completions check metadata only and only notify roots',
    () async {
      final agent = _RoleLookupAgent(threads: const [_threadA]);
      final harness = await _createHarness(agent);
      final completions = <TurnCompletion>[];
      final subscription = harness.controller.turnCompletions.listen(
        completions.add,
      );
      addTearDown(subscription.cancel);

      for (final threadId in ['child', 'main']) {
        agent.emit(
          _notification('turn/completed', threadId: threadId, turnId: 't'),
        );
        agent.emit(
          _notification('turn/completed', threadId: threadId, turnId: 't'),
        );
      }
      await _waitUntil(() => agent.lookups.length == 2);
      expect(completions, isEmpty);
      expect(agent.metadataCalls, ['child', 'main']);
      agent.lookups['child']!.complete(
        const AgentThread(id: 'child', source: 'subAgent'),
      );
      agent.lookups['main']!.complete(
        const AgentThread(id: 'main', title: 'Root title', source: 'vscode'),
      );
      await _drainAsyncWork();

      expect(completions.map((item) => item.threadId), ['main']);
      expect(completions.single.threadTitle, 'Root title');
      agent.emit(
        _notification('turn/completed', threadId: 'child', turnId: 'next'),
      );
      agent.emit(
        _notification('turn/completed', threadId: 'main', turnId: 'next'),
      );
      await _drainAsyncWork();
      expect(agent.metadataCalls, ['child', 'main']);
      expect(completions.map((item) => item.turnId), ['t', 'next']);
      expect(agent.resumeCalls, isEmpty);
      expect(agent.readCalls, isEmpty);
      expect(agent.olderCalls, isEmpty);
      expect(harness.controller.state.activeThread, isNull);
    },
  );

  test(
    'unresolved, mismatched and stale-generation Codex lookups are silent',
    () async {
      final agent = _RoleLookupAgent(threads: const [_threadA]);
      final harness = await _createHarness(agent);
      final completions = <TurnCompletion>[];
      final subscription = harness.controller.turnCompletions.listen(
        completions.add,
      );
      addTearDown(subscription.cancel);

      for (final id in ['unresolved', 'failed', 'mismatch', 'old']) {
        agent.emit(_notification('turn/completed', threadId: id, turnId: 't'));
      }
      await _waitUntil(() => agent.lookups.length == 4);
      agent.lookups['unresolved']!.complete(
        const AgentThread(id: 'unresolved', source: 'unknown'),
      );
      agent.lookups['failed']!.completeError(StateError('unavailable'));
      agent.lookups['mismatch']!.complete(
        const AgentThread(id: 'another', source: 'vscode'),
      );
      await _drainAsyncWork();
      agent.remoteGeneration++;
      agent.lookups['old']!.complete(
        const AgentThread(id: 'old', source: 'vscode'),
      );
      await _drainAsyncWork();
      expect(completions, isEmpty);
      expect(agent.resumeCalls, isEmpty);
      expect(agent.readCalls, isEmpty);
    },
  );

  test(
    'notifications received on the thread list update the cached transcript',
    () async {
      final agent = _ResumeAgent(threads: const [_threadA, _threadB]);
      final harness = await _createHarness(agent);
      final firstResume = agent.gateNextResume(_threadA.id);

      harness.controller.openThread(_threadA);
      await _waitUntil(
        () =>
            harness.controller.state.activeThread?.id == _threadA.id &&
            harness.controller.state.loading,
      );
      firstResume.complete(
        const AgentSession(
          thread: _threadA,
          timeline: <TimelineEntry>[
            TimelineEntry(
              id: 'item-a',
              kind: TimelineKind.agentMessage,
              text: '旧内容',
              turnId: 'turn-a',
            ),
          ],
          tokenUsage: TokenUsage(
            modelContextWindow: 1_000,
            last: TokenUsageBreakdown(totalTokens: 100),
            total: TokenUsageBreakdown(totalTokens: 100),
          ),
        ),
      );
      await _waitUntil(() => !harness.controller.state.loading);
      harness.controller.backToThreadList();

      agent.emit(
        _notificationWithParams('item/agentMessage/delta', <String, Object?>{
          'threadId': _threadA.id,
          'turnId': 'turn-a',
          'itemId': 'item-a',
          'delta': '，新内容',
        }),
      );
      agent.emit(
        _notificationWithParams('thread/tokenUsage/updated', <String, Object?>{
          'threadId': _threadA.id,
          'tokenUsage': <String, Object?>{
            'modelContextWindow': 1_000,
            'last': <String, Object?>{'totalTokens': 240},
            'total': <String, Object?>{'totalTokens': 240},
          },
        }),
      );
      await _drainAsyncWork();

      final nextResume = agent.gateNextResume(_threadA.id);
      harness.controller.openThread(_threadA);
      await _waitUntil(
        () =>
            harness.controller.state.activeThread?.id == _threadA.id &&
            harness.controller.state.loading,
      );
      expect(harness.controller.state.timeline.single.text, '旧内容，新内容');
      expect(harness.controller.state.tokenUsage?.last.totalTokens, 240);
      nextResume.complete(const AgentSession(thread: _threadA, timeline: []));
    },
  );

  test(
    're-entering a revised thread keeps a command completed on the list',
    () async {
      final agent = _ResumeAgent(threads: const [_threadAActive, _threadB]);
      final harness = await _createHarness(agent);
      final firstResume = agent.gateNextResume(_threadA.id);

      harness.controller.openThread(_threadAActive);
      await _waitUntil(() => harness.controller.state.loading);
      firstResume.complete(
        const AgentSession(
          thread: _threadAActive,
          timeline: <TimelineEntry>[
            TimelineEntry(
              id: 'command-1',
              kind: TimelineKind.command,
              command: 'flutter test',
              status: 'inProgress',
              turnId: 'turn-a',
            ),
          ],
          turnIds: <String>['turn-a'],
        ),
      );
      await _waitUntil(() => !harness.controller.state.loading);
      harness.controller.backToThreadList();

      agent.emit(
        _notificationWithParams('item/completed', <String, Object?>{
          'threadId': _threadA.id,
          'turnId': 'turn-a',
          'item': <String, Object?>{
            'id': 'command-1',
            'type': 'commandExecution',
            'command': 'flutter test',
            'status': 'completed',
            'aggregatedOutput': 'All tests passed',
          },
        }),
      );
      agent.emit(
        _notification(
          'turn/completed',
          threadId: _threadA.id,
          turnId: 'turn-a',
        ),
      );
      await _drainAsyncWork();

      const refreshedThread = AgentThread(
        id: 'thread-a',
        title: 'Thread A',
        source: 'appServer',
        status: 'idle',
        updatedAt: 11,
      );
      agent.threads = const <AgentThread>[refreshedThread, _threadB];
      final secondResume = agent.gateNextResume(_threadA.id);
      harness.controller.openThread(refreshedThread);
      await _waitUntil(() => harness.controller.state.loading);
      expect(
        harness.controller.state.timeline.single.kind,
        TimelineKind.command,
      );

      secondResume.complete(
        const AgentSession(
          thread: refreshedThread,
          timeline: <TimelineEntry>[
            TimelineEntry(
              id: 'agent-1',
              kind: TimelineKind.agentMessage,
              text: '测试完成',
              turnId: 'turn-a',
            ),
          ],
          turnIds: <String>['turn-a'],
        ),
      );
      await _waitUntil(() => !harness.controller.state.loading);

      final command = harness.controller.state.timeline.singleWhere(
        (entry) => entry.kind == TimelineKind.command,
      );
      expect(command.command, 'flutter test');
      expect(command.status, 'completed');
      expect(command.output, 'All tests passed');
    },
  );

  for (final view in ['items', 'full']) {
    test(
      'reopening $view history keeps the latest retry and final error',
      () async {
        final agent = _ResumeAgent(threads: const [_threadAActive, _threadB]);
        final controller = (await _createHarness(agent)).controller;
        const question = TimelineEntry(
          id: 'question',
          kind: TimelineKind.userMessage,
          text: 'test',
          turnId: 'turn-a',
          turnStatus: 'inProgress',
        );
        const failure = 'Upstream request failed: HTTP 400';
        Iterable<TimelineEntry> notices() => controller.state.timeline.where(
          (row) => row.kind == TimelineKind.notice,
        );
        Future<void> open(AgentThread thread, List<TimelineEntry> rows) async {
          final resume = agent.gateNextResume(thread.id);
          final calls = agent.resumeCalls.length;
          controller.openThread(thread);
          await _waitUntil(() => agent.resumeCalls.length > calls);
          // Thread history does not include live error notifications.
          resume.complete(
            AgentSession(
              thread: thread,
              timeline: rows,
              turnIds: const ['turn-a'],
              itemsView: view,
            ),
          );
          await _waitUntil(() => !controller.state.loading);
        }

        void retry(int attempt, int status) {
          agent.emit(
            _notificationWithParams('error', {
              'threadId': _threadA.id,
              'turnId': 'turn-a',
              'willRetry': true,
              'error': {
                'message': 'Reconnecting... $attempt/5',
                'codexErrorInfo': {
                  'responseStreamConnectionFailed': {'httpStatusCode': status},
                },
              },
            }),
          );
        }

        await open(_threadAActive, [question]);
        retry(1, 502);
        await _drainAsyncWork();
        expect(notices(), hasLength(1));
        expect(notices().single.text, contains('1/5'));
        controller.backToThreadList();
        retry(2, 503);
        await _drainAsyncWork();
        expect(controller.state.screen, AppScreen.threads);
        expect(controller.state.timeline, isEmpty);

        await open(_threadAActive, [question]);
        expect(controller.state.running, isTrue);
        expect(controller.state.error, isNull);
        expect(notices(), hasLength(1));
        final retryNotice = notices().single;
        expect(retryNotice.turnId, 'turn-a');
        expect(retryNotice.text, contains('2/5'));
        expect(retryNotice.text, contains('HTTP 503'));
        expect(retryNotice.text, isNot(contains('HTTP 502')));
        agent.emit(
          _notification(
            'item/agentMessage/delta',
            threadId: _threadA.id,
            turnId: 'turn-a',
            itemId: 'reply',
            delta: 'response started',
          ),
        );
        await _drainAsyncWork();
        expect(notices(), isEmpty);
        expect(controller.state.timeline.last.text, 'response started');

        retry(1, 502);
        agent.emit(
          _notificationWithParams('error', {
            'threadId': _threadA.id,
            'turnId': 'turn-a',
            'willRetry': false,
            'error': {'message': failure},
          }),
        );
        await _drainAsyncWork();
        expect(controller.state.running, isFalse);
        expect(notices(), hasLength(1));
        expect(notices().single.text, failure);
        agent.threads = const [_threadA, _threadB];
        controller.backToThreadList();
        await open(_threadA, [
          question.copyWith(turnStatus: 'failed'),
          const TimelineEntry(
            id: 'reply',
            kind: TimelineKind.agentMessage,
            text: 'response started',
            turnId: 'turn-a',
            turnStatus: 'failed',
          ),
        ]);
        expect(controller.state.running, isFalse);
        expect(notices(), hasLength(1));
        expect(notices().single.turnId, 'turn-a');
        expect(notices().single.text, failure);
      },
    );
  }

  test('re-entering keeps an active command on the list', () async {
    final agent = _ResumeAgent(threads: const [_threadAActive, _threadB]);
    final harness = await _createHarness(agent);
    final firstResume = agent.gateNextResume(_threadA.id);

    harness.controller.openThread(_threadAActive);
    await _waitUntil(() => harness.controller.state.loading);
    firstResume.complete(
      const AgentSession(
        thread: _threadAActive,
        timeline: <TimelineEntry>[
          TimelineEntry(
            id: 'command-running',
            kind: TimelineKind.command,
            command: 'flutter build apk',
            status: 'inProgress',
            turnId: 'turn-a',
          ),
        ],
        turnIds: <String>['turn-a'],
      ),
    );
    await _waitUntil(() => !harness.controller.state.loading);
    harness.controller.backToThreadList();

    const refreshedActiveThread = AgentThread(
      id: 'thread-a',
      title: 'Thread A',
      source: 'appServer',
      status: 'active',
      activeTurnId: 'turn-a',
      updatedAt: 11,
    );
    final secondResume = agent.gateNextResume(_threadA.id);
    harness.controller.openThread(refreshedActiveThread);
    await _waitUntil(() => harness.controller.state.loading);
    secondResume.complete(
      const AgentSession(
        thread: refreshedActiveThread,
        timeline: <TimelineEntry>[
          TimelineEntry(
            id: 'agent-running',
            kind: TimelineKind.agentMessage,
            text: '正在构建',
            turnId: 'turn-a',
          ),
        ],
        turnIds: <String>['turn-a'],
      ),
    );
    await _waitUntil(() => !harness.controller.state.loading);

    final command = harness.controller.state.timeline.singleWhere(
      (entry) => entry.kind == TimelineKind.command,
    );
    expect(command.status, 'inProgress');
    expect(harness.controller.state.running, isTrue);
    expect(harness.controller.state.activeTurnId, 'turn-a');
  });
}

class _Harness {
  const _Harness(this.controller);

  final AppController controller;
}

Future<_Harness> _createHarness(
  _ResumeAgent agent, {
  StoredProfiles? storedProfiles,
  bool waitForAgent = true,
  ThreadSnapshotStore? snapshots,
  RequestUsageController? usage,
  DiagnosticLogger? diagnostics,
}) async {
  final store = _MemoryProfileStore(
    storedProfiles ??
        const StoredProfiles(profiles: [_profile], selectedProfileId: 'server'),
  );
  final connections = ServerConnectionManager(clientFactory: _Host.new);
  final agents = AgentConnectionManager(
    connections,
    clientFactory: (_) => agent,
  );
  final controller = AppController(
    store,
    connections,
    agents,
    diagnostics,
    null,
    null,
    null,
    null,
    snapshots,
    null,
    null,
    usage,
  );
  addTearDown(() async {
    controller.dispose();
    await agents.close();
    await connections.close();
  });
  await _waitUntil(() => !controller.state.loading);
  await controller.requestConnect(_profile);
  if (!waitForAgent) return _Harness(controller);
  await controller.ensureActiveAgent();
  await _waitUntil(
    () => controller.state.threads.length == agent.threads.length,
  );
  return _Harness(controller);
}

class _TimingLogger extends DiagnosticLogger {
  final records = <String>[];
  List<String> finished(String stage) => records
      .where(
        (record) =>
            record.contains('stage=$stage ') &&
            !record.contains('status=started'),
      )
      .toList();

  @override
  Future<bool> initialize() async => true;
  @override
  void info(String tag, String message) {
    if (tag == 'Performance') records.add(message);
  }

  @override
  void warn(String tag, String message, [Object? error, StackTrace? stack]) {}
}

class _TimedLoadAgent extends _RuntimeResumeAgent {
  _TimedLoadAgent({required super.threads});
  final models = Completer<List<AgentModel>>();
  int modelCalls = 0;
  @override
  Future<List<AgentModel>> listModels() {
    modelCalls++;
    return models.future;
  }
}

class _CountedResumeAgent extends _ResumeAgent
    implements RemoteAgentThreadPaginationClient, RemoteAgentThreadCountClient {
  _CountedResumeAgent({required super.threads});
  final counts = <Completer<int?>>[];
  final searches = <String?>[];
  String? pageSearch;
  Completer<AgentThreadPage>? pageGate;
  bool failRefresh = false;

  @override
  Future<AgentThreadPage> listThreads({String? searchTerm}) async {
    if (failRefresh) throw StateError('刷新失败');
    return AgentThreadPage(threads: threads, nextCursor: 'next');
  }

  @override
  Future<int?> countThreads({String? searchTerm}) {
    searches.add(searchTerm);
    final result = Completer<int?>();
    counts.add(result);
    return result.future;
  }

  @override
  Future<AgentThreadPage> listThreadsPage({
    String? cursor,
    String? searchTerm,
  }) async {
    pageSearch = searchTerm;
    if (pageGate != null) return pageGate!.future;
    return const AgentThreadPage(threads: [_threadB], nextCursor: 'third');
  }
}

class _SnapshotStore implements ThreadSnapshotStore {
  final reads = <Completer<ThreadSessionSnapshot?>>[];
  final writes = <ThreadSessionSnapshot>[];
  @override
  Future<ThreadSessionSnapshot?> read(String scope, String id) {
    final pending = Completer<ThreadSessionSnapshot?>();
    reads.add(pending);
    return pending.future;
  }

  @override
  Future<void> write(String scope, ThreadSessionSnapshot snapshot) async =>
      writes.add(snapshot);
  @override
  Future<void> remove(String scope, String id) async {}
  @override
  Future<void> removeScope(String scope) async {}
}

class _ReusableResumeAgent extends _ResumeAgent
    implements RemoteAgentThreadReuseClient {
  _ReusableResumeAgent({required super.threads});
  bool reusable = true;
  @override
  bool canReuseThread(String threadId, ApprovalMode mode) =>
      connected && reusable;
  @override
  Future<AgentSession> resumeCachedThread(
    AgentSession snapshot, {
    ApprovalMode approvalMode = ApprovalMode.requestApproval,
  }) async {
    // The controller can also pass stale history for metadata validation. A
    // scripted remote response models metadata requiring a fresh read; do not
    // silently reuse the snapshot and leave that response unconsumed.
    if (_resumeGates[snapshot.thread.id]?.isNotEmpty ?? false) {
      return resumeThread(snapshot.thread.id, approvalMode: approvalMode);
    }
    return AgentSession(
      thread: snapshot.thread,
      timeline: snapshot.timeline,
      nextTurnsCursor: snapshot.nextTurnsCursor,
      tokenUsage: snapshot.tokenUsage,
      activeTurnStartedAtMillis: snapshot.activeTurnStartedAtMillis,
      responseSequence: -1,
      itemsView: 'cached',
    );
  }
}

class _MemoryProfileStore implements ProfileStore {
  _MemoryProfileStore(this.value);

  StoredProfiles value;

  @override
  Future<StoredProfiles> load() async => value;

  @override
  Future<void> save(StoredProfiles value) async {
    this.value = value;
  }
}

class _Host implements RemoteServerClient {
  bool connected = false;
  final Completer<void> _closed = Completer<void>();

  @override
  Future<void> connect(ServerProfile profile) async => connected = true;

  @override
  Future<void> disconnect() async {
    connected = false;
    if (!_closed.isCompleted) _closed.complete();
  }

  @override
  Future<void> get done => _closed.future;

  @override
  bool get isConnected => connected;

  @override
  Future<String> probeFingerprint(ServerProfile profile) async => 'SHA256:test';

  @override
  Future<ServerMetrics> readServerMetrics(ServerProfile profile) async =>
      const ServerMetrics();

  @override
  Future<String> run(
    String command, {
    Duration timeout = const Duration(seconds: 15),
    int maxOutputBytes = 1024 * 1024,
  }) async => '';

  @override
  SSHClient requireSshClient() => throw UnimplementedError();

  @override
  void close() {
    connected = false;
    if (!_closed.isCompleted) _closed.complete();
  }
}

class _RoleLookupAgent extends _ResumeAgent
    implements RemoteAgentThreadMetadataClient {
  _RoleLookupAgent({required super.threads});

  final metadataCalls = <String>[];
  final lookups = <String, Completer<AgentThread>>{};
  @override
  Future<AgentThread> readThreadMetadata(String threadId) {
    metadataCalls.add(threadId);
    return (lookups[threadId] ??= Completer<AgentThread>()).future;
  }
}

class _ResumeAgent
    implements
        RemoteAgentClient,
        RemoteAgentGenerationClient,
        RemoteAgentThreadInspectionClient {
  _ResumeAgent({required this.threads});

  List<AgentThread> threads;
  int listThreadsCount = 0;
  Completer<AgentThreadPage>? listGate;
  final List<String> resumeCalls = [];
  final List<String> readCalls = [];
  final List<({String threadId, String cursor})> olderCalls = [];
  final StreamController<RemoteAgentEvent> _events =
      StreamController<RemoteAgentEvent>.broadcast(sync: true);
  final Map<String, List<Completer<AgentSession>>> _resumeGates = {};
  final Map<String, List<Completer<AgentTurnsPage>>> _olderGates = {};
  final Map<String, AgentSession> readSessions = {};
  bool connected = false;
  int remoteGeneration = 1;

  @override
  AgentKind get kind => AgentKind.codex;

  @override
  AgentCapabilities get capabilities => AgentCapabilities.codex;

  @override
  bool get isConnected => connected;

  @override
  int? get currentGeneration => connected ? remoteGeneration : null;

  @override
  Stream<RemoteAgentEvent> get events => _events.stream;

  Completer<AgentSession> gateNextResume(String threadId) {
    final result = Completer<AgentSession>();
    (_resumeGates[threadId] ??= <Completer<AgentSession>>[]).add(result);
    return result;
  }

  Completer<AgentTurnsPage> gateNextOlderTurns(String threadId) {
    final result = Completer<AgentTurnsPage>();
    (_olderGates[threadId] ??= <Completer<AgentTurnsPage>>[]).add(result);
    return result;
  }

  void emit(CodexRpcNotification notification) {
    _events.add(RemoteAgentNotification(notification));
  }

  void emitLoss(String message) {
    connected = false;
    _events.add(RemoteAgentConnectionLost(message));
  }

  @override
  Future<void> connect(ServerProfile profile, RemoteServerClient host) async {
    connected = true;
  }

  @override
  Future<List<AgentModel>> listModels() async => const <AgentModel>[];

  @override
  Future<AgentThreadPage> listThreads({String? searchTerm}) async {
    listThreadsCount += 1;
    if (listGate != null) return listGate!.future;
    return AgentThreadPage(threads: threads);
  }

  @override
  Future<AgentSession> resumeThread(
    String threadId, {
    ApprovalMode approvalMode = ApprovalMode.requestApproval,
  }) async {
    resumeCalls.add(threadId);
    final gates = _resumeGates[threadId];
    if (gates != null && gates.isNotEmpty) {
      return gates.removeAt(0).future;
    }
    final thread = threads.firstWhere((candidate) => candidate.id == threadId);
    return AgentSession(thread: thread, timeline: const <TimelineEntry>[]);
  }

  @override
  Future<AgentSession> readThread(String threadId) async {
    readCalls.add(threadId);
    final session = readSessions[threadId];
    if (session == null) throw UnsupportedError('test read not configured');
    return session;
  }

  @override
  Future<AgentTurnsPage> loadOlderTurns({
    required String threadId,
    required String cursor,
    int? subAgentCreatedAt,
  }) async {
    olderCalls.add((threadId: threadId, cursor: cursor));
    final gates = _olderGates[threadId];
    if (gates != null && gates.isNotEmpty) {
      return gates.removeAt(0).future;
    }
    return const AgentTurnsPage(timeline: <TimelineEntry>[]);
  }

  @override
  Future<void> disconnect() async => connected = false;

  @override
  void close() {
    connected = false;
    for (final gates in _resumeGates.values) {
      for (final gate in gates) {
        if (!gate.isCompleted) {
          gate.completeError(StateError('closed'));
        }
      }
    }
    if (!_events.isClosed) unawaited(_events.close());
  }
}

class _RuntimeResumeAgent extends _ResumeAgent
    implements RemoteAgentRuntimeClient {
  _RuntimeResumeAgent({required super.threads});
  int inspectCalls = 0;
  Completer<void>? inspectGate;

  @override
  Future<AgentRuntimeInspection> inspectRuntime(
    ServerProfile profile,
    RemoteServerClient host,
  ) async {
    inspectCalls++;
    await inspectGate?.future;
    return AgentRuntimeInspection.bypass(profile.remoteCommand);
  }

  @override
  Future<void> installRuntime(
    ServerProfile profile,
    RemoteServerClient host, {
    required void Function(RemoteInstallProgress progress) onProgress,
  }) async => throw UnsupportedError('not used');

  @override
  Future<void> uninstallRuntime(
    ServerProfile profile,
    RemoteServerClient host,
  ) async => throw UnsupportedError('not used');
}

CodexRpcNotification _notification(
  String method, {
  required String threadId,
  String turnId = '',
  String itemId = '',
  String delta = '',
  int sequence = 0,
}) {
  final turn = <String, Object?>{
    if (turnId.isNotEmpty) 'id': turnId,
    'status': 'completed',
  };
  final params = <String, Object?>{
    'threadId': threadId,
    if (turnId.isNotEmpty) 'turnId': turnId,
    if (method == 'turn/completed') 'turn': turn,
    if (itemId.isNotEmpty) 'itemId': itemId,
    if (delta.isNotEmpty) 'delta': delta,
  };
  return CodexRpcNotification(
    generation: 1,
    sequence: sequence,
    raw: <String, Object?>{'method': method, 'params': params},
    method: method,
    params: params,
    isKnown: true,
  );
}

CodexRpcNotification _notificationWithParams(
  String method,
  Map<String, Object?> params,
) => CodexRpcNotification(
  generation: 1,
  sequence: 0,
  raw: <String, Object?>{'method': method, 'params': params},
  method: method,
  params: params,
  isKnown: true,
);

Future<void> _waitUntil(bool Function() condition) async {
  for (var attempt = 0; attempt < 300; attempt += 1) {
    if (condition()) return;
    await Future<void>.delayed(Duration.zero);
  }
  fail('condition was not met');
}

Future<void> _drainAsyncWork() async {
  for (var attempt = 0; attempt < 20; attempt += 1) {
    await Future<void>.delayed(Duration.zero);
  }
}
