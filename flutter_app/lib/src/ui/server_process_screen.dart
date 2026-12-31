import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../app/app_controller.dart';
import '../domain/models.dart';
import '../domain/server_process.dart';
import '../ssh/server_connection_manager.dart';
import '../ssh/server_process.dart';
import 'server_process_view.dart';

class ServerProcessScreen extends ConsumerStatefulWidget {
  const ServerProcessScreen({super.key, required this.profile});
  final ServerProfile profile;

  @override
  ConsumerState<ServerProcessScreen> createState() =>
      _ServerProcessScreenState();
}

class _ServerProcessScreenState extends ConsumerState<ServerProcessScreen>
    with WidgetsBindingObserver {
  ServerConnectionManager get _connections =>
      ref.read(serverConnectionManagerProvider);
  ServerConnectionLease? _lease;
  ServerProcessSnapshot? _snapshot;
  String? _error;
  int _interval = 0;
  Timer? _timer;
  bool _busy = false;
  bool _foreground = true;
  bool _visible = false;
  bool _needsLoad = true;
  bool _connected = false;
  int _generation = 0;

  bool get _active =>
      mounted &&
      _foreground &&
      _connected &&
      _visible &&
      ModalRoute.of(context)?.isCurrent == true;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _foreground =
        (WidgetsBinding.instance.lifecycleState ?? AppLifecycleState.resumed) ==
        AppLifecycleState.resumed;
  }

  void _invalidate() {
    _generation++;
    _timer?.cancel();
    _needsLoad = true;
    _lease = null;
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _foreground = state == AppLifecycleState.resumed;
    if (!_foreground) {
      _invalidate();
    } else {
      _schedule();
    }
  }

  @override
  void dispose() {
    _invalidate();
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  void _schedule() {
    _timer?.cancel();
    if (!_active || _busy) return;
    if (_needsLoad) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (_active && _needsLoad) unawaited(_refresh());
      });
      WidgetsBinding.instance.ensureVisualUpdate();
    } else if (_interval > 0) {
      _timer = Timer(Duration(seconds: _interval), _refresh);
    }
  }

  Future<void> _refresh() async {
    if (!_active || _busy) return;
    final generation = _generation;
    _timer?.cancel();
    _needsLoad = false;
    setState(() => _busy = true);
    try {
      final lease = _connections.connectedLease(widget.profile);
      if (lease == null) throw StateError('未连接');
      final snapshot = await readServerProcesses(
        lease,
        previous: lease == _lease ? _snapshot : null,
      );
      if (!mounted || _generation != generation) return;
      if (!_connections.isLeaseCurrent(widget.profile, lease)) {
        throw StateError('连接已变化');
      }
      _snapshot = snapshot;
      _lease = lease;
      _error = null;
    } catch (_) {
      if (mounted && _generation == generation) {
        _error = '无法读取进程，请检查 Linux 主机连接和权限后刷新。';
      }
    } finally {
      if (mounted) {
        setState(() => _busy = false);
        _schedule();
      }
    }
  }

  Future<void> _signal(ServerProcessInfo target, ProcessSignal signal) async {
    final lease = _lease;
    final state = ref.read(appControllerProvider);
    if (!_foreground ||
        _busy ||
        !_connected ||
        !target.canSignal ||
        state.screen != AppScreen.serverStatus ||
        state.selectedProfileId != widget.profile.id ||
        ModalRoute.of(context)?.isCurrent != true ||
        !(_snapshot?.processes.contains(target) ?? false) ||
        lease == null ||
        !_connections.isLeaseCurrent(widget.profile, lease)) {
      _notice('连接或进程状态已变化，请刷新后重新选择。');
      return;
    }
    final generation = _generation;
    _timer?.cancel();
    setState(() => _busy = true);
    try {
      final result = await sendProcessSignal(lease, target, signal);
      if (!mounted || generation != _generation) return;
      if (!_connections.isLeaseCurrent(widget.profile, lease)) {
        _notice('连接已变化，请刷新确认进程状态。');
      } else {
        _notice(switch (result) {
          ProcessSignalResult.sent =>
            '已向 ${target.name} (${target.pid}) 发送 SIG${signal.name.toUpperCase()}',
          ProcessSignalResult.stale => '该进程已退出或 PID 已被复用，未发送信号。',
          ProcessSignalResult.denied => '当前 SSH 用户无权操作该进程。',
          ProcessSignalResult.failed => '未能确认发送结果，请检查进程状态。',
        });
      }
    } catch (_) {
      if (mounted && generation == _generation) {
        _notice('未能确认发送结果，请检查进程状态。');
      }
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
          _needsLoad = true;
        });
        _schedule();
      }
    }
  }

  void _notice(String text) {
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(text)));
  }

  @override
  Widget build(BuildContext context) {
    final (sameProfile, connected) = ref.watch(
      appControllerProvider.select(
        (s) => (
          s.screen == AppScreen.serverStatus &&
              s.selectedProfileId == widget.profile.id &&
              s.profiles.any(
                (p) =>
                    p.id == widget.profile.id &&
                    p.hasSameConnectionIdentity(widget.profile),
              ),
          s.connectionStates[widget.profile.id]?.phase ==
              ConnectionPhase.connected,
        ),
      ),
    );
    final visible = ModalRoute.isCurrentOf(context) == true;
    if (!sameProfile) {
      _connected = false;
      _visible = false;
      _invalidate();
      final route = ModalRoute.of(context);
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || route == null || !route.isActive) return;
        final navigator = Navigator.of(context);
        navigator.popUntil((r) => r == route);
        navigator.pop();
      });
      return const SizedBox.shrink();
    }
    if (connected != _connected || visible != _visible) {
      _connected = connected;
      _visible = visible;
      if (!connected) _invalidate();
      // A menu or a confirmation sheet suspends polling without changing
      // the selected snapshot or refreshing underneath the dialog.
      _schedule();
    }
    return ServerProcessView(
      hostName: widget.profile.name,
      snapshot: _snapshot,
      error: connected ? _error : '连接已断开，等待重新连接。',
      loading: _busy || (_needsLoad && connected),
      intervalSeconds: _interval,
      onIntervalChanged: (value) {
        setState(() => _interval = value);
        _schedule();
      },
      onRefresh: _refresh,
      onSignal: _signal,
      onBack: () => Navigator.pop(context),
    );
  }
}
