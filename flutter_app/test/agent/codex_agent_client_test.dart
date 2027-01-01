import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:codex_remote/src/agent/agent_connection_manager.dart';
import 'package:codex_remote/src/agent/claude_code_agent_client.dart';
import 'package:codex_remote/src/agent/codex_agent_client.dart';
import 'package:codex_remote/src/agent/codex_protocol.dart';
import 'package:codex_remote/src/agent/opencode_agent_client.dart';
import 'package:codex_remote/src/agent/remote_agent_client.dart';
import 'package:codex_remote/src/agent/remote_bootstrap.dart';
import 'package:codex_remote/src/domain/model_catalog.dart';
import 'package:codex_remote/src/domain/models.dart';
import 'package:codex_remote/src/ssh/server_connection_manager.dart';
import 'package:codex_remote/src/ssh/ssh_server_client.dart';
import 'package:dartssh2/dartssh2.dart';
import 'package:flutter_test/flutter_test.dart';

List<String> _historyTimings(CodexAgentClient client) {
  final logs = <String>[];
  final subscription = client.events.listen((event) {
    if (event is RemoteAgentDiagnostic &&
        event.message.startsWith('timing ') &&
        (event.message.contains('stage=agent_resume_') ||
            event.message.contains('stage=agent_read_'))) {
      logs.add(event.message);
    }
  });
  addTearDown(subscription.cancel);
  return logs;
}

void _expectHistoryTimings(List<String> logs, Map<String, String> stages) {
  expect(logs, hasLength(stages.length * 2));
  for (final entry in stages.entries) {
    final pair = logs
        .where((line) => line.contains('stage=${entry.key} '))
        .toList();
    expect(pair, hasLength(2));
    expect(pair.first, contains('status=started'));
    expect(pair.last, contains('status=${entry.value}'));
    final operation = RegExp(
      r'operation=\d+',
    ).firstMatch(pair.first)!.group(0)!;
    expect(pair.last, contains(operation));
    for (final line in pair) {
      expect(line, contains('agent=codex'));
      expect(line, matches(RegExp(r'generation=\d+')));
      expect(line, matches(RegExp(r'elapsedMs=\d+')));
    }
  }
}

class _FakeCodexHost
    implements RemoteServerClient, RemoteServerKeepAliveClient {
  _FakeCodexHost({this.connected = true, this.keepAliveGate});

  bool connected;
  final Completer<void>? keepAliveGate;
  final Completer<void> closed = Completer<void>();
  int connectCount = 0;
  int disconnectCount = 0;
  int closeCount = 0;
  int runCount = 0;
  int keepAliveCount = 0;

  @override
  Future<void> connect(ServerProfile profile) async {
    connectCount++;
    connected = true;
  }

  @override
  Future<void> disconnect() async {
    disconnectCount++;
    connected = false;
    if (!closed.isCompleted) closed.complete();
  }

  @override
  Future<void> get done => closed.future;

  @override
  bool get isConnected => connected;

  @override
  Future<void> keepAlive() async {
    keepAliveCount++;
    await keepAliveGate?.future;
  }

  @override
  Future<ServerMetrics> readServerMetrics(ServerProfile profile) {
    throw UnimplementedError();
  }

  @override
  SSHClient requireSshClient() => throw UnimplementedError();

  @override
  Future<String> probeFingerprint(ServerProfile profile) {
    throw UnimplementedError();
  }

  @override
  Future<String> run(
    String command, {
    Duration timeout = const Duration(seconds: 15),
    int maxOutputBytes = 1024 * 1024,
  }) {
    runCount++;
    throw UnimplementedError();
  }

  @override
  void close() {
    closeCount++;
    connected = false;
    if (!closed.isCompleted) closed.complete();
  }

  void fail(Object error) {
    connected = false;
    if (!closed.isCompleted) closed.completeError(error);
  }
}

class _ThreadListHost extends _FakeCodexHost
    implements RemoteServerScriptClient {
  @override
  Future<String> runShellScript(
    String script, {
    Duration timeout = const Duration(seconds: 15),
    int maxOutputBytes = 1024 * 1024,
  }) async => '__CODEX_GLOBAL_MODEL_PROVIDER=test-provider';
}

class _FakeCodexSession implements CodexSession, RemoteServerProcessSession {
  _FakeCodexSession({
    this.models = const [],
    this.results = const {},
    this.replyFor,
  });

  final List<Map<String, Object?>> models;
  final Map<String, Object?> results;
  final Map<String, Object?> Function(Map<String, Object?> request)? replyFor;
  final StreamController<Uint8List> _stdout = StreamController<Uint8List>(
    sync: true,
  );
  final StreamController<Uint8List> _stderr = StreamController<Uint8List>(
    sync: true,
  );
  final List<String> writes = <String>[];
  final Completer<void> _done = Completer<void>();
  int flushCount = 0;
  bool terminated = false;

  void notify(String method, Map<String, Object?> params) {
    _stdout.add(
      Uint8List.fromList(
        utf8.encode('${jsonEncode({'method': method, 'params': params})}\n'),
      ),
    );
  }

  @override
  Stream<Uint8List> get stdout => _stdout.stream;

  @override
  Stream<Uint8List> get stderr => _stderr.stream;

  @override
  Future<void> get done => _done.future;

  @override
  void write(Uint8List data) {
    final line = utf8.decode(data);
    writes.add(line);
    final payload = jsonDecode(line) as Map<String, Object?>;
    final id = payload['id'];
    if (id == null) return;
    final result = payload['method'] == 'model/list'
        ? <String, Object?>{
            'data': models
                .where(
                  (model) =>
                      (payload['params'] as Map?)?['includeHidden'] == true ||
                      model['hidden'] != true,
                )
                .toList(),
            'nextCursor': null,
          }
        : results[payload['method']] ?? <String, Object?>{};
    scheduleMicrotask(() {
      if (!_stdout.isClosed) {
        _stdout.add(
          Uint8List.fromList(
            utf8.encode(
              '${jsonEncode(<String, Object?>{'id': id, ...?replyFor?.call(payload), if (replyFor == null) 'result': result})}\n',
            ),
          ),
        );
      }
    });
  }

  @override
  void terminate() {
    terminated = true;
    if (!_done.isCompleted) _done.complete();
    unawaited(_stdout.close());
    unawaited(_stderr.close());
  }
}

class _FakeLocalCodexHost extends _FakeCodexHost
    implements LocalRemoteServerClient, RemoteServerCodexProcessClient {
  _FakeLocalCodexHost(this.session);

  final RemoteServerProcessSession session;
  int openCount = 0;

  @override
  Future<RemoteServerProcessSession> openCodexAppServer() async {
    openCount++;
    return session;
  }
}

class _ExitingSession extends _FakeCodexSession {
  _ExitingSession(this.lastStderr, {this.transportError});

  final String lastStderr;
  final Object? transportError;

  @override
  void write(Uint8List data) {
    if (_done.isCompleted) return;
    if (transportError == null) {
      _done.complete();
    } else {
      _done.completeError(transportError!);
    }
    // SSH can report the channel close before delivering stderr. Also
    // exercise shells that leave the final error without a newline.
    Timer.run(() {
      if (!_stderr.isClosed) {
        _stderr.add(Uint8List.fromList(utf8.encode(lastStderr)));
        unawaited(_stderr.close());
      }
    });
  }
}

class _FakeLocalOpenCodeHost extends _FakeCodexHost
    implements LocalRemoteServerClient, RemoteServerAgentProcessClient {
  _FakeLocalOpenCodeHost(this.session);

  final RemoteServerProcessSession session;
  int openCount = 0;
  AgentKind? openedAgent;

  @override
  Future<RemoteServerProcessSession> openAgentAppServer(AgentKind agent) async {
    openCount++;
    openedAgent = agent;
    return session;
  }
}

class _FakeSshSocket implements SSHSocket {
  final StreamController<Uint8List> _incoming = StreamController<Uint8List>(
    sync: true,
  );
  final StreamController<List<int>> _outgoing = StreamController<List<int>>(
    sync: true,
  );
  final Completer<void> _done = Completer<void>();
  final List<Uint8List> writes = <Uint8List>[];

  _FakeSshSocket() {
    _outgoing.stream.listen((bytes) => writes.add(Uint8List.fromList(bytes)));
  }

  @override
  Stream<Uint8List> get stream => _incoming.stream;

  @override
  StreamSink<List<int>> get sink => _outgoing.sink;

  @override
  Future<void> get done => _done.future;

  @override
  Future<void> close() async => destroy();

  @override
  void destroy() {
    if (!_done.isCompleted) _done.complete();
    unawaited(_incoming.close());
    unawaited(_outgoing.close());
  }

  @override
  Future<void> flush() async {}

  void add(List<int> bytes) => _incoming.add(Uint8List.fromList(bytes));
}

void main() {
  group('thread repair', () {
    const profile = ServerProfile(id: 's', remoteCommand: 'codex app-server');
    const key = AgentConnectionKey(profileId: 's', agent: AgentKind.codex);
    const fresh = {
      'thread': {
        'id': 'new',
        'cwd': '/project',
        'turns': [],
        'status': {'type': 'idle'},
      },
    };
    const messages = [
      (assistant: false, text: 'synthetic user text'),
      (assistant: true, text: 'synthetic assistant text'),
    ];
    Future<CodexAgentClient> open(_FakeCodexSession session) async {
      final client = CodexAgentClient(sessionOpener: (_, _) async => session);
      addTearDown(client.close);
      await client.connect(profile, _FakeCodexHost());
      return client;
    }

    List<dynamic> calls(_FakeCodexSession session) => session.writes
        .map(jsonDecode)
        .where((r) => !['initialize', 'initialized'].contains(r['method']))
        .toList();

    group('original repair preflight', () {
      const target = {
        'id': 'source',
        'path': '/sessions/rollout-date-source.jsonl',
        'cwd': '/project',
        'source': 'vscode',
        'ephemeral': false,
        'canAcceptDirectInput': true,
        'status': {'type': 'idle'},
        'turns': [],
      };
      const loaded = {
        'data': ['source'],
        'nextCursor': null,
      };

      test('checks every loaded thread and reads only metadata', () async {
        final wire = _FakeCodexSession(
          replyFor: (call) {
            final params = call['params'] as Map?;
            return {
              'result': switch (call['method']) {
                'thread/loaded/list' =>
                  params!['cursor'] == null
                      ? {
                          'data': ['source'],
                          'nextCursor': 'after-source',
                        }
                      : {
                          'data': ['other'],
                          'nextCursor': null,
                        },
                'thread/read' => {
                  'thread': {...target, 'id': params!['threadId']},
                },
                _ => {},
              },
            };
          },
        );
        final hosts = ServerConnectionManager(
          clientFactory: _FakeCodexHost.new,
        );
        addTearDown(hosts.close);
        final manager = AgentConnectionManager(
          hosts,
          clientFactory: (_) =>
              CodexAgentClient(sessionOpener: (_, _) async => wire),
        );
        addTearDown(manager.close);
        expect(manager.supportsOriginalRepair(key), isFalse);
        await hosts.connect(profile);
        await manager.connect(profile, AgentKind.codex);
        expect(manager.supportsOriginalRepair(key), isTrue);
        final result = await manager.inspectRepairThread(key, 'source');
        expect(result, (path: target['path'], cwd: '/project'));
        final requests = calls(wire);
        expect(requests.map((r) => r['method']), [
          'thread/loaded/list',
          'thread/loaded/list',
          'thread/read',
          'thread/read',
        ]);
        expect(requests[1]['params']['cursor'], 'after-source');
        expect(requests[2]['params'], {
          'threadId': 'other',
          'includeTurns': false,
        });
        expect(requests[3]['params'], {
          'threadId': 'source',
          'includeTurns': false,
        });
      });

      test('local Windows stdio accepts absolute paths for a reload', () async {
        const path = r'C:\sessions\rollout-date-source.jsonl';
        const cwd = r'D:\my project';
        final wire = _FakeCodexSession(
          results: {
            'thread/loaded/list': loaded,
            'thread/read': {
              'thread': {...target, 'path': path, 'cwd': cwd},
            },
          },
        );
        final client = CodexAgentClient();
        addTearDown(client.close);
        await client.connect(
          profile.copyWith(remoteCommand: 'codex.exe app-server'),
          _FakeLocalCodexHost(wire),
        );
        expect(client.supportsOriginalRepair, isTrue);
        expect(await client.inspectRepairThread('source'), (
          path: path,
          cwd: cwd,
        ));
      });

      test('systemError requires proof that the last turn failed', () async {
        for (final status in ['failed', 'inProgress', 'unknown']) {
          final wire = _FakeCodexSession(
            results: {
              'thread/loaded/list': loaded,
              'thread/read': {
                'thread': {
                  ...target,
                  'status': {'type': 'systemError'},
                },
              },
              'thread/turns/list': {
                'data': [
                  {'id': 'turn', 'status': status},
                ],
              },
            },
          );
          final client = await open(wire);
          final result = client.inspectRepairThread('source');
          if (status == 'failed') {
            expect((await result).path, target['path']);
          } else {
            await expectLater(result, throwsStateError);
          }
          expect(calls(wire).last['params'], {
            'threadId': 'source',
            'limit': 1,
            'sortDirection': 'desc',
            'itemsView': 'notLoaded',
          });
        }
      });

      test(
        'rejects busy or unverified threads, including offscreen tasks',
        () async {
          for (final change in <Map<String, Object?>>[
            {'id': 'other'},
            {'ephemeral': true},
            {'canAcceptDirectInput': null},
            {'canAcceptDirectInput': false},
            {'parentThreadId': 'parent'},
            {'attachedToThreadId': 'parent'},
            {
              'source': {'subAgent': 'other'},
            },
            {'path': '/sessions/rollout-date-other.jsonl'},
            {'cwd': ''},
            {'activeTurnId': 'turn'},
            {
              'turns': [
                {'status': 'inProgress'},
              ],
            },
            {
              'status': {'type': 'notLoaded'},
            },
            {
              'status': {'type': 'unknown'},
            },
            {'status': null},
          ]) {
            final wire = _FakeCodexSession(
              results: {
                'thread/loaded/list': loaded,
                'thread/read': {
                  'thread': {...target, ...change},
                },
              },
            );
            final client = await open(wire);
            await expectLater(
              client.inspectRepairThread('source'),
              throwsStateError,
              reason: change.toString(),
            );
          }
          final wire = _FakeCodexSession(
            results: {
              'thread/loaded/list': {
                'data': ['source', 'hidden'],
                'nextCursor': null,
              },
              'thread/read': {
                'thread': {
                  'id': 'hidden',
                  'status': {'type': 'active'},
                },
              },
            },
          );
          final client = await open(wire);
          await expectLater(
            client.inspectRepairThread('source'),
            throwsA(
              isA<StateError>().having(
                (e) => e.message,
                'message',
                contains('还有任务'),
              ),
            ),
          );
        },
      );

      test(
        'refuses missing targets, ambiguous paging and raw RPC errors',
        () async {
          for (final response in [
            {
              'result': {'data': [], 'nextCursor': null},
            },
            {
              'result': {
                'data': ['source'],
              },
            },
            {
              'result': {
                'data': ['source'],
                'nextCursor': 'loop',
              },
            },
            {
              'result': {
                'data': ['source', 42],
                'nextCursor': null,
              },
            },
            {
              'error': {'code': -32603, 'message': 'private-fixture'},
            },
          ]) {
            final wire = _FakeCodexSession(
              replyFor: (call) => call['method'] == 'thread/loaded/list'
                  ? response
                  : {'result': {}},
            );
            final client = await open(wire);
            await expectLater(
              client.inspectRepairThread('source'),
              throwsA(
                isA<StateError>().having(
                  (e) => e.message,
                  'message',
                  isNot(contains('private-fixture')),
                ),
              ),
            );
            expect(calls(wire).length, lessThanOrEqualTo(2));
          }
        },
      );

      test(
        'rejects durable or custom launchers without touching their threads',
        () async {
          for (final command in [
            'codex app-server --listen ws://127.0.0.1:8000',
            'custom-bridge app-server',
            'codex app-server',
          ]) {
            final wire = _FakeCodexSession();
            final client = CodexAgentClient(
              sessionOpener: (_, _) async => wire,
              useDurableTransport: command == 'codex app-server',
            );
            addTearDown(client.close);
            await client.connect(
              profile.copyWith(remoteCommand: command),
              _FakeCodexHost(),
            );
            expect(client.supportsOriginalRepair, isFalse);
            await expectLater(
              client.inspectRepairThread('source'),
              throwsStateError,
            );
            expect(calls(wire), isEmpty);
          }
        },
      );

      test(
        'a turn starting or connection changing invalidates the inspection',
        () async {
          for (final disconnect in [false, true]) {
            final wire = _FakeCodexSession(
              results: {
                'thread/loaded/list': loaded,
                'thread/read': {'thread': target},
              },
            );
            final client = await open(wire);
            final pending = expectLater(
              client.inspectRepairThread('source'),
              throwsStateError,
            );
            if (disconnect) {
              await client.disconnect();
            } else {
              wire.notify('turn/started', {
                'threadId': 'other',
                'turn': {'id': 'new'},
              });
            }
            await pending;
          }
        },
      );
    });

    test(
      'creates an independent thread and imports only typed text once',
      () async {
        final wire = _FakeCodexSession(results: {'thread/start': fresh});
        final hosts = ServerConnectionManager(
          clientFactory: _FakeCodexHost.new,
        );
        addTearDown(hosts.close);
        final manager = AgentConnectionManager(
          hosts,
          clientFactory: (_) =>
              CodexAgentClient(sessionOpener: (_, _) async => wire),
        );
        addTearDown(manager.close);
        expect(manager.supportsThreadRepair(key), isFalse);
        await hosts.connect(profile);
        await manager.connect(profile, AgentKind.codex);
        expect(manager.supportsThreadRepair(key), isTrue);
        final context = messages.toList();
        final pending = manager.createRepairedThread(
          key,
          sourceThreadId: 'source',
          cwd: '/project',
          model: 'mock-model',
          messages: context,
          approvalMode: ApprovalMode.autoApprove,
          sandbox: SandboxChoice.readOnly,
        );
        context.clear();
        final repaired = await pending;
        expect(repaired.thread.id, 'new');
        expect(repaired.timeline, isEmpty);
        final requests = calls(wire);
        expect(requests.map((r) => r['method']), [
          'thread/start',
          'thread/inject_items',
        ]);
        final start = requests.first['params'];
        expect(start['cwd'], '/project');
        expect(start['model'], 'mock-model');
        expect(start['sandbox'], 'read-only');
        expect(start['approvalPolicy'], 'on-request');
        expect(start['ephemeral'], isFalse);
        expect(requests.last['params'], {
          'threadId': 'new',
          'items': [
            {
              'type': 'message',
              'role': 'user',
              'content': [
                {'type': 'input_text', 'text': messages.first.text},
              ],
            },
            {
              'type': 'message',
              'role': 'assistant',
              'phase': 'final_answer',
              'content': [
                {'type': 'output_text', 'text': messages.last.text},
              ],
            },
          ],
        });
        expect(wire.writes.join(), isNot(contains('source')));
        await manager.disconnect(profile.id);
        expect(manager.supportsThreadRepair(key), isFalse);
      },
    );

    test(
      'only Codex can import context and an empty history skips injection',
      () async {
        for (final client in [ClaudeCodeAgentClient(), OpenCodeAgentClient()]) {
          addTearDown(client.close);
          await expectLater(
            client.createRepairedThread(
              sourceThreadId: 'source',
              cwd: '/project',
              messages: messages,
            ),
            throwsUnsupportedError,
          );
        }
        final wire = _FakeCodexSession(results: {'thread/start': fresh});
        final client = await open(wire);
        final created = await client.createRepairedThread(
          sourceThreadId: 'source',
          cwd: '/project',
          messages: const [],
        );
        expect(created.thread.id, 'new');
        expect(calls(wire).single['method'], 'thread/start');
      },
    );

    test(
      'validates the entire bounded input before creating a new thread',
      () async {
        final wire = _FakeCodexSession(results: {'thread/start': fresh});
        final client = await open(wire);
        for (final invalid in [
          List.filled(121, messages.first),
          [(assistant: false, text: ' ')],
          [(assistant: false, text: '😀' * 30000), messages.last],
        ]) {
          await expectLater(
            client.createRepairedThread(
              sourceThreadId: 'source',
              cwd: '/project',
              messages: invalid,
            ),
            throwsArgumentError,
          );
        }
        expect(calls(wire), isEmpty);
        await client.createRepairedThread(
          sourceThreadId: 'source',
          cwd: '/project',
          messages: List.filled(120, (assistant: false, text: 'a' * 500)),
        );
        expect(calls(wire), hasLength(2));
      },
    );

    test(
      'never appends to the source, an existing thread or an active task',
      () async {
        for (final fields in [
          {'id': 'source'},
          {'id': ' '},
          {'status': 'active'},
          {'activeTurnId': 'busy'},
          {
            'turns': [
              {'id': 'existing'},
            ],
          },
          {'preview': 'previous'},
          {'cwd': '/elsewhere'},
          {'forkedFromId': 'source'},
          {'ephemeral': true},
        ]) {
          final wire = _FakeCodexSession(
            results: {
              'thread/start': {
                'thread': {'id': 'new', ...fields},
              },
            },
          );
          final client = await open(wire);
          await expectLater(
            client.createRepairedThread(
              sourceThreadId: 'source',
              cwd: '/project',
              messages: messages,
            ),
            throwsStateError,
          );
          expect(calls(wire).single['method'], 'thread/start');
        }
      },
    );

    test(
      'a connection change before injection invalidates the repair',
      () async {
        late final CodexAgentClient client;
        final wire = _FakeCodexSession(
          replyFor: (r) {
            if (r['method'] == 'thread/start') {
              scheduleMicrotask(() => unawaited(client.disconnect()));
              return {'result': fresh};
            }
            return {'result': {}};
          },
        );
        client = await open(wire);
        await expectLater(
          client.createRepairedThread(
            sourceThreadId: 'source',
            cwd: '/project',
            messages: messages,
          ),
          throwsStateError,
        );
        expect(calls(wire).single['method'], 'thread/start');
      },
    );

    test(
      'no retry, model request or echoed history on injection failure',
      () async {
        for (final code in [-32601, -32602]) {
          final wire = _FakeCodexSession(
            replyFor: (r) => switch (r['method']) {
              'thread/start' => {'result': fresh},
              'thread/inject_items' => {
                'error': {'code': code, 'message': messages.first.text},
              },
              _ => {'result': {}},
            },
          );
          final client = await open(wire);
          await expectLater(
            client.createRepairedThread(
              sourceThreadId: 'source',
              cwd: '/project',
              messages: messages,
            ),
            throwsA(
              allOf(
                code == -32601 ? isA<UnsupportedError>() : isA<StateError>(),
                predicate<Object>(
                  (error) => !error.toString().contains(messages.first.text),
                ),
              ),
            ),
          );
          expect(calls(wire).map((r) => r['method']), [
            'thread/start',
            'thread/inject_items',
          ]);
        }
      },
    );
  });

  group('history edit', () {
    Future<CodexAgentClient> open(_FakeCodexSession session) async {
      final client = CodexAgentClient(sessionOpener: (_, _) async => session);
      addTearDown(client.close);
      await client.connect(
        const ServerProfile(id: 's', remoteCommand: 'codex app-server'),
        _FakeCodexHost(),
      );
      return client;
    }

    test(
      'verifies the first input before steering and reverts by ID once',
      () async {
        final session = _FakeCodexSession(
          replyFor: (request) => {
            'result': switch (request['method']) {
              'thread/resume' || 'thread/revert' => {
                'thread': {'id': 'source', 'turns': [], 'cwd': '/project'},
              },
              'thread/items/list' =>
                (request['params'] as Map)['cursor'] == null
                    ? {
                        'data': [
                          {
                            'turnId': 'anchor',
                            'item': {
                              'type': 'contextCompaction',
                              'id': 'compact',
                            },
                          },
                        ],
                        'nextCursor': 'next',
                      }
                    : {
                        'data': [
                          for (final id in ['first', 'steer'])
                            {
                              'turnId': 'anchor',
                              'item': {
                                'type': 'userMessage',
                                'id': id,
                                'content': [
                                  {'type': 'text', 'text': 'same'},
                                  {'type': 'localImage', 'path': '/a.png'},
                                ],
                              },
                            },
                        ],
                      },
              _ => {},
            },
          },
        );
        final client = await open(session);
        expect(client.supportsRevertAtTurn, isTrue);
        await client.resumeThread('source');
        final user = await client.firstUserMessageAtTurn(
          threadId: 'source',
          turnId: 'anchor',
        );
        expect(user.id, 'first');
        expect(user.text, 'same');
        expect(user.attachments.single.remotePath, '/a.png');
        expect(
          client.canReuseThread('source', ApprovalMode.requestApproval),
          isTrue,
        );
        final thread = await client.revertAtTurn(
          threadId: 'source',
          turnId: 'anchor',
        );
        expect(thread.cwd, '/project');
        expect(
          client.canReuseThread('source', ApprovalMode.requestApproval),
          isFalse,
        );
        final requests = session.writes.map(jsonDecode);
        const selector = {
          'threadId': 'source',
          'turnId': 'anchor',
          'sortDirection': 'asc',
          'limit': 4,
        };
        expect(
          requests
              .where((r) => r['method'] == 'thread/items/list')
              .map((r) => r['params']),
          [
            selector,
            {...selector, 'cursor': 'next'},
          ],
        );
        expect(
          requests.singleWhere((r) => r['method'] == 'thread/revert')['params'],
          {'threadId': 'source', 'beforeTurnId': 'anchor'},
        );
        expect(
          requests.map((r) => r['method']),
          isNot(contains('thread/rollback')),
        );
      },
    );

    test('rejects mismatched, malformed or cyclic item pages', () async {
      for (final record in [
        {
          'turnId': 'other',
          'item': {
            'type': 'userMessage',
            'id': 'u',
            'content': [
              {'type': 'text', 'text': 'hi'},
            ],
          },
        },
        {'turnId': 'anchor', 'item': null},
        {
          'turnId': 'anchor',
          'item': {'type': 'agentMessage', 'id': 'a'},
        },
      ]) {
        final session = _FakeCodexSession(
          results: {
            'thread/items/list': {
              'data': [record],
              'nextCursor': 'cycle',
            },
          },
        );
        final client = await open(session);
        await expectLater(
          client.firstUserMessageAtTurn(threadId: 'source', turnId: 'anchor'),
          throwsStateError,
        );
        expect(
          session.writes
              .where((line) => line.contains('thread/items/list'))
              .length,
          lessThanOrEqualTo(2),
        );
        expect(session.writes, isNot(contains(contains('thread/revert'))));
      }
    });

    test('refuses a response for a different thread', () async {
      final client = await open(
        _FakeCodexSession(
          results: const {
            'thread/revert': {
              'thread': {'id': 'other'},
            },
          },
        ),
      );
      await expectLater(
        client.revertAtTurn(threadId: 'source', turnId: 'anchor'),
        throwsStateError,
      );
    });

    test(
      'only unknown methods disable editing, no count-based retry',
      () async {
        for (final code in [-32601, -32602]) {
          final session = _FakeCodexSession(
            replyFor: (request) => request['method'] == 'thread/revert'
                ? {
                    'error': {'code': code, 'message': 'rejected'},
                  }
                : {'result': {}},
          );
          final client = await open(session);
          await expectLater(
            client.revertAtTurn(threadId: 'source', turnId: 'anchor'),
            code == -32601
                ? throwsA(
                    isA<UnsupportedError>().having(
                      (e) => e.message,
                      'message',
                      contains('升级'),
                    ),
                  )
                : throwsA(isA<CodexRpcException>()),
          );
          expect(client.supportsRevertAtTurn, code != -32601);
          expect(
            session.writes.where((line) => line.contains('thread/revert')),
            hasLength(1),
          );
          expect(session.writes, isNot(contains(contains('thread/rollback'))));
        }
      },
    );
  });

  test(
    'fork pins the selected turn and safely parses only the new thread',
    () async {
      final session = _FakeCodexSession(
        results: {
          'initialize': {
            'userAgent':
                'codex_remote_android/0.171.0 (Linux; arm64) unknown (android; 1.0)',
          },
          'thread/fork': {
            'thread': {
              'id': 'branch',
              'forkedFromId': 'source',
              'cwd': '/project',
            },
          },
        },
      );
      final client = CodexAgentClient(sessionOpener: (_, _) async => session);
      addTearDown(client.close);
      await client.connect(
        const ServerProfile(id: 's', remoteCommand: 'codex app-server'),
        _FakeCodexHost(),
      );
      expect(client.supportsForkAtTurn, isTrue);
      final branch = await client.forkAtTurn(
        threadId: 'source',
        turnId: 'anchor',
      );
      expect(branch.id, 'branch');
      final request = session.writes
          .map(jsonDecode)
          .where((r) => r['method'] == 'thread/fork')
          .single;
      expect(request['params'], containsPair('threadId', 'source'));
      expect(request['params'], containsPair('lastTurnId', 'anchor'));
      expect(request['params'], containsPair('excludeTurns', true));
      expect(
        request['params']['sandbox'],
        ApprovalMode.requestApproval.sandbox.wireValue,
      );
      expect(
        request['params']['approvalPolicy'],
        ApprovalMode.requestApproval.approvalPolicy,
      );
      expect(session.writes, isNot(contains(contains('thread/rollback'))));
      await client.disconnect();
      expect(client.supportsForkAtTurn, isFalse);
    },
  );

  test(
    'fork only accepts proven native versions and independent branch identities',
    () async {
      for (final ua in [
        null,
        'custom',
        'codex_remote_android/0.10.1 (android/1.8.0)',
        'codex_remote_android/0.153.2 (Linux)',
        'codex_remote_android/0.169.0-alpha (Linux)',
        'codex_remote_android/0.153.3 (Linux)',
      ]) {
        final session = _FakeCodexSession(
          results: {
            'initialize': {'userAgent': ua},
            'thread/fork': {
              'thread': {'id': 'source'},
            },
          },
        );
        final client = CodexAgentClient(sessionOpener: (_, _) async => session);
        await client.connect(
          const ServerProfile(id: 's', remoteCommand: 'codex app-server'),
          _FakeCodexHost(),
        );
        final verified = ua?.contains('/0.153.3 ') ?? false;
        await expectLater(
          client.forkAtTurn(threadId: 'source', turnId: 'anchor'),
          verified ? throwsStateError : throwsUnsupportedError,
        );
        expect(
          session.writes.where(
            (line) => line.contains('"method":"thread/fork"'),
          ),
          hasLength(verified ? 1 : 0),
        );
        await client.disconnect();
        client.close();
      }
    },
  );

  test(
    'item history capability uses one projected open and metadata-only warm verification',
    () async {
      final session = _FakeCodexSession(
        results: {
          'initialize': {'codexRemoteHistoryVersion': 1},
          'codexRemote/history/open': {
            'thread': {
              'id': 'root',
              'updatedAt': 7,
              'status': {'type': 'idle'},
            },
            'initialTurnsPage': {
              'data': [
                {
                  'id': 'turn',
                  'status': 'completed',
                  'items': [
                    {
                      'id': 'command',
                      'type': 'commandExecution',
                      'status': 'completed',
                      'codexRemoteDetailsItemId': 'command',
                    },
                  ],
                },
              ],
              'nextCursor': 'mobile-items-v1:fixture',
            },
          },
          'thread/resume': {
            'thread': {
              'id': 'root',
              'updatedAt': 7,
              'status': {'type': 'idle'},
            },
          },
          'codexRemote/history/page': {
            'data': [
              {
                'id': 'turn',
                'items': [
                  {
                    'id': 'before',
                    'type': 'agentMessage',
                    'text': 'older in same turn',
                  },
                ],
              },
            ],
          },
          'codexRemote/history/item': {
            'data': [
              {
                'id': 'turn',
                'items': [
                  {
                    'id': 'command',
                    'type': 'commandExecution',
                    'status': 'completed',
                    'aggregatedOutput': 'complete body',
                  },
                ],
              },
            ],
          },
        },
      );
      final client = CodexAgentClient(sessionOpener: (_, _) async => session);
      addTearDown(client.close);
      await client.connect(
        const ServerProfile(id: 's', remoteCommand: 'codex app-server'),
        _FakeCodexHost(),
      );
      final opened = await client.resumeThread('root');
      expect(opened.itemsView, 'items');
      expect(opened.timeline.single.detailsItemId, 'command');
      expect(
        client.canReuseThread('root', ApprovalMode.requestApproval),
        isTrue,
      );
      final cached = await client.resumeCachedThread(opened);
      expect(cached.timeline, opened.timeline);
      expect(cached.nextTurnsCursor, opened.nextTurnsCursor);
      final older = await client.loadOlderTurns(
        threadId: 'root',
        cursor: opened.nextTurnsCursor!,
      );
      expect(older.timeline.single.id, 'before');
      final detail = await client.readHistoryItem(
        threadId: 'root',
        turnId: 'turn',
        itemId: 'command',
      );
      expect(detail.timeline.single.output, 'complete body');
      expect(detail.timeline.single.detailsItemId, isEmpty);
      final methods = session.writes
          .map(jsonDecode)
          .map((r) => r['method'])
          .toList();
      expect(
        methods.where((m) => m == 'codexRemote/history/open'),
        hasLength(1),
      );
      expect(methods, isNot(contains('thread/read')));
      expect(methods, isNot(contains('thread/turns/list')));
      expect(
        session.writes
            .map(jsonDecode)
            .singleWhere(
              (r) => r['method'] == 'thread/resume',
            )['params']['initialTurnsPage'],
        isNull,
      );
    },
  );

  test('advertised item history falls back for unsupported methods', () async {
    final session = _FakeCodexSession(
      replyFor: (request) {
        if (request['method'] == 'initialize') {
          return {
            'result': {'codexRemoteHistoryVersion': 1},
          };
        }
        if (request['method'] == 'codexRemote/history/open') {
          return {
            'error': {'code': -32601, 'message': 'fixture error'},
          };
        }
        return {
          'result': {
            'thread': {'id': 'root'},
          },
        };
      },
    );
    final client = CodexAgentClient(sessionOpener: (_, _) async => session);
    addTearDown(client.close);
    await client.connect(
      const ServerProfile(id: 's', remoteCommand: 'codex app-server'),
      _FakeCodexHost(),
    );
    expect((await client.resumeThread('root')).itemsView, 'full');
    await client.resumeThread('root');
    expect(
      session.writes
          .map(jsonDecode)
          .where((r) => r['method'] == 'codexRemote/history/open'),
      hasLength(1),
    );
  });
  test('legacy item fallback is limited to its own thread', () async {
    final session = _FakeCodexSession(
      replyFor: (request) {
        if (request['method'] == 'initialize') {
          return {
            'result': {'codexRemoteHistoryVersion': 1},
          };
        }
        final id = (request['params'] as Map?)?['threadId'];
        if (request['method'] == 'codexRemote/history/open' && id == 'legacy') {
          return {
            'error': {
              'code': -32601,
              'message': 'thread/items/list is not supported yet',
            },
          };
        }
        return {
          'result': {
            'thread': {'id': id ?? 'root'},
          },
        };
      },
    );
    final client = CodexAgentClient(sessionOpener: (_, _) async => session);
    addTearDown(client.close);
    await client.connect(
      const ServerProfile(id: 's', remoteCommand: 'codex app-server'),
      _FakeCodexHost(),
    );
    expect((await client.resumeThread('legacy')).itemsView, 'full');
    expect((await client.resumeThread('legacy')).itemsView, 'full');
    expect((await client.resumeThread('paginated')).itemsView, 'items');
    expect(
      session.writes
          .map(jsonDecode)
          .where((r) => r['method'] == 'codexRemote/history/open'),
      hasLength(2),
    );
  });

  test(
    'item history preserves genuine errors instead of issuing a full read',
    () async {
      final session = _FakeCodexSession(
        replyFor: (request) => switch (request['method']) {
          'initialize' => {
            'result': {'codexRemoteHistoryVersion': 1},
          },
          'codexRemote/history/open' => {
            'error': {'code': -32000, 'message': 'fixture unavailable'},
          },
          _ => {'result': <String, Object?>{}},
        },
      );
      final client = CodexAgentClient(sessionOpener: (_, _) async => session);
      addTearDown(client.close);
      await client.connect(
        const ServerProfile(id: 's', remoteCommand: 'codex app-server'),
        _FakeCodexHost(),
      );
      await expectLater(
        client.resumeThread('root'),
        throwsA(isA<CodexRpcException>()),
      );
      expect(
        session.writes.map(jsonDecode).map((r) => r['method']),
        isNot(contains('thread/resume')),
      );
    },
  );

  for (final includedInSnapshot in [true, false]) {
    test(
      'detail read retains concurrent output without duplication (included=$includedInSnapshot)',
      () async {
        late _FakeCodexSession session;
        session = _FakeCodexSession(
          replyFor: (request) {
            if (request['method'] != 'codexRemote/history/item') {
              return {'result': <String, Object?>{}};
            }
            for (final thread in ['unrelated', 'root']) {
              session.notify('item/commandExecution/outputDelta', {
                'threadId': thread,
                'turnId': 'turn',
                'itemId': 'command',
                'delta': 'new',
              });
            }
            return {
              'result': {
                'data': [
                  {
                    'id': 'turn',
                    'items': [
                      {
                        'id': 'command',
                        'type': 'commandExecution',
                        'status': 'inProgress',
                        'aggregatedOutput': includedInSnapshot
                            ? 'oldnew'
                            : 'old',
                      },
                    ],
                  },
                ],
              },
            };
          },
        );
        final client = CodexAgentClient(sessionOpener: (_, _) async => session);
        addTearDown(client.close);
        await client.connect(
          const ServerProfile(id: 's', remoteCommand: 'codex app-server'),
          _FakeCodexHost(),
        );
        final result = await client.readHistoryItem(
          threadId: 'root',
          turnId: 'turn',
          itemId: 'command',
        );
        final combined =
            result.timeline.single.output +
            result.notifications.map((n) => n.params['delta']).join();
        expect(combined, 'oldnew');
        expect(
          result.notifications.every((n) => n.params['threadId'] == 'root'),
          isTrue,
        );
      },
    );
  }

  for (final supportsIndex in [false, true]) {
    test(
      'thread count uses negotiated index capability: $supportsIndex',
      () async {
        final requests = <Map<String, Object?>>[];
        final session = _FakeCodexSession(
          replyFor: (request) {
            requests.add(request);
            return {
              'result': switch (request['method']) {
                'initialize' => <String, Object?>{
                  if (supportsIndex) 'codexRemoteThreadListVersion': 1,
                },
                'thread/list' => <String, Object?>{
                  'data': [],
                  'nextCursor': null,
                  'totalCount': 47,
                },
                'codexRemote/threads/count' => <String, Object?>{
                  'totalCount': 47,
                },
                _ => <String, Object?>{},
              },
            };
          },
        );
        final client = CodexAgentClient(sessionOpener: (_, _) async => session);
        addTearDown(client.close);
        await client.connect(
          const ServerProfile(id: 's', remoteCommand: 'codex app-server'),
          _ThreadListHost(),
        );
        expect((await client.listThreads()).totalCount, 47);
        expect(
          await client.countThreads(searchTerm: ' fixture '),
          supportsIndex ? 47 : null,
        );
        final list =
            requests.singleWhere(
                  (request) => request['method'] == 'thread/list',
                )['params']
                as Map;
        expect(list['limit'], 10);
        expect(list['useStateDbOnly'], supportsIndex ? true : null);
        final counts = requests.where(
          (request) => request['method'] == 'codexRemote/threads/count',
        );
        expect(counts.length, supportsIndex ? 1 : 0);
        if (supportsIndex) {
          expect(counts.single['params'], {
            'searchTerm': 'fixture',
            'modelProviders': ['test-provider'],
          });
        }
      },
    );
  }

  for (final kind in AgentKind.values) {
    test(
      'thread pages remain bounded and preserve cursor/search ($kind)',
      () async {
        final requests = <Map<String, Object?>>[];
        final session = _FakeCodexSession(
          replyFor: (request) {
            if (request['method'] != 'thread/list') {
              return {'result': <String, Object?>{}};
            }
            final params = request['params'] as Map<String, Object?>;
            requests.add(params);
            final offset = params['cursor'] == null ? 0 : 20;
            return {
              'result': {
                'data': List.generate(
                  offset == 0 ? 20 : 5,
                  (index) => {
                    'id': 'thread-${offset + index}',
                    'preview': 'search result ${offset + index}',
                  },
                ),
                'nextCursor': offset == 0 ? 'page-2' : null,
              },
            };
          },
        );
        final CodexAgentClient client = switch (kind) {
          AgentKind.codex => CodexAgentClient(
            sessionOpener: (_, _) async => session,
          ),
          AgentKind.openCode => OpenCodeAgentClient(
            sessionOpener: (_, _) async => session,
          ),
          AgentKind.claudeCode => ClaudeCodeAgentClient(
            sessionOpener: (_, _) async => session,
          ),
        };
        addTearDown(client.close);
        await client.connect(
          const ServerProfile(id: 's', remoteCommand: 'codex app-server'),
          _ThreadListHost(),
        );
        final first = await client.listThreads(searchTerm: ' search ');
        expect(first.threads, hasLength(20));
        expect(first.nextCursor, 'page-2');
        // The initial request must not eagerly fetch all remaining pages.
        expect(requests, hasLength(1));
        final second = await client.listThreadsPage(
          searchTerm: ' search ',
          cursor: first.nextCursor,
        );
        expect(second.threads.map((thread) => thread.id), [
          'thread-20',
          'thread-21',
          'thread-22',
          'thread-23',
          'thread-24',
        ]);
        expect(second.nextCursor?.isNotEmpty ?? false, isFalse);
        expect(requests, hasLength(2));
        expect(requests.first.containsKey('cursor'), isFalse);
        expect(requests.last['cursor'], 'page-2');
        for (final params in requests) {
          expect(params['limit'], 10);
          expect(params['searchTerm'], 'search');
          expect(params['sortKey'], 'updated_at');
          expect(params['sortDirection'], 'desc');
          expect(params['archived'], isFalse);
          expect(
            params['modelProviders'],
            kind == AgentKind.codex ? ['test-provider'] : isNull,
          );
        }
      },
    );
  }

  for (final metadataFails in [false, true]) {
    test(
      'cached resume times metadata and full fallback ($metadataFails)',
      () async {
        const profileId = '12345678-1234-1234-1234-123456789012';
        const threadId = '87654321-4321-4321-4321-210987654321';
        final session = _FakeCodexSession(
          replyFor: (request) {
            if (request['method'] != 'thread/resume') {
              return {'result': <String, Object?>{}};
            }
            if (!(request['params'] as Map).containsKey('initialTurnsPage') &&
                metadataFails) {
              return {
                'error': {'code': -32600, 'message': 'private-metadata-error'},
              };
            }
            return {
              'result': {
                'thread': {'id': threadId, 'updatedAt': 2},
              },
            };
          },
        );
        final client = CodexAgentClient(sessionOpener: (_, _) async => session);
        addTearDown(client.close);
        final logs = _historyTimings(client);
        await client.connect(
          const ServerProfile(id: profileId, remoteCommand: 'codex app-server'),
          _FakeCodexHost(),
        );
        await client.resumeThread(threadId);
        logs.clear();
        final result = await client.resumeCachedThread(
          const AgentSession(
            thread: AgentThread(id: threadId, updatedAt: 1),
            timeline: [],
          ),
        );
        expect(result.thread.updatedAt, 2);
        _expectHistoryTimings(logs, {
          'agent_resume_metadata': metadataFails ? 'failed' : 'success',
          'agent_resume_full': 'success',
        });
        for (final line in logs) {
          expect(line, contains('profile=$profileId'));
          expect(line, contains('thread=$threadId'));
          expect(line.length, lessThanOrEqualTo(240));
        }
        expect(logs.join('\n'), isNot(contains('private-metadata-error')));
      },
    );
  }

  test(
    'warm resume checks writer without requesting history and retains progress',
    () async {
      final session = _FakeCodexSession(
        results: const {
          'thread/resume': {
            'thread': {
              'id': 'root',
              'status': {'type': 'active'},
            },
          },
        },
      );
      final client = CodexAgentClient(sessionOpener: (_, _) async => session);
      addTearDown(client.close);
      await client.connect(
        const ServerProfile(id: 's', remoteCommand: 'codex app-server'),
        _FakeCodexHost(),
      );
      await client.resumeThread('root');
      const cached = AgentSession(
        thread: AgentThread(id: 'root', status: 'active', activeTurnId: 'turn'),
        timeline: [
          TimelineEntry(
            id: 'text',
            kind: TimelineKind.agentMessage,
            text: 'cached body',
            turnId: 'turn',
          ),
        ],
        tokenUsage: TokenUsage(modelContextWindow: 1000),
        nextTurnsCursor: 'older-page',
        activeTurnStartedAtMillis: 1234,
      );
      final checked = await client.resumeCachedThread(cached);
      final requests = session.writes
          .map(jsonDecode)
          .where((r) => r['method'] == 'thread/resume')
          .toList();
      expect(requests, hasLength(2));
      expect(requests.first['params']['initialTurnsPage'], isNotNull);
      expect(requests.last['params']['initialTurnsPage'], isNull);
      expect(requests.last['params']['excludeTurns'], isTrue);
      expect(checked.timeline, cached.timeline);
      expect(checked.nextTurnsCursor, cached.nextTurnsCursor);
      expect(checked.thread.activeTurnId, 'turn');
      expect(checked.activeTurnStartedAtMillis, 1234);
      expect(checked.tokenUsage, cached.tokenUsage);
      expect(checked.responseSequence, -1);
    },
  );

  test('only a live writable full resume permits cache reuse', () async {
    final session = _FakeCodexSession(
      results: const {
        'thread/resume': {
          'thread': {'id': 'root', 'status': 'idle', 'turns': []},
        },
        'thread/read': {
          'thread': {'id': 'child', 'status': 'idle', 'turns': []},
        },
        'thread/turns/list': {'data': [], 'nextCursor': null},
      },
    );
    final client = CodexAgentClient(sessionOpener: (_, _) async => session);
    addTearDown(client.close);
    await client.connect(
      const ServerProfile(id: 's', remoteCommand: 'codex app-server'),
      _FakeCodexHost(),
    );
    expect(
      client.canReuseThread('root', ApprovalMode.requestApproval),
      isFalse,
    );
    await client.readThread('child');
    expect(
      client.canReuseThread('child', ApprovalMode.requestApproval),
      isFalse,
    );
    await client.resumeThread('root');
    expect(client.canReuseThread('root', ApprovalMode.requestApproval), isTrue);
    expect(client.canReuseThread('root', ApprovalMode.fullAccess), isFalse);
    for (final event in [
      {
        'method': 'thread/closed',
        'params': {'threadId': 'root'},
      },
      {
        'method': 'thread/archived',
        'params': {'threadId': 'root'},
      },
      {
        'method': 'thread/deleted',
        'params': {'threadId': 'root'},
      },
      {
        'method': 'thread/reverted',
        'params': {'threadId': 'root'},
      },
      {
        'method': 'thread/status/changed',
        'params': {
          'threadId': 'root',
          'status': {'type': 'notLoaded'},
        },
      },
      {
        'method': 'thread/status/changed',
        'params': {
          'threadId': 'root',
          'status': {'type': 'systemError'},
        },
      },
    ]) {
      session._stdout.add(
        Uint8List.fromList(utf8.encode('${jsonEncode(event)}\n')),
      );
      await Future<void>.delayed(Duration.zero);
      expect(
        client.canReuseThread('root', ApprovalMode.requestApproval),
        isFalse,
        reason: event.toString(),
      );
      await client.resumeThread('root');
    }
    await client.disconnect();
    expect(
      client.canReuseThread('root', ApprovalMode.requestApproval),
      isFalse,
    );
  });

  test('ownership fallback never authorizes cache reuse', () async {
    final session = _FakeCodexSession(
      replyFor: (request) => switch (request['method']) {
        'thread/resume' => {
          'error': {
            'code': -32600,
            'message': 'thread root already has an active writer',
          },
        },
        'thread/read' => {
          'result': {
            'thread': {'id': 'root', 'status': 'idle'},
          },
        },
        'thread/turns/list' => {
          'result': {'data': [], 'nextCursor': null},
        },
        _ => {'result': <String, Object?>{}},
      },
    );
    final client = CodexAgentClient(sessionOpener: (_, _) async => session);
    addTearDown(client.close);
    await client.connect(
      const ServerProfile(id: 's', remoteCommand: 'codex app-server'),
      _FakeCodexHost(),
    );
    final result = await client.resumeThread('root');
    expect(result.thread.isExternallyOwned, isTrue);
    expect(
      client.canReuseThread('root', ApprovalMode.requestApproval),
      isFalse,
    );
  });

  for (final readOnly in [false, true]) {
    test(
      '${readOnly ? 'read-only' : 'resume'} opens newest complete turn and pages all older turns',
      () async {
        final turns = List.generate(
          7,
          (index) => <String, Object?>{
            'id': 'turn-$index',
            'status': 'completed',
            'items': [
              {
                'id': 'user-$index',
                'type': 'userMessage',
                'content': [
                  {'type': 'text', 'text': 'Question $index'},
                ],
              },
              {
                'id': 'answer-$index',
                'type': 'agentMessage',
                'text': 'Complete answer $index',
              },
            ],
          },
        );
        final pageRequests = <({int limit, String? cursor})>[];
        final session = _FakeCodexSession(
          replyFor: (request) {
            final method = request['method'];
            const thread = {'id': 'root', 'status': 'idle'};
            if (method == 'thread/read') {
              expect((request['params'] as Map)['includeTurns'], isFalse);
              return {
                'result': {'thread': thread},
              };
            }
            if (method != 'thread/resume' && method != 'thread/turns/list') {
              return {'result': <String, Object?>{}};
            }
            final params = request['params'] as Map;
            final page = method == 'thread/resume'
                ? params['initialTurnsPage'] as Map
                : params;
            expect(page['itemsView'], 'full');
            expect(page['sortDirection'], 'desc');
            final cursor = page['cursor'] as String?;
            final offset = cursor == null
                ? 0
                : int.parse(cursor.substring('older:'.length));
            final limit = page['limit'] as int;
            pageRequests.add((limit: limit, cursor: cursor));
            final selected = turns.reversed.skip(offset).take(limit).toList();
            final nextOffset = offset + selected.length;
            final payload = {
              'data': selected,
              'nextCursor': nextOffset < turns.length
                  ? 'older:$nextOffset'
                  : null,
            };
            return {
              'result': method == 'thread/resume'
                  ? {'thread': thread, 'initialTurnsPage': payload}
                  : payload,
            };
          },
        );
        final client = CodexAgentClient(sessionOpener: (_, _) async => session);
        addTearDown(() async {
          await client.disconnect();
          client.close();
        });
        await client.connect(
          const ServerProfile(id: 'server', remoteCommand: 'codex app-server'),
          _FakeCodexHost(),
        );
        final latest = readOnly
            ? await client.readThread('root')
            : await client.resumeThread('root');
        expect(latest.turnIds, ['turn-6']);
        expect(latest.timeline.map((item) => item.text), [
          'Question 6',
          'Complete answer 6',
        ]);
        expect(latest.nextTurnsCursor, 'older:1');
        final timeline = latest.timeline.toList();
        var cursor = latest.nextTurnsCursor;
        while (cursor != null) {
          final older = await client.loadOlderTurns(
            threadId: 'root',
            cursor: cursor,
          );
          timeline.insertAll(0, older.timeline);
          cursor = older.nextCursor;
        }
        expect(pageRequests, [
          (limit: 1, cursor: null),
          (limit: 4, cursor: 'older:1'),
          (limit: 4, cursor: 'older:5'),
        ]);
        expect(timeline.map((item) => item.text), [
          for (var index = 0; index < turns.length; index++) ...[
            'Question $index',
            'Complete answer $index',
          ],
        ]);
        expect(
          session.writes
              .map(jsonDecode)
              .where((request) => request['method'] == 'thread/resume')
              .length,
          readOnly ? 0 : 1,
        );
      },
    );
  }

  test(
    'resume bounds an oversized newest turn without losing its cursor',
    () async {
      final session = _FakeCodexSession(
        replyFor: (request) {
          if (request['method'] != 'thread/resume') {
            return {'result': <String, Object?>{}};
          }
          final page = (request['params'] as Map)['initialTurnsPage'] as Map;
          return {
            'result': page['itemsView'] == 'notLoaded'
                ? {
                    'thread': {'id': 'root'},
                    'initialTurnsPage': {
                      'data': [
                        {'id': 'latest', 'items': []},
                      ],
                      'nextCursor': 'older',
                    },
                  }
                : {'padding': 'x' * 2048},
          };
        },
      );
      final client = CodexAgentClient(
        sessionOpener: (_, _) async => session,
        maxLineChars: 1024,
      );
      final logs = _historyTimings(client);
      addTearDown(() async {
        await client.disconnect();
        client.close();
      });
      await client.connect(
        const ServerProfile(id: 'server', remoteCommand: 'codex app-server'),
        _FakeCodexHost(),
      );
      final result = await client.resumeThread('root');
      expect(result.itemsView, 'notLoaded');
      expect(result.turnIds, ['latest']);
      expect(result.nextTurnsCursor, 'older');
      final pages = session.writes
          .map(jsonDecode)
          .where((request) => request['method'] == 'thread/resume')
          .map(
            (request) => (request['params'] as Map)['initialTurnsPage'] as Map,
          );
      expect(pages.map((page) => page['limit']), [1, 1, 1]);
      expect(pages.map((page) => page['itemsView']), [
        'full',
        'summary',
        'notLoaded',
      ]);
      _expectHistoryTimings(logs, {
        'agent_resume_full': 'failed',
        'agent_resume_summary': 'failed',
        'agent_resume_not_loaded': 'success',
      });
    },
  );

  test(
    'writer collision reads bounded history and retry reacquires input',
    () async {
      var occupied = true;
      final session = _FakeCodexSession(
        replyFor: (request) {
          switch (request['method']) {
            case 'thread/resume':
              return occupied
                  ? {
                      'error': {
                        'code': -32600,
                        'message': 'thread root already has an active writer',
                      },
                    }
                  : {
                      'result': {
                        'thread': {
                          'id': 'root',
                          'status': {'type': 'idle'},
                        },
                      },
                    };
            case 'thread/read':
              return {
                'result': {
                  'thread': {
                    'id': 'root',
                    'status': {'type': 'notLoaded'},
                  },
                },
              };
            case 'thread/turns/list':
              return {
                'result': {
                  'data': [
                    {
                      'id': 'root-turn',
                      'items': [
                        {
                          'id': 'answer',
                          'type': 'agentMessage',
                          'text': 'Existing conversation',
                        },
                      ],
                      'status': 'completed',
                    },
                  ],
                  'nextCursor': 'older',
                },
              };
            default:
              return {'result': <String, Object?>{}};
          }
        },
      );
      final client = CodexAgentClient(sessionOpener: (_, _) async => session);
      addTearDown(() async {
        await client.disconnect();
        client.close();
      });
      await client.connect(
        const ServerProfile(id: 'server', remoteCommand: 'codex app-server'),
        _FakeCodexHost(),
      );
      final readOnly = await client.resumeThread('root');
      expect(readOnly.thread.isExternallyOwned, isTrue);
      expect(readOnly.timeline.single.text, 'Existing conversation');
      expect(readOnly.nextTurnsCursor, 'older');
      final requests = session.writes
          .map(jsonDecode)
          .where(
            (x) =>
                x['method'] == 'thread/resume' ||
                x['method'] == 'thread/read' ||
                x['method'] == 'thread/turns/list',
          )
          .toList();
      expect(requests.map((x) => x['method']), [
        'thread/resume',
        'thread/read',
        'thread/turns/list',
      ]);
      expect(requests[1]['params'], {
        'threadId': 'root',
        'includeTurns': false,
      });
      expect(requests[2]['params'], {
        'threadId': 'root',
        'limit': 1,
        'sortDirection': 'desc',
        'itemsView': 'full',
      });
      occupied = false;
      final resumed = await client.resumeThread('root');
      expect(resumed.thread.isExternallyOwned, isFalse);
    },
  );

  test(
    'writer collision survives a read failure as a typed ownership error',
    () async {
      final session = _FakeCodexSession(
        replyFor: (request) => switch (request['method']) {
          'thread/resume' => {
            'error': {
              'code': -32600,
              'message': 'thread root already has an active writer',
            },
          },
          'thread/read' => {
            'error': {'code': -32603, 'message': 'history unavailable'},
          },
          _ => {'result': <String, Object?>{}},
        },
      );
      final client = CodexAgentClient(sessionOpener: (_, _) async => session);
      addTearDown(() async {
        await client.disconnect();
        client.close();
      });
      await client.connect(
        const ServerProfile(id: 'server', remoteCommand: 'codex app-server'),
        _FakeCodexHost(),
      );
      await expectLater(
        client.resumeThread('root'),
        throwsA(
          isA<CodexThreadOwnedException>()
              .having((x) => x.threadId, 'thread', 'root')
              .having(
                (x) => isCodexThreadOwnershipError(x, threadId: 'root'),
                'ownership retained',
                isTrue,
              )
              .having(
                (x) => x.readError,
                'underlying read error',
                isA<CodexRpcException>(),
              ),
        ),
      );
    },
  );

  test(
    'unrelated resume failures do not switch to read-only history',
    () async {
      final session = _FakeCodexSession(
        replyFor: (request) => request['method'] == 'thread/resume'
            ? {
                'error': {'code': -32600, 'message': 'thread root not found'},
              }
            : {'result': <String, Object?>{}},
      );
      final client = CodexAgentClient(sessionOpener: (_, _) async => session);
      addTearDown(() async {
        await client.disconnect();
        client.close();
      });
      await client.connect(
        const ServerProfile(id: 'server', remoteCommand: 'codex app-server'),
        _FakeCodexHost(),
      );
      await expectLater(
        client.resumeThread('root'),
        throwsA(isA<CodexRpcException>()),
      );
      expect(
        session.writes.map(jsonDecode).any((x) => x['method'] == 'thread/read'),
        isFalse,
      );
    },
  );

  test(
    'reads an unloaded real child snapshot without resuming parent or child',
    () async {
      final fixture =
          jsonDecode(
                File(
                  'test/fixtures/subagent_child_history_live.json',
                ).readAsStringSync(),
              )
              as Map<String, dynamic>;
      final snapshots = fixture['snapshots'] as List;
      final payload = snapshots.last['response'] as Map<String, dynamic>;
      final thread = payload['thread'] as Map<String, dynamic>;
      final session = _FakeCodexSession(
        results: {
          'thread/read': payload,
          'thread/turns/list': {
            'data': (thread['turns'] as List).reversed.toList(),
          },
        },
      );
      final client = CodexAgentClient(sessionOpener: (_, _) async => session);
      addTearDown(() async {
        await client.disconnect();
        client.close();
      });
      await client.connect(
        const ServerProfile(id: 'server', remoteCommand: 'codex app-server'),
        _FakeCodexHost(),
      );
      final result = await client.readThread(thread['id'] as String);
      expect(result.thread.id, thread['id']);
      expect(result.thread.source, 'subAgent');
      expect(result.timeline, isNotEmpty);
      final reads = session.writes
          .map(jsonDecode)
          .where((x) => x['method'] == 'thread/read');
      expect(reads.first['params'], {
        'threadId': thread['id'],
        'includeTurns': false,
      });
      expect(
        session.writes
            .map(jsonDecode)
            .any((x) => x['method'] == 'thread/resume'),
        isFalse,
      );
      expect(
        session.writes
            .map(jsonDecode)
            .any((x) => (x['params'] as Map?)?.containsKey('config') == true),
        isFalse,
      );
    },
  );

  test(
    'read-only history bounds oversized newest turn through detail views',
    () async {
      final session = _FakeCodexSession(
        replyFor: (request) {
          if (request['method'] == 'thread/read') {
            return {
              'result': {
                'thread': {'id': 'child', 'parentThreadId': 'parent'},
              },
            };
          }
          if (request['method'] == 'thread/turns/list') {
            final params = request['params'] as Map;
            return {
              'result': params['itemsView'] == 'notLoaded'
                  ? {
                      'data': [
                        {'id': 'child-turn', 'items': []},
                      ],
                      'nextCursor': 'older',
                    }
                  : {'padding': 'x' * 2048},
            };
          }
          return {'result': <String, Object?>{}};
        },
      );
      final client = CodexAgentClient(
        sessionOpener: (_, _) async => session,
        maxLineChars: 1024,
      );
      final logs = _historyTimings(client);
      addTearDown(() async {
        await client.disconnect();
        client.close();
      });
      await client.connect(
        const ServerProfile(id: 'server', remoteCommand: 'codex app-server'),
        _FakeCodexHost(),
      );
      final result = await client.readThread('child');
      expect(result.itemsView, 'notLoaded');
      expect(result.turnIds, ['child-turn']);
      expect(result.nextTurnsCursor, 'older');
      final pages = session.writes
          .map(jsonDecode)
          .where((x) => x['method'] == 'thread/turns/list')
          .toList();
      expect(pages.map((x) => (x['params'] as Map)['limit']), [1, 1, 1]);
      expect(pages.map((x) => (x['params'] as Map)['itemsView']), [
        'full',
        'summary',
        'notLoaded',
      ]);
      _expectHistoryTimings(logs, {
        'agent_read_metadata': 'success',
        'agent_read_full': 'failed',
        'agent_read_summary': 'failed',
        'agent_read_not_loaded': 'success',
      });
      expect(
        session.writes
            .map(jsonDecode)
            .any((x) => x['method'] == 'thread/resume'),
        isFalse,
      );
    },
  );

  test(
    'unsupported read endpoint never falls back to resuming a child',
    () async {
      final session = _FakeCodexSession(
        replyFor: (request) => request['method'] == 'thread/read'
            ? {
                'error': {'code': -32601, 'message': 'unsupported'},
              }
            : {'result': <String, Object?>{}},
      );
      final client = CodexAgentClient(sessionOpener: (_, _) async => session);
      addTearDown(() async {
        await client.disconnect();
        client.close();
      });
      await client.connect(
        const ServerProfile(id: 'server', remoteCommand: 'codex app-server'),
        _FakeCodexHost(),
      );
      await expectLater(client.readThread('child'), throwsA(isA<Exception>()));
      expect(
        session.writes
            .map(jsonDecode)
            .any((x) => x['method'] == 'thread/resume'),
        isFalse,
      );
    },
  );

  test('legacy read endpoint is used when pagination is unavailable', () async {
    final session = _FakeCodexSession(
      replyFor: (request) {
        if (request['method'] == 'thread/turns/list') {
          return {
            'error': {'code': -32601, 'message': 'unsupported'},
          };
        }
        if (request['method'] == 'thread/read') {
          final includeTurns =
              (request['params'] as Map)['includeTurns'] == true;
          return {
            'result': {
              'thread': {
                'id': 'child',
                'parentThreadId': 'parent',
                'turns': includeTurns
                    ? [
                        {
                          'id': 'child-turn',
                          'items': [
                            {
                              'id': 'child-item',
                              'type': 'agentMessage',
                              'text': 'child',
                            },
                          ],
                        },
                      ]
                    : [],
              },
            },
          };
        }
        return {'result': <String, Object?>{}};
      },
    );
    final client = CodexAgentClient(sessionOpener: (_, _) async => session);
    final logs = _historyTimings(client);
    addTearDown(() async {
      await client.disconnect();
      client.close();
    });
    await client.connect(
      const ServerProfile(id: 'server', remoteCommand: 'codex app-server'),
      _FakeCodexHost(),
    );
    final result = await client.readThread('child');
    expect(result.timeline.map((item) => item.text), ['child']);
    _expectHistoryTimings(logs, {
      'agent_read_metadata': 'success',
      'agent_read_full': 'failed',
      'agent_read_legacy': 'success',
    });
    expect(
      session.writes.map(jsonDecode).any((x) => x['method'] == 'thread/resume'),
      isFalse,
    );
  });

  test(
    'child pagination keeps the verified history boundary from resume',
    () async {
      const childId = '01a0b573-91cc-7ad3-ad41-72bd0b489c52';
      const childTurnId = '01a0b573-91f2-7523-b25d-4fd4bc1fdc8e';
      const parentTurnId = '01a0b573-9000-7c51-a2e0-4389f0c8c6b2';
      Map<String, Object?> turn(String id, String text) => {
        'id': id,
        'items': [
          {'id': '$text-item', 'type': 'agentMessage', 'text': text},
        ],
      };
      final session = _FakeCodexSession(
        results: {
          'thread/resume': {
            'thread': {
              'id': childId,
              'source': 'vscode',
              'parentThreadId': 'parent',
              'createdAt': 1789750645,
              'turns': [turn(childTurnId, 'child')],
            },
          },
          'thread/turns/list': {
            'nextCursor': 'older',
            'data': [turn(childTurnId, 'child'), turn(parentTurnId, 'parent')],
          },
        },
      );
      final client = CodexAgentClient(sessionOpener: (_, _) async => session);
      addTearDown(() async {
        await client.disconnect();
        client.close();
      });
      await client.connect(
        const ServerProfile(id: 'server', remoteCommand: 'codex app-server'),
        _FakeCodexHost(),
      );
      await client.resumeThread(childId);
      final page = await client.loadOlderTurns(
        threadId: childId,
        cursor: 'first',
      );
      expect(page.timeline.map((entry) => entry.text), ['child']);
      expect(page.nextCursor, isNull);
      final ordinaryPage = await client.loadOlderTurns(
        threadId: 'ordinary-thread',
        cursor: 'first',
      );
      expect(ordinaryPage.timeline.map((entry) => entry.text), [
        'parent',
        'child',
      ]);
      expect(ordinaryPage.nextCursor, 'older');
    },
  );

  test(
    'Codex rejects automatic provider models, preserves exact native efforts and explicit additions',
    () async {
      const astra = 'gpt-6.3-astra';
      const levels = [
        'low',
        'medium',
        'high',
        'xhigh',
        'max',
        'ultra',
        'persistent',
      ];
      final first = _FakeCodexSession(
        results: {
          'initialize': {
            'codexRemoteBundledModelIds': [astra, 'native-next', 'legacy'],
          },
          'turn/start': {
            'turn': {'id': 'ok'},
          },
        },
        models: [
          {
            'id': 'native-next',
            'hidden': true,
            'efforts': ['high'],
          },
          {'id': 'custom', 'isDefault': true, 'efforts': levels},
          {'id': 'provider/alias', 'displayName': 'GPT-6.3-Astra'},
          {
            'id': astra,
            'displayName': 'GPT-6.3-Astra',
            'isCustom': true,
            'supportedReasoningEfforts': levels,
            'defaultReasoningEffort': 'low',
          },
          {'id': 'legacy', 'hidden': true},
        ],
      );
      final second = _FakeCodexSession(
        models: [
          {'id': 'native-next'},
          {'id': 'provider/alias', 'model': 'provider/gpt-6.3-astra'},
          {'id': 'gpt-6.3-astra-proxy', 'efforts': levels},
          {'id': 'glm-5.3-flash', 'isCustom': false, 'isDefault': true},
          {
            'id': 'gpt-5.6-luna',
            'description': 'Custom model routed through Sub2API.',
          },
          {
            'id': astra,
            'description': 'OpenAI GPT coding model routed through Sub2API.',
            'isCustom': true,
            'supportedReasoningEfforts': [],
          },
          {
            'id': 'gpt-5.5',
            'efforts': ['low', 'high'],
            'defaultReasoningEffort': 'high',
          },
          {'id': 'gpt-6-astra', 'model': 'some-other-upstream'},
        ],
      );
      final sessions = [first, second];
      final client = CodexAgentClient(
        sessionOpener: (_, _) async => sessions.removeAt(0),
      );
      addTearDown(client.close);
      const profile = ServerProfile(id: 'server');
      await client.connect(profile, _FakeCodexHost());
      expect(client.isNativeModel('native-next'), isTrue);
      expect(client.isNativeModel('provider/alias'), isFalse);
      final native = await client.listModels();
      expect(native.map((m) => m.model), ['native-next', astra, 'legacy']);
      expect(native.every((m) => !m.isCustom && !m.isDefault), isTrue);
      expect(native.last.efforts, isEmpty);
      final manual = buildModelCatalog(
        native,
        const [
          CustomModelDefinition(modelId: astra, displayName: 'My Astra'),
          CustomModelDefinition(
            modelId: 'provider/alias',
            displayName: 'My model',
          ),
        ],
        const ['native-next'],
      );
      expect(manual.map((m) => m.model), [astra, 'legacy', 'provider/alias']);
      expect(manual.first.displayName, 'My Astra');
      expect(manual.first.efforts, levels);
      expect(manual.last.efforts, isEmpty);
      expect(
        editableCustomModelDefinitions(manual, const []).map((m) => m.modelId),
        [astra, 'provider/alias'],
      );
      for (final effort in levels) {
        await client.startTurn(
          threadId: 't',
          text: 'test',
          model: astra,
          effort: effort,
        );
        final params = jsonDecode(first.writes.last)['params'] as Map;
        expect(params['model'], astra);
        expect(params['effort'], effort);
      }
      await client.startTurn(
        threadId: 't',
        text: 'user choice',
        model: modelWireName(manual.last),
      );
      final sent = jsonDecode(first.writes.last)['params'] as Map;
      expect(sent['model'], 'provider/alias');
      expect(sent['effort'], isNull);
      await client.connect(profile.copyWith(id: 'other'), _FakeCodexHost());
      expect(client.isNativeModel('native-next'), isFalse);
      expect(client.isNativeModel(astra), isTrue);
      final fallback = await client.listModels();
      expect(fallback.map((m) => m.model), ['gpt-5.6-luna', astra, 'gpt-5.5']);
      expect(fallback.first.efforts, ['low', 'medium', 'high', 'xhigh', 'max']);
      expect(fallback[1].displayName, 'GPT-6.3-Astra');
      expect(fallback[1].efforts, levels);
      expect(fallback[1].defaultEffort, 'low');
      expect(fallback.last.efforts, ['low', 'high']);
      expect(fallback.last.defaultEffort, 'high');
      expect(
        fallback.every(
          (m) => !m.description.contains('Sub2API') && !m.isCustom,
        ),
        isTrue,
      );
    },
  );

  test(
    'model pages retain native provider, hidden models and opaque cursors',
    () async {
      final requests = <Map<String, Object?>>[];
      final session = _FakeCodexSession(
        replyFor: (request) {
          if (request['method'] == 'initialize') {
            return {
              'result': {
                'codexRemoteBundledModelIds': ['wire-first', 'wire-hidden'],
              },
            };
          }
          if (request['method'] != 'model/list') return {'result': {}};
          final params = request['params'] as Map<String, Object?>;
          requests.add(params);
          return {
            'result': requests.length == 1
                ? {
                    'data': [
                      {'id': 'first', 'model': 'wire-first'},
                    ],
                    'nextCursor': 'provider:page/2=',
                  }
                : {
                    'data': [
                      {
                        'id': 'first',
                        'model': 'wire-first',
                        'displayName': 'updated',
                      },
                      {
                        'id': 'hidden',
                        'model': 'wire-hidden',
                        'hidden': true,
                        'defaultReasoningEffort': 'high',
                      },
                    ],
                    'nextCursor': null,
                  },
          };
        },
      );
      final client = CodexAgentClient(sessionOpener: (_, _) async => session);
      addTearDown(client.close);
      await client.connect(
        const ServerProfile(id: 'server', remoteCommand: 'codex app-server'),
        _ThreadListHost(),
      );
      final models = await client.listModels();
      expect(models.map((model) => model.model), ['wire-first', 'wire-hidden']);
      expect(models.first.displayName, 'updated');
      expect(models.last.defaultEffort, 'high');
      expect(requests, [
        {'limit': 100, 'includeHidden': true},
        {'limit': 100, 'includeHidden': true, 'cursor': 'provider:page/2='},
      ]);
    },
  );

  for (final failure in ['provider', 'endless', 'disconnect']) {
    test(
      'model paging fails safely on $failure without a partial catalogue',
      () async {
        var pages = 0;
        late CodexAgentClient client;
        final session = _FakeCodexSession(
          replyFor: (request) {
            if (request['method'] != 'model/list') return {'result': {}};
            pages++;
            if (pages == 2 && failure == 'provider') {
              return {
                'error': {
                  'code': -32600,
                  'message': 'Restart required for provider',
                },
              };
            }
            if (pages == 2 && failure == 'disconnect') {
              unawaited(client.disconnect());
            }
            return {
              'result': {
                // An empty page with a continuation is not the end of the catalogue.
                'data': pages == 1
                    ? []
                    : [
                        {'id': 'partial'},
                      ],
                'nextCursor': 'cursor-$pages',
              },
            };
          },
        );
        client = CodexAgentClient(sessionOpener: (_, _) async => session);
        addTearDown(client.close);
        await client.connect(
          const ServerProfile(id: 'server', remoteCommand: 'codex app-server'),
          _ThreadListHost(),
        );
        await expectLater(
          client.listModels(),
          throwsA(
            failure == 'provider'
                ? isA<CodexRpcException>()
                : isA<StateError>(),
          ),
        );
        expect(pages, failure == 'endless' ? 20 : 2);
      },
    );
  }

  for (final invalidCursor in [17, 'repeated']) {
    test('model pagination rejects invalid cursor $invalidCursor', () async {
      var pages = 0;
      final session = _FakeCodexSession(
        replyFor: (request) {
          if (request['method'] != 'model/list') return {'result': {}};
          pages++;
          return {
            'result': {
              'data': [
                {'id': 'partial'},
              ],
              'nextCursor': invalidCursor,
            },
          };
        },
      );
      final client = CodexAgentClient(sessionOpener: (_, _) async => session);
      addTearDown(client.close);
      await client.connect(
        const ServerProfile(id: 'server', remoteCommand: 'codex app-server'),
        _FakeCodexHost(),
      );
      await expectLater(client.listModels(), throwsStateError);
      expect(pages, invalidCursor is String ? 2 : 1);
    });
  }

  test(
    'lists all server-hidden models and preserves custom model efforts',
    () async {
      final session = _FakeCodexSession(
        results: {
          'initialize': {
            'codexRemoteBundledModelIds': [
              'gpt-6-astra',
              'another-hidden-model',
              'visible-model',
              'legacy-model',
            ],
          },
        },
        models: [
          {
            'id': 'gpt-6-astra',
            'model': 'gpt-6-astra',
            'displayName': 'GPT-6-Astra',
            'hidden': true,
            'defaultReasoningEffort': 'medium',
            'supportedReasoningEfforts': [
              {'reasoningEffort': 'low'},
              {'reasoningEffort': 'medium'},
              {'reasoningEffort': 'high'},
              {'reasoningEffort': 'xhigh'},
              {'reasoningEffort': 'max'},
              {'reasoningEffort': 'ultra'},
            ],
          },
          {
            'id': 'another-hidden-model',
            'hidden': true,
            'supportedReasoningEfforts': [
              {'reasoningEffort': 'low'},
              {'reasoningEffort': 'high'},
            ],
          },
          {'id': 'visible-model', 'hidden': false, 'isDefault': true},
          {'id': 'legacy-model'},
        ],
      );
      final client = CodexAgentClient(sessionOpener: (_, _) async => session);
      addTearDown(client.close);
      await client.connect(
        const ServerProfile(id: 'server', remoteCommand: 'codex app-server'),
        _FakeCodexHost(),
      );

      final models = await client.listModels();
      expect(models.map((model) => model.model), [
        'gpt-6-astra',
        'another-hidden-model',
        'visible-model',
        'legacy-model',
      ]);
      expect(models[1].efforts, ['low', 'high']);
      expect(models[2].isDefault, isTrue);
      expect(models[2].efforts, isEmpty);

      final catalog = buildModelCatalog(
        models,
        const [
          CustomModelDefinition(
            modelId: 'gpt-6-astra',
            displayName: 'My Astra',
          ),
        ],
        const ['another-hidden-model'],
      );
      expect(catalog.map((model) => model.model), [
        'gpt-6-astra',
        'visible-model',
        'legacy-model',
      ]);
      expect(catalog.first.displayName, 'My Astra');
      expect(catalog.first.defaultEffort, 'medium');
      expect(catalog.first.efforts, [
        'low',
        'medium',
        'high',
        'xhigh',
        'max',
        'ultra',
      ]);
      expect(catalog.first.isCustom, isTrue);
      await client.disconnect();
    },
  );

  test('builds the app-server command with env and a quoted workspace', () {
    const profile = ServerProfile(
      id: 'server',
      workspace: "/srv/team's app",
      remoteCommand: '~/.local/bin/codex-remote app-server --listen stdio://',
    );

    final command = buildCodexAppServerCommand(profile);

    expect(command, contains(r'. "$HOME/.codex/codex-remote.env"'));
    expect(
      command,
      endsWith('exec ~/.local/bin/codex-remote app-server --listen stdio://'),
    );
  });

  test('rejects an empty remote command', () {
    expect(
      () => buildCodexAppServerCommand(
        const ServerProfile(id: 'server', remoteCommand: '  '),
      ),
      throwsStateError,
    );
  });

  test(
    'optional server metrics relay keeps workspace quoting and foreground launch',
    () async {
      const profile = ServerProfile(
        id: 'server',
        workspace: "/srv/team's app",
        remoteCommand: '~/.local/bin/codex-remote app-server --listen stdio://',
      );
      final command = buildCodexAppServerCommand(
        profile,
        metricsSource: 'function runRelay(command) { /* fixture */ }',
      );
      expect(command, contains('exec "\$metrics_node" -e'));
      expect(
        command,
        contains('else exec ~/.local/bin/codex-remote app-server'),
      );
      expect(command, contains('&& { metrics_node='));
      expect(command, isNot(contains('setsid')));
      expect(command, isNot(contains('nohup')));
      expect(command, isNot(contains('base_url')));
      final syntax = await Process.run('/bin/sh', ['-n', '-c', command]);
      expect(syntax.exitCode, 0, reason: '${syntax.stderr}');
      expect(supportsCodexMetricsRelay('custom-bridge --stdio'), isFalse);
      expect(
        supportsCodexMetricsRelay('codex app-server | tee output'),
        isFalse,
      );
      expect(
        supportsCodexMetricsRelay('codex app-server --listen ws://localhost:1'),
        isFalse,
      );
    },
  );

  test('keeps legacy stdio as the default Agent transport', () async {
    final host = _FakeCodexHost();
    final client = CodexAgentClient();
    const profile = ServerProfile(
      id: 'server',
      host: 'example.com',
      username: 'root',
      hostFingerprint: 'SHA256:verified',
      remoteCommand: 'codex app-server --listen stdio://',
    );

    expect(client.useDurableTransport, isFalse);
    await expectLater(client.connect(profile, host), throwsA(anything));
    expect(host.runCount, 0);
    client.close();
  });

  test(
    'discovered quoted Codex commands enable server timing on connect',
    () async {
      for (final path in [
        '/root/.local/bin/codex-remote',
        '/srv/team space/codex',
      ]) {
        final inspection = AgentRuntimeInspection(
          os: 'Linux',
          architecture: 'x86_64',
          home: '/root',
          libc: 'glibc',
          hasShell: true,
          hasTar: true,
          hasSha256: true,
          hasFlock: true,
          hasSetsidWait: true,
          managedVersion: 'codex-cli $pinnedCodexVersion',
          managedPath: path,
        );
        String? openedCommand;
        final client = CodexAgentClient(
          metricsRelayLoader: () async => 'function runRelay(command) {}',
          sessionOpener: (_, command) async {
            openedCommand = command;
            return _FakeCodexSession();
          },
        );
        addTearDown(client.close);
        await client.connect(
          ServerProfile(id: 's', remoteCommand: inspection.compatibleCommand!),
          _FakeCodexHost(),
        );
        expect(
          openedCommand,
          contains('exec "\$metrics_node" -e'),
          reason: path,
        );
      }
      expect(
        supportsCodexMetricsRelay('"/srv/team space/codex" app-server'),
        isTrue,
      );
      for (final command in [
        'echo /bin/codex app-server',
        "'/bin/codex' app-server -c model=test",
        "'/bin/codex' app-server; echo nope",
        "'/bin/codex' app-server --listen ws://localhost:1",
      ]) {
        expect(supportsCodexMetricsRelay(command), isFalse, reason: command);
      }
    },
  );

  for (final websocket in [false, true]) {
    test(
      'production connect command measures server TTFT over ${websocket ? 'WebSocket' : 'HTTPS'}',
      () async {
        final binary = Platform.environment['CODEX_TEST_BIN']!;
        String? launch;
        final client = CodexAgentClient(
          metricsRelayLoader: () =>
              File('assets/codex-request-metrics.cjs').readAsString(),
          sessionOpener: (_, command) async {
            launch = command;
            return _FakeCodexSession();
          },
        );
        addTearDown(client.close);
        await client.connect(
          ServerProfile(
            id: 's',
            remoteCommand: '${shellQuote(binary)} app-server --listen stdio://',
          ),
          _FakeCodexHost(),
        );
        expect(launch, contains('exec "\$metrics_node" -e'));
        final result = await Process.run(
          'node',
          [
            '../scripts/test-codex-request-metrics-live.cjs',
            if (websocket) '--ws',
          ],
          environment: {'CODEX_TEST_LAUNCH_COMMAND': launch!},
        );
        expect(
          result.exitCode,
          0,
          reason: '${result.stdout}\n${result.stderr}',
        );
      },
      skip: Platform.environment['CODEX_TEST_BIN'] == null
          ? 'Opt-in loopback probe requires an installed Codex binary'
          : false,
    );
  }

  test('builds a stable detached Unix-socket app-server command', () async {
    const profile = ServerProfile(
      id: 'server',
      workspace: "/srv/team's app",
      remoteCommand: 'codex app-server --listen stdio://',
    );

    final first = buildDurableCodexAppServerCommands(profile);
    final second = buildDurableCodexAppServerCommands(profile);

    expect(first.key, hasLength(24));
    expect(first.key, second.key);
    expect(first.startCommand, startsWith("sh -c '"));
    expect(first.startCommand, contains('nohup'));
    expect(first.startCommand, contains('setsid'));
    expect(first.startCommand, contains(r'CODEX_REMOTE_SOCKET'));
    expect(first.startCommand, isNot(contains('stdio://')));
    expect(first.stopCommand, contains('kill -9'));
    final syntax = await Process.run('sh', <String>[
      '-n',
      '-c',
      first.startCommand,
    ]);
    expect(syntax.exitCode, 0, reason: syntax.stderr.toString());
    expect(supportsDurableCodexAppServer(profile.remoteCommand), isTrue);
    expect(supportsDurableCodexAppServer('bridge --listen stdio://'), isFalse);
  });

  test(
    'force takeover cleanup script has valid shell syntax and narrow markers',
    () async {
      final script = buildCodexForceTakeoverScript();
      expect(script, contains('CODEX_TAKEOVER|terminated|'));
      expect(script, contains('opencode'));
      expect(script, contains('app-server'));
      final directory = await Directory.systemTemp.createTemp(
        'codex-force-takeover-test-',
      );
      final file = File('${directory.path}/takeover.sh');
      try {
        await file.writeAsString(script);
        final syntax = await Process.run('sh', <String>['-n', file.path]);
        expect(syntax.exitCode, 0, reason: syntax.stderr.toString());
      } finally {
        await directory.delete(recursive: true);
      }
    },
  );

  test('bridges JSONL over a masked WebSocket text frame', () async {
    const key = 'dGhlIHNhbXBsZSBub25jZQ==';
    final socket = _FakeSshSocket();
    final opening = openCodexWebSocketSession(socket, webSocketKey: key);
    await Future<void>.delayed(Duration.zero);

    expect(ascii.decode(socket.writes.single), contains('GET / HTTP/1.1'));
    socket.add(
      ascii.encode(
        'HTTP/1.1 101 Switching Protocols\r\n'
        'Upgrade: websocket\r\n'
        'Connection: Upgrade\r\n'
        'Sec-WebSocket-Accept: s3pPLMBiTxaQ9kYGzzhZRbK+xOo=\r\n'
        '\r\n',
      ),
    );
    final session = await opening;

    session.write(Uint8List.fromList(utf8.encode('{"id":1}\n')));
    final frame = socket.writes.last;
    expect(frame[0], 0x81);
    expect(frame[1] & 0x80, 0x80, reason: 'client frames must be masked');
    final payloadLength = frame[1] & 0x7f;
    final mask = frame.sublist(2, 6);
    final decoded = List<int>.generate(
      payloadLength,
      (index) => frame[6 + index] ^ mask[index % 4],
    );
    expect(utf8.decode(decoded), '{"id":1}');

    final response = utf8.encode('{"id":1,"result":{}}');
    final stdout = session.stdout.first;
    socket.add(<int>[0x81, response.length, ...response]);
    expect(utf8.decode(await stdout), '{"id":1,"result":{}}\n');

    session.terminate();
    await session.done;
  });

  test('writes JSONL without flushing the shared SSH socket', () async {
    final session = _FakeCodexSession();
    final client = CodexAgentClient(sessionOpener: (_, _) async => session);
    const profile = ServerProfile(
      id: 'server',
      host: 'example.com',
      username: 'root',
      hostFingerprint: 'SHA256:verified',
      remoteCommand: 'codex app-server --listen stdio://',
    );

    await client.connect(profile, _FakeCodexHost());
    await client.disconnect();

    expect(session.writes.length, 2);
    expect(session.flushCount, 0);
    expect(session.terminated, isTrue);
  });

  test('keeps the Agent on a dedicated SSH transport', () async {
    final session = _FakeCodexSession();
    final host = _FakeCodexHost();
    final dedicatedHost = _FakeCodexHost(connected: false);
    RemoteServerClient? openedHost;
    final client = CodexAgentClient(
      dedicatedHostFactory: () => dedicatedHost,
      sessionOpener: (sessionHost, _) async {
        openedHost = sessionHost;
        return session;
      },
    );
    const profile = ServerProfile(
      id: 'server',
      host: 'example.com',
      username: 'root',
      hostFingerprint: 'SHA256:verified',
      remoteCommand: 'codex app-server --listen stdio://',
    );

    await client.connect(profile, host);
    await client.keepAlive();

    expect(openedHost, same(dedicatedHost));
    expect(dedicatedHost.connectCount, 1);
    expect(dedicatedHost.keepAliveCount, 1);
    expect(host.connectCount, 0);
    expect(host.keepAliveCount, 0);

    await client.disconnect();

    expect(session.terminated, isTrue);
    expect(dedicatedHost.disconnectCount, 1);
    expect(host.disconnectCount, 0);
  });

  test('reuses JSONL protocol over a native Host process session', () async {
    final session = _FakeCodexSession();
    final host = _FakeLocalCodexHost(session);
    final dedicatedHost = _FakeCodexHost(connected: false);
    final client = CodexAgentClient(dedicatedHostFactory: () => dedicatedHost);
    const profile = ServerProfile(
      id: 'agent-local-windows',
      host: 'local-windows',
      port: 1,
      username: 'local',
      hostFingerprint: 'local-windows',
    );

    await client.connect(profile, host);

    expect(host.openCount, 1);
    expect(dedicatedHost.connectCount, 0);
    expect(client.usesIndependentConnection, isFalse);
    expect(session.writes, hasLength(2));
    expect(
      jsonDecode(session.writes.first),
      containsPair('method', 'initialize'),
    );
    expect(
      jsonDecode(session.writes.last),
      containsPair('method', 'initialized'),
    );

    await client.disconnect();
    expect(session.terminated, isTrue);
  });

  test(
    'OpenCode selects the native OpenCode process on a local Host',
    () async {
      final session = _FakeCodexSession();
      final host = _FakeLocalOpenCodeHost(session);
      final client = OpenCodeAgentClient(bridgeLoader: () async => 'bridge');
      const profile = ServerProfile(
        id: 'agent-local-windows',
        host: 'local-windows',
        port: 1,
        username: 'local',
        hostFingerprint: 'local-windows',
      );

      await client.connect(profile, host);

      expect(host.openCount, 1);
      expect(host.openedAgent, AgentKind.openCode);
      expect(session.writes, hasLength(2));

      await client.disconnect();
      client.close();
    },
  );

  test(
    'coalesces Agent heartbeats while the previous ping is pending',
    () async {
      final session = _FakeCodexSession();
      final gate = Completer<void>();
      final dedicatedHost = _FakeCodexHost(
        connected: false,
        keepAliveGate: gate,
      );
      final client = CodexAgentClient(
        dedicatedHostFactory: () => dedicatedHost,
        sessionOpener: (_, _) async => session,
      );
      const profile = ServerProfile(
        id: 'server',
        host: 'example.com',
        username: 'root',
        hostFingerprint: 'SHA256:verified',
        remoteCommand: 'codex app-server --listen stdio://',
      );

      await client.connect(profile, _FakeCodexHost());
      final first = client.keepAlive();
      final second = client.keepAlive();
      await Future<void>.delayed(Duration.zero);

      expect(dedicatedHost.keepAliveCount, 1);
      gate.complete();
      await Future.wait<void>([first, second]);
      expect(dedicatedHost.keepAliveCount, 1);

      await client.disconnect();
    },
  );

  test('sanitizes ANSI control sequences from Agent diagnostics', () {
    expect(
      sanitizeAgentDiagnostic(
        '\u001b[2m2026-08-10T10:45:20Z\u001b[0m '
        '\u001b[31mERROR\u001b[0m codex_app_server',
      ),
      '2026-08-10T10:45:20Z ERROR codex_app_server',
    );
  });

  test(
    'startup EOF reports the missing workspace even with a late stderr tail',
    () async {
      const profile = ServerProfile(id: 'host', workspace: '/missing/folder');
      final client = CodexAgentClient(
        sessionOpener: (_, _) async => _ExitingSession(
          'bash: line 1: cd: /missing/folder: No such file or directory',
        ),
      );
      addTearDown(client.close);
      final lost = client.events
          .where((e) => e is RemoteAgentConnectionLost)
          .cast<RemoteAgentConnectionLost>()
          .first;
      const reason = '工作目录「/missing/folder」不存在';
      await expectLater(
        client.connect(profile, _FakeCodexHost()),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains(reason),
          ),
        ),
      );
      expect((await lost).message, contains(reason));
    },
  );

  test(
    'startup diagnostics are redacted and do not survive reconnection',
    () async {
      final sessions = [
        _ExitingSession(
          'ERROR startup failed OPENAI_API_KEY=mockValue https://fake.invalid/token\nWARN shutting down\n',
        ),
        _ExitingSession(
          'ERROR Codex is ignoring 2 unrecognized configuration settings.',
        ),
      ];
      final client = CodexAgentClient(
        sessionOpener: (_, _) async => sessions.removeAt(0),
      );
      addTearDown(client.close);
      const profile = ServerProfile(id: 'host');
      await expectLater(
        client.connect(profile, _FakeCodexHost()),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            allOf(
              contains('startup failed'),
              isNot(contains('mockValue')),
              isNot(contains('fake.invalid')),
            ),
          ),
        ),
      );
      await expectLater(
        client.connect(profile, _FakeCodexHost()),
        throwsA(
          isA<StateError>().having((e) => e.message, 'message', 'Codex 服务已退出'),
        ),
      );
    },
  );

  test(
    'transport failures retain the network cause instead of a generic exit',
    () async {
      final client = CodexAgentClient(
        sessionOpener: (_, _) async => _ExitingSession(
          '',
          transportError: StateError('Connection refused'),
        ),
      );
      addTearDown(client.close);
      await expectLater(
        client.connect(const ServerProfile(id: 'host'), _FakeCodexHost()),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains('Connection refused'),
          ),
        ),
      );
    },
  );

  test('retains provider fallback detail without closing the Agent', () async {
    final session = _FakeCodexSession();
    final client = CodexAgentClient(sessionOpener: (_, _) async => session);
    final events = <RemoteAgentEvent>[];
    final subscription = client.events.listen(events.add);
    addTearDown(subscription.cancel);
    addTearDown(client.disconnect);
    await client.connect(
      const ServerProfile(id: 'server', remoteCommand: 'codex app-server'),
      _FakeCodexHost(),
    );
    const warning =
        'Falling back from WebSockets to HTTPS transport. '
        'websocket closed by server before response.completed';
    session._stdout.add(
      Uint8List.fromList(
        utf8.encode(
          '${jsonEncode({
            'method': 'warning',
            'params': {'threadId': 'thread-1', 'message': warning},
          })}\n',
        ),
      ),
    );
    await Future<void>.delayed(Duration.zero);
    expect(events.whereType<RemoteAgentDiagnostic>().last.message, warning);
    expect(events.whereType<RemoteAgentDiagnostic>().last.isStderr, isTrue);
    expect(session.terminated, isFalse);
    expect(
      events.whereType<RemoteAgentNotification>().last.message.method,
      'warning',
    );
  });

  test('reports the dedicated SSH transport close reason', () async {
    final session = _FakeCodexSession();
    final dedicatedHost = _FakeCodexHost(connected: false);
    final client = CodexAgentClient(
      dedicatedHostFactory: () => dedicatedHost,
      sessionOpener: (_, _) async => session,
    );
    const profile = ServerProfile(
      id: 'server',
      host: 'example.com',
      username: 'root',
      hostFingerprint: 'SHA256:verified',
      remoteCommand: 'codex app-server --listen stdio://',
    );

    await client.connect(profile, _FakeCodexHost());
    final diagnostic = client.events
        .where((event) => event is RemoteAgentDiagnostic)
        .cast<RemoteAgentDiagnostic>()
        .firstWhere((event) => event.isTransport);
    dedicatedHost.fail(StateError('socket aborted'));

    final event = await diagnostic;
    expect(event.message, contains('transport_error'));
    expect(event.message, contains('socket aborted'));

    await client.disconnect();
  });
}
