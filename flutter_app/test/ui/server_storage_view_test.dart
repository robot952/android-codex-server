import 'package:codex_remote/src/domain/server_storage.dart';
import 'package:codex_remote/src/ui/server_storage_view.dart';
import 'package:codex_remote/src/ui/theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

const _gib = 1 << 30;
const _device = StorageDevice(
  name: 'nvme0n1',
  type: 'disk',
  model: 'Example 512',
  sizeBytes: 477 * _gib,
  bus: 'NVME',
  partitionCount: 2,
  mounted: true,
  rotational: false,
);
const _boot = StorageDevice(
  name: 'nvme0n1p1',
  type: 'part',
  fsType: 'vfat',
  sizeBytes: _gib,
  fsSizeBytes: _gib,
  mount: '/boot/efi',
  usedBytes: 0,
  availableBytes: _gib,
  mounted: true,
  system: true,
  parent: 'nvme0n1',
);
const _volume = StorageDevice(
  name: 'data',
  type: 'crypt',
  mount: '/data',
  encrypted: true,
  expandable: true,
  sizeBytes: 20 * _gib,
  fsSizeBytes: 10 * _gib,
  usedBytes: 9 * _gib,
  availableBytes: _gib,
  fsType: 'ext4',
  mounted: true,
);
const _snapshot = ServerStorageSnapshot(
  devices: [
    _device,
    _boot,
    _volume,
    StorageDevice(name: 'nvme0n1p2', type: 'part', idle: true),
  ],
  raid: [
    StorageArray(
      name: 'md0',
      level: 'raid1',
      state: 'active',
      degraded: true,
      members: ['sda', 'sdb'],
    ),
  ],
  zfs: [StoragePool(name: 'tank', health: 'ONLINE', sizeBytes: 64 * _gib)],
  tools: ['lsblk', 'fstrim'],
  trimTimer: 'active',
);

class _Page {
  int refreshes = 0;
  int interval = 0;
  int backs = 0;

  Future<void> show(
    WidgetTester tester, {
    ServerStorageSnapshot? snapshot = _snapshot,
    String? error,
    bool loading = false,
    double scale = 1,
  }) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: buildCodexTheme(),
        home: MediaQuery.withClampedTextScaling(
          minScaleFactor: scale,
          child: ServerStorageView(
            hostName: 'test-host',
            snapshot: snapshot,
            error: error,
            loading: loading,
            intervalSeconds: interval,
            onIntervalChanged: (s) => interval = s,
            onRefresh: () async {
              refreshes++;
            },
            onBack: () => backs++,
          ),
        ),
      ),
    );
    await tester.pump();
  }
}

Future<void> _tap(WidgetTester tester, Finder finder) async {
  await tester.tap(finder);
  await tester.pumpAndSettle();
}

void main() {
  testWidgets(
    'overview and local search/filter preserve the last query across samples',
    (tester) async {
      final p = _Page();
      await p.show(tester);
      expect(find.text('477 GiB'), findsOneWidget);
      expect(find.text('1 空闲'), findsOneWidget);
      expect(find.text('需检查'), findsOneWidget);
      expect(find.text('/dev/nvme0n1 · 477 GiB · NVME · SSD'), findsOneWidget);
      expect(find.text('2 分区'), findsOneWidget);
      expect(find.text('已用 0 B · 可用 1.0 GiB'), findsOneWidget);

      for (final pair in [
        ('exAMPle', 'nvme0n1 · Example 512'),
        ('vfat', 'nvme0n1p1'),
        ('/boot', 'nvme0n1p1'),
        ('n1p2', 'nvme0n1p2'),
      ]) {
        await tester.enterText(find.byType(TextField), pair.$1);
        await tester.pumpAndSettle();
        expect(find.text(pair.$2), findsOneWidget);
        expect(find.text('data'), findsNothing);
      }
      await _tap(tester, find.text('LUKS').first);
      expect(find.text('没有匹配的磁盘或卷'), findsOneWidget);
      await _tap(tester, find.byTooltip('清除筛选'));
      expect(find.text('data'), findsOneWidget);
      expect(find.text('nvme0n1p1'), findsNothing);
      await _tap(tester, find.text('可扩展'));
      expect(find.textContaining('仅列出可能有扩展空间'), findsOneWidget);
      expect(find.text('data'), findsOneWidget);
      await _tap(tester, find.text('已挂载').at(1));
      expect(find.text('nvme0n1p1'), findsOneWidget);
      expect(find.text('nvme0n1p2'), findsNothing);
      await _tap(tester, find.text('空闲').first);
      expect(find.text('nvme0n1p2'), findsOneWidget);
      await tester.enterText(find.byType(TextField), 'nvme');
      await p.show(
        tester,
        snapshot: const ServerStorageSnapshot(devices: [_device, _boot]),
      );
      expect(find.text('没有匹配的磁盘或卷'), findsOneWidget);
      await _tap(tester, find.text('全部'));
      expect(find.text('nvme0n1p1'), findsOneWidget);
      expect(find.text('nvme'), findsOneWidget);
      expect(p.refreshes, 0);
    },
  );

  testWidgets(
    'disk and partition sheets only copy a path after an explicit tap',
    (tester) async {
      final p = _Page();
      final clipboard = <String>[];
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'Clipboard.setData') {
          clipboard.add(call.arguments['text'] as String);
        }
        return null;
      });
      addTearDown(
        () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
      );
      await p.show(tester);
      await _tap(tester, find.byTooltip('存储详情 nvme0n1'));
      expect(find.text('Example 512'), findsOneWidget);
      expect(find.text('复制挂载点'), findsNothing);
      expect(clipboard, isEmpty);
      await _tap(tester, find.text('复制设备路径'));
      expect(clipboard, ['/dev/nvme0n1']);
      await tester.ensureVisible(find.text('nvme0n1p1'));
      await _tap(tester, find.text('nvme0n1p1'));
      expect(find.text('/boot/efi'), findsOneWidget);
      expect(find.text('父设备'), findsOneWidget);
      await _tap(tester, find.text('复制挂载点'));
      expect(clipboard, ['/dev/nvme0n1', '/boot/efi']);
      expect(p.refreshes, 0);
    },
  );

  testWidgets(
    'separate RAID and ZFS states, read-only maintenance and refresh preferences',
    (tester) async {
      final p = _Page();
      await p.show(tester);
      await _tap(tester, find.text('RAID'));
      expect(find.text('active · 需检查'), findsOneWidget);
      expect(find.text('sda · sdb'), findsOneWidget);
      await _tap(tester, find.text('ZFS'));
      expect(find.text('tank'), findsOneWidget);
      expect(find.text('ONLINE'), findsOneWidget);
      await _tap(tester, find.text('维护'));
      expect(find.text('fstrim.timer'), findsOneWidget);
      expect(find.text('lsblk · fstrim'), findsOneWidget);
      expect(find.text('/dev/data'), findsOneWidget);
      expect(find.textContaining('占用达到 90%'), findsOneWidget);
      expect(p.refreshes, 0);
      await _tap(tester, find.byTooltip('刷新存储'));
      expect(p.refreshes, 1);
      await _tap(tester, find.byTooltip('自动刷新'));
      await _tap(
        tester,
        find.ancestor(
          of: find.text('每 30 秒刷新'),
          matching: find.byType(CheckedPopupMenuItem<int>),
        ),
      );
      expect(p.interval, 30);
      await _tap(tester, find.byType(BackButton));
      expect(p.backs, 1);
    },
  );

  testWidgets(
    'unknown storage is distinct from missing arrays, stale snapshots remain usable',
    (tester) async {
      final p = _Page();
      await p.show(tester, snapshot: null, loading: true);
      expect(find.text('正在读取存储信息…'), findsOneWidget);
      await p.show(
        tester,
        snapshot: const ServerStorageSnapshot(limited: true),
      );
      expect(find.text('信息不全'), findsOneWidget);
      expect(find.textContaining('部分存储信息不可用'), findsOneWidget);
      expect(find.text('健康'), findsNothing);
      await _tap(tester, find.text('RAID'));
      expect(find.textContaining('无法读取 RAID'), findsOneWidget);
      await _tap(tester, find.text('ZFS'));
      expect(find.textContaining('无法读取 ZFS'), findsOneWidget);
      await p.show(
        tester,
        snapshot: const ServerStorageSnapshot(raid: [], zfs: []),
        error: '当前连接不可用',
      );
      expect(find.text('当前连接不可用'), findsOneWidget);
      expect(find.text('未检测到 ZFS 存储池'), findsOneWidget);
      await _tap(tester, find.text('RAID'));
      expect(find.text('未检测到软件 RAID 阵列'), findsOneWidget);
    },
  );

  testWidgets(
    'narrow screens, large text and many devices keep details usable',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(320, 780);
      addTearDown(tester.view.reset);
      final p = _Page();
      await p.show(
        tester,
        scale: 2,
        snapshot: ServerStorageSnapshot(
          devices: [
            _volume,
            for (var i = 0; i < 300; i++)
              StorageDevice(
                name: 'longdisk-$i',
                type: 'part',
                mount: '/mnt/${"test" * 32}',
                mounted: true,
              ),
          ],
        ),
      );
      expect(find.text('longdisk-299'), findsNothing);
      await _tap(tester, find.byTooltip('存储详情 data'));
      await tester.ensureVisible(find.text('复制挂载点'));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    },
  );
}
