import 'dart:convert';
import 'dart:io';

import 'package:codex_remote/src/domain/models.dart';
import 'package:codex_remote/src/ui/sub_agent_presentation.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/sub_agent_harness.dart';
import '../support/user_input_harness.dart' show drain;

void main() {
  test(
    'old completion notification cannot claim a child missing from the list',
    () async {
      final h = SubAgentHarness();
      addTearDown(h.close);
      h.session.addThread('former-notification-child');
      h.session.threads['former-notification-child']!['source'] = {
        'subAgent': 'review',
      };
      await h.start();
      await h.controller.openCompletedThread(
        subAgentProfile.id,
        AgentKind.codex,
        'former-notification-child',
      );
      await drain();
      expect(h.controller.state.activeThread?.id, 'former-notification-child');
      expect(h.controller.state.screen, AppScreen.agentWork);
      expect(h.controller.state.isThreadReadOnly, isTrue);
      expect(
        h.session.requests.where(
          (r) =>
              r['method'] == 'thread/resume' &&
              r['params']?['threadId'] == 'former-notification-child',
        ),
        isEmpty,
      );
    },
  );

  for (final mainSource in ['', 'vscode']) {
    test('child messaging recipients do not turn a reopened main thread into '
        'a read-only agent (main source: "$mainSource")', () async {
      final h = SubAgentHarness();
      addTearDown(h.close);
      h.session.threads['parent']!['source'] = mainSource;
      h.session.addThread('child');
      h.session.threads['child']!['source'] = {'subAgent': 'review'};
      h.session.addThread('sibling');
      h.session.threads['sibling']!['source'] = {'subAgent': 'review'};
      await h.start();
      expect(h.controller.state.screen, AppScreen.work);

      // The child is entered directly, not by a parent/spawn card: the app
      // has no cached parent edge to help it recognise the reply recipient.
      h.session.collaboration(
        'child',
        {'sibling': 'running'},
        turn: 'child-turn',
        id: 'child-to-sibling',
        tool: 'sendMessage',
      );
      await drain();
      h.controller.backToThreadList();
      h.controller.openThread(
        const AgentThread(id: 'child', source: 'subAgent'),
      );
      await drain();
      expect(h.controller.state.screen, AppScreen.agentWork);
      expect(h.controller.state.isThreadReadOnly, isTrue);
      h.session.collaboration(
        'child',
        {'parent': 'running'},
        turn: 'child-turn',
        id: 'child-reply',
        tool: 'sendMessage',
      );
      await drain();
      // Re-entering the child now also exercises the historical replay of
      // the live reply, not just the item/completed notification.
      h.controller.backToThreadList();
      h.controller.openThread(
        const AgentThread(id: 'child', source: 'subAgent'),
      );
      await drain();
      expect(
        h.controller.state.timeline.any(
          (e) => e.subAgentActivity == 'sendMessage',
        ),
        isTrue,
      );

      h.controller.backToThreadList();
      h.controller.openThread(
        h.controller.state.threads.singleWhere((t) => t.id == 'parent'),
      );
      await drain();
      expect(h.controller.state.activeThread?.id, 'parent');
      expect(h.controller.state.screen, AppScreen.work);
      expect(h.controller.state.isThreadReadOnly, isFalse);
      await h.controller.sendMessage(text: '主会话继续');
      expect(
        h.session.requests.where(
          (r) =>
              r['method'] == 'turn/start' &&
              r['params']['threadId'] == 'parent',
        ),
        hasLength(1),
      );
      expect(
        h.session.requests.where(
          (r) =>
              r['params']?['threadId'] == 'child' &&
              (r['method'] == 'turn/start' || r['method'] == 'thread/resume'),
        ),
        isEmpty,
      );
    });
  }

  for (final targetIsChild in [false, true]) {
    test('opening an unknown message target resolves its own metadata '
        '(child: $targetIsChild)', () async {
      final h = SubAgentHarness();
      addTearDown(h.close);
      h.session.addThread('sender');
      h.session.threads['sender']!['source'] = {'subAgent': 'review'};
      h.session.addThread('recipient');
      h.session.threads['recipient']!['source'] = targetIsChild
          ? {'subAgent': 'review'}
          : 'vscode';
      await h.start();
      h.controller.backToThreadList();
      h.controller.openThread(
        const AgentThread(id: 'sender', source: 'subAgent'),
      );
      await drain();
      h.session.collaboration(
        'sender',
        {'recipient': 'running'},
        turn: 'sender-turn',
        id: 'send-to-peer',
        tool: 'sendMessage',
      );
      await drain();
      h.controller.openSubAgentThread('recipient', '收件人');
      await drain();
      final requests = h.session.requests
          .where((r) => r['params']?['threadId'] == 'recipient')
          .toList();
      expect(requests, isNotEmpty);
      expect(requests.first['method'], 'thread/read');
      expect(requests.first['params']['includeTurns'], isFalse);
      expect(h.controller.state.activeThread?.id, 'recipient');
      expect(
        h.controller.state.screen,
        targetIsChild ? AppScreen.agentWork : AppScreen.work,
      );
      expect(h.controller.state.isThreadReadOnly, targetIsChild);
      if (targetIsChild) {
        expect(requests.where((r) => r['method'] == 'thread/resume'), isEmpty);
      }
    });
  }

  test(
    'failed identity lookup keeps the current thread and never claims the recipient',
    () async {
      final h = SubAgentHarness();
      addTearDown(h.close);
      h.session.addThread('recipient');
      h.session.threads['recipient']!['source'] = 'vscode';
      await h.start();
      h.session.collaboration(
        'parent',
        {'recipient': 'running'},
        id: 'message',
        tool: 'sendMessage',
      );
      await drain();
      h.session.failNextResume.add('recipient');
      h.controller.openSubAgentThread('recipient', '收件人');
      await drain();
      expect(h.controller.state.activeThread?.id, 'parent');
      expect(h.controller.state.screen, AppScreen.work);
      expect(h.controller.state.isThreadReadOnly, isFalse);
      expect(h.controller.state.error, isNot(isNull));
      final methods = h.session.requests
          .where((r) => r['params']?['threadId'] == 'recipient')
          .map((r) => r['method']);
      expect(methods, ['thread/read']);
      // A transient failure must not become a lasting child identity.
      h.controller.openSubAgentThread('recipient', '收件人');
      await drain();
      expect(h.controller.state.activeThread?.id, 'recipient');
      expect(h.controller.state.screen, AppScreen.work);
      expect(h.controller.state.isThreadReadOnly, isFalse);
    },
  );

  test(
    'recorded live parallel, nested and followup events stay isolated',
    () async {
      // Codex 0.154.0, real configured provider, 2026-09-18. Only the IDs and
      // timestamps were normalized; these are actual collaboration event shapes.
      final events =
          jsonDecode(
                File(
                  'test/fixtures/subagent_live_events.json',
                ).readAsStringSync(),
              )
              as List;
      final h = SubAgentHarness();
      addTearDown(h.close);
      for (final id in ['alpha', 'beta', 'beta/gamma']) {
        h.session.addThread(id);
      }
      await h.start();
      var observedRestart = false;
      for (final raw in events) {
        final event = Map<String, Object?>.from(raw as Map);
        final params = Map<String, Object?>.from(event['params'] as Map);
        final thread = params['threadId'] as String;
        switch (event['method']) {
          case 'item/completed':
            h.session.item(
              thread,
              params['turnId'] as String,
              Map<String, Object?>.from(params['item'] as Map),
            );
          case 'turn/started':
            h.session.startTurn(
              thread,
              (params['turn'] as Map)['id'] as String,
            );
          case 'turn/completed':
            h.session.completeTurn(
              thread,
              (params['turn'] as Map)['id'] as String,
            );
        }
        await drain();
        final workers = h.controller.state.timeline
            .toBackgroundSubAgentPresentations();
        // The grandchild belongs only to beta, and wait is never a fake worker.
        expect(
          workers.map((x) => x.threadId).toSet().difference({'alpha', 'beta'}),
          isEmpty,
        );
        if (thread == 'alpha' &&
            event['method'] == 'turn/started' &&
            (params['turn'] as Map)['id'] == 'turn-6') {
          expect(
            workers.singleWhere((x) => x.threadId == 'alpha').status.isActive,
            isTrue,
          );
          observedRestart = true;
        }
      }
      expect(observedRestart, isTrue);
      final workers = h.controller.state.timeline
          .toBackgroundSubAgentPresentations();
      expect(workers.map((x) => x.name).toSet(), {'alpha', 'beta'});
      expect(
        workers.every((x) => x.status == SubAgentDisplayStatus.completed),
        isTrue,
      );
      h.controller.openSubAgentThread('beta', 'beta');
      await drain();
      expect(
        h.controller.state.timeline
            .toBackgroundSubAgentPresentations()
            .single
            .threadId,
        'beta/gamma',
      );
      h.controller.backFromSubAgentThread();
      await drain();
      expect(h.controller.state.activeThread?.id, 'parent');
      expect(
        h.controller.state.timeline.toBackgroundSubAgentPresentations(),
        hasLength(2),
      );
    },
  );
}
