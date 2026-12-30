import 'package:codex_remote/src/app/app_controller.dart';
import 'package:codex_remote/src/app/codex_remote_app.dart';
import 'package:codex_remote/src/domain/models.dart';
import 'package:codex_remote/src/persistence/profile_store.dart';
import 'package:codex_remote/src/ssh/server_connection_manager.dart';
import 'package:codex_remote/src/ssh/ssh_server_client.dart';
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
}

class _StatusClient extends Fake
    implements RemoteServerClient, RemoteServerScriptClient {
  int requests = 0;
  @override
  Future<String> runShellScript(
    String script, {
    Duration? timeout,
    int? maxOutputBytes,
  }) async {
    requests++;
    return '''CODEX_STATUS
up ${900 + requests * 2}
cpu ${1000 + requests * 100} ${500 + requests * 20}
cpu0 ${1000 + requests * 100} ${500 + requests * 20}
MemTotal: 8000000
MemAvailable: 6000000
net enx12345 2300 1300
details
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
  @override
  ServerConnectionLease? connectedLease(ServerProfile profile) =>
      profile.id == _profile.id ? (client: host, generation: 1) : null;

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

      final route = Navigator.of(
        tester.element(find.byType(ServerStatusScreen)),
      );
      route.push<void>(MaterialPageRoute(builder: (_) => const Scaffold()));
      await tester.pumpAndSettle();
      await tester.pump(const Duration(seconds: 5));
      expect(client.requests, 3);
      route.pop();
      await tester.pumpAndSettle();
      expect(client.requests, 4);
      await tester.tap(find.byTooltip('刷新服务器状态'));
      await tester.pump();
      expect(client.requests, 5);

      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      await tester.pump(const Duration(seconds: 15));
      expect(find.byType(ThreadListScreen), findsOneWidget);
      expect(client.requests, 5);
      controller.showList(connected: false);
      await tester.pump();
      expect(tester.widget<IconButton>(button).onPressed, isNull);
      expect(tester.takeException(), isNull);
    },
  );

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
    await tester.tap(find.text('进程'));
    await tester.pumpAndSettle();
    expect(find.text('dart'), findsNothing);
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
