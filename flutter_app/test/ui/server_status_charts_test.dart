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
      await tester.tap(find.text('Swap'));
      await tester.pumpAndSettle();
      expect(find.text('当前 25.0%'), findsOneWidget);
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
      expect(find.text('当前 600 B/s'), findsOneWidget);
      await tester.ensureVisible(find.text('温度'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('温度'));
      await tester.pumpAndSettle();
      expect(find.text('当前 42.0 °C'), findsOneWidget);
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
