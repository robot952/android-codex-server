import 'package:codex_remote/src/domain/server_process.dart';
import 'package:codex_remote/src/ui/server_process_view.dart';
import 'package:codex_remote/src/ui/theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

const _dart = ServerProcessInfo(
  pid: 73,
  startTicks: 500,
  ppid: 7,
  user: 'alice',
  name: 'dart',
  command: '/bin/dart main.dart',
  cpuPercent: 25,
  memoryPercent: 5,
  rssBytes: 1048576,
  virtualBytes: 8388608,
  threads: 4,
  nice: 0,
  state: 'R+',
  cpuTime: '00:01:00',
  elapsed: '01:00:00',
  tty: 'pts/1',
  readBytes: 2048,
  writeBytes: 1024,
  readBytesPerSecond: 2048,
);
const _worker = ServerProcessInfo(
  pid: 42,
  startTicks: 1200,
  name: 'helper',
  user: 'root',
  command: '/opt/lane/worker',
  cpuPercent: 4,
  rssBytes: 2097152,
);
const _kernel = ServerProcessInfo(
  pid: 2,
  startTicks: 1,
  name: 'kthreadd',
  user: 'root',
  command: '[kthreadd]',
  kernel: true,
);
const _rows = [_kernel, _worker, _dart];
final _confirm = find.byKey(const ValueKey('process-confirm-signal'));

class _Page {
  final signals = <(ServerProcessInfo, ProcessSignal)>[];
  int refreshes = 0;
  int interval = 0;

  Future<void> show(
    WidgetTester tester, {
    List<ServerProcessInfo> rows = _rows,
    String? error,
    bool loading = false,
    bool truncated = false,
    double textScale = 1,
  }) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: buildCodexTheme(),
        home: MediaQuery.withClampedTextScaling(
          minScaleFactor: textScale,
          child: ServerProcessView(
            hostName: 'test-host',
            snapshot: ServerProcessSnapshot(
              uptime: 120,
              processes: rows,
              load1: .2,
              load5: .4,
              load15: .5,
              truncated: truncated,
            ),
            error: error,
            loading: loading,
            intervalSeconds: interval,
            onIntervalChanged: (n) => interval = n,
            onRefresh: () async {
              refreshes++;
            },
            onSignal: (p, signal) async {
              signals.add((p, signal));
            },
            onBack: () {},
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
  testWidgets('summary, local filters, eight sort keys and refresh choices', (
    tester,
  ) async {
    final page = _Page();
    await page.show(tester);
    expect(find.text('1 运行中 · 1 内核'), findsOneWidget);
    expect(find.text('0.20'), findsOneWidget);
    expect(find.text('0.40 · 0.50'), findsOneWidget);
    expect(find.text('25.0%'), findsOneWidget);
    final first = find.text('dart (73)'), second = find.text('helper (42)');
    bool dartFirst() =>
        tester.getTopLeft(first).dy < tester.getTopLeft(second).dy;
    expect(dartFirst(), isTrue);
    expect(find.text('kthreadd (2)'), findsNothing);
    await _tap(tester, find.byTooltip('改为升序'));
    expect(dartFirst(), isFalse);
    await _tap(tester, find.byTooltip('排序字段'));
    for (final key in ['CPU', '内存', 'RSS', '读取', '写入', 'PID', '用户', '名称']) {
      expect(find.text(key), findsWidgets);
    }
    // CheckedPopupMenuItem handles taps on the surface above its label.
    await tester.tapAt(tester.getCenter(find.text('RSS')));
    await tester.pumpAndSettle();
    expect(dartFirst(), isFalse);
    await _tap(tester, find.byTooltip('改为升序'));
    expect(dartFirst(), isTrue);
    await _tap(tester, find.text('全部（含内核）'));
    expect(find.text('kthreadd (2)'), findsOneWidget);
    for (final query in ['helPer', '/lane', '42']) {
      await tester.enterText(find.byType(TextField), query);
      await tester.pump();
      expect(second, findsOneWidget);
      expect(first, findsNothing);
    }
    await tester.enterText(find.byType(TextField), 'AliCe');
    await tester.pump();
    expect(first, findsOneWidget);
    expect(second, findsNothing);
    await tester.enterText(find.byType(TextField), 'none');
    await tester.pump();
    expect(find.text('没有匹配的进程'), findsOneWidget);
    await _tap(tester, find.byTooltip('清除筛选'));
    expect(first, findsOneWidget);
    expect(second, findsOneWidget);
    expect(page.refreshes, 0);
    await _tap(tester, find.byTooltip('刷新进程'));
    expect(page.refreshes, 1);
    await _tap(tester, find.byTooltip('自动刷新'));
    await tester.tapAt(tester.getCenter(find.text('每 10 秒刷新')));
    await tester.pumpAndSettle();
    expect(page.interval, 10);
  });

  testWidgets(
    'cancelling or confirming process menus sends zero or one signal',
    (tester) async {
      final page = _Page();
      await page.show(tester);
      for (final signal in [ProcessSignal.term, ProcessSignal.kill]) {
        await _tap(tester, find.byTooltip('进程操作 73'));
        await _tap(
          tester,
          find.text(
            signal == ProcessSignal.term ? '停止 (SIGTERM)' : '强制终止 (SIGKILL)',
          ),
        );
        expect(
          find.textContaining('test-host\n进程　dart (PID 73)'),
          findsOneWidget,
        );
        if (signal == ProcessSignal.kill) {
          expect(find.textContaining('未保存的数据'), findsOneWidget);
        }
        expect(page.signals, isEmpty);
        await _tap(tester, find.text('取消'));
        expect(page.signals, isEmpty);
        await _tap(tester, find.byTooltip('进程操作 73'));
        await _tap(
          tester,
          find.text(
            signal == ProcessSignal.term ? '停止 (SIGTERM)' : '强制终止 (SIGKILL)',
          ),
        );
        await _tap(tester, _confirm);
        expect(page.signals, [(_dart, signal)]);
        page.signals.clear();
      }
    },
  );

  testWidgets('details show memory, I/O and copy only the displayed command', (
    tester,
  ) async {
    final page = _Page();
    await page.show(tester);
    String? copied;
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') {
        copied = call.arguments['text'] as String;
      }
      return null;
    });
    addTearDown(
      () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
    );
    await _tap(tester, find.text('dart (73)'));
    expect(find.text('73 / 7'), findsOneWidget);
    expect(find.text('运行中 (R+)'), findsOneWidget);
    expect(find.text('1.0 MB / 8.0 MB'), findsOneWidget);
    expect(find.text('2.0 KB / 1.0 KB'), findsOneWidget);
    await tester.ensureVisible(find.text('复制命令'));
    await tester.pumpAndSettle();
    await _tap(tester, find.text('复制命令'));
    expect(copied, _dart.command);
    final pause = find.text('暂停 (SIGSTOP)');
    await tester.ensureVisible(pause);
    await tester.pumpAndSettle();
    await _tap(tester, pause);
    expect(page.signals, isEmpty);
    await _tap(tester, _confirm);
    expect(page.signals, [(_dart, ProcessSignal.stop)]);
  });

  testWidgets('protects kernel rows, stale data and recycled PIDs', (
    tester,
  ) async {
    final page = _Page();
    await page.show(tester, rows: [_kernel]);
    await _tap(tester, find.text('全部（含内核）'));
    await _tap(tester, find.text('kthreadd (2)'));
    expect(find.text('此进程当前不可操作。'), findsOneWidget);
    expect(find.text('停止 (SIGTERM)'), findsNothing);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    await page.show(tester, rows: [_dart], error: '读取失败');
    await _tap(tester, find.byTooltip('进程操作 73'));
    await _tap(tester, find.text('停止 (SIGTERM)'));
    expect(_confirm, findsNothing);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    await page.show(tester, rows: [_dart]);
    await _tap(tester, find.byTooltip('进程操作 73'));
    await _tap(tester, find.text('停止 (SIGTERM)'));
    await page.show(
      tester,
      rows: [
        const ServerProcessInfo(
          pid: 73,
          startTicks: 501,
          name: 'dart',
          user: 'alice',
          command: '/bin/dart main.dart',
        ),
      ],
    );
    await _tap(tester, _confirm);
    expect(page.signals, isEmpty);
    expect(find.textContaining('进程状态已变化'), findsOneWidget);
  });

  testWidgets(
    'narrow large text and truncated list stay scrollable with lazy rows',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(320, 820);
      addTearDown(tester.view.reset);
      final page = _Page();
      await page.show(
        tester,
        rows: [
          for (var i = 0; i < 1000; i++)
            ServerProcessInfo(
              pid: 100 + i,
              name: 'server-with-long-name-$i',
              user: 'long-username',
              command: 'start $i',
              cpuPercent: 1000 - i.toDouble(),
              rssBytes: 54321000,
              memoryPercent: 100.0,
            ),
        ],
        textScale: 1.8,
        truncated: true,
      );
      expect(find.textContaining('进程列表过长'), findsOneWidget);
      expect(
        find.textContaining('server-with-long-name-').evaluate().length,
        lessThan(12),
      );
      expect(tester.takeException(), isNull);
      await _tap(tester, find.byTooltip('进程操作 100'));
      await _tap(tester, find.text('详情'));
      expect(tester.takeException(), isNull);
    },
  );
}
