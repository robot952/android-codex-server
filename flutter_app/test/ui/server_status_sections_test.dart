import 'package:codex_remote/src/domain/server_status.dart';
import 'package:codex_remote/src/ui/server_status_sections.dart';
import 'package:codex_remote/src/ui/theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final at = DateTime.utc(2026, 12, 31);
  const gib = 1024 * 1024 * 1024;
  final storage = ServerStatus(
    sampledAt: at,
    fileSystems: const [
      (mount: '/work', type: 'ext4', totalBytes: 64 * gib, usedBytes: 32 * gib),
    ],
    mounts: const {
      '/work': (
        device: '/dev/nvme0n1p1',
        availableBytes: 30 * gib,
        readBytesPerSecond: 2048,
        writeBytesPerSecond: 0,
      ),
    },
    disks: const [
      (
        name: 'nvme0n1',
        bus: 'nvme',
        model: 'Test Drive',
        sizeBytes: 128 * gib,
        readBytes: 2 * gib,
        writeBytes: gib,
        readBytesPerSecond: 4096,
        writeBytesPerSecond: null,
      ),
    ],
  );

  ServerStatus network({int bytes = 1024}) => ServerStatus(
    sampledAt: at,
    interfaces: [
      (
        name: 'eth0',
        downloadBytesPerSecond: 2048,
        uploadBytesPerSecond: 0,
        receivedBytes: bytes,
        sentBytes: 256,
      ),
    ],
    interfaceAddresses: const {'eth0': '192.0.2.1/24,2001:db8::1/64'},
    defaultInterface: 'eth0',
    tcpEstablished: 4,
    tcpListening: 3,
    tcpTimeWait: 0,
    tcpStates: const {'ESTAB': 4, 'SYN_SENT': 2, 'CLOSE_WAIT': 1},
    tcpFailures: 24,
    socketCount: 41,
  );

  Future<void> show(
    WidgetTester tester,
    ServerStatus status, {
    VoidCallback? onProcesses,
    double scale = 1,
  }) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: buildCodexTheme(),
        home: Scaffold(
          body: MediaQuery.withClampedTextScaling(
            minScaleFactor: scale,
            maxScaleFactor: scale,
            child: Builder(
              builder: (context) => SingleChildScrollView(
                padding: const EdgeInsets.all(14),
                child: Column(
                  children: serverStatusSections(
                    context,
                    status,
                    onProcesses: onProcesses ?? () {},
                  ).toList(),
                ),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  testWidgets(
    'heading and preview open processes even with a missing ps summary',
    (tester) async {
      var opened = 0;
      await show(
        tester,
        ServerStatus(sampledAt: at),
        onProcesses: () => opened++,
      );
      await tester.tap(find.text('查看全部进程'));
      expect(opened, 1);
      expect(find.text('0 个进程'), findsNothing);
      await show(
        tester,
        ServerStatus(
          sampledAt: at,
          processCount: 270,
          runningProcessCount: 1,
          load1: 0,
          processes: [
            for (var i = 1; i <= 6; i++)
              (pid: i, name: 'task-$i', cpuPercent: 0.2, memoryPercent: 0.1),
          ],
        ),
        onProcesses: () => opened++,
      );
      expect(find.text('270 个进程 · 1 运行中 · 负载 0.00'), findsOneWidget);
      expect(find.text('task-6'), findsNothing);
      await tester.tap(find.text('进程'));
      await tester.tap(find.text('task-5'));
      expect(opened, 3);
    },
  );

  testWidgets('mount free bytes and rates stay distinct from device totals', (
    tester,
  ) async {
    await show(tester, storage);
    expect(find.text('1 个挂载点 · 1 个设备'), findsOneWidget);
    expect(find.textContaining('ext4 · /dev/nvme0n1p1'), findsOneWidget);
    expect(
      find.textContaining('读 2.0 KB/s · 写 0 B/s · 可用 30.0 GB'),
      findsOneWidget,
    );
    expect(find.text('50.0%'), findsOneWidget);
    expect(find.text('NVME'), findsOneWidget);
    expect(find.text('Test Drive'), findsNothing);
    await tester.tap(find.text('nvme0n1'));
    await tester.pumpAndSettle();
    expect(find.text('Test Drive'), findsOneWidget);
    expect(find.text('4.0 KB/s'), findsOneWidget);
    expect(find.text('—'), findsOneWidget);
    expect(find.text('2.0 GB'), findsOneWidget);
    await tester.tap(find.text('文件系统'));
    await tester.pumpAndSettle();
    expect(find.text('Test Drive'), findsNothing);
  });

  testWidgets(
    'interface details persist across samples and TCP states are not repeated',
    (tester) async {
      await show(tester, network());
      expect(find.text('↓ 2.0 KB/s'), findsOneWidget);
      expect(find.text('↓ 1.0 KB'), findsOneWidget);
      expect(find.text('↑ 256 B'), findsOneWidget);
      expect(find.text('ESTAB 4'), findsOneWidget);
      expect(find.text('LISTEN 3'), findsOneWidget);
      expect(find.text('SYN_SENT 2'), findsOneWidget);
      expect(find.text('套接字 41'), findsOneWidget);
      expect(find.text('累计失败 24'), findsOneWidget);
      expect(find.text('TIME_WAIT 0'), findsNothing);
      await tester.tap(find.text('eth0'));
      await tester.pumpAndSettle();
      expect(find.text('192.0.2.1/24\n2001:db8::1/64'), findsOneWidget);
      expect(find.text('默认路由'), findsOneWidget);
      await show(tester, network(bytes: 3072));
      expect(find.text('3072 B'), findsOneWidget);
      expect(find.text('1024 B'), findsNothing);
    },
  );

  testWidgets('narrow phone with large text shows GPU, sensors and hardware', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(320, 700);
    addTearDown(tester.view.reset);
    await show(
      tester,
      ServerStatus(
        sampledAt: at,
        processCount: 1234,
        runningProcessCount: 128,
        load1: 0.12,
        uptime: const Duration(days: 10, hours: 12),
        cpuMHz: 2600,
        physicalCoreCount: 1,
        cores: const [(id: 0, cpuPercent: 50.3), (id: 1, cpuPercent: null)],
        temperatures: const [
          (name: 'CPU', celsius: 49.3),
          (name: 'nvme composite-0', celsius: 31.1),
        ],
        gpus: const [(name: 'card0', busyPercent: 4.1, memoryPercent: 25)],
        gpuDetails: const {
          'card0': (
            driver: 'amdgpu',
            memoryUsedBytes: gib,
            memoryTotalBytes: 4 * gib,
          ),
        },
        fileSystems: storage.fileSystems,
        mounts: storage.mounts,
        disks: storage.disks,
        interfaces: network().interfaces,
        interfaceAddresses: network().interfaceAddresses,
        tcpStates: network().tcpStates,
      ),
      scale: 2,
    );
    expect(find.textContaining('最高 49.3 °C'), findsOneWidget);
    expect(find.text('card0 · amdgpu · 使用率'), findsOneWidget);
    expect(find.text('显存 25.0% · 1.0 GB / 4.0 GB'), findsOneWidget);
    expect(find.text('1 核 · 2 线程'), findsOneWidget);
    expect(find.textContaining('2.60 GHz'), findsOneWidget);
    expect(find.text('磁盘容量'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
