import 'package:codex_remote/src/domain/server_process.dart';
import 'package:codex_remote/src/ssh/server_connection_manager.dart';
import 'package:codex_remote/src/ssh/server_process.dart';
import 'package:codex_remote/src/ssh/ssh_server_client.dart';
import 'package:flutter_test/flutter_test.dart';

String _row({
  int pid = 73,
  String ticks = '830',
  String read = '200',
  String write = '40',
  String kernel = '0',
  String state = 'R+',
  String name = 'demo task',
  String command = 'demo --mode test',
}) => [
  pid,
  7,
  'operator',
  '135.6',
  '2.4',
  8192,
  1024,
  'pts/1',
  state,
  -5,
  3,
  '00:02:12',
  '02:10',
  ticks,
  read,
  write,
  kernel,
  name,
  command,
].join('\t');

String _table(List<String> rows, {String uptime = '1000.5'}) => [
  'banner',
  'PROCS $uptime 2.5 1.3 0.8',
  ...rows,
  'END_PROCS',
  'footer',
].join('\n');

/// Records transport requests without opening an SSH session or executing code.
class _Client extends Fake implements RemoteServerClient {
  final calls = <(String, Duration, int)>[];
  String output = '';
  ServerConnectionLease get lease => (client: this, generation: 1);

  @override
  Future<String> run(
    String command, {
    Duration timeout = Duration.zero,
    int maxOutputBytes = 0,
  }) async {
    calls.add((command, timeout, maxOutputBytes));
    return output;
  }
}

class _ScriptClient extends _Client implements RemoteServerScriptClient {
  @override
  Future<String> runShellScript(
    String script, {
    Duration timeout = Duration.zero,
    int maxOutputBytes = 0,
  }) => super.run(script, timeout: timeout, maxOutputBytes: maxOutputBytes);

  @override
  Future<String> run(
    String command, {
    Duration timeout = Duration.zero,
    int maxOutputBytes = 0,
  }) => throw StateError('Expected the stdin script transport');
}

void main() {
  test(
    'process listing preserves identities, partial rows and redacted labels',
    () {
      final table = parseServerProcesses(
        _table([
          _row(),
          _row(pid: 2, kernel: '1', name: 'kernel worker', command: ''),
          _row(pid: 15, command: 'worker [hidden]', read: '-', write: '-'),
          '21\t1\t-\t-\t-\t-\t-\t-\tS\t0\t2\t-\t-\t42\t-\t-\t0\tnative\t',
          'TRUNCATED',
        ]),
      );
      expect(table.uptime, 1000.5);
      expect((table.load1, table.load5, table.load15), (2.5, 1.3, 0.8));
      expect(table.truncated, isTrue);
      expect(table.processes.map((p) => p.pid), [73, 2, 15, 21]);
      final p = table.processes.first;
      expect((p.ppid, p.startTicks, p.user), (7, 830, 'operator'));
      expect((p.name, p.command), ('demo task', 'demo --mode test'));
      expect((p.cpuPercent, p.memoryPercent), (135.6, 2.4));
      expect((p.virtualBytes, p.rssBytes), (8388608, 1048576));
      expect((p.tty, p.state, p.nice, p.threads), ('pts/1', 'R+', -5, 3));
      expect((p.cpuTime, p.elapsed), ('00:02:12', '02:10'));
      expect((p.readBytes, p.writeBytes), (200, 40));
      expect(p.readBytesPerSecond, isNull);
      expect(p.canSignal, isTrue);
      final kernel = table.processes[1];
      expect(kernel.canSignal, isFalse);
      expect(kernel.command, kernel.name);
      expect(table.processes[2].command, 'worker [参数已隐藏]');
      expect(table.processes[2].readBytes, isNull);
      final fallback = table.processes.last;
      expect(fallback.user, '—');
      expect(fallback.rssBytes, isNull);
      expect(fallback.cpuPercent, isNull);
      expect(fallback.command, 'native');
    },
  );

  test('I/O needs matching PID, start tick, monotonic counter and uptime', () {
    final previous = parseServerProcesses(
      _table([_row(), _row(pid: 8, ticks: '-'), _row(pid: 9, read: '-')]),
    );
    final next = parseServerProcesses(
      _table([
        _row(pid: 9, read: '777', write: '40'),
        _row(pid: 8, ticks: '-', read: '405'),
        _row(read: '2200', write: '840'),
        _row(pid: 5),
      ], uptime: '1003.0'),
      previous: previous,
    ).processes;
    expect(next[0].readBytesPerSecond, isNull);
    expect(next[0].writeBytesPerSecond, 0);
    expect(next[1].readBytesPerSecond, isNull);
    expect(
      (next[2].readBytesPerSecond, next[2].writeBytesPerSecond),
      (800, 320),
    );
    expect(next[3].readBytesPerSecond, isNull);

    for (final (row, time) in [
      (_row(ticks: '831'), '1001'),
      (_row(read: '2', write: '3'), '1001'),
      (_row(), '1000.5'),
      (_row(), '100'),
    ]) {
      final p = parseServerProcesses(
        _table([row], uptime: time),
        previous: previous,
      ).processes.single;
      expect(p.readBytesPerSecond, isNull);
      expect(p.writeBytesPerSecond, isNull);
    }
  });

  test('skips malformed or duplicate rows without losing valid neighbors', () {
    final table = parseServerProcesses(
      _table([
        _row(pid: 0),
        _row(pid: 4194305),
        _row(pid: -1),
        _row(pid: 15, name: ''),
        _row(pid: 16, command: 'x\u0001y'),
        _row(pid: 17, command: 'x' * 1030),
        'bad\trow',
        _row(),
        _row(ticks: '99'),
        _row(pid: 77),
      ]),
    );
    expect(table.processes.map((p) => p.pid), [73, 77]);
    expect(table.processes.first.startTicks, 830);
    expect(table.truncated, isFalse);
  });

  test(
    'rejects missing boundaries, invalid uptime, empty tables and oversized payloads',
    () {
      for (final raw in [
        '',
        _table([]),
        _table(['malformed']),
        _table([_row()], uptime: 'NaN'),
        _table([_row()], uptime: '-1'),
        _table([_row()], uptime: '1e12'),
        _table([_row()]).replaceAll('END_PROCS', ''),
        _table([_row()]).replaceAll('PROCS ', ''),
        _table([_row(), 'x' * (4 * 1024 * 1024)]),
        _table([_row(), ...List.filled(16385, 'bad')]),
      ]) {
        expect(() => parseServerProcesses(raw), throwsFormatException);
      }
      final rows = List.generate(16384, (i) => _row(pid: i + 1));
      expect(
        () => parseServerProcesses(_table([...rows, _row(pid: 16385)])),
        throwsFormatException,
      );
      final table = parseServerProcesses(_table([...rows, 'TRUNCATED']));
      expect(table.processes.length, 16384);
      expect(table.truncated, isTrue);
    },
  );

  test('invalid targets never reach the SSH transport', () async {
    final host = _Client();
    final unsafe = parseServerProcesses(
      _table([
        _row(pid: 1),
        _row(pid: 2, kernel: '1'),
        _row(pid: 3, kernel: '-'),
        _row(pid: 4, state: 'Z+'),
        _row(pid: 5, ticks: '0'),
        _row(pid: 6, ticks: '-'),
      ]),
    );
    for (final target in [
      ...unsafe.processes,
      for (final pid in [0, -2, 4194305])
        ServerProcessInfo(
          pid: pid,
          startTicks: 23,
          user: 'user',
          name: 'name',
          command: 'cmd',
        ),
    ]) {
      expect(target.canSignal, isFalse);
      await expectLater(
        sendProcessSignal(host.lease, target, ProcessSignal.term),
        throwsStateError,
      );
    }
    expect(host.calls, isEmpty);
  });

  test(
    'scripts vary only by numeric process identity and the selected fixed signal',
    () {
      const target = ServerProcessInfo(
        pid: 83,
        startTicks: 7248,
        name: 'task name',
        user: 'sample user',
        command: 'synthetic command',
      );
      final other = parseServerProcesses(_table([_row()])).processes.single;
      final template = serverProcessSignalScript(
        other,
        ProcessSignal.term,
      ).split('\n').skip(1).join('\n');
      const allowed = {
        ProcessSignal.term: 'TERM',
        ProcessSignal.kill: 'KILL',
        ProcessSignal.stop: 'STOP',
        ProcessSignal.cont: 'CONT',
        ProcessSignal.hup: 'HUP',
      };
      expect(allowed.length, ProcessSignal.values.length);
      for (final signal in ProcessSignal.values) {
        final script = serverProcessSignalScript(target, signal);
        expect(script, 'set -- 83 7248 ${allowed[signal]}\n$template');
        expect(script, isNot(contains(target.name)));
        expect(script, isNot(contains(target.command)));
        expect(script, isNot(contains(target.user)));
      }
    },
  );

  test(
    'plain and script transports bound reads and distinguish signal outcomes',
    () async {
      for (final host in [_Client(), _ScriptClient()]) {
        host.output = _table([_row()]);
        final list = await readServerProcesses(host.lease);
        expect(host.calls.single, (
          serverProcessScript,
          const Duration(seconds: 12),
          4 * 1024 * 1024,
        ));
        final p = list.processes.single;
        for (final pair in {
          'SENT\n': ProcessSignalResult.sent,
          'STALE': ProcessSignalResult.stale,
          'DENIED': ProcessSignalResult.denied,
          'FAILED': ProcessSignalResult.failed,
          'SENT\nFAILED': ProcessSignalResult.failed,
          '': ProcessSignalResult.failed,
        }.entries) {
          host.output = pair.key;
          final result = await sendProcessSignal(
            host.lease,
            p,
            ProcessSignal.kill,
          );
          expect(result, pair.value);
          expect(host.calls.last, (
            serverProcessSignalScript(p, ProcessSignal.kill),
            const Duration(seconds: 12),
            1024,
          ));
        }
        expect(host.calls.length, 7);
      }
    },
  );
}
