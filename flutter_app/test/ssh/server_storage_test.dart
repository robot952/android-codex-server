import 'dart:convert';

import 'package:codex_remote/src/ssh/server_storage.dart';
import 'package:codex_remote/src/ssh/ssh_server_client.dart';
import 'package:flutter_test/flutter_test.dart';

String _output({
  String kind = 'BLOCKS',
  List<Map<String, Object?>> devices = const [],
  String? raw,
  String raid = '',
  String zfs = '',
  String tools = '',
}) => [
  'login banner',
  'CODEX_STORAGE',
  kind,
  raw ?? jsonEncode({'blockdevices': devices}),
  'RAID',
  raid,
  'ZFS',
  zfs,
  'TOOLS',
  tools,
  'END_STORAGE',
].join('\n');

class _Client extends Fake
    implements RemoteServerClient, RemoteServerScriptClient {
  final calls = <(String, Duration, int)>[];

  @override
  Future<String> runShellScript(
    String script, {
    Duration timeout = Duration.zero,
    int maxOutputBytes = 0,
  }) async {
    calls.add((script, timeout, maxOutputBytes));
    return _output();
  }
}

void main() {
  const gib = 1 << 30;
  test(
    'hierarchy preserves disk identity and mount counts without adding partitions twice',
    () {
      final sample = parseServerStorage(
        _output(
          devices: [
            {
              'name': 'nvme0n1',
              'type': 'disk',
              'model': ' Demo SSD ',
              'size': '${10 * gib}',
              'tran': 'nvme',
              'rota': 0,
              'ro': '0',
              'children': [
                {
                  'name': 'nvme0n1p1',
                  'type': 'part',
                  'fstype': 'vfat',
                  'mountpoint': '/boot/efi',
                  'size': gib,
                },
                {
                  'name': 'nvme0n1p2',
                  'type': 'part',
                  'fstype': 'LVM2_member',
                  'children': [
                    {
                      'name': 'vg0-root',
                      'kname': 'dm-0',
                      'type': 'lvm',
                      'path': '/dev/mapper/vg0-root',
                      'fstype': 'ext4',
                      'mountpoint': '/',
                      'size': 9 * gib,
                      'fssize': 8 * gib,
                      'fsused': 3 * gib,
                      'fsavail': 4 * gib,
                      'ro': false,
                    },
                  ],
                },
              ],
            },
            {'name': 'loop0', 'type': 'loop'},
            {'name': 'zram0', 'type': 'disk'},
          ],
          tools: 'lsblk\nfstrim\ntrim active',
        ).replaceAll('\n', '\r\n'),
      );
      expect(sample.limited, isFalse);
      expect(sample.totalBytes, 10 * gib);
      expect(sample.mountedCount, 2);
      expect(sample.idleCount, 0);
      final disk = sample.disks.single;
      expect(disk.model, 'Demo SSD');
      expect(disk.rotational, isFalse);
      expect(disk.bus, 'NVME');
      expect(disk.partitionCount, 2);
      expect(disk.mounted, isTrue);
      expect(sample.volumes.length, 3);
      final root = sample.volumes.firstWhere((d) => d.mount == '/');
      expect(root.path, '/dev/mapper/vg0-root');
      expect(root.parent, 'nvme0n1p2');
      expect((root.usedBytes, root.availableBytes), (3 * gib, 4 * gib));
      expect(root.system, isTrue);
      expect(root.expandable, isTrue);
      expect(sample.trimTimer, 'active');
      expect(sample.tools, ['lsblk', 'fstrim']);
      expect(sample.raid, isEmpty);
      expect(sample.zfs, isEmpty);
    },
  );

  test(
    'identifies LUKS and avoids calling unmounted but formatted devices idle',
    () {
      final snapshot = parseServerStorage(
        _output(
          devices: [
            {
              'name': 'sda',
              'type': 'disk',
              'fstype': 'crypto_LUKS',
              'ro': false,
              'size': 30 * gib,
              'children': [
                {
                  'name': 'vault',
                  'type': 'crypt',
                  'fstype': 'xfs',
                  'ro': true,
                  'size': 30 * gib,
                  'fssize': 12 * gib,
                  'mountpoint': '/media/my disk',
                },
              ],
            },
            {
              'name': 'sdb',
              'mountpoint': null,
              'type': 'disk',
              'fstype': null,
              'size': gib,
              'ro': false,
            },
            {
              'name': 'sdc',
              'type': 'disk',
              'fstype': 'ext4',
              'size': gib,
              'ro': false,
            },
            {
              'name': 'sdd',
              'type': 'disk',
              'fstype': 'swap',
              'mountpoint': '[SWAP]',
            },
          ],
        ),
      );
      expect(snapshot.devices.where((d) => d.encrypted).length, 2);
      expect(snapshot.volumes.single.expandable, isFalse);
      expect(snapshot.mountedCount, 1);
      expect(snapshot.devices.singleWhere((d) => d.idle).name, 'sdb');
      expect(snapshot.totalBytes, isNull);
    },
  );

  test(
    'de-duplicates multi-parent volumes and flags degraded Linux arrays',
    () {
      final snapshot = parseServerStorage(
        _output(
          devices: [
            for (final disk in ['sda', 'sdb'])
              {
                'name': disk,
                'type': 'disk',
                'size': gib,
                'children': [
                  {'name': 'md0', 'type': 'raid1', 'mountpoint': '/data'},
                ],
              },
          ],
          raid:
              'Personalities : [raid1]\n'
              'md0 : active raid1 sda[0] sdb[1](F)\n'
              '      987 blocks super 1.2 [2/1] [U_]\n'
              '      [=>] recovery = 18%\n\n'
              'md1 : active raid1 sdc[0] sdd[1]\n'
              '      1000 blocks [2/2] [UU]\n'
              'unused devices: <none>',
          zfs: 'pool\t10000\t3000\t7000\tONLINE',
        ),
      );
      expect(snapshot.mountedCount, 1);
      expect(snapshot.disks.every((d) => d.mounted), isTrue);
      expect(snapshot.volumes.single.name, 'md0');
      expect(snapshot.raid!.length, 2);
      final array = snapshot.raid!.first;
      expect(array.level, 'raid1');
      expect(array.sizeBytes, 987 * 1024);
      expect(array.members, ['sda', 'sdb']);
      expect(array.detail, contains('18%'));
      expect(array.degraded, isTrue);
      expect(snapshot.raid!.last.degraded, isFalse);
      expect(snapshot.zfs!.single.health, 'ONLINE');
      expect(snapshot.zfs!.single.availableBytes, 7000);
    },
  );

  test('degraded probes distinguish unknown metadata from zeros', () {
    final basic = parseServerStorage(
      _output(
        kind: 'BASIC',
        devices: [
          {'name': 'sda', 'type': 'disk', 'size': 100, 'ro': 0},
        ],
        raid: 'UNAVAILABLE',
        zfs: 'UNAVAILABLE',
      ),
    );
    expect(basic.limited, isTrue);
    expect(basic.raid, isNull);
    expect(basic.zfs, isNull);
    expect(basic.disks.single.idle, isFalse);
    expect(basic.disks.single.availableBytes, isNull);
    final fallback = parseServerStorage(
      _output(
        kind: 'PARTITIONS',
        raw: 'sda\tdisk\t900\t\t\nsda1\tpart\t420\text4\t/media/data\\040disk',
      ),
    );
    expect(fallback.totalBytes, 900 * 1024);
    expect(fallback.volumes.single.mount, '/media/data disk');
    expect(fallback.limited, isTrue);
  });

  test(
    'rejects damaged, incomplete and oversized reports without reflecting raw input',
    () {
      for (final input in [
        'invalid',
        _output(raw: 'broken'),
        _output(raw: '{}'),
        _output(kind: 'PARTITIONS', raw: 'UNAVAILABLE'),
        _output().replaceFirst('END_STORAGE', ''),
        _output().replaceFirst('ZFS', ''),
        _output(raw: 'x' * (512 * 1024)),
        _output(
          devices: [
            {'type': 'part', 'name': 'bad\nname'},
          ],
        ),
      ]) {
        expect(() => parseServerStorage(input), throwsFormatException);
      }
    },
  );

  test('one bounded script is sent via SSH stdin', () async {
    final client = _Client();
    final snapshot = await readServerStorage((client: client, generation: 1));
    expect(snapshot.devices, isEmpty);
    expect(client.calls.single, (
      serverStorageScript,
      const Duration(seconds: 12),
      512 * 1024,
    ));
  });
}
