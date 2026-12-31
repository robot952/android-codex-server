import 'package:codex_remote/src/app/app_controller.dart';
import 'package:codex_remote/src/app/codex_remote_app.dart';
import 'package:codex_remote/src/domain/models.dart';
import 'package:codex_remote/src/domain/server_system.dart';
import 'package:codex_remote/src/persistence/profile_store.dart';
import 'package:codex_remote/src/ssh/server_connection_manager.dart';
import 'package:codex_remote/src/ssh/server_process.dart';
import 'package:codex_remote/src/ssh/server_storage.dart';
import 'package:codex_remote/src/ssh/server_system.dart';
import 'package:codex_remote/src/ssh/ssh_server_client.dart';
import 'package:codex_remote/src/ui/server_status_charts.dart';
import 'package:codex_remote/src/ui/server_status_screen.dart';
import 'package:codex_remote/src/ui/thread_list_screen.dart';
import 'package:flutter/material.dart' hide ConnectionState;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

const _profile = ServerProfile(
  id: 'demo',
  name: '测试主机',
  host: 'fixture.invalid',
);
const _connected = ConnectionState(phase: ConnectionPhase.connected);

class _Store implements ProfileStore {
  @override
  Future<StoredProfiles> load() async => const StoredProfiles();
  @override
  Future<void> save(StoredProfiles value) async {}
}

class _Controller extends AppController {
  _Controller(ServerConnectionManager connections)
    : super(_Store(), connections);

  void showList({bool connected = true}) {
    state = AppUiState(
      screen: AppScreen.threads,
      profiles: const [_profile],
      selectedProfileId: _profile.id,
      connectionStates: connected ? {_profile.id: _connected} : {},
      agentConnectionStates: {
        const AgentConnectionKey(profileId: 'demo', agent: AgentKind.codex):
            _connected,
      },
    );
  }

  @override
  Future<void> refreshServerMetrics(String profileId) async {}

  void setConnected(bool connected) {
    state = state.copyWith(
      connectionStates: connected ? {_profile.id: _connected} : {},
    );
  }
}

class _StatusClient extends Fake
    implements RemoteServerClient, RemoteServerScriptClient {
  int requests = 0;
  int processReads = 0;
  final inventories = <String>[];
  final signals = <String>[];
  @override
  Future<String> runShellScript(
    String script, {
    Duration? timeout,
    int? maxOutputBytes,
  }) async {
    if (script == serverStorageScript) {
      inventories.add('存储');
      return 'CODEX_STORAGE\nBLOCKS\n{"blockdevices":[{"name":"sda","type":"disk","size":1024}]}\nRAID\nZFS\nTOOLS\nEND_STORAGE\n';
    }
    for (final kind in ServerSystemKind.values) {
      if (script != serverSystemScript(kind)) continue;
      inventories.add(kind.name);
      final row = switch (kind) {
        ServerSystemKind.jobs => 'job\t1\t1\t0 2 * * *\tdaily-task',
        ServerSystemKind.services =>
          'service\tdemo.service\tloaded\tfailed\tfailed\t1\nservice\tother.service\tloaded\tactive\trunning\t-',
        ServerSystemKind.accounts =>
          'user\ttest-user\t1000\t1000\t/home/demo\t/bin/sh\t1\t0\ngroup\tusers\t1000\ttest-user',
      };
      return 'CODEX_SYSTEM ${kind.name}\n$row\nEND_SYSTEM\n';
    }
    if (script == serverProcessScript) {
      processReads++;
      return 'PROCS 900 0 0 0\n'
          '23\t1\tdemo\t1\t2\t3\t4\t?\tS\t0\t1\t00:01\t00:02\t245\t0\t0\t0\tdart\tdart test\n'
          'END_PROCS\n';
    }
    if (script.startsWith('set -- ')) {
      signals.add(script.split('\n').first);
      return 'SENT\n';
    }
    requests++;
    return '''CODEX_STATUS
up ${900 + requests * 2}
cpu ${1000 + requests * 100} ${500 + requests * 20}
cpu0 ${1000 + requests * 100} ${500 + requests * 20}
MemTotal: 8000000
MemAvailable: 6000000
disk sda ${requests * 4} ${requests * 2}
net enx12345 ${requests * 2300} ${requests * 1300}
details
system 1 1 1 1 2 demo.service 1 1 0 0 1
storage 1 4 3 0
host fixture
os Ubuntu
ps 23 18.5 0.5 dart
fs ext4 1000 750 /boot
tcp 4 3 2
temp 42700 CPU
gpu 20 1234 5678 card0
model Example processor
CODEX_STATUS_END''';
  }
}

class _Connections extends ServerConnectionManager {
  final host = _StatusClient();
  int generation = 1;
  @override
  ServerConnectionLease? connectedLease(ServerProfile profile) =>
      profile.id == _profile.id ? (client: host, generation: generation) : null;

  @override
  bool isLeaseCurrent(ServerProfile profile, ServerConnectionLease lease) =>
      connectedLease(profile) == lease;
}

Future<(_Controller, _StatusClient)> _openList(WidgetTester tester) async {
  final manager = _Connections();
  final controller = _Controller(manager);
  addTearDown(manager.close);
  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        appControllerProvider.overrideWith((ref) => controller),
        serverConnectionManagerProvider.overrideWithValue(manager),
      ],
      child: const CodexRemoteApp(),
    ),
  );
  await tester.pump();
  controller.showList();
  await tester.pumpAndSettle();
  return (controller, manager.host);
}

void main() {
  final button = find.byKey(const ValueKey('thread-list-server-status'));
  testWidgets(
    'details stay off until opened and pause outside the foreground',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(680, 780);
      addTearDown(tester.view.reset);
      final (controller, client) = await _openList(tester);
      final network = tester.getRect(find.byIcon(Icons.network_check));
      final more = tester.getRect(button);
      expect(more.left, greaterThan(network.right));
      expect(more.left - network.right, lessThan(140));
      await tester.pump(const Duration(seconds: 20));
      expect(client.requests, 0);

      await tester.tap(button);
      await tester.pumpAndSettle();
      expect(find.byType(ServerStatusScreen), findsOneWidget);
      expect(find.text('磁盘读写'), findsOneWidget);
      expect(client.requests, 1);
      await tester.pump(const Duration(seconds: 2));
      await tester.pump();
      expect(client.requests, 2);
      expect(find.text('80.0%'), findsWidgets);

      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      await tester.pump(const Duration(minutes: 1));
      expect(client.requests, 2);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pumpAndSettle();
      expect(client.requests, 3);

      await tester.tap(find.byTooltip('分享状态卡片'));
      await tester.pumpAndSettle();
      expect(find.text('分享图片'), findsOneWidget);
      await tester.pump(const Duration(seconds: 4));
      expect(client.requests, 5);
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(client.requests, 5);
      final history = tester
          .widget<ServerStatusCharts>(find.byType(ServerStatusCharts))
          .history;
      expect(history, hasLength(5));
      expect(history[2].cpuPercent, isNull); // New baseline after background.
      for (final sample in history.skip(3)) {
        expect(sample.cpuPercent, 80);
        expect(sample.diskReadBytesPerSecond, 1024);
        expect(sample.downloadBytesPerSecond, 1150);
      }
      await tester.tap(find.byTooltip('刷新服务器状态'));
      await tester.pump();
      expect(client.requests, 6);

      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      await tester.pump(const Duration(seconds: 15));
      expect(find.byType(ThreadListScreen), findsOneWidget);
      expect(client.requests, 6);
      controller.showList(connected: false);
      await tester.pump();
      expect(tester.widget<IconButton>(button).onPressed, isNull);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'overview keeps sampling while each inventory refreshes independently',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(390, 900);
      addTearDown(tester.view.reset);
      final (controller, client) = await _openList(tester);
      await tester.tap(button);
      await tester.pumpAndSettle();
      expect(client.inventories, isEmpty);
      final pages = [
        ('存储', '存储', '物理磁盘'),
        ('定时任务', 'jobs', 'daily-task'),
        ('服务', 'services', 'other.service'),
        ('失败单元', 'services', 'demo.service'),
        ('用户与组', 'accounts', 'test-user'),
      ];
      final expected = <String>[];
      for (final (title, source, detail) in pages) {
        final link = find.byKey(
          ValueKey(
            title == '失败单元'
                ? 'status-failed-service'
                : 'server-status-link-$title',
          ),
        );
        await tester.scrollUntilVisible(
          link,
          240,
          scrollable: find
              .descendant(
                of: find.byType(ListView),
                matching: find.byType(Scrollable),
              )
              .first,
        );
        await tester.pumpAndSettle();
        expect(client.inventories, expected);
        await tester.tap(link);
        await tester.pumpAndSettle();
        expected.add(source);
        expect(client.inventories, expected);
        expect(find.text(detail), findsWidgets);
        if (title == '失败单元') {
          expect(find.text('other.service'), findsNothing);
          expect(
            tester
                .widget<TextField>(
                  find.byKey(const ValueKey('server-system-search')),
                )
                .controller!
                .text,
            'demo.service',
          );
        }
        final count = client.requests;
        await tester.pump(const Duration(seconds: 16));
        expect(client.requests, count + 8, reason: title);
        expect(client.inventories, expected);
        expect(client.processReads, 0);
        if (title == '存储') {
          await tester.tap(find.byTooltip('自动刷新'));
          await tester.pumpAndSettle();
          await tester.tap(find.text('每 10 秒刷新'));
          await tester.pumpAndSettle();
          await tester.pump(const Duration(seconds: 10));
          await tester.pumpAndSettle();
          expected.add(source);
          expect(client.inventories, expected);
          final beforePause = client.requests;
          tester.binding.handleAppLifecycleStateChanged(
            AppLifecycleState.inactive,
          );
          tester.binding.handleAppLifecycleStateChanged(
            AppLifecycleState.hidden,
          );
          tester.binding.handleAppLifecycleStateChanged(
            AppLifecycleState.paused,
          );
          await tester.pump(const Duration(minutes: 1));
          expect(client.inventories, expected);
          expect(client.requests, beforePause);
          tester.binding.handleAppLifecycleStateChanged(
            AppLifecycleState.hidden,
          );
          tester.binding.handleAppLifecycleStateChanged(
            AppLifecycleState.inactive,
          );
          tester.binding.handleAppLifecycleStateChanged(
            AppLifecycleState.resumed,
          );
          await tester.pumpAndSettle();
          expected.add(source);
          expect(client.inventories, expected);
          expect(client.requests, beforePause + 1);
        }
        if (title == '定时任务') {
          controller.setConnected(false);
          await tester.pumpAndSettle();
          await tester.pump(const Duration(seconds: 20));
          expect(client.requests, count + 8);
          expect(client.inventories, expected);
          controller.setConnected(true);
          await tester.pumpAndSettle();
          expected.add(source);
          expect(client.inventories, expected);
          expect(client.requests, count + 9);
        }
        final beforeReturn = client.requests;
        await tester.binding.handlePopRoute();
        // A pop must not trigger a fresh baseline. The regular timer may
        // legitimately fire while the reverse transition is animating.
        await tester.pump();
        expect(client.requests, beforeReturn, reason: title);
        await tester.pump(const Duration(seconds: 2));
        expect(client.requests, beforeReturn + 1, reason: title);
        await tester.pumpAndSettle();
      }
      final overview = find
          .descendant(
            of: find.byType(ListView),
            matching: find.byType(Scrollable),
          )
          .first;
      tester.state<ScrollableState>(overview).position.jumpTo(0);
      await tester.pumpAndSettle();
      final history = tester
          .widget<ServerStatusCharts>(find.byType(ServerStatusCharts))
          .history;
      expect(history, hasLength(client.requests));
      // Eight samples from the last child plus the one after returning.
      for (final sample in history.skip(history.length - 9)) {
        expect(sample.cpuPercent, 80);
        expect(sample.memoryPercent, 25);
        expect(sample.diskReadBytesPerSecond, 1024);
        expect(sample.downloadBytesPerSecond, 1150);
      }
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      await tester.pump(const Duration(seconds: 60));
      expect(client.inventories, expected);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('confirmation cannot send signals to a new SSH lease', (
    tester,
  ) async {
    final (_, client) = await _openList(tester);
    await tester.tap(button);
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(
      find.text('进程'),
      250,
      scrollable: find
          .descendant(
            of: find.byType(ListView),
            matching: find.byType(Scrollable),
          )
          .first,
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('进程'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('进程操作 23'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('强制终止 (SIGKILL)'));
    await tester.pumpAndSettle();
    final container = ProviderScope.containerOf(
      tester.element(find.byType(AlertDialog)),
      listen: false,
    );
    (container.read(serverConnectionManagerProvider) as _Connections)
        .generation++;
    await tester.tap(find.byKey(const ValueKey('process-confirm-signal')));
    await tester.pumpAndSettle();
    expect(client.signals, isEmpty);
    expect(find.textContaining('连接或进程状态已变化'), findsOneWidget);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
  });

  testWidgets('narrow details scroll, fold and return to the same list', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(340, 750);
    addTearDown(tester.view.reset);
    final (_, client) = await _openList(tester);
    await tester.tap(button);
    await tester.pumpAndSettle();
    final list = find.byType(ListView);
    await tester.scrollUntilVisible(
      find.text('进程'),
      250,
      scrollable: find
          .descendant(of: list, matching: find.byType(Scrollable))
          .first,
    );
    await tester.pumpAndSettle();
    expect(client.processReads, 0);
    await tester.tap(find.text('进程'));
    await tester.pumpAndSettle();
    expect(find.text('dart (23)'), findsOneWidget);
    final detailReads = client.requests;
    await tester.pump(const Duration(seconds: 10));
    expect(client.requests, detailReads + 5);
    expect(client.processReads, 1);
    await tester.tap(find.byTooltip('进程操作 23'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('停止 (SIGTERM)'));
    await tester.pumpAndSettle();
    final beforeConfirmation = client.requests;
    await tester.pump(const Duration(seconds: 4));
    expect(client.requests, beforeConfirmation + 2);
    expect(client.processReads, 1);
    expect(client.signals, isEmpty);
    await tester.tap(find.byKey(const ValueKey('process-confirm-signal')));
    await tester.pumpAndSettle();
    expect(client.signals, ['set -- 23 245 TERM']);
    expect(client.processReads, 2);
    await tester.tap(find.byTooltip('自动刷新'));
    await tester.pumpAndSettle();
    await tester.tap(
      find.ancestor(
        of: find.text('每 3 秒刷新'),
        matching: find.byType(CheckedPopupMenuItem<int>),
      ),
    );
    await tester.pumpAndSettle();
    await tester.pump(const Duration(seconds: 3));
    await tester.pumpAndSettle();
    expect(client.processReads, 3);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    await tester.pump(const Duration(seconds: 30));
    expect(client.processReads, 3);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpAndSettle();
    expect(client.processReads, 4);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    await tester.pump(const Duration(seconds: 6));
    expect(client.processReads, 4);
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(
      find.text('系统与硬件'),
      250,
      scrollable: find
          .descendant(of: list, matching: find.byType(Scrollable))
          .first,
    );
    await tester.pumpAndSettle();
    expect(find.text('Example processor'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.tap(find.byType(BackButton));
    await tester.pumpAndSettle();
    expect(find.byType(ThreadListScreen), findsOneWidget);
    final count = client.requests;
    await tester.pump(const Duration(seconds: 25));
    expect(client.requests, count);
  });
}
