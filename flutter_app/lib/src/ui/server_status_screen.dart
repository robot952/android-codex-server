import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../app/app_controller.dart';
import '../app/server_status_monitor.dart';
import '../domain/models.dart';
import '../domain/server_status.dart';
import '../domain/server_storage.dart';
import '../domain/server_system.dart';
import '../ssh/server_storage.dart';
import '../ssh/server_system.dart';
import 'server_detail_screen.dart';
import 'server_process_screen.dart';
import 'server_status_charts.dart';
import 'server_status_sections.dart';
import 'server_status_share.dart';
import 'server_storage_view.dart';
import 'server_system_view.dart';
import 'theme.dart';

class ServerStatusScreen extends ConsumerWidget {
  const ServerStatusScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final (profile, connected, inServerStatus) = ref.watch(
      appControllerProvider.select((state) {
        final id = state.selectedProfileId;
        return (
          state.profiles.where((p) => p.id == id).firstOrNull,
          state.connectionStates[id]?.phase == ConnectionPhase.connected,
          state.screen == AppScreen.serverStatus &&
              state.remoteSetup == null &&
              !state.agentSettingsVisible &&
              !state.workspacePickerVisible,
        );
      }),
    );
    // AnimatedSwitcher keeps the outgoing page mounted during its fade.
    if (profile == null) return const SizedBox.shrink();
    return _StatusView(
      key: ValueKey(profile.id),
      profile: profile,
      connected: connected,
      // Detail routes and sheets cover the overview but share its sampling
      // session. Only leaving server status should end it during navigation.
      inServerStatus: inServerStatus,
      onBack: ref.read(appControllerProvider.notifier).closeServerStatus,
    );
  }
}

class _StatusView extends ConsumerStatefulWidget {
  const _StatusView({
    super.key,
    required this.profile,
    required this.connected,
    required this.inServerStatus,
    required this.onBack,
  });

  final ServerProfile profile;
  final bool connected;
  final bool inServerStatus;
  final VoidCallback onBack;

  @override
  ConsumerState<_StatusView> createState() => _StatusViewState();
}

class _StatusViewState extends ConsumerState<_StatusView>
    with WidgetsBindingObserver {
  late ServerStatusMonitor _monitor;
  bool _foreground = true;

  @override
  void initState() {
    super.initState();
    final binding = WidgetsBinding.instance;
    binding.addObserver(this);
    _foreground =
        (binding.lifecycleState ?? AppLifecycleState.resumed) ==
        AppLifecycleState.resumed;
    _createMonitor();
  }

  void _createMonitor() {
    _monitor = ServerStatusMonitor(
      ref.read(serverConnectionManagerProvider),
      widget.profile,
    );
    _sync();
  }

  void _sync() => _monitor.setActive(
    _foreground && widget.inServerStatus && widget.connected,
  );

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _foreground = state == AppLifecycleState.resumed;
    _sync();
  }

  @override
  void didUpdateWidget(_StatusView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!oldWidget.profile.hasSameConnectionIdentity(widget.profile)) {
      _monitor.dispose();
      _createMonitor();
    } else {
      _sync();
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _monitor.dispose();
    super.dispose();
  }

  Future<void> _refresh() => _monitor.refresh(full: true);

  void _open(Widget screen) {
    if (!widget.inServerStatus || ModalRoute.of(context)?.isCurrent != true) {
      return;
    }
    Navigator.of(context).push<void>(MaterialPageRoute(builder: (_) => screen));
  }

  void _openStorage() {
    final profile = widget.profile;
    _open(
      ServerDetailScreen<ServerStorageSnapshot>(
        profile: profile,
        title: '存储',
        read: (lease, _) => readServerStorage(lease),
        builder: (context, page) => ServerStorageView(
          hostName: profile.name,
          snapshot: page.snapshot,
          loading: page.loading,
          error: page.error,
          intervalSeconds: page.intervalSeconds,
          onIntervalChanged: page.setInterval,
          onRefresh: page.refresh,
          onBack: () => Navigator.pop(context),
        ),
      ),
    );
  }

  void _openSystem(ServerSystemKind kind, String? filter) {
    final profile = widget.profile;
    _open(
      ServerDetailScreen<ServerSystemSnapshot>(
        profile: profile,
        title: switch (kind) {
          ServerSystemKind.jobs => '定时任务',
          ServerSystemKind.services => '服务',
          ServerSystemKind.accounts => '用户与组',
        },
        read: (lease, _) => readServerSystem(lease, kind),
        builder: (context, page) => ServerSystemView(
          kind: kind,
          hostName: profile.name,
          initialFilter: filter,
          snapshot: page.snapshot,
          loading: page.loading,
          error: page.error,
          intervalSeconds: page.intervalSeconds,
          onIntervalChanged: page.setInterval,
          onRefresh: page.refresh,
          onBack: () => Navigator.pop(context),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    // An opaque detail page mutes the covered route. Skip rebuilding its
    // charts until it becomes visible again, without stopping the monitor.
    final Listenable updates = TickerMode.valuesOf(context).enabled
        ? _monitor
        : kAlwaysDismissedAnimation;
    return Scaffold(
      appBar: AppBar(
        leading: BackButton(onPressed: widget.onBack),
        title: Text(
          widget.profile.name,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
        ),
        actions: [
          ListenableBuilder(
            listenable: updates,
            builder: (context, _) => IconButton(
              tooltip: '分享状态卡片',
              onPressed: _monitor.history.isEmpty
                  ? null
                  : () => showServerStatusShare(context, _monitor.history),
              icon: const Icon(Icons.ios_share_outlined),
            ),
          ),
          IconButton(
            tooltip: '刷新服务器状态',
            onPressed: widget.connected ? _refresh : null,
            icon: const Icon(Icons.refresh_rounded),
          ),
        ],
      ),
      body: SafeArea(
        top: false,
        child: ListenableBuilder(
          listenable: updates,
          builder: (context, _) {
            final status = _monitor.history.lastOrNull;
            final error = widget.connected
                ? _monitor.error
                : '服务器连接已断开，等待重新连接。';
            if (status == null && error == null) {
              return const Center(
                child: CircularProgressIndicator(strokeWidth: 2),
              );
            }
            return RefreshIndicator(
              onRefresh: _refresh,
              child: ListView(
                physics: const AlwaysScrollableScrollPhysics(),
                padding: const EdgeInsets.fromLTRB(14, 0, 14, 28),
                children: [
                  if (error != null)
                    Padding(
                      padding: const EdgeInsets.only(top: 8, bottom: 14),
                      child: Text(
                        error,
                        style: const TextStyle(color: codexAmber),
                      ),
                    ),
                  if (status != null) ...[
                    _Header(
                      status: status,
                      stale: error != null,
                      elapsed: _monitor.elapsed,
                    ),
                    ServerStatusCharts(history: _monitor.history),
                    ...serverStatusSections(
                      context,
                      status,
                      elapsed: error == null ? _monitor.elapsed : null,
                      onProcesses: () =>
                          _open(ServerProcessScreen(profile: widget.profile)),
                      onStorage: _openStorage,
                      onSystem: _openSystem,
                    ),
                  ],
                ],
              ),
            );
          },
        ),
      ),
    );
  }
}

class _Header extends StatelessWidget {
  const _Header({
    required this.status,
    required this.stale,
    required this.elapsed,
  });

  final ServerStatus status;
  final bool stale;
  final Duration? elapsed;

  @override
  Widget build(BuildContext context) {
    final t = status.sampledAt.toLocal();
    final time = [
      t.hour,
      t.minute,
      t.second,
    ].map((v) => v.toString().padLeft(2, '0')).join(':');
    final up = status.uptime;
    return Padding(
      padding: const EdgeInsets.fromLTRB(2, 0, 2, 14),
      child: Wrap(
        spacing: 10,
        runSpacing: 4,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                Icons.circle,
                size: 7,
                color: stale ? codexAmber : codexGreen,
              ),
              const SizedBox(width: 5),
              Text(
                stale ? '上次更新 $time' : 'SSH · $time',
                style: Theme.of(context).textTheme.bodySmall,
              ),
            ],
          ),
          if (elapsed != null && !stale)
            Text(
              '采样 ${elapsed!.inMilliseconds} ms',
              style: Theme.of(context).textTheme.bodySmall,
            ),
          if (status.os != null)
            Text(status.os!, style: Theme.of(context).textTheme.bodySmall),
          if (up != null)
            Text(
              '已运行 ${up.inDays} 天 ${up.inHours % 24} 时 ${up.inMinutes % 60} 分',
              style: Theme.of(context).textTheme.bodySmall,
            ),
        ],
      ),
    );
  }
}
