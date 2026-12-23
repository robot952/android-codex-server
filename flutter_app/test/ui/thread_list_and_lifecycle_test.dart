import 'dart:async';

import 'package:codex_remote/src/agent/remote_version_catalog.dart';
import 'package:codex_remote/src/app/codex_remote_app.dart';
import 'package:codex_remote/src/app/app_controller.dart';
import 'package:codex_remote/src/app/request_usage_controller.dart';
import 'package:codex_remote/src/domain/models.dart' hide ConnectionState;
import 'package:codex_remote/src/domain/models.dart'
    as domain
    show ConnectionState;
import 'package:codex_remote/src/persistence/profile_store.dart';
import 'package:codex_remote/src/platform/windows_local_server_client.dart';
import 'package:codex_remote/src/ssh/server_connection_manager.dart';
import 'package:codex_remote/src/ssh/terminal_manager.dart';
import 'package:codex_remote/src/ui/theme.dart';
import 'package:codex_remote/src/ui/thread_list_screen.dart';
import 'package:codex_remote/src/ui/usage_history_screen.dart';
import 'package:codex_remote/src/ui/work_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/request_usage_fixture.dart';

class _MemoryStore implements ProfileStore {
  @override
  Future<StoredProfiles> load() async => const StoredProfiles();

  @override
  Future<void> save(StoredProfiles value) async {}
}

class _ThreadListController extends AppController {
  // AppController keeps its injected fields private to the production library.
  // ignore: use_super_parameters
  _ThreadListController(ProfileStore store, ServerConnectionManager manager)
    : super(store, manager);

  int refreshThreadsCount = 0;
  bool? lastRefreshSilent;
  Completer<void>? refreshGate;
  bool hasMoreThreads = false;
  int? totalCount;
  @override
  int? get activeThreadListTotal => totalCount;
  int loadMoreThreadsCount = 0;
  Completer<void>? loadMoreGate;
  AgentKind? selectedAgent;
  int resumedSetupCount = 0;
  bool fileManagerOpened = false;
  bool workspaceOpened = false;
  final List<AgentKind> versionRefreshes = [];
  (String, AgentKind, String)? versionChange;

  void showState(AppUiState value) => state = value;

  @override
  bool get activeThreadListHasMore => hasMoreThreads;

  @override
  Future<void> loadMoreThreads() async {
    loadMoreThreadsCount++;
    await loadMoreGate?.future;
  }

  final List<(VersionNetwork?, String?)> versionNetworks = [];

  @override
  Future<void> refreshAgentVersions(
    String profileId,
    AgentKind agent, {
    VersionNetwork? network,
    String? proxyUrl,
  }) async {
    versionNetworks.add((network, proxyUrl));
    versionRefreshes.add(agent);
  }

  @override
  Future<void> changeAgentVersion(
    String profileId,
    AgentKind agent,
    String version,
  ) async {
    versionChange = (profileId, agent, version);
  }

  @override
  void selectAgent(AgentKind agent) {
    selectedAgent = agent;
  }

  @override
  void resumeRemoteSetup() {
    resumedSetupCount++;
  }

  @override
  void showFileManager() {
    fileManagerOpened = true;
  }

  @override
  Future<void> showWorkspacePicker() async {
    workspaceOpened = true;
  }

  @override
  Future<void> refreshThreads({bool silent = false}) async {
    refreshThreadsCount += 1;
    lastRefreshSilent = silent;
    await refreshGate?.future;
  }
}

class _ConnectedTerminalManager extends TerminalManager {
  _ConnectedTerminalManager(super.connections);

  @override
  TerminalSessionState? stateFor(String profileId) => TerminalSessionState(
    profileId: profileId,
    profileName: '测试服务器',
    endpoint: 'root@example.test:22',
    phase: TerminalPhase.connected,
  );
}

AppUiState _pagedThreadListState(
  List<AgentThread> threads, {
  String query = '',
  String? diagnostic,
}) {
  const profile = ServerProfile(
    id: 'server',
    name: '测试服务器',
    host: 'example.test',
    username: 'root',
    authMode: AuthMode.password,
  );
  const key = AgentConnectionKey(profileId: 'server', agent: AgentKind.codex);
  return AppUiState(
    profiles: const [profile],
    selectedProfileId: profile.id,
    connectionStates: const {
      'server': domain.ConnectionState(phase: ConnectionPhase.connected),
    },
    agentConnectionStates: {
      key: const domain.ConnectionState(phase: ConnectionPhase.connected),
    },
    agentThreadLists: {key: threads},
    threadSearch: query,
    diagnostic: diagnostic,
  );
}

Future<_ThreadListController> _pumpPagedThreadList(
  WidgetTester tester,
  AppUiState state,
) async {
  final manager = ServerConnectionManager();
  final controller = _ThreadListController(_MemoryStore(), manager);
  addTearDown(manager.close);
  await tester.pumpWidget(
    ProviderScope(
      overrides: [appControllerProvider.overrideWith((ref) => controller)],
      child: MaterialApp(
        theme: buildCodexTheme(),
        home: const ThreadListScreen(),
      ),
    ),
  );
  await tester.pump();
  controller.hasMoreThreads = true;
  controller.showState(state);
  await tester.pumpAndSettle();
  return controller;
}

Future<void> verifyVersionNetwork(
  WidgetTester tester, {
  required String saved,
  bool onDevice = false,
}) async {
  if (!onDevice) {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(360, 720);
    addTearDown(tester.view.reset);
  }
  final initial = _pagedThreadListState([]);
  final profile = initial.profiles.single.copyWith(proxyUrl: saved);
  final controller = await _pumpPagedThreadList(
    tester,
    initial.copyWith(profiles: [profile], codexVersions: const ['0.180.0']),
  );
  expect(controller.versionNetworks, isEmpty);
  await tester.tap(find.byTooltip('设置'));
  await tester.pumpAndSettle();
  await tester.tap(find.text('Codex 版本'));
  await tester.pumpAndSettle();
  expect(controller.versionNetworks.single, (VersionNetwork.server, null));
  final network = find.byKey(const ValueKey('version-network'));
  final versions = find.byKey(const ValueKey('codex-version-selector'));
  await tester.ensureVisible(versions);
  await tester.tap(versions);
  await tester.pumpAndSettle();
  await tester.tap(find.text('Codex 0.180.0').last);
  await tester.pumpAndSettle();

  Future<void> select(String name) async {
    await tester.ensureVisible(network);
    await tester.tap(network);
    await tester.pumpAndSettle();
    await tester.tap(find.text(name).last);
    await tester.pumpAndSettle();
  }

  await select('服务器代理');
  final proxy = find.byKey(const ValueKey('version-proxy'));
  expect(tester.widget<TextFormField>(proxy).initialValue, saved);
  if (saved.isEmpty) {
    expect(controller.versionNetworks, hasLength(1));
  } else {
    expect(controller.versionNetworks.last, (
      VersionNetwork.serverProxy,
      saved,
    ));
  }
  const temporary = 'http://other.example:8088';
  if (onDevice) {
    await tester.ensureVisible(proxy);
    await tester.tap(proxy);
    for (var i = 0; i < 35 && tester.view.viewInsets.bottom == 0; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
      if (i == 10 || i == 20) await tester.tap(proxy);
      await tester.pump();
    }
    await tester.pumpAndSettle();
    expect(tester.view.viewInsets.bottom, greaterThan(0));
  } else {
    tester.view.viewInsets = const FakeViewPadding(bottom: 300);
  }
  await tester.enterText(proxy, temporary);
  await tester.pumpAndSettle();
  final submit = find.byTooltip('通过代理获取版本');
  await tester.ensureVisible(submit);
  await tester.pumpAndSettle();
  expect(submit.hitTestable(), findsOneWidget);
  final view = tester.view;
  expect(
    tester.getBottomRight(submit).dy,
    lessThanOrEqualTo(
      (view.physicalSize.height - view.viewInsets.bottom) /
          view.devicePixelRatio,
    ),
  );
  await tester.tap(submit);
  if (!onDevice) tester.view.resetViewInsets();
  await tester.pumpAndSettle();
  expect(controller.versionNetworks.last, (
    VersionNetwork.serverProxy,
    temporary,
  ));
  expect(controller.state.profiles.single.proxyUrl, saved);
  await select('手机直连');
  expect(controller.versionNetworks.last, (VersionNetwork.device, null));
  expect(proxy, findsNothing);
  await select('服务器直连');
  expect(controller.versionNetworks.last, (VersionNetwork.server, null));
  expect(find.text('Codex 0.180.0'), findsOneWidget);
  expect(controller.versionChange, isNull);
  await tester.tap(find.text('取消'));
  await tester.pumpAndSettle();
  expect(tester.takeException(), isNull);
}

void main() {
  for (final cached in [false, true]) {
    testWidgets('shows the failing connection and retry with cache=$cached', (
      tester,
    ) async {
      const key = AgentConnectionKey(
        profileId: 'server',
        agent: AgentKind.codex,
      );
      const agentReason = '工作目录 /missing 不存在';
      const hostReason = 'Connection refused (errno = 111)';
      final initial =
          _pagedThreadListState(
            cached
                ? const [AgentThread(id: 'recent', title: '缓存会话')]
                : const [],
          ).copyWith(
            agentConnectionStates: {
              key: const domain.ConnectionState(
                phase: ConnectionPhase.failed,
                message: agentReason,
              ),
            },
          );
      final controller = await _pumpPagedThreadList(tester, initial);
      expect(find.text(agentReason), findsOneWidget);
      expect(find.byTooltip('重新连接 Codex'), findsOneWidget);
      controller.showState(
        initial.copyWith(
          connectionStates: const {
            'server': domain.ConnectionState(
              phase: ConnectionPhase.failed,
              message: hostReason,
            ),
          },
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text(hostReason), findsOneWidget);
      expect(find.text(agentReason), findsNothing);
      expect(find.byTooltip('重新连接服务器'), findsOneWidget);
      if (cached) expect(find.text('缓存会话'), findsOneWidget);
    });
  }

  testWidgets('recent updates stay above older cached and refreshed rows', (
    tester,
  ) async {
    final now = DateTime.now().millisecondsSinceEpoch;
    final older = AgentThread(
      id: 'older',
      title: 'Older conversation',
      updatedAt: (now - const Duration(hours: 1).inMilliseconds) ~/ 1000,
    );
    final recent = AgentThread(
      id: 'recent',
      title: 'Recent conversation',
      updatedAt: now ~/ 1000,
    );
    final source = [older, recent];
    final controller = await _pumpPagedThreadList(
      tester,
      _pagedThreadListState(source),
    );
    expect(find.text('刚刚'), findsOneWidget);
    expect(
      tester.getTopLeft(find.text(recent.title)).dy,
      lessThan(tester.getTopLeft(find.text(older.title)).dy),
    );
    expect(source.first.id, older.id, reason: 'Do not mutate the cache');

    // A refreshed timestamp must move an existing row rather than retaining
    // its cached position; ties keep the original order.
    controller.showState(
      _pagedThreadListState([recent, older.copyWith(updatedAt: now + 1000)]),
    );
    await tester.pumpAndSettle();
    expect(
      tester.getTopLeft(find.text(older.title)).dy,
      lessThan(tester.getTopLeft(find.text(recent.title)).dy),
    );
    expect(tester.takeException(), isNull);
  });

  test('cached and searched lists share timestamp units and stable ties', () {
    const threads = [
      AgentThread(id: 'unknown', title: 'Match', updatedAt: 0),
      AgentThread(id: 'old-millis', title: 'Match', updatedAt: 1999996400000),
      AgentThread(id: 'tie-seconds', title: 'Match', updatedAt: 2000000000),
      AgentThread(id: 'tie-millis', title: 'Match', updatedAt: 2000000000000),
      AgentThread(id: 'new-seconds', title: 'Other', updatedAt: 2000000030),
    ];
    for (final connected in [false, true]) {
      expect(
        visibleAgentThreads(
          threads,
          '',
          agentConnected: connected,
        ).map((thread) => thread.id),
        ['new-seconds', 'tie-seconds', 'tie-millis', 'old-millis', 'unknown'],
      );
      expect(
        visibleAgentThreads(
          threads,
          'match',
          agentConnected: connected,
        ).map((thread) => thread.id),
        ['tie-seconds', 'tie-millis', 'old-millis', 'unknown'],
      );
    }
  });

  for (final query in ['', 'matching']) {
    testWidgets(
      'a ${query.isEmpty ? 'short' : 'filtered empty'} page can load more and retry',
      (tester) async {
        const firstPage = [AgentThread(id: 'one', title: 'First thread')];
        final initialState = _pagedThreadListState(firstPage, query: query);
        final controller = await _pumpPagedThreadList(tester, initialState);
        final loadMore = find.byKey(const ValueKey('thread-list-load-more'));
        expect(loadMore, findsOneWidget);
        expect(controller.loadMoreThreadsCount, 0);
        if (query.isNotEmpty) expect(find.text('没有匹配任务'), findsOneWidget);

        controller.loadMoreGate = Completer<void>();
        await tester.tap(loadMore);
        await tester.pump();
        expect(controller.loadMoreThreadsCount, 1);
        expect(tester.widget<TextButton>(loadMore).onPressed, isNull);

        // The controller preserves the cursor and exposes an error on failure.
        // Rebuilding an empty result must not unlock an in-flight page request.
        controller.showState(initialState.copyWith(diagnostic: '读取更多会话失败'));
        await tester.pump();
        expect(tester.widget<TextButton>(loadMore).onPressed, isNull);
        controller.loadMoreGate!.complete();
        await tester.pumpAndSettle();
        expect(tester.widget<TextButton>(loadMore).onPressed, isNotNull);
        expect(controller.loadMoreThreadsCount, 1);

        controller.loadMoreGate = Completer<void>();
        await tester.tap(loadMore);
        await tester.pump();
        expect(controller.loadMoreThreadsCount, 2);
        controller.hasMoreThreads = false;
        controller.showState(
          _pagedThreadListState([
            ...firstPage,
            const AgentThread(id: 'two', title: 'matching next'),
          ], query: query),
        );
        controller.loadMoreGate!.complete();
        await tester.pumpAndSettle();
        expect(find.text('matching next'), findsOneWidget);
        expect(loadMore, findsNothing);
        expect(tester.takeException(), isNull);
      },
    );
  }

  testWidgets('scrolling a full page loads one page without eagerly draining', (
    tester,
  ) async {
    final threads = List.generate(
      20,
      (index) => AgentThread(id: 'thread-$index', title: 'Thread $index'),
    );
    final initialState = _pagedThreadListState(threads);
    final controller = await _pumpPagedThreadList(tester, initialState);
    final scroll = find.byKey(const ValueKey('thread-list-scroll'));
    expect(controller.loadMoreThreadsCount, 0);

    controller.loadMoreGate = Completer<void>();
    await tester.drag(scroll, const Offset(0, -2000));
    await tester.pump();
    expect(controller.loadMoreThreadsCount, 1);
    await tester.drag(scroll, const Offset(0, -200));
    await tester.pump();
    expect(controller.loadMoreThreadsCount, 1);

    controller.showState(initialState.copyWith(diagnostic: '读取更多会话失败'));
    controller.loadMoreGate!.complete();
    await tester.pumpAndSettle();
    expect(controller.loadMoreThreadsCount, 1);
    final loadMore = find.byKey(const ValueKey('thread-list-load-more'));
    expect(tester.widget<TextButton>(loadMore).onPressed, isNotNull);
    expect(tester.takeException(), isNull);
  });

  testWidgets('usage statistics are accessible from settings while offline', (
    tester,
  ) async {
    final manager = ServerConnectionManager();
    final controller = _ThreadListController(_MemoryStore(), manager);
    addTearDown(manager.close);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          appControllerProvider.overrideWith((ref) => controller),
          requestUsageStoreProvider.overrideWithValue(
            MemoryRequestUsageStore(),
          ),
        ],
        child: MaterialApp(
          theme: buildCodexTheme(),
          home: const ThreadListScreen(),
        ),
      ),
    );
    await tester.pumpAndSettle();
    controller.showState(
      const AppUiState(
        profiles: [
          ServerProfile(
            id: 'server',
            name: '离线服务器',
            host: 'example.test',
            username: 'root',
            authMode: AuthMode.password,
          ),
        ],
        selectedProfileId: 'server',
      ),
    );
    await tester.pump();
    await tester.tap(find.byTooltip('设置'));
    await tester.pumpAndSettle();
    expect(find.text('消耗统计'), findsOneWidget);
    await tester.tap(find.text('消耗统计'));
    await tester.pumpAndSettle();
    expect(find.byType(UsageHistoryScreen), findsOneWidget);
    expect(find.text('当前筛选暂无记录'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
  test(
    'formats thread timestamps as relative time at every requested scale',
    () {
      final now = DateTime.fromMillisecondsSinceEpoch(2_000_000_000_000);
      int secondsAgo(int seconds) =>
          now.subtract(Duration(seconds: seconds)).millisecondsSinceEpoch ~/
          1000;

      expect(threadUpdatedAtLabel(0, now: now), isNull);
      expect(threadUpdatedAtLabel(secondsAgo(30), now: now), '刚刚');
      expect(threadUpdatedAtLabel(secondsAgo(5 * 60), now: now), '5 分钟');
      expect(threadUpdatedAtLabel(secondsAgo(3 * 3600), now: now), '3 小时');
      expect(threadUpdatedAtLabel(secondsAgo(4 * 86400), now: now), '4 天');
      expect(threadUpdatedAtLabel(secondsAgo(3 * 604800), now: now), '3 周');
      expect(threadUpdatedAtLabel(secondsAgo(4 * 2592000), now: now), '4 个月');
      expect(
        threadUpdatedAtLabel(
          now.subtract(const Duration(hours: 2)).millisecondsSinceEpoch,
          now: now,
        ),
        '2 小时',
      );
      expect(
        threadUpdatedAtLabel(
          now.add(const Duration(minutes: 5)).millisecondsSinceEpoch,
          now: now,
        ),
        '刚刚',
      );
    },
  );

  test('keeps cached threads visible while the agent lane reconnects', () {
    const threads = <AgentThread>[AgentThread(id: 'one', title: 'One')];

    expect(visibleAgentThreads(threads, '', agentConnected: false), threads);
    expect(visibleAgentThreads(threads, '', agentConnected: true), threads);
  });

  test('filters connected thread list by title, preview, and cwd', () {
    const threads = <AgentThread>[
      AgentThread(id: 'title', title: 'Deploy service'),
      AgentThread(id: 'preview', title: 'Other', preview: 'release notes'),
      AgentThread(id: 'cwd', title: 'Other', cwd: '/srv/project'),
    ];

    expect(
      visibleAgentThreads(
        threads,
        'release',
        agentConnected: true,
      ).map((thread) => thread.id),
      ['preview'],
    );
    expect(
      visibleAgentThreads(
        threads,
        '/srv',
        agentConnected: true,
      ).map((thread) => thread.id),
      ['cwd'],
    );
  });

  test('treats working status as an active thread', () {
    expect(
      isAgentThreadRunning(const AgentThread(id: 'working', status: 'working')),
      isTrue,
    );
    expect(
      isAgentThreadRunning(const AgentThread(id: 'idle', status: 'idle')),
      isFalse,
    );
  });

  test('dismisses the keyboard for every non-resumed lifecycle state', () {
    expect(shouldDismissWorkKeyboard(AppLifecycleState.resumed), isFalse);
    expect(shouldDismissWorkKeyboard(AppLifecycleState.inactive), isTrue);
    expect(shouldDismissWorkKeyboard(AppLifecycleState.paused), isTrue);
    expect(shouldDismissWorkKeyboard(AppLifecycleState.hidden), isTrue);
    expect(shouldDismissWorkKeyboard(AppLifecycleState.detached), isTrue);
  });

  test('keeps the app process alive for host, Agent, or running work', () {
    expect(keepsAppAliveInBackground(const AppUiState()), isFalse);
    expect(
      keepsAppAliveInBackground(
        const AppUiState(
          connectionStates: {
            'server': domain.ConnectionState(phase: ConnectionPhase.connected),
          },
        ),
      ),
      isTrue,
    );
    expect(
      keepsAppAliveInBackground(
        AppUiState(
          agentConnectionStates: {
            const AgentConnectionKey(
              profileId: 'server',
              agent: AgentKind.codex,
            ): const domain.ConnectionState(
              phase: ConnectionPhase.installing,
            ),
          },
        ),
      ),
      isTrue,
    );
    expect(keepsAppAliveInBackground(const AppUiState(running: true)), isTrue);
  });

  test('pauses background metrics while a conversation surface is active', () {
    expect(
      shouldPollBackgroundMetricsInBackground(
        const AppUiState(screen: AppScreen.servers),
      ),
      isTrue,
    );
    expect(
      shouldPollBackgroundMetricsInBackground(
        const AppUiState(screen: AppScreen.threads),
      ),
      isTrue,
    );
    expect(
      shouldPollBackgroundMetricsInBackground(
        const AppUiState(screen: AppScreen.work),
      ),
      isFalse,
    );
    expect(
      shouldPollBackgroundMetricsInBackground(
        const AppUiState(screen: AppScreen.agentWork),
      ),
      isFalse,
    );
    expect(
      shouldPollBackgroundMetricsInBackground(
        const AppUiState(screen: AppScreen.threads, running: true),
      ),
      isFalse,
    );
  });

  testWidgets('right-aligns the thread source after a long workspace path', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(360, 800);
    addTearDown(tester.view.reset);

    final manager = ServerConnectionManager();
    final controller = _ThreadListController(_MemoryStore(), manager);
    addTearDown(manager.close);
    const profile = ServerProfile(
      id: 'server',
      name: '测试服务器',
      host: 'example.test',
      username: 'root',
      authMode: AuthMode.password,
    );
    const key = AgentConnectionKey(profileId: 'server', agent: AgentKind.codex);

    await tester.pumpWidget(
      ProviderScope(
        overrides: [appControllerProvider.overrideWith((ref) => controller)],
        child: MaterialApp(
          theme: buildCodexTheme(),
          home: const ThreadListScreen(),
        ),
      ),
    );
    await tester.pump();
    controller.showState(
      AppUiState(
        profiles: [profile],
        selectedProfileId: 'server',
        connectionStates: {
          'server': domain.ConnectionState(phase: ConnectionPhase.connected),
        },
        agentConnectionStates: {
          key: domain.ConnectionState(phase: ConnectionPhase.connected),
        },
        agentThreadLists: {
          key: const [
            AgentThread(
              id: 'thread',
              title: '检查任务来源标签布局',
              cwd: '/home/yan/projects/a-very-long-workspace-directory',
              source: 'vscode',
            ),
          ],
        },
      ),
    );
    await tester.pumpAndSettle();

    expect(tester.takeException(), isNull);
    final sourceRight = tester.getTopRight(find.text('vscode')).dx;
    expect(sourceRight, greaterThanOrEqualTo(338));
  });

  testWidgets('allows selecting OpenCode for the native Windows profile', (
    tester,
  ) async {
    final manager = ServerConnectionManager();
    final controller = _ThreadListController(_MemoryStore(), manager);
    addTearDown(manager.close);
    final profile = localWindowsProfile();
    final codexKey = AgentConnectionKey(
      profileId: profile.id,
      agent: AgentKind.codex,
    );

    await tester.pumpWidget(
      ProviderScope(
        overrides: [appControllerProvider.overrideWith((ref) => controller)],
        child: MaterialApp(
          theme: buildCodexTheme(),
          home: const ThreadListScreen(),
        ),
      ),
    );
    controller.showState(
      AppUiState(
        profiles: [profile],
        selectedProfileId: profile.id,
        connectionStates: {
          profile.id: const domain.ConnectionState(
            phase: ConnectionPhase.connected,
          ),
        },
        agentConnectionStates: {
          codexKey: const domain.ConnectionState(
            phase: ConnectionPhase.connected,
          ),
        },
      ),
    );
    await tester.pump();

    await tester.tap(find.text('OpenCode'));
    await tester.pump();

    expect(controller.selectedAgent, AgentKind.openCode);
    expect(tester.takeException(), isNull);
  });

  for (final width in [320.0, 360.0]) {
    for (final textScale in [1.0, 2.0]) {
      testWidgets(
        'three Agent lanes fit at $width dp and $textScale text scale',
        (tester) async {
          await tester.binding.setSurfaceSize(Size(width, 800));
          addTearDown(() => tester.binding.setSurfaceSize(null));
          final manager = ServerConnectionManager();
          final controller = _ThreadListController(_MemoryStore(), manager);
          addTearDown(manager.close);
          const profile = ServerProfile(
            id: 'server',
            name: '测试服务器',
            host: 'example.test',
            username: 'root',
            authMode: AuthMode.password,
          );
          await tester.pumpWidget(
            ProviderScope(
              overrides: [
                appControllerProvider.overrideWith((ref) => controller),
              ],
              child: MaterialApp(
                theme: buildCodexTheme(),
                builder: (context, child) => MediaQuery(
                  data: MediaQuery.of(
                    context,
                  ).copyWith(textScaler: TextScaler.linear(textScale)),
                  child: child!,
                ),
                home: const ThreadListScreen(),
              ),
            ),
          );
          final state = AppUiState(
            profiles: [profile],
            selectedProfileId: profile.id,
            connectionStates: {
              profile.id: const domain.ConnectionState(
                phase: ConnectionPhase.connected,
              ),
            },
            agentConnectionStates: {
              for (final agent in AgentKind.values)
                AgentConnectionKey(
                  profileId: profile.id,
                  agent: agent,
                ): domain.ConnectionState(
                  phase: agent == AgentKind.claudeCode
                      ? ConnectionPhase.connected
                      : agent == AgentKind.openCode
                      ? ConnectionPhase.failed
                      : ConnectionPhase.disconnected,
                ),
            },
          );
          controller.showState(state);
          await tester.pumpAndSettle();
          expect(tester.takeException(), isNull);

          for (final agent in AgentKind.values) {
            final tab = find.byKey(ValueKey('select-agent-${agent.name}'));
            final bounds = tester.getRect(tab);
            final label = tester.getRect(find.text(agent.label));
            expect(bounds.height, greaterThanOrEqualTo(48));
            expect(label.left, greaterThanOrEqualTo(bounds.left));
            expect(label.right, lessThanOrEqualTo(bounds.right));
            final dot = tester.widget<Container>(
              find.byKey(ValueKey('agent-status-${agent.name}')),
            );
            final color = (dot.decoration! as BoxDecoration).color;
            expect(
              color,
              agent == AgentKind.claudeCode
                  ? codexGreen
                  : agent == AgentKind.openCode
                  ? codexRed
                  : codexMuted.withValues(alpha: 0.62),
            );
          }

          await tester.tap(find.text('Claude Code'));
          expect(controller.selectedAgent, AgentKind.claudeCode);
          controller.showState(
            state.copyWith(activeAgent: AgentKind.claudeCode),
          );
          await tester.pumpAndSettle();
          final selectedTab = find.byKey(
            const ValueKey('select-agent-claudeCode'),
          );
          final semantics = tester.widgetList<Semantics>(
            find.ancestor(of: selectedTab, matching: find.byType(Semantics)),
          );
          expect(
            semantics.any((node) => node.properties.selected == true),
            isTrue,
          );
          expect(tester.takeException(), isNull);

          controller.showState(
            state.copyWith(
              activeAgent: AgentKind.claudeCode,
              agentSetupStates: {
                const AgentConnectionKey(
                  profileId: 'server',
                  agent: AgentKind.claudeCode,
                ): const AgentSetupState(
                  prompt: RemoteSetupPrompt(
                    title: 'Claude Code',
                    detail: '安装运行时',
                    os: 'Linux',
                    architecture: 'x86_64',
                    home: '/home/test',
                    agent: AgentKind.claudeCode,
                  ),
                  inProgress: true,
                  minimized: true,
                  percent: 66,
                ),
              },
            ),
          );
          await tester.pumpAndSettle();
          final progressTab = find.byKey(
            const ValueKey('resume-claudeCode-setup'),
          );
          final progressBounds = tester.getRect(progressTab);
          expect(
            tester.getTopRight(find.text('66%')).dx,
            lessThanOrEqualTo(progressBounds.right),
          );
          expect(
            tester
                .widget<LinearProgressIndicator>(
                  find.descendant(
                    of: progressTab,
                    matching: find.byType(LinearProgressIndicator),
                  ),
                )
                .value,
            0.66,
          );
          await tester.tap(progressTab);
          expect(controller.resumedSetupCount, 1);
          expect(tester.takeException(), isNull);
        },
      );
    }
  }

  testWidgets('updates visible relative times while the list remains open', (
    tester,
  ) async {
    var now = DateTime.now();
    final manager = ServerConnectionManager();
    final controller = _ThreadListController(_MemoryStore(), manager);
    addTearDown(manager.close);
    const profile = ServerProfile(
      id: 'server',
      name: '测试服务器',
      host: 'example.test',
      username: 'root',
      authMode: AuthMode.password,
    );
    const key = AgentConnectionKey(profileId: 'server', agent: AgentKind.codex);
    final updatedAt =
        now.subtract(const Duration(seconds: 30)).millisecondsSinceEpoch ~/
        1000;

    await tester.pumpWidget(
      ProviderScope(
        overrides: [appControllerProvider.overrideWith((ref) => controller)],
        child: MaterialApp(
          theme: buildCodexTheme(),
          home: ThreadListScreen(now: () => now),
        ),
      ),
    );
    controller.showState(
      AppUiState(
        profiles: const [profile],
        selectedProfileId: 'server',
        connectionStates: const {
          'server': domain.ConnectionState(phase: ConnectionPhase.connected),
        },
        agentConnectionStates: {
          key: const domain.ConnectionState(phase: ConnectionPhase.connected),
        },
        agentThreadLists: {
          key: [AgentThread(id: 'thread', title: '相对时间', updatedAt: updatedAt)],
        },
      ),
    );
    await tester.pump();

    expect(find.text('刚刚'), findsOneWidget);
    now = now.add(const Duration(minutes: 1));
    await tester.pump(const Duration(minutes: 1));
    expect(find.text('刚刚'), findsNothing);
    expect(find.textContaining('分钟'), findsOneWidget);
  });

  testWidgets('shows a green terminal icon while its PTY remains connected', (
    tester,
  ) async {
    final manager = ServerConnectionManager();
    final terminalManager = _ConnectedTerminalManager(manager);
    final controller = _ThreadListController(_MemoryStore(), manager);
    addTearDown(terminalManager.close);
    addTearDown(manager.close);
    const profile = ServerProfile(
      id: 'server',
      name: '测试服务器',
      host: 'example.test',
      username: 'root',
      authMode: AuthMode.password,
    );
    const key = AgentConnectionKey(profileId: 'server', agent: AgentKind.codex);

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          appControllerProvider.overrideWith((ref) => controller),
          terminalManagerProvider.overrideWithValue(terminalManager),
        ],
        child: MaterialApp(
          theme: buildCodexTheme(),
          home: const ThreadListScreen(),
        ),
      ),
    );
    controller.showState(
      AppUiState(
        profiles: const [profile],
        selectedProfileId: 'server',
        connectionStates: const {
          'server': domain.ConnectionState(phase: ConnectionPhase.connected),
        },
        agentConnectionStates: {
          key: const domain.ConnectionState(phase: ConnectionPhase.connected),
        },
      ),
    );
    await tester.pump();

    final button = find.byKey(const ValueKey('thread-list-terminal'));
    final icon = tester.widget<Icon>(
      find.descendant(of: button, matching: find.byIcon(Icons.terminal)),
    );
    expect(icon.color, codexGreen);
  });

  testWidgets(
    'file manager and workspace selection remain available after Codex fails',
    (tester) async {
      final manager = ServerConnectionManager();
      final controller = _ThreadListController(_MemoryStore(), manager);
      addTearDown(manager.close);
      const profile = ServerProfile(
        id: 'server',
        name: '测试服务器',
        host: 'example.test',
        username: 'root',
        authMode: AuthMode.password,
      );
      const key = AgentConnectionKey(
        profileId: 'server',
        agent: AgentKind.codex,
      );

      await tester.pumpWidget(
        ProviderScope(
          overrides: [appControllerProvider.overrideWith((ref) => controller)],
          child: MaterialApp(
            theme: buildCodexTheme(),
            home: const ThreadListScreen(),
          ),
        ),
      );
      controller.showState(
        AppUiState(
          profiles: const [profile],
          selectedProfileId: profile.id,
          connectionStates: {
            profile.id: const domain.ConnectionState(
              phase: ConnectionPhase.connected,
            ),
          },
          agentConnectionStates: {
            key: const domain.ConnectionState(phase: ConnectionPhase.failed),
          },
        ),
      );
      await tester.pump();

      final settingsButton = find.byTooltip('设置');
      final fileManagerButton = find.byKey(
        const ValueKey('thread-list-file-manager'),
      );
      expect(settingsButton, findsOneWidget);
      expect(fileManagerButton, findsOneWidget);
      expect(
        tester.getTopLeft(fileManagerButton).dx,
        greaterThan(tester.getTopLeft(settingsButton).dx),
      );

      await tester.tap(fileManagerButton);
      expect(controller.fileManagerOpened, isTrue);

      await tester.tap(settingsButton);
      await tester.pumpAndSettle();
      expect(find.text('文件管理'), findsNothing);
      expect(find.text('Codex 版本'), findsOneWidget);
      await tester.tap(find.text('选择工作目录'));
      await tester.pumpAndSettle();
      expect(controller.workspaceOpened, isTrue);
    },
  );

  for (final saved in ['', 'https://proxy.example:8080']) {
    testWidgets(
      'Codex version network and transient proxy, saved=${saved.isNotEmpty}',
      (tester) => verifyVersionNetwork(tester, saved: saved),
    );
  }

  for (final agent in [AgentKind.openCode, AgentKind.claudeCode]) {
    testWidgets('${agent.label} version menu applies only its own catalog', (
      tester,
    ) async {
      final manager = ServerConnectionManager();
      final controller = _ThreadListController(_MemoryStore(), manager);
      addTearDown(manager.close);
      final profile = ServerProfile(
        id: 'server',
        name: '测试服务器',
        host: 'example.test',
        activeAgent: agent,
        codexVersion: '0.162.0',
        openCodeVersion: '1.18.10',
        claudeCodeVersion: '2.1.292',
      );
      final selectedVersion = agent == AgentKind.openCode
          ? '1.18.11'
          : '2.1.293';
      final currentVersion = agent == AgentKind.openCode
          ? profile.openCodeVersion
          : profile.claudeCodeVersion;

      await tester.pumpWidget(
        ProviderScope(
          overrides: [appControllerProvider.overrideWith((ref) => controller)],
          child: MaterialApp(
            theme: buildCodexTheme(),
            home: const ThreadListScreen(),
          ),
        ),
      );
      controller.showState(
        AppUiState(
          profiles: [profile],
          selectedProfileId: profile.id,
          activeAgent: agent,
          connectionStates: {
            profile.id: const domain.ConnectionState(
              phase: ConnectionPhase.connected,
            ),
          },
          codexVersions: const ['0.162.1'],
          openCodeVersions: const ['1.18.11'],
          claudeCodeVersions: const ['2.1.293'],
        ),
      );
      await tester.pump();
      await tester.tap(find.byTooltip('设置'));
      await tester.pumpAndSettle();
      expect(find.text('${agent.label} 版本'), findsOneWidget);
      expect(find.text('Codex 版本'), findsNothing);
      await tester.tap(find.text('${agent.label} 版本'));
      await tester.pumpAndSettle();

      expect(controller.versionRefreshes, [agent]);
      expect(controller.versionNetworks.single, (VersionNetwork.server, null));
      expect(find.text('当前配置：${agent.label} $currentVersion'), findsOneWidget);
      expect(
        tester
            .widget<FilledButton>(find.widgetWithText(FilledButton, '应用版本'))
            .onPressed,
        isNull,
      );
      final selector = find.byKey(ValueKey('${agent.name}-version-selector'));
      await tester.tap(selector);
      await tester.pumpAndSettle();
      expect(find.text('Codex 0.162.1'), findsNothing);
      expect(
        find.text(
          agent == AgentKind.openCode
              ? 'Claude Code 2.1.293'
              : 'OpenCode 1.18.11',
        ),
        findsNothing,
      );
      await tester.tap(find.text('${agent.label} $selectedVersion').last);
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('刷新版本列表'));
      controller.showState(
        controller.state.copyWith(
          openCodeVersions: const ['1.18.12'],
          claudeCodeVersions: const ['2.1.294'],
        ),
      );
      await tester.pumpAndSettle();
      expect(controller.versionRefreshes, [agent, agent]);
      expect(tester.takeException(), isNull);
      expect(find.text('${agent.label} $selectedVersion'), findsOneWidget);
      await tester.tap(find.text('应用版本'));
      await tester.pumpAndSettle();

      expect(controller.versionChange, (profile.id, agent, selectedVersion));
      expect(find.byType(AlertDialog), findsNothing);
    });
  }

  testWidgets('pulling the thread panel reveals refresh states below search', (
    tester,
  ) async {
    final manager = ServerConnectionManager();
    final controller = _ThreadListController(_MemoryStore(), manager);
    addTearDown(manager.close);
    const profile = ServerProfile(
      id: 'server',
      name: '测试服务器',
      host: 'example.test',
      username: 'root',
      authMode: AuthMode.password,
    );
    const key = AgentConnectionKey(profileId: 'server', agent: AgentKind.codex);

    await tester.pumpWidget(
      ProviderScope(
        overrides: [appControllerProvider.overrideWith((ref) => controller)],
        child: MaterialApp(
          theme: buildCodexTheme(),
          home: const ThreadListScreen(),
        ),
      ),
    );
    controller.showState(
      AppUiState(
        profiles: const [profile],
        selectedProfileId: 'server',
        connectionStates: const {
          'server': domain.ConnectionState(phase: ConnectionPhase.connected),
        },
        agentConnectionStates: {
          key: const domain.ConnectionState(phase: ConnectionPhase.connected),
        },
        agentThreadLists: {
          key: const [AgentThread(id: 'thread', title: '短对话')],
        },
      ),
    );
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('thread-list-refresh')), findsOneWidget);
    expect(find.byType(RefreshIndicator), findsNothing);
    final searchTop = tester.getTopLeft(find.byType(TextField)).dy;
    final headerTop = tester.getTopLeft(find.text('最近任务')).dy;
    final totalTop = tester
        .getTopLeft(find.byKey(const ValueKey('thread-list-total')))
        .dy;
    controller.totalCount = 47;
    controller.showState(controller.state.copyWith());
    await tester.pump();
    expect(find.text('47'), findsOneWidget);
    final gesture = await tester.startGesture(
      tester.getCenter(find.byKey(const ValueKey('thread-list-scroll'))),
    );
    await gesture.moveBy(const Offset(0, 180));
    await tester.pump();

    expect(find.text('松开刷新'), findsOneWidget);
    expect(tester.getTopLeft(find.byType(TextField)).dy, searchTop);
    expect(tester.getTopLeft(find.text('最近任务')).dy, closeTo(headerTop, 0.1));

    controller.refreshGate = Completer<void>();
    await gesture.up();
    await tester.pump();

    expect(find.text('正在刷新'), findsOneWidget);
    expect(controller.refreshThreadsCount, 1);
    expect(controller.lastRefreshSilent, isTrue);
    expect(tester.getTopLeft(find.byType(TextField)).dy, searchTop);
    expect(tester.getTopLeft(find.text('最近任务')).dy, closeTo(headerTop, 0.1));
    expect(
      tester.getTopLeft(find.byKey(const ValueKey('thread-list-total'))).dy,
      closeTo(totalTop, 0.1),
    );

    controller.refreshGate!.complete();
    await tester.pumpAndSettle();

    expect(tester.getTopLeft(find.text('最近任务')).dy, closeTo(headerTop, 0.1));
    expect(find.text('短对话'), findsOneWidget);
  });
}
