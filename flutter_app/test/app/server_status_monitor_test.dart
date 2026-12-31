import 'dart:async';

import 'package:codex_remote/src/app/server_status_monitor.dart';
import 'package:codex_remote/src/domain/models.dart';
import 'package:codex_remote/src/ssh/server_connection_manager.dart';
import 'package:codex_remote/src/ssh/server_status.dart';
import 'package:codex_remote/src/ssh/ssh_server_client.dart';
import 'package:flutter_test/flutter_test.dart';

const _profile = ServerProfile(id: 'one', host: 'example.invalid');

String _sample(int n, {bool full = true}) => [
  'CODEX_STATUS',
  'up $n',
  'cpu $n 0',
  if (full) ...['details', 'host test-$n'],
  'CODEX_STATUS_END',
].join('\n');

class _Client extends Fake implements RemoteServerClient {
  final commands = <String>[];
  Completer<String>? pending;

  Completer<String> holdNext() => pending = Completer<String>();

  @override
  Future<String> run(
    String command, {
    Duration timeout = Duration.zero,
    int maxOutputBytes = 0,
  }) async {
    commands.add(command);
    final wait = pending;
    pending = null;
    if (wait != null) return wait.future;
    return _sample(commands.length, full: command == serverStatusScript);
  }
}

class _ScriptClient extends _Client implements RemoteServerScriptClient {
  final runs = <(Duration, int)>[];

  @override
  Future<String> runShellScript(
    String script, {
    Duration timeout = Duration.zero,
    int maxOutputBytes = 0,
  }) {
    runs.add((timeout, maxOutputBytes));
    return super.run(script);
  }
}

class _Connections extends Fake implements ServerConnectionManager {
  _Connections(this._client);

  final _Client _client;
  int generation = 1;
  bool connected = true;

  @override
  ServerConnectionLease? connectedLease(ServerProfile profile) =>
      connected && profile == _profile
      ? (client: _client, generation: generation)
      : null;

  @override
  bool isLeaseCurrent(ServerProfile profile, ServerConnectionLease lease) =>
      lease == connectedLease(profile);
}

void main() {
  testWidgets('only a visible page polls, with infrequent full samples', (
    tester,
  ) async {
    final client = _ScriptClient();
    final monitor = ServerStatusMonitor(
      _Connections(client),
      _profile,
      now: tester.binding.clock.now,
    );
    await monitor.refresh(full: true);
    await tester.pump(const Duration(minutes: 1));
    expect(client.commands, isEmpty);

    monitor.setActive(true);
    await tester.pump();
    expect(client.commands, [serverStatusScript]);
    expect(client.runs.single, (const Duration(seconds: 10), 64 * 1024));
    expect(monitor.history.single.cpuPercent, isNull);
    monitor.setActive(true);
    await tester.pump(const Duration(seconds: 1));
    expect(client.commands, hasLength(1));
    await tester.pump(const Duration(seconds: 1));
    expect(client.commands, hasLength(2));
    expect(client.commands.last, isNot(contains('echo details')));
    expect(monitor.history.last.hostname, 'test-1');
    expect(monitor.history.last.cpuPercent, 100);

    await tester.pump(const Duration(seconds: 12));
    expect(client.commands.where((c) => c == serverStatusScript), hasLength(1));
    await tester.pump(const Duration(seconds: 2));
    expect(client.commands, hasLength(9));
    expect(monitor.history.last.hostname, 'test-9');
    await monitor.refresh(full: true);
    expect(monitor.history.last.hostname, 'test-10');

    monitor.setActive(false);
    await monitor.refresh(full: true);
    await tester.pump(const Duration(minutes: 1));
    expect(client.commands, hasLength(10));
    monitor.setActive(true);
    await tester.pump();
    expect(monitor.history, hasLength(11));
    expect(monitor.history.last.hostname, 'test-11');
    expect(monitor.history.last.cpuPercent, isNull);
    monitor.dispose();
    await tester.pump(const Duration(minutes: 1));
    expect(client.commands, hasLength(11));
  });

  testWidgets('a slow request drains before restarting after a quick resume', (
    tester,
  ) async {
    final client = _Client();
    final monitor = ServerStatusMonitor(_Connections(client), _profile);
    var notifications = 0;
    monitor.addListener(() => notifications++);
    final wait = client.holdNext();
    monitor.setActive(true);
    await tester.pump(const Duration(seconds: 4));
    await monitor.refresh(full: true);
    monitor.setActive(false);
    monitor.setActive(true);
    await tester.pump(const Duration(seconds: 2));
    expect(client.commands, hasLength(1));
    wait.complete(_sample(1));
    await tester.pump();
    expect(client.commands, [serverStatusScript, serverStatusScript]);
    expect(notifications, 1);
    expect(monitor.history.single.hostname, 'test-2');
    monitor.dispose();
  });

  testWidgets('late samples and errors cannot change an inactive page', (
    tester,
  ) async {
    final client = _Client();
    final monitor = ServerStatusMonitor(_Connections(client), _profile);
    for (final failed in [false, true]) {
      final wait = client.holdNext();
      monitor.setActive(true);
      monitor.setActive(false);
      if (failed) {
        wait.completeError(const FormatException('stale response'));
      } else {
        wait.complete(_sample(1));
      }
      await tester.pump(const Duration(minutes: 1));
      expect(monitor.history, isEmpty);
      expect(monitor.error, isNull);
    }
    expect(client.commands, hasLength(2));
    monitor.dispose();
  });

  testWidgets('invalid output retains last sample and retries more slowly', (
    tester,
  ) async {
    final client = _Client();
    final monitor = ServerStatusMonitor(_Connections(client), _profile);
    monitor.setActive(true);
    await tester.pump();
    final first = monitor.history.single;
    client.holdNext().complete('broken');
    await tester.pump(ServerStatusMonitor.interval);
    expect(monitor.error, isNotNull);
    expect(monitor.history.single, same(first));
    await tester.pump(const Duration(seconds: 9));
    expect(client.commands, hasLength(2));
    await tester.pump(const Duration(seconds: 1));
    expect(monitor.error, isNull);
    expect(monitor.history, hasLength(2));
    await tester.pump(ServerStatusMonitor.interval);
    expect(client.commands, hasLength(4));
    monitor.dispose();
  });

  testWidgets('a changed lease drops in-flight data and resets the baseline', (
    tester,
  ) async {
    final client = _Client();
    final connections = _Connections(client);
    final monitor = ServerStatusMonitor(connections, _profile);
    monitor.setActive(true);
    await tester.pump();
    final wait = client.holdNext();
    await tester.pump(ServerStatusMonitor.interval);
    connections.generation++;
    wait.complete(_sample(2));
    await tester.pump();
    expect(monitor.error, isNotNull);
    expect(monitor.history.single.hostname, 'test-1');
    connections.connected = false;
    await monitor.refresh();
    expect(client.commands, hasLength(2));
    connections.connected = true;
    await monitor.refresh();
    expect(client.commands.last, serverStatusScript);
    expect(monitor.history.single.hostname, 'test-3');
    expect(monitor.history.single.cpuPercent, isNull);
    expect(monitor.error, isNull);
    monitor.dispose();
  });

  testWidgets('history is bounded by both time and sample count', (
    tester,
  ) async {
    var now = tester.binding.clock.now();
    final monitor = ServerStatusMonitor(
      _Connections(_Client()),
      _profile,
      now: () => now,
    );
    monitor.setActive(true);
    await tester.pump();
    final first = monitor.history.single;
    now = now.add(const Duration(minutes: 5));
    await monitor.refresh();
    expect(monitor.history.first, same(first));
    now = now.add(const Duration(milliseconds: 1));
    await monitor.refresh();
    expect(monitor.history, hasLength(2));
    expect(monitor.history, isNot(contains(first)));

    for (var i = 0; i < 160; i++) {
      await monitor.refresh();
    }
    expect(monitor.history, hasLength(151));
    expect(monitor.history.first.uptime, const Duration(seconds: 13));
    expect(monitor.history.last.uptime, const Duration(seconds: 163));
    monitor.dispose();
  });
}
