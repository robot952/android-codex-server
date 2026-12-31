import 'dart:async';

import 'package:codex_remote/src/domain/server_status.dart';
import 'package:codex_remote/src/ui/server_status_share.dart';
import 'package:codex_remote/src/ui/theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:share_plus/share_plus.dart';

void main() {
  final sample = ServerStatus(
    sampledAt: DateTime(2026, 12, 31, 7, 6, 5),
    hostname: 'private-host',
    defaultInterface: 'private-net',
    interfaceAddresses: const {'private-net': '192.0.2.20'},
    processes: const [
      (name: 'private-command', pid: 42, cpuPercent: 1, memoryPercent: 5),
    ],
    cpuPercent: 36.5,
    memoryUsedBytes: 1 << 30,
    memoryTotalBytes: 8 << 30,
    diskReadBytesPerSecond: 1024,
    diskWriteBytesPerSecond: 2048,
    downloadBytesPerSecond: 0,
    uptime: const Duration(hours: 27),
    load1: 1.05,
  );

  Future<void> preview(
    WidgetTester tester,
    List<ServerStatus> history, {
    required Future<ShareResult> Function(ShareParams) share,
  }) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: buildCodexTheme(),
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () =>
                  showServerStatusShare(context, history, share: share),
              child: const Text('预览'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('预览'));
    await tester.pumpAndSettle();
  }

  testWidgets('copy exports only the previewed numeric sample', (tester) async {
    String? copied;
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') {
        copied = (call.arguments as Map)['text'] as String;
      }
      return null;
    });
    addTearDown(
      () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
    );
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(320, 668);
    addTearDown(tester.view.reset);
    tester.platformDispatcher.textScaleFactorTestValue = 1.8;
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    final history = [sample];
    var shares = 0;
    await preview(
      tester,
      history,
      share: (_) async {
        shares++;
        return ShareResult.unavailable;
      },
    );
    history.clear();
    expect(copied, isNull);
    expect(find.text('36.5%'), findsOneWidget);
    expect(find.text('1.0 GB / 8.0 GB'), findsOneWidget);
    expect(find.textContaining('private-'), findsNothing);
    final action = find.text('复制文本');
    await tester.ensureVisible(action);
    await tester.pumpAndSettle();
    await tester.tap(action);
    await tester.pumpAndSettle();
    expect(copied, contains('2026-12-31 07:06:05'));
    expect(copied, contains('↓ 0 B/s · ↑ —'));
    expect(copied, contains('36.5%'));
    expect(copied, isNot(contains('private-')));
    expect(copied, isNot(contains('192.0.2.20')));
    expect(shares, 0);
    expect(tester.takeException(), isNull);
  });

  testWidgets('PNG only goes to the share handler after an explicit tap', (
    tester,
  ) async {
    final sent = Completer<ShareParams>();
    await preview(
      tester,
      [sample],
      share: (params) async {
        sent.complete(params);
        return const ShareResult('', ShareResultStatus.dismissed);
      },
    );
    expect(sent.isCompleted, isFalse);
    await tester.tap(find.text('分享图片'));
    // The rasterizer encodes PNG bytes outside the test binding's fake clock.
    for (var i = 0; !sent.isCompleted && i < 100; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 25)),
      );
      await tester.pump();
    }
    expect(sent.isCompleted, isTrue);
    final params = await sent.future;
    expect(params.text, isNull);
    expect(params.fileNameOverrides, ['server-status.png']);
    final png = params.files!.single;
    expect(png.mimeType, 'image/png');
    expect((await png.readAsBytes()).take(8), [
      137,
      80,
      78,
      71,
      13,
      10,
      26,
      10,
    ]);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  testWidgets('empty history does not enable sharing', (tester) async {
    await preview(tester, [], share: (_) => throw StateError('not requested'));
    expect(find.text('暂无可分享的状态数据'), findsOneWidget);
    expect(find.text('分享图片'), findsNothing);
  });
}
