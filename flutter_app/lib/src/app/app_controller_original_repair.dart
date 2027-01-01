part of 'app_controller.dart';

extension _OriginalThreadRepair on AppController {
  String? get _originalRepairBlockReason {
    if (!canRepairActiveThread) return '请先打开空闲且可写的 Codex 主会话';
    final key = AgentConnectionKey(
      profileId: state.selectedProfileId!,
      agent: AgentKind.codex,
    );
    if (!_agents.supportsOriginalRepair(key)) {
      return '原会话操作仅支持本应用独立启动的 Codex 连接';
    }
    if (_repairingCodexConnections.contains(key) || _otherWorkPending(key)) {
      return '此 Codex 连接还有任务、审批或排队消息，请处理完再试';
    }
    return null;
  }

  String? get _historyRepairBlockReason {
    final basic = _originalRepairBlockReason;
    if (basic != null) return basic;
    final host = _connections.client(state.selectedProfileId!);
    if (host is! RemoteServerScriptClient || host is WindowsLocalServerClient) {
      return '原地修复和恢复备份需要支持脚本的 Linux 服务器';
    }
    return null;
  }

  bool _otherWorkPending(AgentConnectionKey key) =>
      _pendingApprovalsByThread[key]?.values.any((q) => q.isNotEmpty) == true ||
      _messageQueues.values.any(
        (q) => q.key == key && (q.items.isNotEmpty || q.dispatch != null),
      ) ||
      state.agentThreadLists[key]?.any(
            (t) =>
                t.id != state.activeThread?.id &&
                !t.isExternallyOwned &&
                _threadIsRunning(t),
          ) ==
          true;

  // Use a new Codex process, not a fresh SSH connection or a fork. The latter
  // inherits the old checkpoint, and unsubscribe alone can leave a writer.
  Future<String?> _repairOriginalThread(String? action) async {
    if (!mounted || state.submitting) return null;
    final block = action == null
        ? _originalRepairBlockReason
        : _historyRepairBlockReason;
    if (block != null) {
      state = state.copyWith(error: block);
      return null;
    }
    final source = state.activeThread!;
    final profile = state.profiles.firstWhereOrNull(
      (p) => p.id == state.selectedProfileId,
    );
    if (profile == null) return null;
    final lease = _connections.connectedLease(profile);
    if (lease == null) return null;
    final key = AgentConnectionKey(
      profileId: profile.id,
      agent: AgentKind.codex,
    );
    final generation = _agents.generation(key);
    final remote = _agents.remoteGeneration(key);
    final navigation = _sessionNavigationGenerations[key] ?? 0;
    bool onSource() =>
        _isCurrentSessionNavigation(key, navigation, source.id) &&
        state.screen == AppScreen.work;
    bool sameHost() => mounted && _connections.isLeaseCurrent(profile, lease);
    void checkCurrent() {
      if (!onSource() ||
          !sameHost() ||
          !_agents.isCurrentGeneration(key, generation) ||
          _agents.remoteGeneration(key) != remote ||
          !_repairSourceReady ||
          _otherWorkPending(key)) {
        throw const _RepairFailure('会话或连接已变化，请核对后再操作');
      }
    }

    if (!_beginThreadMutation(key, source.id)) return null;
    var restarting = false;
    String? result;
    try {
      final helper = action == null ? null : await _loadRepairHelper();
      checkCurrent();
      final info = await _agents.inspectRepairThread(key, source.id);
      checkCurrent();
      if (info.cwd.isEmpty || info.cwd != source.cwd) {
        throw const _RepairFailure('无法核对原会话工作目录，已取消操作');
      }
      final script = helper == null
          ? null
          : _repairCommand(helper, source.id, action!, info.path);
      _flushPendingDraft();
      _cacheActiveThreadSession(key, expectedThreadId: source.id);
      _liveThreadSnapshots.remove(
        threadPreferenceKey(profile.id, key.agent, source.id),
      );
      restarting = true;
      _repairingCodexConnections.add(key);
      state = state.copyWith(loading: true);
      await _agents.disconnect(profile.id, agent: key.agent);
      if (!sameHost() || !_agents.isCurrentGeneration(key, generation + 1)) {
        throw const _RepairFailure('连接已变化，已取消操作');
      }
      if (script != null &&
          onSource() &&
          !state.isThreadReadOnly &&
          !_otherWorkPending(key)) {
        // Never retry an uncertain write. The only response accepted here
        // is a fixed status, never JSONL, a remote exception or a path.
        try {
          result =
              (await (lease.client as RemoteServerScriptClient).runShellScript(
                script,
                timeout: const Duration(seconds: 45),
                maxOutputBytes: 1024,
              )).trim();
        } catch (_) {
          result = 'unknown';
        }
      }
      if (!sameHost() || !_agents.isCurrentGeneration(key, generation + 1)) {
        throw const _RepairFailure('连接已变化，请重新打开原会话核对结果');
      }
      await _agents.connect(profile, key.agent);
      if (!onSource() || !sameHost()) return null;
      // Even a refused repair released our writer. Reattach using a fresh
      // resume, retaining history pagination, local notices and drafts.
      var resumed = false;
      await _resumeThread(
        key,
        profile,
        source,
        _threadCaches.putIfAbsent(key, ThreadSessionCache.new),
        navigationGeneration: navigation,
        targetScreen: AppScreen.work,
        activeAgentName: null,
        subAgentBackNavigation: false,
        initialSnapshot: null,
        onResumed: () => resumed = true,
        onResumeFailure: (_) => true,
      );
      if (!onSource()) return null;
      if (!resumed ||
          !sameHost() ||
          !_isHostAndAgentConnected(key) ||
          state.isThreadReadOnly ||
          state.activeThread?.cwd != info.cwd) {
        throw _RepairFailure(_reopenFailure(result));
      }
      if (action == null) return '已重新连接原会话，历史保持不变。请手动发送下一条消息。';
      if (action == 'repair' && result == 'repaired') {
        return '已备份并解除旧压缩响应的关联，已重新打开原会话。请手动发送验证。';
      }
      if (action == 'restore' && result == 'restored') {
        return '已恢复修复前的备份，已重新打开原会话。';
      }
      throw _RepairFailure(_repairStatusMessage(result));
    } catch (error) {
      if (onSource()) {
        final message = switch (error) {
          _RepairFailure(:final message) => message,
          _ when restarting => _reopenFailure(result),
          StateError(:final message)
              when message.startsWith('此 Codex 连接还有任务') =>
            '此 Codex 连接还有任务或待处理请求，请等待结束后重试',
          _ => '无法确认原会话可安全重连。请重新打开已保存的主会话，或选择新建对话恢复。',
        };
        state = state.copyWith(error: message);
      }
      return null;
    } finally {
      _repairingCodexConnections.remove(key);
      // Back to servers retains the old active thread. Clear its progress
      // flags without applying a late result to the next conversation.
      if (onSource() ||
          (mounted &&
              state.screen == AppScreen.servers &&
              _isActiveThread(key, source.id) &&
              state.submitting)) {
        if (restarting && state.loading) state = state.copyWith(loading: false);
        _finishThreadMutation(key, source.id);
      } else {
        _threadMutationLanes.remove(key);
      }
      if (restarting && _connectionNeedsRecovery(profile.id)) {
        _scheduleConnectionRecovery(
          profile.id,
          source: 'original_thread_repair',
        );
      }
    }
  }
}

Future<String> _loadRepairHelper() async => (await Future.wait([
  rootBundle.loadString('assets/codex-thread-rebuild.py'),
  rootBundle.loadString('assets/codex-thread-repair.py'),
])).join('\n');

String _repairCommand(String helper, String id, String action, String path) {
  if (!RegExp(r'^[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}$').hasMatch(id) ||
      !path.startsWith('/') ||
      !path.endsWith('-$id.jsonl') ||
      path.contains(RegExp(r'[\x00-\x1f]'))) {
    throw const _RepairFailure('无法确认原会话文件，已取消操作');
  }
  return '''
if [ "\$(uname -s)" != Linux ] || ! command -v python3 >/dev/null 2>&1; then
  echo unsupported
  exit 0
fi
python3 -I - ${shellQuote(id)} ${shellQuote(action)} ${shellQuote(path)} <<'CODEX_REPAIR_PY'
$helper
CODEX_REPAIR_PY
''';
}

String _reopenFailure(String? result) => switch (result) {
  'repaired' => '已备份并修改压缩记录，但未能重新打开。请重连后核对，新增历史前可恢复上次备份。',
  'restored' => '已恢复备份，但未能重新打开，请重新连接并核对原会话。',
  null => '无法重新打开原会话，请检查 Codex 连接后再试',
  _ => '未能重新打开原会话，请重连后核对操作结果',
};

String _repairStatusMessage(String? status) => switch (status) {
  'busy' => '其他进程仍在写入此会话，未修改历史。请等待写入结束后再试。',
  'no_checkpoint' => '未找到可解除关联的压缩记录。可尝试重新连接或新建对话恢复。',
  'already_repaired' => '当前记录已修复，无需重复操作。',
  'no_backup' => '未找到这个会话的修复备份',
  'conflict' => '历史已有变化或备份校验不一致，已停止操作以避免覆盖消息。',
  'not_found' || 'ambiguous' || 'unsafe' => '无法安全定位唯一的会话文件，请检查 Codex 存储目录和权限。',
  'too_large' => '会话文件超过 64 MiB，建议新建对话恢复。',
  'unsupported' => '需要 Linux、Python 3 和支持的 Codex 文字压缩格式。可使用新建对话恢复。',
  _ => '未能确认操作结果，请先核对原会话和备份，避免重复操作。',
};
