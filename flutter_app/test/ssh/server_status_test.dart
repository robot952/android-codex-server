import 'dart:io';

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
system 1 2 1 123 300 demo.service 1 2 1 64 70
storage 1 4 3 0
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

  test('slow payload carries counts but child page data stays on demand', () {
    expect(initial.storageCounts, (disks: 1, volumes: 4, mounted: 3, idle: 0));
    expect(initial.systemSummary.jobsEnabled, 1);
    expect(initial.systemSummary.failedUnit, 'demo.service');
    expect(initial.systemSummary.failedExitCode, 1);
    expect(initial.systemSummary.groups, 70);
    final cached = parseServerStatus(_next, previous: initial);
    expect(cached.storageCounts, initial.storageCounts);
    expect(cached.systemSummary, same(initial.systemSummary));
    final reset = parseServerStatus(
      _next.replaceFirst(
        'CODEX_STATUS_END',
        'details\nstorage 1 1 3 0\nsystem - - 0 1 1 - - - - - -\nCODEX_STATUS_END',
      ),
      previous: cached,
    );
    expect(reset.storageCounts, isNull);
    expect(reset.systemSummary.failedUnit, isNull);
    expect(reset.systemSummary.servicesFailed, 0);
    expect(reset.systemSummary.jobsEnabled, isNull);
    expect(serverStatusScript, contains('status_service_counts'));
    expect(serverStatusScript, isNot(contains('CODEX_STORAGE')));
    expect(serverStatusScript, isNot(contains('CODEX_SYSTEM')));
    expect(serverStatusScript, isNot(contains('zpool list')));
  });

  test('uses remote uptime, disk sectors and the default interface', () {
    final next = parseServerStatus(
      _next.replaceAll('\n', '\r\n'),
      sampledAt: at.add(const Duration(seconds: 6)),
      previous: initial,
    );
    expect(next.cpuPercent, 40);
    expect(next.cores, [
      (id: 0, cpuPercent: 0.0, mhz: null),
      (id: 7, cpuPercent: 80.0, mhz: null),
    ]);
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

  test('per-core readings follow sparse CPU ids and expire each sample', () {
    final first = parseServerStatus(
      _first
          .replaceFirst('cpu0 500 300', 'cpu0 500 300 900.5')
          .replaceFirst('cpu7 500 300', 'cpu7 500 300 3300')
          .replaceFirst('details', 'details\nmhz 500'),
    );
    expect(first.cores.first.mhz, 900.5);
    expect(first.cores.last.mhz, 3300);
    expect(first.cpuMHz, 2100.25);
    final next = parseServerStatus(
      _next.replaceFirst(
        'cpu0 600 400\ncpu7 600 320',
        'cpu7 600 320 1800\ncpu0 600 400\ncpu8 5 2 NaN\ncpu9 5 2 0',
      ),
      previous: first,
    );
    expect(next.cores, [
      (id: 7, cpuPercent: 80.0, mhz: 1800.0),
      (id: 0, cpuPercent: 0.0, mhz: null),
      (id: 8, cpuPercent: null, mhz: null),
      (id: 9, cpuPercent: null, mhz: null),
    ]);
    expect(next.cpuMHz, 1800);
    final missing = parseServerStatus(
      _next.replaceFirst('111.125', '113.125'),
      previous: next,
    );
    expect(missing.cpuMHz, isNull);
    expect(missing.cores.every((core) => core.mhz == null), isTrue);
  });

  test(
    'fast script falls back to sysfs kHz only for missing cores',
    () {
      final dir = Directory.systemTemp.createTempSync('core-frequency-');
      addTearDown(() => dir.deleteSync(recursive: true));
      void write(String path, String data) {
        File('${dir.path}/$path')
          ..createSync(recursive: true)
          ..writeAsStringSync(data);
      }

      write('uptime', '100 0\n');
      write('loadavg', '0 0 0\n');
      write(
        'stat',
        'cpu 100 0 0 20\ncpu0 40 0 0 5\ncpu7 10 0 0 5\ncpu8 50 0 0 10\n',
      );
      write('meminfo', '');
      write('cpuinfo', 'processor : 7\ncpu MHz : 2480.5\nprocessor : 0\n');
      write('cpu0/cpufreq/scaling_cur_freq', '1234000\n');
      write('cpu7/cpufreq/scaling_cur_freq', '1000000\n');
      final script = serverStatusScriptFor(
        initial,
        now: at,
      ).replaceAll('/proc/', './').replaceAll('/sys/devices/system/cpu/', './');
      final result = Process.runSync('sh', [
        '-c',
        script,
      ], workingDirectory: dir.path);
      expect(result.exitCode, 0);
      final sample = parseServerStatus(result.stdout as String);
      expect(sample.cores.map((core) => core.mhz), [1234, 2480.5, null]);
      expect(sample.cpuMHz, 1857.25);
    },
    skip: !Platform.isLinux,
  );

  test('uses smaller live script until the next slow refresh', () {
    expect(serverStatusScriptFor(null), serverStatusScript);
    final small = serverStatusScriptFor(
      initial,
      now: at.add(const Duration(seconds: 14)),
    );
    expect(small, contains('/proc/stat'));
    expect(small, contains('/proc/cpuinfo'));
    expect(small, contains('cpufreq/scaling_cur_freq'));
    expect(small, isNot(contains('/sys/class/')));
    expect(small, isNot(contains('ps -')));
    expect(small, isNot(contains('df -')));
    expect(small, isNot(contains('lsblk')));
    expect(small, isNot(contains('systemctl')));
    expect(small, isNot(contains('crontab')));
    expect(small, isNot(contains('/etc/passwd')));
    expect(small, isNot(contains('ip -o')));
    expect(small, isNot(contains('/proc/net/tcp')));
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

  test(
    'breaks CPU time into non-overlapping shares, reads memory and swap',
    () {
      final start = parseServerStatus(
        _first.replaceFirst(
          'cpu 1000 600',
          'cpu 1000 600\nticks 200 140 560 40\nmhz 2512.5\ncores 4',
        ),
      );
      expect(start.cpuUserPercent, isNull);
      final next = parseServerStatus(
        _next.replaceFirst('cpu 1200 720', '''
cpu 1200 720
ticks 250 160 656 64
MemFree: 120
Cached: 405
Buffers: 10
SwapTotal: 512
SwapFree: 256
SwapCached: 31'''),
        previous: start,
      );
      expect(next.cpuUserPercent, 25);
      expect(next.cpuSystemPercent, 10);
      expect(next.cpuIdlePercent, 48);
      expect(next.cpuIoWaitPercent, 12);
      expect(next.cpuOtherPercent, 5);
      expect(next.cpuPercent, 40);
      expect(next.cpuMHz, 2512.5);
      expect(next.physicalCoreCount, 4);
      expect(next.memoryAvailableBytes, 512 * 1024);
      expect(next.memoryFreeBytes, 120 * 1024);
      expect(next.memoryBuffersBytes, 10 * 1024);
      expect(next.memoryCachedBytes, 405 * 1024);
      expect(next.swapCachedBytes, 31 * 1024);
      expect(next.swapFreeBytes, 256 * 1024);
      final invalid = parseServerStatus(
        _next.replaceFirst('cpu 1200 720', 'cpu 1200 720\nticks 210 150 0 0'),
        previous: start,
      );
      expect(invalid.cpuUserPercent, isNull);
      expect(invalid.cpuPercent, 40);
    },
  );

  test(
    'counts each physical disk once and retains metadata for live mount I/O',
    () {
      final start = parseServerStatus(
        _first.replaceFirst('details', r'''
disk nvme0n1p1 50 10
disk dm-0 20 0
details
drive nvme0n1 10000000000 nvme Fast\x20SSD
drive sda 12000000000  Some\x20Drive
mount /dev/nvme0n1p1 ext4 1000 350 600 /boot
mount /dev/dm-0 ext4 5000 500 4250 /root path'''),
      );
      expect(start.disks, hasLength(2));
      expect(start.disks.last.readBytesPerSecond, isNull);
      expect(start.mounts['/boot']?.readBytesPerSecond, isNull);
      final next = parseServerStatus(
        _next.replaceFirst('CODEX_STATUS_END', '''
disk nvme0n1p1 53 14
disk dm-0 22 1
CODEX_STATUS_END'''),
        previous: start,
      );
      expect(next.diskReadBytesPerSecond, 1024);
      expect(next.diskWriteBytesPerSecond, 2048);
      expect(next.disks.first.name, 'sda');
      expect(next.disks.first.readBytesPerSecond, 1024);
      expect(next.disks.first.readBytes, 104 * 512);
      expect(next.disks.first.bus, isNull);
      expect(next.disks.first.model, 'Some Drive');
      expect(next.disks.last.name, 'nvme0n1');
      expect(next.disks.last.model, 'Fast SSD');
      expect(next.disks.last.bus, 'NVME');
      expect(next.disks.last.sizeBytes, 10000000000);
      expect(next.disks.last.writeBytes, 22 * 512);
      expect(next.disks.last.writeBytesPerSecond, 512);
      expect(next.mounts['/boot'], (
        device: '/dev/nvme0n1p1',
        availableBytes: 600 * 1024,
        readBytesPerSecond: 768,
        writeBytesPerSecond: 1024,
      ));
      expect(next.mounts['/root path']?.readBytesPerSecond, 512);
      expect(next.mounts['/root path']?.writeBytesPerSecond, 256);
    },
  );

  test(
    'process, TCP, addresses and graphics details only persist until refresh',
    () {
      final first = parseServerStatus(
        _first.replaceFirst('CODEX_STATUS_END', '''
driver card0 amdgpu
procs 250 2
ip eth0 192.0.2.1/24
ip eth0 2001:db8::1/64
ip tap0 malformed
sockets 420
state 01 7
state 0A 8
state 02 5
state FF 6
state 03 -3
failed 88
CODEX_STATUS_END'''),
      );
      final next = parseServerStatus(_next, previous: first);
      expect(next.processCount, 250);
      expect(next.runningProcessCount, 2);
      expect(next.tcpStates, {'ESTAB': 7, 'LISTEN': 8, 'SYN_SENT': 5});
      expect(next.tcpFailures, 88);
      expect(next.socketCount, 420);
      expect(next.defaultInterface, 'eth0');
      expect(next.interfaceAddresses, {'eth0': '192.0.2.1/24, 2001:db8::1/64'});
      expect(next.gpuDetails['card0'], (
        memoryUsedBytes: 64,
        memoryTotalBytes: 256,
        driver: 'amdgpu',
      ));
      final fresh = parseServerStatus(
        _next.replaceFirst(
          'CODEX_STATUS_END',
          'details\nprocs 2 3\nCODEX_STATUS_END',
        ),
        previous: first,
      );
      expect(fresh.tcpStates, isEmpty);
      expect(fresh.tcpFailures, isNull);
      expect(fresh.socketCount, isNull);
      expect(fresh.gpuDetails, isEmpty);
      expect(fresh.runningProcessCount, isNull);
      expect(fresh.interfaceAddresses, isEmpty);
    },
  );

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
