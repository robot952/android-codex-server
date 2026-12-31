import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../app/app_controller.dart';
import '../domain/models.dart';
import '../ssh/server_connection_manager.dart';

/// A foreground-only child route of the server status page. No timers or
/// process / inventory data outlive the page that requested them.
class ServerDetailScreen<T extends Object> extends ConsumerStatefulWidget {
  const ServerDetailScreen({
    super.key,
    required this.profile,
    required this.title,
    required this.read,
    required this.builder,
  });

  final ServerProfile profile;
  final String title;
  final Future<T> Function(ServerConnectionLease lease, T? previous) read;
  final Widget Function(BuildContext context, ServerDetailState<T> page)
  builder;

  @override
  ServerDetailState<T> createState() => ServerDetailState<T>();
}

class ServerDetailState<T extends Object>
    extends ConsumerState<ServerDetailScreen<T>>
    with WidgetsBindingObserver {
  T? get snapshot => _snapshot;
  bool get loading => _busy || (_needsLoad && _connected);
  String? get error => _connected ? _error : '连接已断开，等待重新连接。';
  int get intervalSeconds => _interval;

  void setInterval(int seconds) {
    setState(() => _interval = seconds);
    _schedule();
  }

  ServerConnectionManager get _connections =>
      ref.read(serverConnectionManagerProvider);
  ServerConnectionLease? _lease;
  T? _snapshot;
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
        if (_active && _needsLoad) unawaited(refresh());
      });
      WidgetsBinding.instance.ensureVisualUpdate();
    } else if (_interval > 0) {
      _timer = Timer(Duration(seconds: _interval), refresh);
    }
  }

  Future<void> refresh() async {
    if (!_active || _busy) return;
    final generation = _generation;
    _timer?.cancel();
    _needsLoad = false;
    setState(() => _busy = true);
    try {
      final lease = _connections.connectedLease(widget.profile);
      if (lease == null) throw StateError('未连接');
      final snapshot = await widget.read(
        lease,
        lease == _lease ? _snapshot : null,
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
        _error = '无法读取${widget.title}，请检查 Linux 主机连接和权限后刷新。';
      }
    } finally {
      if (mounted) {
        setState(() => _busy = false);
        _schedule();
      }
    }
  }

  /// Only a foreground page may act on the original snapshot and SSH lease.
  Future<void> runAction({
    required bool Function(T snapshot) accepts,
    required Future<String> Function(ServerConnectionLease lease) send,
  }) async {
    final lease = _lease;
    final state = ref.read(appControllerProvider);
    if (!_foreground ||
        _busy ||
        !_connected ||
        state.screen != AppScreen.serverStatus ||
        state.selectedProfileId != widget.profile.id ||
        ModalRoute.of(context)?.isCurrent != true ||
        _snapshot == null ||
        !accepts(_snapshot!) ||
        lease == null ||
        !_connections.isLeaseCurrent(widget.profile, lease)) {
      _notice('连接或${widget.title}状态已变化，请刷新后重新选择。');
      return;
    }
    final generation = _generation;
    _timer?.cancel();
    setState(() => _busy = true);
    try {
      final message = await send(lease);
      if (!mounted || generation != _generation) return;
      if (!_connections.isLeaseCurrent(widget.profile, lease)) {
        _notice('连接已变化，请刷新确认${widget.title}状态。');
      } else {
        _notice(message);
      }
    } catch (_) {
      if (mounted && generation == _generation) {
        _notice('未能确认发送结果，请检查${widget.title}状态。');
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
    return widget.builder(context, this);
  }
}
