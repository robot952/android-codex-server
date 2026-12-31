import 'dart:async';

import 'package:flutter/foundation.dart';

import '../domain/models.dart';
import '../domain/server_status.dart';
import '../ssh/server_connection_manager.dart';
import '../ssh/server_status.dart';
import '../ssh/ssh_server_client.dart';

/// Owned by the foreground details screen. Never contributes to the regular
/// server metrics poller, background service or persisted application state.
class ServerStatusMonitor extends ChangeNotifier {
  ServerStatusMonitor(
    this._connections,
    this._profile, {
    DateTime Function()? now,
  }) : _now = now ?? DateTime.now;

  final DateTime Function() _now;
  final ServerConnectionManager _connections;
  final ServerProfile _profile;
  static const interval = Duration(seconds: 2);
  static const _window = Duration(minutes: 5);
  Timer? _timer;
  int _epoch = 0;
  bool _active = false;
  bool _busy = false;
  ServerConnectionLease? _lease;
  bool _resetCounters = true;
  Duration? _elapsed;
  Duration? get elapsed => _elapsed;
  List<ServerStatus> _history = const [];
  String? _error;

  List<ServerStatus> get history => _history;
  String? get error => _error;

  void setActive(bool active) {
    if (_active == active) return;
    _active = active;
    _epoch++;
    _timer?.cancel();
    // Never derive a rate from counters spanning an invisible interval.
    _resetCounters = true;
    if (active) unawaited(refresh());
  }

  Future<void> refresh({bool full = false}) async {
    if (!_active || _busy) return;
    final epoch = _epoch;
    _timer?.cancel();
    _busy = true;
    try {
      final lease = _connections.connectedLease(_profile);
      if (lease == null) throw StateError('未连接');
      final last = _lease == lease ? _history.lastOrNull : null;
      final previous = _resetCounters ? null : last;
      final run = switch (lease.client) {
        RemoteServerScriptClient client => client.runShellScript,
        final client => client.run,
      };
      final watch = Stopwatch()..start();
      final output = await run(
        full
            ? serverStatusScript
            : serverStatusScriptFor(previous, now: _now()),
        timeout: const Duration(seconds: 10),
        maxOutputBytes: 64 * 1024,
      );
      if (_epoch != epoch) return;
      if (!_connections.isLeaseCurrent(_profile, lease)) {
        throw StateError('连接已变化');
      }
      final current = parseServerStatus(
        output,
        previous: previous,
        sampledAt: _now(),
      );
      final oldest = current.sampledAt.subtract(_window);
      // Keep a hard limit even if the phone's wall clock changes.
      _history = [
        if (last != null && current.uptime! >= last.uptime!)
          for (final item in _history.skip(
            _history.length > 150 ? _history.length - 150 : 0,
          ))
            if (!item.sampledAt.isBefore(oldest) &&
                !item.sampledAt.isAfter(current.sampledAt))
              item,
        current,
      ];
      _lease = lease;
      _resetCounters = false;
      _elapsed = watch.elapsed;
      _error = null;
    } on FormatException {
      if (epoch == _epoch) _error = '未读到有效的 Linux 状态，请检查服务器系统和读取权限。';
    } catch (_) {
      if (epoch == _epoch) _error = '服务器状态更新失败，稍后自动重试。';
    } finally {
      _busy = false;
      if (_active) {
        if (epoch != _epoch) {
          // Resumed while an earlier SSH exec was still draining.
          unawaited(refresh());
        } else {
          _timer = Timer(
            _error == null ? interval : const Duration(seconds: 10),
            refresh,
          );
          notifyListeners();
        }
      }
    }
  }

  @override
  void dispose() {
    setActive(false);
    super.dispose();
  }
}
