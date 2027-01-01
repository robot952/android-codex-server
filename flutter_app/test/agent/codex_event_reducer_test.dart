import 'package:codex_remote/src/agent/codex_event_reducer.dart';
import 'package:codex_remote/src/agent/codex_protocol.dart';
import 'package:codex_remote/src/agent/codex_turn_notice.dart';
import 'package:codex_remote/src/domain/models.dart';
import 'package:flutter_test/flutter_test.dart';

CodexRpcNotification _notification(
  String method,
  Map<String, Object?> params,
) => CodexRpcNotification(
  generation: 1,
  raw: <String, Object?>{'method': method, 'params': params},
  method: method,
  params: params,
  isKnown: true,
);

AppUiState _state() => AppUiState(
  screen: AppScreen.work,
  activeThread: const AgentThread(id: 'thread-1', title: '任务'),
  threads: const [
    AgentThread(id: 'thread-1', title: '任务'),
    AgentThread(id: 'thread-2', title: '后台任务'),
  ],
  tokenUsage: const TokenUsage(
    modelContextWindow: 1000,
    total: TokenUsageBreakdown(totalTokens: 120),
  ),
);

void main() {
  test('a partial command update retains actions only for the same row', () {
    const action = CommandAction(kind: CommandActionKind.search, query: 'abc');
    const first = TimelineEntry(
      id: 'cmd',
      turnId: 'turn',
      kind: TimelineKind.command,
      commandAction: action,
    );
    final update = first.copyWith(commandAction: null, status: 'completed');
    expect(mergeCodexTimelineEntry(first, update).commandAction, action);
    expect(
      mergeCodexTimelineEntry(
        first,
        update.copyWith(turnId: 'other'),
      ).commandAction,
      isNull,
    );
    expect(
      mergeCodexTimelineEntry(
        first,
        update.copyWith(id: 'other'),
      ).commandAction,
      isNull,
    );
  });

  test(
    'native threadName and legacy notification aliases rename only their thread',
    () {
      for (final key in ['threadName', 'name', 'title']) {
        final value = reduceCodexNotification(
          _state(),
          _notification('thread/name/updated', {
            'threadId': 'thread-1',
            key: 'Numbered (2)',
          }),
        );
        expect(value.activeThread!.title, 'Numbered (2)');
        expect(value.threads.first.title, 'Numbered (2)');
        expect(value.threads.last.title, '后台任务');
      }
    },
  );

  test(
    'agent phase survives stream and replay and can arrive on terminal turn snapshot',
    () {
      final state = _state().copyWith(running: true, activeTurnId: 'turn-1');
      final scope = {'threadId': 'thread-1', 'turnId': 'turn-1'};
      var updated = reduceCodexNotification(
        state,
        _notification('item/started', {
          ...scope,
          'item': {
            'id': 'progress',
            'type': 'agentMessage',
            'phase': 'commentary',
            'text': '',
          },
        }),
      );
      updated = reduceCodexNotification(
        updated,
        _notification('item/agentMessage/delta', {
          ...scope,
          'itemId': 'progress',
          'delta': 'still working',
        }),
      );
      updated = reduceCodexNotification(
        updated,
        _notification('item/completed', {
          ...scope,
          'item': {
            'id': 'progress',
            'type': 'agentMessage',
            'text': 'still working',
          },
        }),
      );
      expect(updated.timeline.single.agentMessagePhase, 'commentary');
      updated = reduceCodexNotification(
        updated,
        _notification('turn/completed', {
          'threadId': 'thread-1',
          'turn': {
            'id': 'turn-1',
            'status': 'completed',
            'items': [
              {
                'id': 'answer',
                'type': 'agentMessage',
                'phase': 'final_answer',
                'text': 'done',
              },
            ],
          },
        }),
      );
      expect(updated.timeline.map((row) => row.agentMessagePhase), [
        'commentary',
        'final_answer',
      ]);
      expect(updated.timeline.last.text, 'done');
    },
  );
  test(
    'restricted snapshot supersedes previews, questions and stale replay',
    () {
      const old = TimelineEntry(
        id: 'answer',
        turnId: 'turn-1',
        kind: TimelineKind.agentMessage,
        text: 'SENSITIVE_FIXTURE',
        detailsItemId: 'answer',
        questions: [
          InputQuestion(
            id: 'secret',
            header: '',
            question: 'SENSITIVE_FIXTURE',
          ),
        ],
      );
      final item = {
        'type': 'agentMessage',
        'id': 'answer',
        'text': 'SENSITIVE_FIXTURE',
        'moderation': {
          'moderated': true,
          'display': {
            'version': 1,
            'mode': 'block',
            'reason': {'kind': 'protection', 'protectionType': 'fixture'},
          },
        },
      };
      final base = _state().copyWith(
        timeline: [old],
        activeTurnId: 'turn-1',
        running: true,
      );
      final live = reduceCodexNotification(
        base,
        _notification('item/completed', {
          'threadId': 'thread-1',
          'turnId': 'turn-1',
          'item': item,
        }),
      );
      final settled = reduceCodexNotification(
        base,
        _notification('turn/completed', {
          'threadId': 'thread-1',
          'turn': {
            'id': 'turn-1',
            'status': 'completed',
            'items': [item],
          },
        }),
      );
      final replay = reduceCodexNotification(
        live,
        _notification('item/agentMessage/delta', {
          'threadId': 'thread-1',
          'turnId': 'turn-1',
          'itemId': 'answer',
          'delta': 'SENSITIVE_FIXTURE',
        }),
      );
      for (final row in [
        live.timeline.single,
        settled.timeline.single,
        replay.timeline.single,
        mergeCodexTimelineEntry(replay.timeline.single, old),
      ]) {
        expect(isCodexRestrictedAnswer(row), isTrue);
        expect(row.text, isNot(contains('SENSITIVE_FIXTURE')));
        expect(row.questions, isEmpty);
        expect(row.detailsItemId, isEmpty);
      }
    },
  );

  test('fork status comes from the enclosing turn, not finished tools', () {
    const item = TimelineEntry(
      id: 'cmd',
      kind: TimelineKind.command,
      status: 'completed',
      turnId: 'turn-1',
    );
    final base = _state().copyWith(
      timeline: [
        item,
        item.copyWith(id: 'other', turnId: 'turn-2'),
      ],
      activeTurnId: 'turn-1',
      running: true,
    );
    expect(base.timeline.first.turnStatus, isEmpty);
    final unscoped = reduceCodexNotification(
      base,
      _notification('turn/completed', {
        'turn': {'id': 'turn-1', 'status': 'completed'},
      }),
    );
    expect(unscoped.timeline.first.turnStatus, isEmpty);
    for (final status in ['completed', 'failed', 'interrupted', '']) {
      final updated = reduceCodexNotification(
        base,
        _notification('turn/completed', {
          'threadId': 'thread-1',
          'turn': {'id': 'turn-1', 'status': status},
        }),
      );
      expect(updated.timeline.first.turnStatus, status);
      expect(updated.timeline.last.turnStatus, isEmpty);
      expect(
        mergeCodexTimelineEntry(updated.timeline.first, item).turnStatus,
        status,
      );
    }
  });

  test('provider fallback is diagnostic-only without settling the turn', () {
    var state = _state().copyWith(running: true, activeTurnId: 'turn-1');
    const message =
        'Falling back from WebSockets to HTTPS transport. stream disconnected before completion: websocket closed by server before response.completed';
    for (var i = 0; i < 3; i++) {
      state = reduceCodexNotification(
        state,
        _notification('warning', {'threadId': 'thread-1', 'message': message}),
        nowMillis: i,
      );
    }
    expect(state.timeline, isEmpty);
    expect(state.running, isTrue);
    expect(state.activeTurnId, 'turn-1');
    expect(state.error, isNull);
    final other = reduceCodexNotification(
      state,
      _notification('warning', {'threadId': 'thread-2', 'message': message}),
    );
    expect(other, state);
    state = reduceCodexNotification(
      state,
      _notification('error', {
        'threadId': 'thread-1',
        'error': {'message': 'Authentication failed'},
      }),
    );
    expect(state.timeline.single.text, 'Authentication failed');
    state = reduceCodexNotification(
      state.copyWith(activeTurnId: 'turn-2'),
      _notification('warning', {
        'threadId': 'thread-1',
        'message': '$message: no available account',
      }),
    );
    expect(state.timeline.single.text, 'Authentication failed');
  });

  test(
    'terminal upstream error settles the current turn without completion',
    () {
      const history = [
        TimelineEntry(
          id: 'user-1',
          kind: TimelineKind.userMessage,
          text: '保留原聊天记录',
        ),
        TimelineEntry(
          id: 'agent-1',
          kind: TimelineKind.agentMessage,
          text: '已有回复',
        ),
      ];
      var state = reduceCodexNotification(
        _state().copyWith(
          timeline: history,
          submitting: true,
          threads: const [
            AgentThread(id: 'thread-1', title: '任务'),
            AgentThread(
              id: 'thread-2',
              title: '后台任务',
              status: 'active',
              activeTurnId: 'background-turn',
            ),
          ],
        ),
        _notification('turn/started', {
          'threadId': 'thread-1',
          'turn': {'id': 'turn-1', 'status': 'inProgress'},
        }),
        nowMillis: 100,
      );
      final failure = _notification('error', {
        'threadId': 'thread-1',
        'turnId': 'turn-1',
        'willRetry': false,
        'error': {
          'message': 'Upstream request failed: HTTP 400',
          'codexErrorInfo': 'badRequest',
        },
      });
      state = reduceCodexNotification(state, failure, nowMillis: 200);
      expect(state.running, isFalse);
      expect(state.submitting, isFalse);
      expect(state.activeTurnId, isNull);
      expect(state.activeThread?.status, 'idle');
      expect(state.activeThread?.activeTurnId, isNull);
      expect(state.threads.first.status, 'idle');
      expect(state.threads.first.activeTurnId, isNull);
      expect(state.threads.last.status, 'active');
      expect(state.threads.last.activeTurnId, 'background-turn');
      expect(state.turnTiming?.startedAtMillis, 100);
      expect(state.turnTiming?.completedAtMillis, 200);
      expect(state.turnTiming?.stopped, isFalse);
      expect(state.error, 'Upstream request failed: HTTP 400');
      expect(state.timeline.take(2), history);
      expect(state.timeline.last.kind, TimelineKind.notice);
      expect(state.timeline.last.text, 'Upstream request failed: HTTP 400');
      expect(
        reduceCodexNotification(state, failure, nowMillis: 300),
        same(state),
      );

      state = reduceCodexNotification(
        state,
        _notification('turn/started', {
          'threadId': 'thread-1',
          'turn': {'id': 'turn-2', 'status': 'inProgress'},
        }),
        nowMillis: 400,
      );
      expect(state.running, isTrue);
      expect(state.activeTurnId, 'turn-2');
      expect(state.turnTiming?.startedAtMillis, 400);
      expect(state.turnTiming?.completedAtMillis, isNull);
      state = reduceCodexNotification(
        state,
        _notification('item/agentMessage/delta', {
          'threadId': 'thread-1',
          'turnId': 'turn-2',
          'itemId': 'agent-2',
          'delta': '继续回复',
        }),
      );
      state = reduceCodexNotification(
        state,
        _notification('turn/completed', {
          'threadId': 'thread-1',
          'turn': {'id': 'turn-2', 'status': 'completed'},
        }),
        nowMillis: 500,
      );
      expect(state.running, isFalse);
      expect(state.timeline.take(2), history);
      expect(state.timeline.last.text, '继续回复');
      expect(state.turnTiming?.completedAtMillis, 500);
    },
  );

  group('turn-scoped retry notices', () {
    final active = _state().copyWith(running: true, activeTurnId: 'turn-1');
    CodexRpcNotification retry({String turn = 'turn-1', int count = 1}) =>
        _notification('error', {
          'threadId': 'thread-1',
          'turnId': turn,
          'willRetry': true,
          'error': {
            'message': 'Reconnecting... $count/5',
            'additionalDetails':
                'unexpected status 503, url: https://fixture.invalid/private',
          },
        });
    test(
      'shows first cause, updates one row and ignores unrelated activity',
      () {
        final first = reduceCodexNotification(active, retry());
        final row = first.timeline.single;
        expect(row.text, '正在重连 1/5\nHTTP 503 · 服务暂时不可用');
        expect(row.turnId, 'turn-1');
        expect(first.error, isNull);
        final second = reduceCodexNotification(first, retry(count: 2));
        expect(second.timeline.single.id, row.id);
        expect(second.timeline.single.text, contains('2/5'));
        expect(
          reduceCodexNotification(second, retry(turn: 'older')),
          same(second),
        );
        final unrelated = reduceCodexNotification(
          second,
          _notification('item/agentMessage/delta', {
            'threadId': 'thread-1',
            'turnId': 'other',
            'itemId': 'old',
            'delta': 'old',
          }),
        );
        expect(unrelated.timeline.where(isCodexRetry), hasLength(1));
        final recovered = reduceCodexNotification(
          unrelated,
          _notification('item/reasoning/textDelta', {
            'threadId': 'thread-1',
            'turnId': 'turn-1',
            'itemId': 'r',
            'delta': 'next',
          }),
        );
        expect(recovered.timeline.where(isCodexRetry), isEmpty);
        expect(recovered.running, isTrue);
      },
    );

    test(
      'missing cause is explicit, stop and completion clear a transient retry',
      () {
        final waiting = reduceCodexNotification(
          active,
          _notification('error', {
            'threadId': 'thread-1',
            'turnId': 'turn-1',
            'willRetry': true,
            'error': {'message': 'Reconnecting... 1/3'},
          }),
        );
        expect(waiting.timeline.single.text, '正在重连 1/3\n上游暂未提供具体原因');
        for (final done in [
          settleActiveTurnLocally(
            waiting,
            threadId: 'thread-1',
            turnId: 'turn-1',
            stopped: true,
          ),
          reduceCodexNotification(
            waiting,
            _notification('turn/completed', {
              'threadId': 'thread-1',
              'turn': {'id': 'turn-1', 'status': 'completed'},
            }),
          ),
          reduceCodexNotification(
            waiting,
            _notification('thread/status/changed', {
              'threadId': 'thread-1',
              'status': 'idle',
            }),
          ),
        ]) {
          expect(done.timeline, isEmpty);
          expect(reduceCodexNotification(done, retry()).timeline, isEmpty);
        }
      },
    );

    test(
      'a failed snapshot and live terminal events agree without duplicate errors',
      () {
        const error = {
          'message':
              'unexpected status 503, url: https://fixture.invalid/private',
        };
        const turn = {
          'id': 'turn-1',
          'status': 'failed',
          'error': error,
          'items': [
            {'id': 'answer', 'type': 'agentMessage', 'text': 'partial'},
          ],
        };
        final history = CodexPayloadParser.parseTurnsPage({
          'data': [turn],
        }).timeline;
        expect(history.first.text, 'partial');
        expect(history.last.text, 'HTTP 503 · 服务暂时不可用');
        final waiting = reduceCodexNotification(active, retry());
        final failed = reduceCodexNotification(
          waiting,
          _notification('error', {
            'threadId': 'thread-1',
            'turnId': 'turn-1',
            'willRetry': false,
            'error': error,
          }),
        );
        for (final current in [waiting, failed]) {
          final done = reduceCodexNotification(
            current,
            _notification('turn/completed', {
              'threadId': 'thread-1',
              'turn': turn,
            }),
          );
          expect(done.timeline.single, history.last);
          expect(done.running, isFalse);
          expect(done.error, history.last.text);
          expect(
            restoreCodexTurnNotices(history, done.timeline, null),
            history,
          );
          expect(restoreCodexTurnNotices([], done.timeline, null), isEmpty);
        }
      },
    );

    test('stale retries do not survive new output or another active turn', () {
      final waiting = reduceCodexNotification(active, retry());
      const answer = TimelineEntry(
        id: 'answer',
        kind: TimelineKind.agentMessage,
        turnId: 'turn-1',
        text: 'continued',
      );
      expect(restoreCodexTurnNotices([answer], waiting.timeline, 'turn-1'), [
        answer,
      ]);
      for (final id in ['turn-2', null]) {
        expect(
          restoreCodexTurnNotices(waiting.timeline, waiting.timeline, id),
          isEmpty,
        );
      }
    });
  });

  test('retrying errors and warnings keep the current turn running', () {
    for (final params in <Map<String, Object?>>[
      {'willRetry': true},
      {},
      {'willRetry': 'false'},
    ]) {
      final state = _state().copyWith(
        running: true,
        submitting: true,
        activeTurnId: 'turn-1',
      );
      final next = reduceCodexNotification(
        state,
        _notification('error', {
          'threadId': 'thread-1',
          'turnId': 'turn-1',
          'message': 'Connection failed',
          ...params,
        }),
      );
      expect(next.running, isTrue);
      expect(next.submitting, isTrue);
      expect(next.activeTurnId, 'turn-1');
      expect(next.error, isNull);
      expect(next.timeline.single.text, 'Connection failed');
    }
    final warning = reduceCodexNotification(
      _state().copyWith(running: true, activeTurnId: 'turn-1'),
      _notification('warning', {
        'threadId': 'thread-1',
        'turnId': 'turn-1',
        'willRetry': false,
        'message': 'Configuration warning',
      }),
    );
    expect(warning.running, isTrue);
    expect(warning.activeTurnId, 'turn-1');
    expect(warning.error, isNull);
    expect(warning.timeline.single.text, 'Configuration warning');
  });

  test('terminal errors from older turns or other threads are ignored', () {
    final state = _state().copyWith(
      running: true,
      submitting: true,
      activeTurnId: 'turn-2',
    );
    for (final scope in [
      {'threadId': 'thread-1', 'turnId': 'turn-1'},
      {'threadId': 'thread-2', 'turnId': 'turn-2'},
    ]) {
      expect(
        reduceCodexNotification(
          state,
          _notification('error', {
            ...scope,
            'willRetry': false,
            'message': 'Upstream request failed',
          }),
        ),
        same(state),
      );
    }
  });

  test(
    'terminal errors require an explicit matching active turn to settle',
    () {
      for (final activeTurnId in <String?>['turn-1', null]) {
        final state = _state().copyWith(
          running: true,
          submitting: true,
          activeTurnId: activeTurnId,
        );
        final next = reduceCodexNotification(
          state,
          _notification('error', {
            'threadId': 'thread-1',
            if (activeTurnId == null) 'turnId': 'turn-1',
            'willRetry': false,
            'message': 'Upstream request failed',
          }),
        );
        expect(next.running, isTrue);
        expect(next.submitting, isTrue);
        expect(next.activeTurnId, activeTurnId);
        expect(next.error, isNull);
        expect(next.timeline.single.text, 'Upstream request failed');
      }
    },
  );

  test('reduces turn lifecycle and streamed agent text', () {
    var state = _state();
    state = reduceCodexNotification(
      state,
      _notification('turn/started', {
        'threadId': 'thread-1',
        'turn': {'id': 'turn-1', 'status': 'inProgress'},
      }),
      nowMillis: 100,
    );
    expect(state.running, isTrue);
    expect(state.activeTurnId, 'turn-1');
    expect(state.turnTiming?.startedAtMillis, 100);

    state = reduceCodexNotification(
      state,
      _notification('item/agentMessage/delta', {
        'threadId': 'thread-1',
        'turnId': 'turn-1',
        'itemId': 'item-1',
        'delta': '你好',
      }),
    );
    state = reduceCodexNotification(
      state,
      _notification('item/agentMessage/delta', {
        'threadId': 'thread-1',
        'turnId': 'turn-1',
        'itemId': 'item-1',
        'delta': '，世界',
      }),
    );
    expect(state.timeline.single.text, '你好，世界');

    state = reduceCodexNotification(
      state,
      _notification('turn/completed', {
        'threadId': 'thread-1',
        'turn': {'id': 'turn-1', 'status': 'completed'},
      }),
      nowMillis: 200,
    );
    expect(state.running, isFalse);
    expect(state.activeTurnId, isNull);
    expect(state.turnTiming?.completedAtMillis, 200);
    expect(state.activeThread?.status, 'idle');
  });

  test(
    'statusless live compaction follows item events, not the running turn',
    () {
      var state = _state().copyWith(running: true, activeTurnId: 'turn-1');
      CodexRpcNotification compaction(String method, String id) =>
          _notification(method, {
            'threadId': 'thread-1',
            'turnId': 'turn-1',
            'item': {'id': id, 'type': 'contextCompaction'},
          });
      state = reduceCodexNotification(
        state,
        compaction('item/started', 'compact-1'),
      );
      expect(state.timeline.single.text, '正在压缩上下文');
      expect(state.timeline.single.status, 'inProgress');
      state = reduceCodexNotification(
        state,
        compaction('item/completed', 'compact-1'),
      );
      expect(state.timeline.single.text, '上下文已压缩');
      expect(state.timeline.single.status, 'completed');
      expect(state.running, isTrue);
      state = reduceCodexNotification(
        state,
        compaction('item/started', 'compact-2'),
      );
      expect(state.timeline.map((e) => e.status), ['completed', 'inProgress']);
      expect(state.activeTurnId, 'turn-1');
    },
  );

  test('preserves a failed compaction instead of reporting completion', () {
    var state = _state().copyWith(running: true, activeTurnId: 'turn-1');
    state = reduceCodexNotification(
      state,
      _notification('item/started', {
        'threadId': 'thread-1',
        'turnId': 'turn-1',
        'item': {
          'id': 'compact-1',
          'type': 'contextCompaction',
          'status': 'inProgress',
        },
      }),
    );
    expect(state.timeline.single.text, '正在压缩上下文');
    expect(state.timeline.single.status, 'inProgress');

    state = reduceCodexNotification(
      state,
      _notification('item/completed', {
        'threadId': 'thread-1',
        'turnId': 'turn-1',
        'item': {
          'id': 'compact-1',
          'type': 'contextCompaction',
          'status': 'failed',
        },
      }),
    );
    expect(state.timeline.single.text, '上下文压缩失败');
    expect(state.timeline.single.status, 'failed');
  });

  test(
    'retains async questions across sparse updates and accepts new choices',
    () {
      var state = _state().copyWith(running: true, activeTurnId: 'turn-1');
      state = reduceCodexNotification(
        state,
        _notification('item/started', {
          'threadId': 'thread-1',
          'turnId': 'turn-1',
          'item': {
            'id': 'question-1',
            'type': 'agentMessage',
            'delivery': 'async',
            'text': '目标输出',
            'questions': [
              {
                'title': '处理范围',
                'options': ['仅审查', '直接修改'],
              },
            ],
          },
        }),
      );
      final originalQuestions = state.timeline.single.questions;
      expect(originalQuestions.single.question, '处理范围');

      state = reduceCodexNotification(
        state,
        _notification('item/agentMessage/delta', {
          'threadId': 'thread-1',
          'turnId': 'turn-1',
          'itemId': 'question-1',
          'delta': '：请选择',
        }),
      );
      state = reduceCodexNotification(
        state,
        _notification('item/completed', {
          'threadId': 'thread-1',
          'turnId': 'turn-1',
          'item': {
            'id': 'question-1',
            'type': 'agentMessage',
            'text': '目标输出：请选择',
          },
        }),
      );
      expect(state.timeline.single.questions, originalQuestions);
      expect(state.timeline.single.text, '目标输出：请选择');
      expect(state.running, isTrue);
      expect(state.approval, isNull);

      state = reduceCodexNotification(
        state,
        _notification('item/completed', {
          'threadId': 'thread-1',
          'turnId': 'turn-1',
          'item': {
            'id': 'question-1',
            'type': 'agentMessage',
            'delivery': 'async',
            'questions': [
              {
                'title': '处理范围',
                'options': ['生成报告', '修复问题'],
              },
            ],
          },
        }),
      );
      expect(
        state.timeline.single.questions.single.options.map(
          (option) => option.label,
        ),
        ['生成报告', '修复问题'],
      );
    },
  );

  test('ignores raw web search JSON in streamed text', () {
    const raw =
        '{"type":"webSearch","id":"exec-1","query":"","results":[{"type":"text_result","ref_id":"turn0search1","snippet":"x"}]}';
    var state = _state().copyWith(
      running: true,
      activeTurnId: 'turn-1',
      activeThread: const AgentThread(
        id: 'thread-1',
        title: '任务',
        status: 'active',
        activeTurnId: 'turn-1',
      ),
    );
    state = reduceCodexNotification(
      state,
      _notification('item/reasoning/summaryTextDelta', {
        'threadId': 'thread-1',
        'turnId': 'turn-1',
        'itemId': 'reasoning-1',
        'delta': raw,
      }),
    );
    expect(state.timeline, isEmpty);

    state = reduceCodexNotification(
      state,
      _notification('item/agentMessage/delta', {
        'threadId': 'thread-1',
        'turnId': 'turn-1',
        'itemId': 'agent-1',
        'delta': raw,
      }),
    );
    expect(state.timeline, isEmpty);
  });

  test('updates a background thread without changing active timeline', () {
    final state = _state();
    final next = reduceCodexNotification(
      state,
      _notification('thread/status/changed', {
        'threadId': 'thread-2',
        'status': {'type': 'active'},
        'activeTurnId': 'turn-2',
      }),
    );
    expect(next.timeline, isEmpty);
    expect(next.activeThread?.id, 'thread-1');
    expect(
      next.threads.firstWhere((thread) => thread.id == 'thread-1').status,
      'idle',
    );
    expect(
      next.threads.firstWhere((thread) => thread.id == 'thread-2').status,
      'active',
    );
  });

  test('keeps an explicit stop marker when completion reports completed', () {
    final state = _state().copyWith(
      running: true,
      activeTurnId: 'turn-1',
      turnTiming: const TurnTiming(
        threadId: 'thread-1',
        turnId: 'turn-1',
        startedAtMillis: 100,
        stopped: true,
      ),
    );

    final next = reduceCodexNotification(
      state,
      _notification('turn/completed', {
        'threadId': 'thread-1',
        'turn': {'id': 'turn-1', 'status': 'completed'},
      }),
      nowMillis: 200,
    );

    expect(next.running, isFalse);
    expect(next.turnTiming?.completedAtMillis, 200);
    expect(next.turnTiming?.stopped, isTrue);
  });

  test('ignores late timeline events after the same turn completed', () {
    final state = _state().copyWith(
      running: false,
      activeTurnId: null,
      activeThread: const AgentThread(
        id: 'thread-1',
        title: '任务',
        status: 'idle',
      ),
      turnTiming: const TurnTiming(
        threadId: 'thread-1',
        turnId: 'turn-1',
        startedAtMillis: 100,
        completedAtMillis: 200,
      ),
    );

    final lateCommand = reduceCodexNotification(
      state,
      _notification('item/completed', {
        'threadId': 'thread-1',
        'turnId': 'turn-1',
        'item': <String, Object?>{
          'id': 'late-command',
          'type': 'commandExecution',
          'status': 'failed',
          'command': 'late command',
        },
      }),
    );
    final lateText = reduceCodexNotification(
      lateCommand,
      _notification('item/agentMessage/delta', {
        'threadId': 'thread-1',
        'turnId': 'turn-1',
        'itemId': 'late-answer',
        'delta': '迟到回答',
      }),
    );
    final lateOutput = reduceCodexNotification(
      lateText,
      _notification('item/commandExecution/outputDelta', {
        'threadId': 'thread-1',
        'turnId': 'turn-1',
        'itemId': 'late-command',
        'delta': '迟到输出',
      }),
    );
    final lateInnerTurnItem = reduceCodexNotification(
      lateOutput,
      _notification('item/completed', {
        'threadId': 'thread-1',
        'item': <String, Object?>{
          'id': 'late-inner-turn',
          'turnId': 'turn-1',
          'type': 'commandExecution',
          'status': 'failed',
          'command': 'late inner turn',
        },
      }),
    );
    final lateNotice = reduceCodexNotification(
      lateInnerTurnItem,
      _notification('error', {
        'threadId': 'thread-1',
        'turnId': 'turn-1',
        'message': '迟到错误',
      }),
    );

    expect(identical(lateCommand, state), isTrue);
    expect(identical(lateText, state), isTrue);
    expect(identical(lateOutput, state), isTrue);
    expect(identical(lateInnerTurnItem, state), isTrue);
    expect(identical(lateNotice, state), isTrue);
    expect(lateNotice.timeline, isEmpty);
    expect(lateNotice.running, isFalse);
    expect(lateNotice.activeTurnId, isNull);
  });

  test('keeps a late background-agent completion after the parent stops', () {
    final state = _state().copyWith(
      running: false,
      activeTurnId: null,
      activeThread: const AgentThread(
        id: 'thread-1',
        title: '任务',
        status: 'idle',
      ),
      timeline: const <TimelineEntry>[
        TimelineEntry(
          id: 'agent-started',
          kind: TimelineKind.subAgent,
          status: 'running',
          turnId: 'turn-1',
          subAgentThreadId: 'child-a',
          subAgentPath: '/workspace/review',
          subAgentActivity: 'started',
        ),
      ],
      turnTiming: const TurnTiming(
        threadId: 'thread-1',
        turnId: 'turn-1',
        startedAtMillis: 100,
        completedAtMillis: 200,
        stopped: true,
      ),
    );

    final next = reduceCodexNotification(
      state,
      _notification('item/completed', {
        'threadId': 'thread-1',
        'turnId': 'turn-1',
        'item': <String, Object?>{
          'id': 'agent-finished',
          'type': 'subAgentActivity',
          'kind': 'completed',
          'agentThreadId': 'child-a',
          'agentPath': '/workspace/review',
          'message': '已完成后台检查',
        },
      }),
    );

    expect(next.running, isFalse);
    expect(next.activeTurnId, isNull);
    expect(next.timeline.last.subAgentThreadId, 'child-a');
    expect(next.timeline.last.status, 'completed');
  });

  test('keeps running after a final answer until turn completion arrives', () {
    final state = _state().copyWith(
      running: true,
      activeTurnId: 'turn-1',
      activeThread: const AgentThread(
        id: 'thread-1',
        title: '任务',
        status: 'active',
        activeTurnId: 'turn-1',
      ),
      turnTiming: const TurnTiming(
        threadId: 'thread-1',
        turnId: 'turn-1',
        startedAtMillis: 100,
      ),
    );

    final next = reduceCodexNotification(
      state,
      _notification('item/completed', {
        'threadId': 'thread-1',
        'turnId': 'turn-1',
        'item': <String, Object?>{
          'id': 'answer-1',
          'type': 'agentMessage',
          'phase': 'final_answer',
          'text': '完成了',
        },
      }),
      nowMillis: 200,
    );

    expect(next.running, isTrue);
    expect(next.activeTurnId, 'turn-1');
    expect(next.activeThread?.status, 'active');
    expect(next.turnTiming?.completedAtMillis, isNull);
    expect(next.timeline.single.text, '完成了');

    final completed = reduceCodexNotification(
      next,
      _notification('turn/completed', {
        'threadId': 'thread-1',
        'turn': {'id': 'turn-1', 'status': 'completed'},
      }),
      nowMillis: 300,
    );
    expect(completed.running, isFalse);
    expect(completed.activeTurnId, isNull);
    expect(completed.turnTiming?.completedAtMillis, 300);
  });

  test(
    'late command output remains visible while the final answer is streaming',
    () {
      var state = _state().copyWith(
        running: true,
        activeTurnId: 'turn-1',
        activeThread: const AgentThread(
          id: 'thread-1',
          title: '任务',
          status: 'active',
          activeTurnId: 'turn-1',
        ),
        turnTiming: const TurnTiming(
          threadId: 'thread-1',
          turnId: 'turn-1',
          startedAtMillis: 100,
        ),
      );
      state = reduceCodexNotification(
        state,
        _notification('item/completed', {
          'threadId': 'thread-1',
          'turnId': 'turn-1',
          'item': {
            'id': 'answer-1',
            'type': 'agentMessage',
            'phase': 'final_answer',
            'text': '先回答，后续还有命令',
          },
        }),
      );
      state = reduceCodexNotification(
        state,
        _notification('item/started', {
          'threadId': 'thread-1',
          'turnId': 'turn-1',
          'item': {
            'id': 'command-1',
            'type': 'commandExecution',
            'status': 'inProgress',
            'command': '继续检查',
          },
        }),
      );
      expect(state.running, isTrue);
      expect(state.timeline.any((entry) => entry.id == 'command-1'), isTrue);
    },
  );

  test('ignores a late start after a locally settled turn', () {
    final state = _state().copyWith(
      running: false,
      activeTurnId: null,
      turnTiming: const TurnTiming(
        threadId: 'thread-1',
        turnId: 'turn-1',
        startedAtMillis: 100,
        completedAtMillis: 200,
        stopped: true,
      ),
    );

    final next = reduceCodexNotification(
      state,
      _notification('turn/started', {
        'threadId': 'thread-1',
        'turn': {'id': 'turn-1', 'status': 'inProgress'},
      }),
    );

    expect(next.running, isFalse);
    expect(next.activeTurnId, isNull);
    expect(next.turnTiming?.stopped, isTrue);
  });

  test('ignores a stale active status after a locally settled turn', () {
    final state = _state().copyWith(
      activeThread: const AgentThread(
        id: 'thread-1',
        title: '任务',
        status: 'idle',
      ),
      threads: const [
        AgentThread(id: 'thread-1', title: '任务', status: 'idle'),
        AgentThread(id: 'thread-2', title: '后台任务'),
      ],
      running: false,
      activeTurnId: null,
      turnTiming: const TurnTiming(
        threadId: 'thread-1',
        turnId: 'turn-1',
        startedAtMillis: 100,
        completedAtMillis: 200,
        stopped: true,
      ),
    );

    final next = reduceCodexNotification(
      state,
      _notification('thread/status/changed', {
        'threadId': 'thread-1',
        'status': {'type': 'active'},
      }),
      nowMillis: 300,
    );

    expect(identical(next, state), isTrue);
    expect(next.running, isFalse);
    expect(next.activeTurnId, isNull);
  });

  test('does not replace a known context window with incomplete usage', () {
    final state = _state();
    final next = reduceCodexNotification(
      state,
      _notification('thread/tokenUsage/updated', {
        'threadId': 'thread-1',
        'tokenUsage': {
          'total': {'totalTokens': 300},
        },
      }),
    );
    expect(next.tokenUsage?.modelContextWindow, 1000);
    expect(next.tokenUsage?.total.totalTokens, 120);
  });

  test('ignores a late completion from an older turn', () {
    final state = _state().copyWith(
      running: true,
      activeTurnId: 'turn-new',
      timeline: const [
        TimelineEntry(
          id: 'old',
          kind: TimelineKind.command,
          turnId: 'turn-old',
        ),
        TimelineEntry(
          id: 'new',
          kind: TimelineKind.command,
          turnId: 'turn-new',
        ),
      ],
      activeThread: const AgentThread(
        id: 'thread-1',
        title: '任务',
        status: 'active',
        activeTurnId: 'turn-new',
      ),
      threads: const [
        AgentThread(
          id: 'thread-1',
          title: '任务',
          status: 'active',
          activeTurnId: 'turn-new',
        ),
      ],
    );
    final next = reduceCodexNotification(
      state,
      _notification('turn/completed', {
        'threadId': 'thread-1',
        'turn': {'id': 'turn-old', 'status': 'completed'},
      }),
    );
    expect(next.running, isTrue);
    expect(next.activeTurnId, 'turn-new');
    expect(next.threads.single.status, 'active');
    expect(next.timeline.first.turnStatus, 'completed');
    expect(next.timeline.last.turnStatus, isEmpty);
  });

  for (final status in ['completed', 'interrupted', 'failed']) {
    test('late $status keeps a newer background turn running', () {
      final state = _state().copyWith(
        threads: const [
          AgentThread(
            id: 'background',
            title: '后台任务',
            status: 'active',
            activeTurnId: 'new-turn',
          ),
        ],
      );
      final late = reduceCodexNotification(
        state,
        _notification('turn/completed', {
          'threadId': 'background',
          'turn': {'id': 'old-turn', 'status': status},
        }),
      );
      expect(identical(late, state), isTrue);
      final completed = reduceCodexNotification(
        late,
        _notification('turn/completed', {
          'threadId': 'background',
          'turn': {'id': 'new-turn', 'status': status},
        }),
      );
      expect(completed.threads.single.status, 'idle');
      expect(completed.threads.single.activeTurnId, isNull);
    });
  }

  test('reconciles an optimistic user row with the server item id', () {
    final state = _state().copyWith(
      timeline: const <TimelineEntry>[
        TimelineEntry(
          id: 'local-user-123',
          kind: TimelineKind.userMessage,
          text: '查看截图',
          attachments: <MessageAttachment>[
            MessageAttachment(
              name: 'screen.png',
              remotePath: '/tmp/screen.png',
              mimeType: 'image/png',
            ),
          ],
        ),
      ],
    );

    final next = reduceCodexNotification(
      state,
      _notification('item/completed', {
        'threadId': 'thread-1',
        'turnId': 'turn-1',
        'item': <String, Object?>{
          'id': 'server-user-1',
          'type': 'userMessage',
          'content': <Object?>[
            <String, Object?>{'type': 'text', 'text': '查看截图'},
            <String, Object?>{'type': 'localImage', 'path': '/tmp/screen.png'},
          ],
        },
      }),
    );

    expect(next.timeline, hasLength(1));
    expect(next.timeline.single.id, 'server-user-1');
    expect(next.timeline.single.turnId, 'turn-1');
    expect(next.timeline.single.attachments.single.mimeType, 'image/*');
  });

  test('reconciles an uploaded image when the server changes its name', () {
    const remotePath =
        '/root/.codex-mobile/uploads/'
        '1f7f2263-6d39-41ba-9242-9187348b-camera-photo.jpg';
    final state = _state().copyWith(
      timeline: const <TimelineEntry>[
        TimelineEntry(
          id: 'local-user-123',
          kind: TimelineKind.userMessage,
          text: '这是啥？',
          attachments: <MessageAttachment>[
            MessageAttachment(
              name: 'camera-photo.jpg',
              remotePath: remotePath,
              mimeType: 'image/jpeg',
            ),
          ],
        ),
      ],
    );

    final next = reduceCodexNotification(
      state,
      _notification('item/completed', {
        'threadId': 'thread-1',
        'turnId': 'turn-1',
        'item': <String, Object?>{
          'id': 'server-user-1',
          'type': 'userMessage',
          'content': <Object?>[
            <String, Object?>{'type': 'text', 'text': '这是啥？'},
            <String, Object?>{'type': 'localImage', 'path': remotePath},
          ],
        },
      }),
    );

    expect(next.timeline, hasLength(1));
    expect(next.timeline.single.id, 'server-user-1');
    expect(
      next.timeline.single.attachments.single.name,
      '1f7f2263-6d39-41ba-9242-9187348b-camera-photo.jpg',
    );
  });

  test(
    'reconciles uploaded text attachments after the server inlines them',
    () {
      const imagePath =
          '/root/.codex-mobile/uploads/96b2bf2f-scaled_1000154875.jpg';
      const logPath =
          '/root/.codex-mobile/uploads/agent-diagnostic-session-123.txt';
      final state = _state().copyWith(
        timeline: const <TimelineEntry>[
          TimelineEntry(
            id: 'local-user-123',
            kind: TimelineKind.userMessage,
            text: '这是怎么回事？',
            attachments: <MessageAttachment>[
              MessageAttachment(
                name: 'scaled_1000154875.jpg',
                remotePath: imagePath,
                mimeType: 'image/jpeg',
              ),
              MessageAttachment(
                name: 'agent-diagnostic-session-123.txt',
                remotePath: logPath,
                mimeType: 'text/plain',
              ),
            ],
          ),
        ],
      );

      final next = reduceCodexNotification(
        state,
        _notification('item/completed', {
          'threadId': 'thread-1',
          'turnId': 'turn-1',
          'item': <String, Object?>{
            'id': 'server-user-1',
            'type': 'userMessage',
            'content': <Object?>[
              <String, Object?>{'type': 'text', 'text': '这是怎么回事？'},
              <String, Object?>{'type': 'localImage', 'path': imagePath},
              <String, Object?>{
                'type': 'text',
                'text': '文本附件 agent-diagnostic-session-123.txt:\n日志内容',
              },
            ],
          },
        }),
      );

      expect(next.timeline, hasLength(1));
      expect(next.timeline.single.id, 'server-user-1');
      expect(next.timeline.single.text, '这是怎么回事？');
      expect(next.timeline.single.attachments, hasLength(2));
    },
  );

  test(
    'reconciles an image-only optimistic row with a renamed server item',
    () {
      const remotePath =
          '/root/.codex-mobile/uploads/'
          '9a94e845-fc5e-4ab1-9fcc-84fd6354-scaled_1000153437.jpg';
      final state = _state().copyWith(
        timeline: const <TimelineEntry>[
          TimelineEntry(
            id: 'local-user-123',
            kind: TimelineKind.userMessage,
            attachments: <MessageAttachment>[
              MessageAttachment(
                name: 'scaled_1000153437.jpg',
                remotePath: remotePath,
                mimeType: 'image/jpeg',
              ),
            ],
          ),
        ],
      );

      final started = reduceCodexNotification(
        state,
        _notification('item/started', {
          'threadId': 'thread-1',
          'turnId': 'turn-1',
          'item': <String, Object?>{
            'id': 'server-user-1',
            'type': 'userMessage',
            'content': <Object?>[
              <String, Object?>{'type': 'localImage', 'path': remotePath},
            ],
          },
        }),
      );
      final completed = reduceCodexNotification(
        started,
        _notification('item/completed', {
          'threadId': 'thread-1',
          'turnId': 'turn-1',
          'item': <String, Object?>{
            'id': 'server-user-1',
            'type': 'userMessage',
            'content': <Object?>[
              <String, Object?>{'type': 'localImage', 'path': remotePath},
            ],
          },
        }),
      );

      expect(started.timeline, hasLength(1));
      expect(completed.timeline, hasLength(1));
      expect(completed.timeline.single.id, 'server-user-1');
      expect(
        completed.timeline.single.attachments.single.name,
        '9a94e845-fc5e-4ab1-9fcc-84fd6354-scaled_1000153437.jpg',
      );
    },
  );

  test('reconciles a repeated image-only server item by remote path', () {
    const remotePath = '/tmp/9a94e845-scaled_1000153437.jpg';
    final state = _state().copyWith(
      timeline: const <TimelineEntry>[
        TimelineEntry(
          id: 'server-user-1',
          kind: TimelineKind.userMessage,
          attachments: <MessageAttachment>[
            MessageAttachment(
              name: 'scaled_1000153437.jpg',
              remotePath: remotePath,
              mimeType: 'image/jpeg',
            ),
          ],
          turnId: 'turn-1',
        ),
      ],
    );

    final next = reduceCodexNotification(
      state,
      _notification('item/completed', {
        'threadId': 'thread-1',
        'turnId': 'turn-1',
        'item': <String, Object?>{
          'id': 'server-user-2',
          'type': 'userMessage',
          'content': <Object?>[
            <String, Object?>{'type': 'localImage', 'path': remotePath},
          ],
        },
      }),
    );

    expect(next.timeline, hasLength(1));
    expect(next.timeline.single.id, 'server-user-2');
  });

  test('keeps image-only messages with different remote paths separate', () {
    final state = _state().copyWith(
      timeline: const <TimelineEntry>[
        TimelineEntry(
          id: 'local-user-123',
          kind: TimelineKind.userMessage,
          attachments: <MessageAttachment>[
            MessageAttachment(
              name: 'same.jpg',
              remotePath: '/tmp/first-same.jpg',
              mimeType: 'image/jpeg',
            ),
          ],
        ),
      ],
    );

    final next = reduceCodexNotification(
      state,
      _notification('item/started', {
        'threadId': 'thread-1',
        'turnId': 'turn-1',
        'item': <String, Object?>{
          'id': 'server-user-1',
          'type': 'userMessage',
          'content': <Object?>[
            <String, Object?>{
              'type': 'localImage',
              'path': '/tmp/second-same.jpg',
            },
          ],
        },
      }),
    );

    expect(next.timeline, hasLength(2));
  });

  test('does not reconcile images with different remote paths', () {
    final state = _state().copyWith(
      timeline: const <TimelineEntry>[
        TimelineEntry(
          id: 'local-user-123',
          kind: TimelineKind.userMessage,
          text: '这是啥？',
          attachments: <MessageAttachment>[
            MessageAttachment(
              name: 'camera-photo.jpg',
              remotePath: '/tmp/first-camera-photo.jpg',
              mimeType: 'image/jpeg',
            ),
          ],
        ),
      ],
    );

    final next = reduceCodexNotification(
      state,
      _notification('item/completed', {
        'threadId': 'thread-1',
        'turnId': 'turn-1',
        'item': <String, Object?>{
          'id': 'server-user-1',
          'type': 'userMessage',
          'content': <Object?>[
            <String, Object?>{'type': 'text', 'text': '这是啥？'},
            <String, Object?>{
              'type': 'localImage',
              'path': '/tmp/second-camera-photo.jpg',
            },
          ],
        },
      }),
    );

    expect(next.timeline, hasLength(2));
  });

  test('reconciles an empty started user item before completed content', () {
    final state = _state().copyWith(
      timeline: const <TimelineEntry>[
        TimelineEntry(
          id: 'local-user-123',
          kind: TimelineKind.userMessage,
          text: '再开个3分钟的',
        ),
      ],
    );

    final started = reduceCodexNotification(
      state,
      _notification('item/started', {
        'threadId': 'thread-1',
        'turnId': 'turn-1',
        'item': <String, Object?>{
          'id': 'server-user-1',
          'type': 'userMessage',
          'content': <Object?>[],
        },
      }),
    );
    expect(started.timeline, hasLength(1));
    expect(started.timeline.single.id, 'server-user-1');
    expect(started.timeline.single.text, '再开个3分钟的');

    final completed = reduceCodexNotification(
      started,
      _notification('item/completed', {
        'threadId': 'thread-1',
        'turnId': 'turn-1',
        'item': <String, Object?>{
          'id': 'server-user-1',
          'type': 'userMessage',
          'content': <Object?>[
            <String, Object?>{'type': 'text', 'text': '再开个3分钟的'},
          ],
        },
      }),
    );
    expect(completed.timeline, hasLength(1));
    expect(completed.timeline.single.id, 'server-user-1');
    expect(completed.timeline.single.text, '再开个3分钟的');
  });

  test('does not reconcile a different optimistic user message', () {
    final state = _state().copyWith(
      timeline: const <TimelineEntry>[
        TimelineEntry(
          id: 'local-user-123',
          kind: TimelineKind.userMessage,
          text: '第一条',
        ),
      ],
    );
    final next = reduceCodexNotification(
      state,
      _notification('item/started', {
        'threadId': 'thread-1',
        'turnId': 'turn-1',
        'item': <String, Object?>{
          'id': 'server-user-1',
          'type': 'userMessage',
          'content': <Object?>[
            <String, Object?>{'type': 'text', 'text': '第二条'},
          ],
        },
      }),
    );

    expect(next.timeline, hasLength(2));
  });

  test('folds repeated formal user item events into one row', () {
    var state = _state().copyWith(
      timeline: const <TimelineEntry>[
        TimelineEntry(
          id: 'server-user-1',
          kind: TimelineKind.userMessage,
          text: '再运行一个30秒的命令',
          turnId: 'turn-1',
        ),
      ],
    );
    for (final id in const [
      'server-user-2',
      'server-user-3',
      'server-user-4',
    ]) {
      state = reduceCodexNotification(
        state,
        _notification('item/completed', {
          'threadId': 'thread-1',
          'turnId': 'turn-1',
          'item': <String, Object?>{
            'id': id,
            'type': 'userMessage',
            'content': <Object?>[
              <String, Object?>{'type': 'text', 'text': '再运行一个30秒的命令'},
            ],
          },
        }),
      );
    }
    expect(state.timeline, hasLength(1));
    expect(state.timeline.single.id, 'server-user-4');
  });

  test('marks a command completed when the completion omits status', () {
    var state = reduceCodexNotification(
      _state(),
      _notification('item/started', {
        'threadId': 'thread-1',
        'turnId': 'turn-1',
        'item': <String, Object?>{
          'id': 'command-1',
          'type': 'commandExecution',
          'command': 'flutter test',
          'status': 'inProgress',
        },
      }),
    );

    expect(state.timeline.single.status, 'inProgress');

    state = reduceCodexNotification(
      state,
      _notification('item/completed', {
        'threadId': 'thread-1',
        'turnId': 'turn-1',
        'item': <String, Object?>{
          'id': 'command-1',
          'type': 'commandExecution',
          'command': 'flutter test',
        },
      }),
    );

    expect(state.timeline.single.status, 'completed');
  });

  test('reuses a completed command when resume changes only its turn id', () {
    var state = _state().copyWith(
      timeline: const <TimelineEntry>[
        TimelineEntry(
          id: 'command-1',
          kind: TimelineKind.command,
          command: 'git status',
          status: 'completed',
          output: 'clean',
          turnId: 'server-turn-1',
        ),
      ],
    );

    state = reduceCodexNotification(
      state,
      _notification('item/started', {
        'threadId': 'thread-1',
        'turnId': 'opencode-turn-1',
        'item': <String, Object?>{
          'id': 'command-1',
          'type': 'commandExecution',
          'command': 'git status',
          'status': 'inProgress',
        },
      }),
    );
    state = reduceCodexNotification(
      state,
      _notification('item/commandExecution/outputDelta', {
        'threadId': 'thread-1',
        'turnId': 'opencode-turn-1',
        'itemId': 'command-1',
        'delta': '\n仍然干净',
      }),
    );

    expect(state.timeline, hasLength(1));
    expect(state.timeline.single.status, 'completed');
    expect(state.timeline.single.output, 'clean\n仍然干净');
  });

  test('keeps the same item id separate across turns and kinds', () {
    var state = _state().copyWith(
      timeline: const <TimelineEntry>[
        TimelineEntry(
          id: 'shared-item',
          kind: TimelineKind.agentMessage,
          text: 'older turn',
          turnId: 'turn-1',
        ),
        TimelineEntry(
          id: 'shared-item',
          kind: TimelineKind.command,
          output: 'command output',
          turnId: 'turn-2',
        ),
      ],
    );

    state = reduceCodexNotification(
      state,
      _notification('item/agentMessage/delta', {
        'threadId': 'thread-1',
        'turnId': 'turn-2',
        'itemId': 'shared-item',
        'delta': 'current turn',
      }),
    );
    state = reduceCodexNotification(
      state,
      _notification('item/completed', {
        'threadId': 'thread-1',
        'turnId': 'turn-2',
        'item': <String, Object?>{
          'id': 'shared-item',
          'type': 'agentMessage',
          'status': 'completed',
        },
      }),
    );

    expect(state.timeline, hasLength(3));
    expect(
      state.timeline
          .firstWhere(
            (entry) =>
                entry.turnId == 'turn-1' &&
                entry.kind == TimelineKind.agentMessage,
          )
          .text,
      'older turn',
    );
    expect(
      state.timeline
          .firstWhere(
            (entry) =>
                entry.turnId == 'turn-2' && entry.kind == TimelineKind.command,
          )
          .output,
      'command output',
    );
    final currentMessage = state.timeline.firstWhere(
      (entry) =>
          entry.turnId == 'turn-2' && entry.kind == TimelineKind.agentMessage,
    );
    expect(currentMessage.text, 'current turn');
    expect(currentMessage.status, 'completed');
  });

  test('rejects an unscoped late parent item on an AgentWork page', () {
    final child = _state().copyWith(screen: AppScreen.agentWork);
    final unscoped = reduceCodexNotification(
      child,
      _notification('item/agentMessage/delta', {
        'turnId': 'parent-turn',
        'itemId': 'parent-message',
        'delta': 'late parent text',
      }),
    );
    final scoped = reduceCodexNotification(
      child,
      _notification('item/agentMessage/delta', {
        'threadId': 'thread-1',
        'turnId': 'child-turn',
        'itemId': 'child-message',
        'delta': 'child text',
      }),
    );

    expect(unscoped.timeline, isEmpty);
    expect(scoped.timeline.single.text, 'child text');
  });

  test('does not resurrect a terminal sub-agent in the same turn', () {
    final completed = _state().copyWith(
      timeline: const <TimelineEntry>[
        TimelineEntry(
          id: 'agent-item',
          kind: TimelineKind.subAgent,
          status: 'completed',
          turnId: 'turn-1',
          subAgentThreadId: 'child-thread',
        ),
      ],
    );
    final sameTurn = reduceCodexNotification(
      completed,
      _notification('item/completed', {
        'threadId': 'thread-1',
        'turnId': 'turn-1',
        'item': <String, Object?>{
          'id': 'agent-item',
          'type': 'subAgentActivity',
          'kind': 'interacted',
          'agentThreadId': 'child-thread',
        },
      }),
    );
    final laterTurn = reduceCodexNotification(
      completed,
      _notification('item/completed', {
        'threadId': 'thread-1',
        'turnId': 'turn-2',
        'item': <String, Object?>{
          'id': 'agent-item',
          'type': 'subAgentActivity',
          'kind': 'interacted',
          'agentThreadId': 'child-thread',
        },
      }),
    );

    expect(sameTurn.timeline.single.status, 'completed');
    expect(laterTurn.timeline, hasLength(2));
    expect(laterTurn.timeline[0].status, 'completed');
    expect(laterTurn.timeline[1].status, 'running');
  });

  test(
    'keeps a completed sub-agent when a late interruption updates its item',
    () {
      final completed = _state().copyWith(
        timeline: const <TimelineEntry>[
          TimelineEntry(
            id: 'agent-item',
            kind: TimelineKind.subAgent,
            status: 'completed',
            turnId: 'turn-1',
            subAgentThreadId: 'child-thread',
          ),
        ],
      );
      final late = reduceCodexNotification(
        completed,
        _notification('item/completed', {
          'threadId': 'thread-1',
          'turnId': 'turn-1',
          'item': <String, Object?>{
            'id': 'agent-item',
            'type': 'subAgentActivity',
            'kind': 'interrupted',
            'agentThreadId': 'child-thread',
          },
        }),
      );

      expect(late.timeline.single.status, 'completed');
    },
  );

  test('keeps active children running when their parent turn completes', () {
    final running = _state().copyWith(
      running: true,
      activeTurnId: 'turn-1',
      timeline: const <TimelineEntry>[
        TimelineEntry(
          id: 'agent-a',
          kind: TimelineKind.subAgent,
          status: 'running',
          turnId: 'turn-1',
          subAgentThreadId: 'child-a',
        ),
        TimelineEntry(
          id: 'agent-b',
          kind: TimelineKind.subAgent,
          status: 'completed',
          turnId: 'turn-1',
          subAgentThreadId: 'child-b',
        ),
      ],
    );

    final completed = reduceCodexNotification(
      running,
      _notification('turn/completed', {
        'threadId': 'thread-1',
        'turn': <String, Object?>{
          'id': 'turn-1',
          'status': <String, Object?>{'type': 'completed'},
        },
      }),
    );

    expect(completed.timeline.map((entry) => entry.status), <String>[
      'running',
      'completed',
    ]);
  });

  test('applies collab agent states to all activities in the turn', () {
    final running = _state().copyWith(
      timeline: const <TimelineEntry>[
        TimelineEntry(
          id: 'agent-started',
          kind: TimelineKind.subAgent,
          status: 'running',
          turnId: 'turn-1',
          subAgentThreadId: 'child-a',
        ),
        TimelineEntry(
          id: 'agent-updated',
          kind: TimelineKind.subAgent,
          status: 'running',
          turnId: 'turn-1',
          subAgentThreadId: 'child-a',
        ),
      ],
    );

    final completed = reduceCodexNotification(
      running,
      _notification('item/completed', {
        'threadId': 'thread-1',
        'turnId': 'turn-1',
        'item': <String, Object?>{
          'id': 'collab-state',
          'type': 'collabAgentToolCall',
          'status': 'completed',
          'agentsStates': <String, Object?>{
            'child-a': <String, Object?>{'status': 'completed'},
          },
        },
      }),
    );

    expect(
      completed.timeline
          .where((entry) => entry.kind == TimelineKind.subAgent)
          .map((entry) => entry.status),
      everyElement('completed'),
    );
  });

  test('collab completion upgrades a prior interrupted activity', () {
    final interrupted = _state().copyWith(
      timeline: const <TimelineEntry>[
        TimelineEntry(
          id: 'agent-item',
          kind: TimelineKind.subAgent,
          status: 'interrupted',
          turnId: 'turn-1',
          subAgentThreadId: 'child-a',
        ),
      ],
    );
    final completed = reduceCodexNotification(
      interrupted,
      _notification('item/completed', {
        'threadId': 'thread-1',
        'turnId': 'turn-1',
        'item': <String, Object?>{
          'id': 'collab-state',
          'type': 'collabAgentToolCall',
          'agentsStates': <String, Object?>{
            'child-a': <String, Object?>{'status': 'completed'},
          },
        },
      }),
    );

    expect(
      completed.timeline
          .where((entry) => entry.subAgentThreadId == 'child-a')
          .map((entry) => entry.status),
      everyElement('completed'),
    );
  });
}
