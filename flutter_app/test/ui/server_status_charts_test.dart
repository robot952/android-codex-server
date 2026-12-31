import 'package:codex_remote/src/domain/server_status.dart';
import 'package:codex_remote/src/ui/server_status_charts.dart';
import 'package:codex_remote/src/ui/theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final now = DateTime.utc(2026, 12, 30, 10);
  final current = ServerStatus(
    sampledAt: now,
    cpuPercent: 20,
    load1: 2.5,
    memoryUsedBytes: 1 << 32,
    memoryTotalBytes: 1 << 34,
    diskReadBytesPerSecond: 1 << 20,
    diskWriteBytesPerSecond: 2 << 20,
    downloadBytesPerSecond: 2048,
    uploadBytesPerSecond: 0,
  );

  Future<void> show(
    WidgetTester tester,
    List<ServerStatus> history, {
    bool light = false,
    double scale = 1,
  }) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: light ? ThemeData.light() : buildCodexTheme(),
        home: Scaffold(
          body: MediaQuery(
            data: MediaQueryData(textScaler: TextScaler.linear(scale)),
            child: SingleChildScrollView(
              padding: const EdgeInsets.all(14),
              child: ServerStatusCharts(history: history),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  testWidgets(
    'shows placeholders until rates are known and preserves real zeroes',
    (tester) async {
      await show(tester, []);
      expect(find.text('平均 —'), findsOneWidget);
      expect(find.text('等待采样'), findsOneWidget);
      await show(tester, [
        ServerStatus(
          sampledAt: now,
          memoryUsedBytes: 1024,
          memoryTotalBytes: 2048,
        ),
      ]);
      expect(find.text('↓ — · ↑ —'), findsOneWidget);
      expect(find.text('读 — · 写 —'), findsOneWidget);
      expect(find.text('50.0%'), findsOneWidget);
      expect(find.textContaining('0 B/s'), findsNothing);
      await tester.tap(find.text('网络速率'));
      await tester.pumpAndSettle();
      expect(find.text('峰值 —'), findsOneWidget);
      await show(tester, [current]);
      expect(find.text('↓ 2.0 KB/s · ↑ 0 B/s'), findsOneWidget);
      expect(find.text('峰值 2.0 KB/s'), findsOneWidget);
    },
  );

  testWidgets(
    'filters by timestamp, ignores missing values and switches totals',
    (tester) async {
      await show(tester, [
        ServerStatus(
          sampledAt: now.subtract(const Duration(seconds: 301)),
          cpuPercent: 99,
        ),
        ServerStatus(
          sampledAt: now.subtract(const Duration(seconds: 300)),
          cpuPercent: 65,
        ),
        ServerStatus(
          sampledAt: now.subtract(const Duration(seconds: 60)),
          cpuPercent: 35,
        ),
        ServerStatus(sampledAt: now.subtract(const Duration(seconds: 10))),
        current,
      ]);
      expect(find.text('平均 40.0%'), findsOneWidget);
      expect(find.text('峰值 65.0%'), findsOneWidget);
      await tester.tap(find.text('1 分钟'));
      await tester.pumpAndSettle();
      expect(find.text('平均 27.5%'), findsOneWidget);
      expect(find.text('峰值 35.0%'), findsOneWidget);
      await tester.tap(find.text('内存'));
      await tester.pumpAndSettle();
      expect(find.text('内存使用率'), findsOneWidget);
      expect(find.text('平均 25.0%'), findsOneWidget);
      await tester.tap(find.text('磁盘读写'));
      await tester.pumpAndSettle();
      expect(find.text('磁盘总读写速度'), findsOneWidget);
      expect(find.text('峰值 3.0 MB/s'), findsOneWidget);
    },
  );

  testWidgets('live chips show the latest data without selecting each chart', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(390, 960);
    addTearDown(tester.view.reset);
    ServerStatus point(int sec) => ServerStatus(
      sampledAt: now.add(Duration(seconds: sec)),
      cpuPercent: sec == 0 ? null : .3,
      memoryUsedBytes: sec == 0 ? 100 : 133,
      memoryTotalBytes: 1000,
      memoryAvailableBytes: 867,
      memoryFreeBytes: 551,
      swapUsedBytes: 0,
      swapTotalBytes: 8 << 30,
      swapCachedBytes: 0,
      fileSystems: const [
        (mount: '/test', type: 'ext4', totalBytes: 1000, usedBytes: 101),
      ],
      diskReadBytesPerSecond: 1024,
      diskWriteBytesPerSecond: 1024,
      downloadBytesPerSecond: 100,
      uploadBytesPerSecond: 10,
      load1: 1.25,
      temperatures: const [(name: 'CPU', celsius: 40.2)],
      gpus: const [(name: 'card0', busyPercent: 2, memoryPercent: 13)],
    );
    await show(tester, [point(0)]);
    expect(find.text('CPU —'), findsOneWidget);
    expect(find.text('内存 10.0%'), findsOneWidget);
    await show(tester, [point(0), point(2)]);
    for (final label in [
      'CPU 0.3%',
      '内存 13.3%',
      'Swap 0.0%',
      '磁盘 10.1%',
      '磁盘读写 2.0 KB/s',
      '网络 110 B/s',
      '负载 1.25',
      '温度 40.2 °C',
      'GPU 2.0%',
    ]) {
      expect(
        find.descendant(
          of: find.byType(ChoiceChip),
          matching: find.text(label),
        ),
        findsOneWidget,
      );
    }
    expect(find.text('CPU 使用率'), findsOneWidget);
    await tester.tap(find.text('内存 13.3%'));
    await tester.pumpAndSettle();
    expect(find.text('空闲 55.1%'), findsOneWidget);
    expect(find.text('可用 86.7%'), findsOneWidget);
    final swap = find.text('Swap 0.0%');
    await tester.ensureVisible(swap);
    await tester.tap(swap);
    await tester.pumpAndSettle();
    expect(find.text('交换空间使用率'), findsOneWidget);
    expect(find.text('0.4%'), findsOneWidget);
    expect(find.text('缓存 0.0%'), findsOneWidget);
    await tester.tap(find.text('网络速率'));
    await tester.pumpAndSettle();
    expect(find.text('网络 110 B/s').hitTestable(), findsOneWidget);
    expect(find.text('网络总速率'), findsOneWidget);
  });

  testWidgets('reads actual samples along a horizontal drag', (tester) async {
    await show(tester, [
      ServerStatus(
        sampledAt: now.subtract(const Duration(seconds: 15)),
        cpuPercent: 12,
      ),
      ServerStatus(
        sampledAt: now.subtract(const Duration(seconds: 7)),
        cpuPercent: 18,
      ),
      current,
    ]);
    final bounds = tester.getRect(
      find.byKey(const ValueKey('server-status-plot')),
    );
    final drag = await tester.startGesture(
      bounds.centerLeft + const Offset(2, 0),
    );
    await drag.moveTo(bounds.center);
    await tester.pump();
    expect(find.text('7 秒前 · 18.0%'), findsOneWidget);
    await drag.moveTo(bounds.centerRight);
    await tester.pump();
    expect(find.text('当前 · 20.0%'), findsOneWidget);
    await drag.up();
    await tester.pump();
    expect(find.text('当前 · 20.0%'), findsNothing);
    await tester.tapAt(bounds.center);
    await tester.pump();
    expect(find.text('7 秒前 · 18.0%'), findsOneWidget);
    await tester.tapAt(bounds.center);
    await tester.pump();
    expect(find.text('7 秒前 · 18.0%'), findsNothing);
  });

  testWidgets(
    'extra metrics, breakdowns, matrix and selected interface use available samples',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(420, 1000);
      addTearDown(tester.view.reset);
      await show(tester, [
        ServerStatus(
          sampledAt: now,
          cpuPercent: 10,
          cpuUserPercent: 7,
          cpuSystemPercent: 3,
          cpuIdlePercent: 90,
          memoryTotalBytes: 2048,
          memoryUsedBytes: 1024,
          memoryAvailableBytes: 1024,
          memoryFreeBytes: 512,
          swapUsedBytes: 256,
          swapTotalBytes: 1024,
          swapFreeBytes: 768,
          swapCachedBytes: 100,
          defaultInterface: 'eth0',
          interfaces: const [
            (
              name: 'eth0',
              downloadBytesPerSecond: 25,
              uploadBytesPerSecond: 10,
              receivedBytes: 55,
              sentBytes: 66,
            ),
            (
              name: 'eth1',
              downloadBytesPerSecond: 500,
              uploadBytesPerSecond: 100,
              receivedBytes: 500,
              sentBytes: 100,
            ),
          ],
          temperatures: const [(name: 'probe', celsius: 42)],
        ),
      ]);
      expect(find.text('用户 7.0%'), findsOneWidget);
      await tester.tap(find.text('内存'));
      await tester.pumpAndSettle();
      expect(find.text('可回收 512 B'), findsOneWidget);
      await tester.ensureVisible(find.text('Swap 25.0%'));
      await tester.tap(find.text('Swap 25.0%'));
      await tester.pumpAndSettle();
      expect(find.bySemanticsLabel('当前 25.0%'), findsOneWidget);
      expect(find.text('缓存 100 B'), findsOneWidget);
      await tester.tap(find.byTooltip('对比四项指标'));
      await tester.pumpAndSettle();
      expect(find.text('指标对比'), findsOneWidget);
      await tester.tap(find.text('网络速率').last);
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('选择设备'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('eth1'));
      await tester.pumpAndSettle();
      expect(find.text('网络 600 B/s'), findsOneWidget);
      await tester.ensureVisible(find.text('温度 42.0 °C'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('温度 42.0 °C'));
      await tester.pumpAndSettle();
      expect(find.bySemanticsLabel('当前 42.0 °C'), findsOneWidget);
      expect(find.text('网络 600 B/s'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('handles large text in narrow screens and both themes', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(320, 880);
    addTearDown(tester.view.reset);
    for (final light in [true, false]) {
      await show(tester, [current], scale: 2, light: light);
      await tester.tap(find.text('磁盘读写'));
      await tester.pumpAndSettle();
      expect(find.text('磁盘总读写速度'), findsOneWidget);
      expect(tester.takeException(), isNull);
    }
  });
}
