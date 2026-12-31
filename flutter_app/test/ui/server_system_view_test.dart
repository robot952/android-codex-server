import 'package:codex_remote/src/domain/server_system.dart';
import 'package:codex_remote/src/ui/server_system_view.dart';
import 'package:codex_remote/src/ui/theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

const _jobs = ServerSystemSnapshot(
  kind: ServerSystemKind.jobs,
  jobs: [
    (name: 'backup', schedule: '0 16 * * Mon', line: 7, enabled: true),
    (name: 'sync', schedule: '@weekly', line: 13, enabled: false),
  ],
);
const _services = ServerSystemSnapshot(
  kind: ServerSystemKind.services,
  services: [
    (
      name: 'backup.service',
      load: 'loaded',
      active: 'failed',
      sub: 'failed',
      exitCode: 6,
    ),
    (
      name: 'jobs.service',
      load: 'loaded',
      active: 'active',
      sub: 'running',
      exitCode: null,
    ),
    (
      name: 'work.service',
      load: 'masked',
      active: 'inactive',
      sub: 'dead',
      exitCode: 0,
    ),
    (
      name: 'sync.service',
      load: 'loaded',
      active: 'active',
      sub: 'exited',
      exitCode: 0,
    ),
  ],
);
const _accounts = ServerSystemSnapshot(
  kind: ServerSystemKind.accounts,
  users: [
    (
      name: 'alex',
      uid: 1000,
      gid: 50,
      home: '/home/alex',
      shell: '/bin/sh',
      admin: true,
      system: false,
    ),
    (
      name: 'sam',
      uid: 1002,
      gid: 50,
      home: '/home/sam',
      shell: '/bin/sh',
      admin: false,
      system: false,
    ),
    (
      name: 'sys',
      uid: 1,
      gid: 1,
      home: '',
      shell: '',
      admin: false,
      system: true,
    ),
  ],
  groups: [
    (name: 'sudo', gid: 12, members: ['alex']),
    (name: 'staff', gid: 50, members: ['sam', 'sys']),
  ],
);

class _Page {
  int interval = 0;
  int reads = 0;
  int backs = 0;

  Future<void> show(
    WidgetTester tester,
    ServerSystemSnapshot? snapshot, {
    String? error,
    String? initial,
    bool loading = false,
    double scale = 1,
  }) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: buildCodexTheme(),
        home: MediaQuery.withClampedTextScaling(
          minScaleFactor: scale,
          child: ServerSystemView(
            kind: snapshot?.kind ?? ServerSystemKind.services,
            hostName: 'a-long-fixture-host-name',
            snapshot: snapshot,
            error: error,
            initialFilter: initial,
            loading: loading,
            intervalSeconds: interval,
            onIntervalChanged: (value) => interval = value,
            onRefresh: () async {
              reads++;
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
  await tester.ensureVisible(finder);
  await tester.tap(finder);
  await tester.pumpAndSettle();
}

Future<void> _closeSheet(WidgetTester tester) async {
  await tester.binding.handlePopRoute();
  await tester.pumpAndSettle();
}

void main() {
  final search = find.byKey(const ValueKey('server-system-search'));

  testWidgets('failed unit deep link pre-fills search only on entry', (
    tester,
  ) async {
    final p = _Page();
    const initial = 'backup.service';
    await p.show(tester, null, initial: initial, loading: true);
    expect(find.text('正在读取服务…'), findsOneWidget);
    expect(find.text('0'), findsNothing);
    await p.show(tester, _services, initial: initial);
    await tester.pumpAndSettle();
    expect(tester.widget<TextField>(search).controller!.text, initial);
    expect(find.text('jobs.service'), findsNothing);
    expect(find.text('failed · 退出码 6'), findsOneWidget);
    await _tap(tester, find.byTooltip('清除筛选'));
    await _tap(tester, find.text('失败').first);
    await _tap(tester, find.text(initial));
    expect(find.text('加载状态'), findsOneWidget);
    expect(find.text('6'), findsOneWidget);
    await _closeSheet(tester);
    await _tap(tester, find.text('运行中').first);
    expect(find.text(initial), findsNothing);
    await _tap(tester, find.text('jobs.service'));
    expect(find.text('退出码'), findsOneWidget);
    expect(find.text('—'), findsOneWidget);
    await _closeSheet(tester);
    await _tap(tester, find.text('未活动').first);
    expect(find.text('work.service'), findsOneWidget);
    expect(find.textContaining('退出码 0'), findsOneWidget);
    await _tap(tester, find.text('其他').first);
    expect(find.text('sync.service'), findsOneWidget);
    await tester.enterText(search, 'OTHER');
    await tester.pumpAndSettle();
    expect(find.text('没有匹配的记录'), findsOneWidget);
    await tester.enterText(search, 'SyNC');
    await p.show(
      tester,
      ServerSystemSnapshot(kind: _services.kind, services: _services.services),
      initial: initial,
    );
    expect(find.text('sync.service'), findsOneWidget);
    expect(tester.widget<TextField>(search).controller!.text, 'SyNC');
    expect(p.reads, 0);
  });

  testWidgets(
    'crontab hides arguments and filters jobs by schedule, row and enabled state',
    (tester) async {
      final p = _Page();
      await p.show(tester, _jobs);
      expect(find.textContaining('当前 SSH 用户的 crontab，已隐藏命令参数'), findsOneWidget);
      await tester.enterText(search, 'mon');
      await tester.pumpAndSettle();
      expect(find.text('backup'), findsOneWidget);
      expect(find.text('sync'), findsNothing);
      await _tap(tester, find.text('已停用').first);
      expect(find.text('没有匹配的记录'), findsOneWidget);
      await tester.enterText(search, '13');
      await tester.pumpAndSettle();
      await _tap(tester, find.text('sync'));
      expect(find.text('执行计划'), findsOneWidget);
      expect(find.text('@weekly'), findsOneWidget);
      expect(
        find.descendant(
          of: find.byType(BottomSheet),
          matching: find.text('13'),
        ),
        findsOneWidget,
      );
      expect(find.byType(FilledButton), findsNothing);
      expect(p.reads, 0);
    },
  );

  testWidgets(
    'user and group details include explicit and primary membership once',
    (tester) async {
      final p = _Page();
      await p.show(tester, _accounts);
      expect(find.textContaining('UID 0 或 sudo、wheel'), findsOneWidget);
      await _tap(tester, find.text('管理员').first);
      expect(find.text('sam'), findsNothing);
      await _tap(tester, find.text('alex'));
      expect(find.text('staff (GID 50)'), findsOneWidget);
      expect(find.text('staff、sudo'), findsOneWidget);
      expect(find.text('/bin/sh'), findsOneWidget);
      await _closeSheet(tester);
      await _tap(tester, find.text('全部'));
      await tester.enterText(search, 'staff');
      await tester.pumpAndSettle();
      expect(find.text('sam'), findsOneWidget);
      expect(find.text('sys'), findsOneWidget);
      await tester.enterText(search, 'sudo');
      await tester.pumpAndSettle();
      expect(find.text('alex'), findsOneWidget);
      expect(find.text('sam'), findsNothing);
      expect(find.text('sys'), findsNothing);
      await _tap(tester, find.text('组'));
      expect(tester.widget<TextField>(search).controller!.text, isEmpty);
      await tester.enterText(search, 'alex');
      await tester.pumpAndSettle();
      expect(find.text('sudo'), findsOneWidget);
      expect(find.text('GID 50 · 3 名成员'), findsOneWidget);
      await _tap(tester, find.text('staff'));
      expect(find.text('alex、sam、sys'), findsOneWidget);
      await _closeSheet(tester);
      await _tap(tester, find.text('用户'));
      await _tap(tester, find.text('系统').first);
      await _tap(tester, find.text('sys'));
      expect(find.text('GID 1'), findsOneWidget);
      expect(find.text('—'), findsWidgets);
      expect(p.reads, 0);
    },
  );

  testWidgets(
    'refresh controls, partial, stale, loading and known empty samples differ',
    (tester) async {
      final p = _Page();
      await p.show(tester, null, error: '不可用');
      expect(find.text('不可用'), findsOneWidget);
      expect(find.text('0'), findsNothing);
      await _tap(tester, find.byTooltip('刷新服务'));
      expect(p.reads, 1);
      await p.show(tester, _services, loading: true);
      expect(find.text('jobs.service'), findsOneWidget);
      await tester.tap(find.byTooltip('刷新服务'));
      expect(p.reads, 1);
      await p.show(tester, _services, error: '连接已断开。');
      await tester.pumpAndSettle();
      expect(find.textContaining('正在显示上次采样'), findsOneWidget);
      expect(find.text('jobs.service'), findsOneWidget);
      await p.show(
        tester,
        const ServerSystemSnapshot(
          kind: ServerSystemKind.services,
          truncated: true,
        ),
      );
      expect(find.textContaining('部分记录'), findsOneWidget);
      expect(find.text('0'), findsNothing);
      await p.show(
        tester,
        const ServerSystemSnapshot(kind: ServerSystemKind.services),
      );
      expect(find.text('暂无服务记录'), findsOneWidget);
      for (final seconds in [10, 30, 60, 0]) {
        await _tap(tester, find.byTooltip('自动刷新'));
        await _tap(
          tester,
          find.ancestor(
            of: find.text(seconds == 0 ? '手动刷新' : '每 $seconds 秒刷新'),
            matching: find.byType(CheckedPopupMenuItem<int>),
          ),
        );
        expect(p.interval, seconds);
      }
      await _tap(tester, find.byType(BackButton));
      expect(p.backs, 1);
    },
  );

  testWidgets(
    'long rows and scrollable details fit a 320dp phone at double text scale',
    (tester) async {
      final p = _Page();
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(320, 760);
      addTearDown(tester.view.reset);
      final name = '${'worker-' * 25}.service';
      await p.show(
        tester,
        ServerSystemSnapshot(
          kind: ServerSystemKind.services,
          services: [
            (
              name: name,
              load: 'loaded',
              active: 'activating',
              sub: 'start',
              exitCode: null,
            ),
          ],
        ),
        scale: 2,
      );
      await _tap(tester, find.text(name));
      expect(find.byType(BottomSheet), findsOneWidget);
      expect(tester.takeException(), isNull);
      await _closeSheet(tester);
      for (final data in [_accounts, _jobs]) {
        await p.show(tester, data, scale: 2);
        await tester.pumpAndSettle();
        await _tap(tester, find.text(data == _accounts ? 'alex' : 'backup'));
        expect(find.byType(BottomSheet), findsOneWidget);
        expect(tester.takeException(), isNull);
        await _closeSheet(tester);
      }
    },
  );
}
