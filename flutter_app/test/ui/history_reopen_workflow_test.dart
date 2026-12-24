import 'dart:convert';
import 'dart:typed_data';

import 'package:codex_remote/src/app/app_controller.dart';
import 'package:codex_remote/src/domain/models.dart';
import 'package:codex_remote/src/ui/theme.dart';
import 'package:codex_remote/src/ui/work_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/sub_agent_harness.dart';
import '../support/user_input_harness.dart' show drain;
import 'sub_agent_workflow_test.dart' show pumpSubAgentEvents;

void main({bool device = false}) {
  testWidgets(
    'running chat pages from a live-only preview to the first user message',
    (tester) async {
      if (!device) {
        tester.view.devicePixelRatio = 1;
        tester.view.physicalSize = const Size(390, 844);
        addTearDown(tester.view.reset);
      }
      final h = (await tester.runAsync(
        () async => SubAgentHarness(session: _ItemHistorySession()),
      ))!;
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.runAsync(h.close);
      });
      final peer = h.session as _ItemHistorySession;
      await tester.runAsync(() async {
        await h.controller
            .requestConnect(subAgentProfile)
            .timeout(const Duration(seconds: 8));
        await h.controller.ensureActiveAgent().timeout(
          const Duration(seconds: 8),
        );
        for (final item in peer.rows.skip(11)) {
          peer.item('parent', 'active-turn', item);
        }
        await drain();
        h.controller.openThread(
          const AgentThread(
            id: 'parent',
            title: '运行中的对话',
            activeTurnId: 'active-turn',
            updatedAt: 10,
            status: 'active',
          ),
        );
        await drain();
      });
      final controller = h.controller;
      await tester.pumpWidget(
        ProviderScope(
          overrides: [appControllerProvider.overrideWith((_) => controller)],
          child: MaterialApp(
            theme: buildCodexTheme(),
            home: const WorkScreen(),
          ),
        ),
      );
      await pumpSubAgentEvents(tester);
      expect(controller.state.running, isTrue);
      expect(controller.state.olderTurnsCursor, 'mobile-items-v1:40');
      final list = find.byType(CustomScrollView);
      final scroll = tester.widget<CustomScrollView>(list).controller!;
      Future<void> pull(String first, {bool exhausted = false}) async {
        for (var attempt = 0; attempt < 8; attempt++) {
          scroll.jumpTo(scroll.position.minScrollExtent);
          await tester.pump(const Duration(milliseconds: 32));
          if (scroll.position.extentBefore < 0.5) break;
        }
        final before = tester.getTopLeft(find.text(first)).dy;
        final finger = await tester.startGesture(
          tester.getTopLeft(list) + const Offset(120, 80),
        );
        await finger.moveBy(const Offset(0, 180));
        await tester.pump();
        expect(find.text(exhausted ? '暂无更早消息' : '松开加载更多'), findsOneWidget);
        await finger.up();
        await pumpSubAgentEvents(tester);
        await tester.pump(const Duration(milliseconds: 400));
        expect(controller.state.olderTurnsLoading, isFalse);
        expect(tester.getTopLeft(find.text(first)).dy, closeTo(before, 2));
      }

      await pull('历史消息 40');
      expect(controller.state.olderTurnsCursor, 'mobile-items-v1:20');
      expect(controller.state.timeline.first.id, 'row-20');
      await pull('历史消息 20');
      expect(controller.state.olderTurnsCursor, isNull);
      await pull('最早的提问', exhausted: true);
      expect(controller.state.timeline.map((e) => e.id), [
        for (var i = 0; i <= 60; i++) 'row-$i',
      ]);
      expect(controller.state.running, isTrue);
      expect(peer.pageReads, 2);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'reopen restores a missing old user before work, never as a new tail',
    (tester) async {
      if (!device) {
        tester.view.devicePixelRatio = 1;
        tester.view.physicalSize = const Size(390, 844);
        addTearDown(tester.view.reset);
      }
      final h = (await tester.runAsync(
        () async => SubAgentHarness(session: _PagedSession()),
      ))!;
      final peer = h.session as _PagedSession;
      final items = <Map<String, Object?>>[
        {
          'id': 'work',
          'type': 'commandExecution',
          'command': 'printf history-fixture',
          'status': 'completed',
        },
        {'id': 'compact', 'type': 'contextCompaction', 'status': 'completed'},
      ];
      peer.threads['parent']!['updatedAt'] = 10;
      peer.threads['parent']!['turns'] = <Map<String, Object?>>[
        {'id': 'active-turn', 'status': 'inProgress', 'items': items},
      ];
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.runAsync(h.close);
      });
      await tester.runAsync(
        () => h.start().timeout(const Duration(seconds: 8)),
      );
      await tester.pumpWidget(
        ProviderScope(
          overrides: [appControllerProvider.overrideWith((_) => h.controller)],
          child: MaterialApp(
            theme: buildCodexTheme(),
            home: const WorkScreen(),
          ),
        ),
      );
      await pumpSubAgentEvents(tester);
      expect(h.controller.state.timeline.map((row) => row.id), [
        'work',
        'compact',
      ]);
      items.insert(0, {
        'id': 'old-question',
        'type': 'userMessage',
        'content': [
          {'type': 'text', 'text': 'Previously sent request (fixture)'},
        ],
      });
      for (var revision = 11; revision <= 13; revision++) {
        h.controller.backToThreadList();
        await pumpSubAgentEvents(tester);
        peer.threads['parent']!['updatedAt'] = revision;
        h.controller.openThread(
          AgentThread(
            id: 'parent',
            title: 'History fixture',
            updatedAt: revision,
          ),
        );
        await pumpSubAgentEvents(tester);
        expect(h.controller.state.timeline.map((row) => row.id), [
          'old-question',
          'work',
          'compact',
        ]);
        expect(find.text('Previously sent request (fixture)'), findsOneWidget);
        expect(
          peer.requests.where((request) => request['method'] == 'turn/start'),
          isEmpty,
        );
        expect(tester.takeException(), isNull);
      }
    },
  );
  testWidgets('paged reopen retains answers before a new user-only turn', (
    tester,
  ) async {
    if (!device) {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(390, 844);
      addTearDown(tester.view.reset);
    }
    final h = (await tester.runAsync(
      () async => SubAgentHarness(session: _PagedSession()),
    ))!;
    final peer = h.session as _PagedSession;
    peer.threads['parent']!['updatedAt'] = 10;
    peer.threads['parent']!['turns'] = <Map<String, Object?>>[
      {
        'id': 'older-turn',
        'status': 'completed',
        'items': [
          {
            'id': 'answer',
            'type': 'agentMessage',
            'text': 'Earlier answer remains visible.',
          },
        ],
      },
      {
        'id': 'latest-turn',
        'status': 'inProgress',
        'items': [
          {
            'id': 'question',
            'type': 'userMessage',
            'content': [
              {'type': 'text', 'text': 'Latest question'},
            ],
          },
        ],
      },
    ];
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.runAsync(h.close);
    });
    await tester.runAsync(() => h.start().timeout(const Duration(seconds: 8)));
    await tester.pumpWidget(
      ProviderScope(
        overrides: [appControllerProvider.overrideWith((_) => h.controller)],
        child: MaterialApp(theme: buildCodexTheme(), home: const WorkScreen()),
      ),
    );
    await pumpSubAgentEvents(tester);
    expect(h.controller.state.loading, isFalse);
    expect(h.controller.state.olderTurnsLoading, isFalse);
    // Cold open no longer downloads a duplicate preview. The legacy runtime
    // still makes its existing single older-page read for a user-only tail.
    expect(peer.pageReads, 1);
    expect(find.text('Earlier answer remains visible.'), findsOneWidget);
    expect(find.text('Latest question'), findsOneWidget);

    for (var revision = 11; revision <= 13; revision++) {
      h.controller.backToThreadList();
      await pumpSubAgentEvents(tester);
      peer.threads['parent']!['updatedAt'] = revision;
      h.controller.openThread(
        AgentThread(id: 'parent', title: 'History test', updatedAt: revision),
      );
      await pumpSubAgentEvents(tester);
      expect(h.controller.state.loading, isFalse);
      expect(h.controller.state.timeline.map((row) => row.id), [
        'answer',
        'question',
      ]);
      expect(find.text('Earlier answer remains visible.'), findsOneWidget);
      expect(find.text('Latest question'), findsOneWidget);
      expect(
        peer.pageReads,
        1,
        reason: 'cached context avoids another full history read',
      );
    }

    final pagination = h.controller.loadOlderTurns();
    await pumpSubAgentEvents(tester);
    expect(h.controller.state.olderTurnsLoading, isFalse);
    await pagination;
    expect(h.controller.state.timeline.map((row) => row.id), [
      'answer',
      'question',
    ]);
    expect(h.controller.state.olderTurnsCursor, isNull);
    expect(tester.takeException(), isNull);
    if (device) {
      debugPrint('HISTORY_REOPEN_SCREENSHOT_READY');
      await Future<void>.delayed(const Duration(seconds: 5));
    }
  });
}

/// A single turn spanning three item pages, with a live event mid-request.
class _ItemHistorySession extends SubAgentSession {
  int pageReads = 0;
  final rows = <Map<String, Object?>>[
    {
      'id': 'row-0',
      'type': 'userMessage',
      'content': [
        {'type': 'text', 'text': '最早的提问'},
      ],
    },
    for (var i = 1; i < 60; i++)
      if (i.isOdd)
        {
          'id': 'row-$i',
          'type': 'commandExecution',
          'command': 'printf $i',
          'status': 'completed',
        }
      else
        {'id': 'row-$i', 'type': 'agentMessage', 'text': '历史消息 $i'},
  ];

  @override
  void write(Uint8List bytes) {
    final request = jsonDecode(utf8.decode(bytes)) as Map<String, dynamic>;
    final method = request['method'];
    if (method == 'initialize') {
      requests.add(request);
      emit({
        'id': request['id'],
        'result': {'codexRemoteHistoryVersion': 1},
      });
      return;
    }
    final opening = method == 'codexRemote/history/open';
    if (!opening && method != 'codexRemote/history/page') {
      super.write(bytes);
      return;
    }
    requests.add(request);
    final end = opening
        ? rows.length
        : int.parse((request['params']['cursor'] as String).split(':').last);
    final start = end - 20;
    if (!opening && ++pageReads == 1) {
      item('parent', 'active-turn', {
        'id': 'row-60',
        'type': 'agentMessage',
        'text': '翻页时收到的回复',
      });
    }
    final page = {
      'data': [
        {
          'id': 'active-turn',
          'status': 'inProgress',
          'items': rows.sublist(start, end),
        },
      ],
      'nextCursor': start == 0 ? null : 'mobile-items-v1:$start',
    };
    emit({
      'id': request['id'],
      'result': opening
          ? {
              'thread': {
                ...threads['parent']!,
                'updatedAt': 10,
                'status': {'type': 'active'},
                'turns': <Object>[],
              },
              'initialTurnsPage': page,
            }
          : page,
    });
  }
}

/// Uses the production JSONL adapter against a bounded protocol fixture.
class _PagedSession extends SubAgentSession {
  int pageReads = 0;

  @override
  void write(Uint8List bytes) {
    final request = jsonDecode(utf8.decode(bytes)) as Map<String, dynamic>;
    final method = request['method'];
    if (method != 'thread/resume' && method != 'thread/turns/list') {
      super.write(bytes);
      return;
    }
    requests.add(request);
    final params = request['params'] as Map;
    final thread = threads[params['threadId']]!;
    final turns = thread['turns'] as List<Map<String, Object?>>;
    final isResume = method == 'thread/resume';
    final paging = isResume ? params['initialTurnsPage'] as Map? : params;
    if (!isResume) pageReads++;
    final cursor = paging?['cursor'] as String?;
    final end = cursor == null ? turns.length : int.parse(cursor);
    final limit = paging?['limit'] as int? ?? 1;
    final start = (end - limit).clamp(0, turns.length);
    final page = {
      'data': turns.sublist(start, end).reversed.toList(),
      'nextCursor': start == 0 ? null : '$start',
    };
    emit({
      'id': request['id'],
      'result': isResume
          ? {
              'thread': {...thread, 'turns': <Object>[]},
              if (paging != null) 'initialTurnsPage': page,
            }
          : page,
    });
  }
}
