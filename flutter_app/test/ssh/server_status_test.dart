import 'package:codex_remote/src/ssh/server_status.dart';
import 'package:flutter_test/flutter_test.dart';

const _first = '''
banner
CODEX_STATUS
up 109.125
load 1.1 0.8 0.2
cpu 1000 600
cpu0 500 300
cpu7 500 300
MemTotal: 1024
MemAvailable: 256
SwapTotal: 128
SwapFree: 64
disk sda 100 20
disk nvme0n1 100 20
default eth0
net eth0 9007199254740992 1500
net tap0 1000 1000
details
os Example Linux
kernel 6.8
arch x86_64
model Test CPU
host test-server
fs ext4 1000 400 /test path
ps 83 180.5 4.2 some process
tcp 7 8 3
temp 45500 sensor CPU package
gpu 35 64 256 card0
CODEX_STATUS_END
shell footer
''';

const _next = '''
CODEX_STATUS
up 111.125
cpu 1200 720
cpu0 600 400
cpu7 600 320
MemTotal: 1024
MemAvailable: 512
disk sda 104 26
disk nvme0n1 100 22
default eth0
net eth0 9007199254740994 1600
net tap0 3000 1100
CODEX_STATUS_END
''';

void main() {
  final at = DateTime.utc(2026, 1, 1);
  final initial = parseServerStatus(_first, sampledAt: at);

  test('first sample shows gauges and omits rates until a baseline exists', () {
    expect(initial.sampledAt, at);
    expect(initial.uptime, const Duration(milliseconds: 109125));
    expect(initial.cpuPercent, isNull);
    expect(initial.cores.first.cpuPercent, isNull);
    expect(initial.downloadBytesPerSecond, isNull);
    expect(initial.diskReadBytesPerSecond, isNull);
    expect(initial.memoryTotalBytes, 1024 * 1024);
    expect(initial.memoryPercent, 75);
    expect(initial.swapPercent, 50);
    expect(initial.load1, 1.1);
    expect(initial.os, 'Example Linux');
    expect(initial.cpuModel, 'Test CPU');
    expect(initial.processes.single, (
      pid: 83,
      name: 'some process',
      cpuPercent: 180.5,
      memoryPercent: 4.2,
    ));
    expect(initial.fileSystems.single, (
      mount: '/test path',
      type: 'ext4',
      totalBytes: 1024000,
      usedBytes: 409600,
    ));
    expect(initial.tcpEstablished, 7);
    expect(initial.tcpListening, 8);
    expect(initial.tcpTimeWait, 3);
    expect(initial.temperatures.single, (
      name: 'sensor CPU package',
      celsius: 45.5,
    ));
    expect(initial.gpus.single, (
      name: 'card0',
      busyPercent: 35.0,
      memoryPercent: 25.0,
    ));
  });

  test('uses remote uptime, disk sectors and the default interface', () {
    final next = parseServerStatus(
      _next.replaceAll('\n', '\r\n'),
      sampledAt: at.add(const Duration(seconds: 6)),
      previous: initial,
    );
    expect(next.cpuPercent, 40);
    expect(next.cores, [(id: 0, cpuPercent: 0.0), (id: 7, cpuPercent: 80.0)]);
    expect(next.diskReadBytesPerSecond, 1024);
    expect(next.diskWriteBytesPerSecond, 2048);
    expect(next.downloadBytesPerSecond, 1);
    expect(next.uploadBytesPerSecond, 50);
    expect(next.interfaces.last.downloadBytesPerSecond, 1000);
    expect(next.memoryPercent, 50);
    expect(next.processes, same(initial.processes));
    expect(next.temperatures, same(initial.temperatures));
    expect(next.detailsAt, at);
    final fallback = parseServerStatus(
      _next.replaceAll('default eth0\n', ''),
      previous: initial,
    );
    expect(fallback.downloadBytesPerSecond, 1001);
    expect(fallback.uploadBytesPerSecond, 100);
  });

  test('uses smaller procfs script until the next slow refresh', () {
    expect(serverStatusScriptFor(null), serverStatusScript);
    final small = serverStatusScriptFor(
      initial,
      now: at.add(const Duration(seconds: 14)),
    );
    expect(small, contains('/proc/stat'));
    expect(small, isNot(contains('/sys')));
    expect(small, isNot(contains('ps -')));
    expect(small, isNot(contains('df -')));
    expect(small.length, lessThan(1024));
    expect(
      serverStatusScriptFor(initial, now: at.add(const Duration(seconds: 15))),
      serverStatusScript,
    );
    expect(serverStatusScript, contains('comm='));
    expect(serverStatusScript, isNot(contains('args=')));
    expect(serverStatusScript, isNot(contains('sleep')));
    final refresh = parseServerStatus(
      _next.replaceFirst(
        'CODEX_STATUS_END',
        'details\nos Next Linux\nCODEX_STATUS_END',
      ),
      previous: initial,
    );
    expect(refresh.os, 'Next Linux');
    expect(refresh.processes, isEmpty);
    expect(refresh.temperatures, isEmpty);
  });

  test('reboot, hotplug and counter rollback never fabricate spikes', () {
    final reboot = parseServerStatus(
      _next.replaceFirst('111.125', '5'),
      previous: initial,
    );
    expect(reboot.cpuPercent, isNull);
    expect(reboot.diskWriteBytesPerSecond, isNull);
    expect(reboot.downloadBytesPerSecond, isNull);
    expect(reboot.hostname, isNull);
    expect(serverStatusScriptFor(reboot), serverStatusScript);

    final reset = parseServerStatus('''
CODEX_STATUS
up 112
cpu 100 10
disk sda 0 0
disk sdb 1000000 2000000
net eth0 0 0
CODEX_STATUS_END
''', previous: initial);
    expect(reset.cpuPercent, isNull);
    expect(reset.diskWriteBytesPerSecond, isNull);
    expect(reset.downloadBytesPerSecond, isNull);
  });

  test('bounds collections and ignores invalid optional data', () {
    final excess = List.generate(
      300,
      (i) => 'cpu$i 100 80\nps $i 5 1 app',
    ).join('\n');
    final status = parseServerStatus('''
CODEX_STATUS
up 12
cpu 100 10
MemTotal: 1000
MemAvailable: 1001
SwapTotal: 0
SwapFree: 0
load NaN Infinity -1
temp -128000 unavailable
gpu 101 - - card0
fs bad 10 11 /bad
$excess
CODEX_STATUS_END
''');
    expect(status.memoryUsedBytes, isNull);
    expect(status.swapPercent, isNull);
    expect(status.load1, isNull);
    expect(status.load5, isNull);
    expect(status.load15, isNull);
    expect(status.temperatures, isEmpty);
    expect(status.gpus, isEmpty);
    expect(status.fileSystems, isEmpty);
    expect(status.processes, hasLength(5));
    expect(status.cores, hasLength(256));
  });

  test('rejects incomplete, malformed and oversized output', () {
    for (final data in [
      '',
      'CODEX_STATUS\nup 12\ncpu 100 10\n',
      'CODEX_STATUS\nup 12\nCODEX_STATUS_END\n',
      'CODEX_STATUS\nup NaN\ncpu 100 10\nCODEX_STATUS_END\n',
      'CODEX_STATUS\nup 2\ncpu 100 110\nCODEX_STATUS_END\n',
      _first.padRight(65537),
    ]) {
      expect(() => parseServerStatus(data), throwsFormatException);
    }
  });
}
