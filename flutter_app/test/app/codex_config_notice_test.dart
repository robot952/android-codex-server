import 'dart:convert';
import 'dart:typed_data';

import 'package:codex_remote/src/agent/thread_session_cache.dart';
import 'package:codex_remote/src/domain/models.dart';
import 'package:codex_remote/src/persistence/thread_snapshot_store.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/sub_agent_harness.dart';
import '../support/user_input_harness.dart' show drain;

// Observed with the native Codex 0.171.0 app-server and an isolated config:
// initialize emits configWarning(summary); each thread emits warning(message).
const _twoSettings =
    'Codex is ignoring 2 unrecognized configuration settings. Check for typos or deprecated settings.\n'
    '  user (/fixture/config.toml): `legacy_alpha` is ignored.\n'
    '  user (/fixture/config.toml): `legacy_beta` is ignored.';
const _oneSetting =
    'Codex is ignoring 1 unrecognized configuration setting. Check for typos or deprecated settings.\n'
    '  user (/fixture/config.toml): `legacy_alpha` is ignored.';

class _NoticePeer extends SubAgentSession {
  _NoticePeer(this.warning);
  String warning;

  void forThread(String threadId, String message) => emit({
    'method': 'warning',
    'params': {'threadId': threadId, 'message': message},
  });

  @override
  void write(Uint8List bytes) {
    final request = jsonDecode(utf8.decode(bytes)) as Map;
    if (request['method'] == 'initialized') {
      emit({
        'method': 'configWarning',
        'params': {'summary': warning, 'details': null},
      });
    }
    if (request['method'] == 'thread/resume') {
      // An echo in the same read cycle as the snapshot can be buffered and
      // replayed. It must not consume another notice or re-enter the history.
      forThread(request['params']['threadId'] as String, warning);
    }
    super.write(bytes);
  }
}

class _OldCache extends NoopThreadSnapshotStore {
  @override
  Future<ThreadSessionSnapshot?> read(String scope, String threadId) async {
    if (threadId != 'parent') return null;
    return ThreadSessionSnapshot(
      thread: const AgentThread(id: 'parent', source: 'vscode'),
      timeline: const [
        TimelineEntry(
          id: 'notice-100',
          kind: TimelineKind.notice,
          text: _twoSettings,
        ),
        TimelineEntry(
          id: 'notice-101',
          kind: TimelineKind.notice,
          text: _twoSettings,
        ),
        // User/assistant content quoting the same warning is not an alert.
        TimelineEntry(
          id: 'assistant-quote',
          kind: TimelineKind.agentMessage,
          text: _twoSettings,
        ),
        TimelineEntry(
          id: 'notice-102',
          kind: TimelineKind.notice,
          text: '其他警告',
        ),
      ],
      savedAtEpochMillis: DateTime.now().millisecondsSinceEpoch,
    );
  }
}

void main() {
  test(
    'an unseen startup warning or stale thread cannot consume the next visible notice',
    () async {
      final peer = _NoticePeer(_twoSettings);
      final h = SubAgentHarness(session: peer);
      addTearDown(h.close);
      // Simulate bootstrap/headless mode before the root UI subscribes.
      await h.start();
      final notices = <String>[];
      final sub = h.controller.codexConfigNotices.listen(notices.add);
      addTearDown(sub.cancel);
      peer.forThread('parent', _twoSettings);
      await drain();
      expect(notices, hasLength(1));
      // A late event from a different thread must not take over the visible UI
      // or mark a changed configuration as already shown.
      peer.forThread('old-thread', _oneSetting);
      await drain();
      expect(notices, hasLength(1));
      peer.forThread('parent', _oneSetting);
      await drain();
      expect(notices, hasLength(2));
      expect(
        h.controller.state.timeline.where((e) => e.kind == TimelineKind.notice),
        isEmpty,
      );
    },
  );

  test(
    'startup, resume, switch, reopen and restart report one configuration once',
    () async {
      final store = SubAgentStore();
      Future<void> exercise({required bool restart}) async {
        final peer = _NoticePeer(_twoSettings);
        final h = SubAgentHarness(session: peer, store: store);
        final notices = <String>[];
        final sub = h.controller.codexConfigNotices.listen(notices.add);
        try {
          peer.addThread('other-root');
          peer.threads['other-root']!['source'] = 'cli';
          await h.start();
          expect(notices.length, restart ? 0 : 1);
          for (final id in ['other-root', 'parent', 'parent']) {
            h.controller.backToThreadList();
            h.controller.openThread(AgentThread(id: id));
            await drain();
            peer.forThread(id, _twoSettings);
            await drain();
            expect(h.controller.state.activeThread?.id, id);
            expect(
              h.controller.state.timeline.where(
                (e) => e.kind == TimelineKind.notice && e.text == _twoSettings,
              ),
              isEmpty,
            );
          }
          expect(notices.length, restart ? 0 : 1);
          if (restart) {
            peer.warning = _oneSetting;
            peer.forThread('parent', _oneSetting);
            peer.forThread('parent', _oneSetting);
            peer.forThread('parent', '工具需要重新认证');
            peer.emit({
              'method': 'error',
              'params': {
                'threadId': 'parent',
                'error': {'message': '操作失败'},
              },
            });
            await drain();
            expect(notices, hasLength(1));
            final rows = h.controller.state.timeline
                .where((e) => e.kind == TimelineKind.notice)
                .map((e) => e.text);
            expect(rows, containsAll(['工具需要重新认证', '操作失败']));
            expect(rows, isNot(contains(_oneSetting)));
          }
        } finally {
          await sub.cancel();
          await h.close();
        }
      }

      await exercise(restart: false);
      await exercise(restart: true);
    },
  );

  test(
    'cached previews never repaint old duplicate config notices or hide unrelated content',
    () async {
      final h = SubAgentHarness(snapshots: _OldCache());
      final painted = <List<TimelineEntry>>[];
      final removeListener = h.controller.addListener(
        (s) => painted.add(s.timeline),
      );
      try {
        await h.start();
        final previews = painted
            .where((rows) => rows.any((e) => e.id == 'assistant-quote'))
            .toList();
        expect(previews, isNotEmpty);
        for (final rows in previews) {
          expect(
            rows.where(
              (e) => e.kind == TimelineKind.notice && e.text == _twoSettings,
            ),
            isEmpty,
          );
          expect(rows.map((e) => e.text), containsAll([_twoSettings, '其他警告']));
        }
      } finally {
        removeListener();
        await h.close();
      }
    },
  );
}
