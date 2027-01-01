import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart' show rootBundle;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:synchronized/synchronized.dart';

import '../agent/agent_connection_manager.dart';
import '../agent/codex_agent_client.dart';
import '../agent/codex_config_notice.dart';
import '../agent/codex_global_settings.dart';
import '../agent/codex_version_catalog.dart';
import '../agent/npm_version_catalog.dart';
import '../agent/open_code_bootstrap.dart';
import '../agent/claude_code_bootstrap.dart';
import '../agent/codex_event_reducer.dart';
import '../agent/codex_protocol.dart';
import '../agent/codex_turn_notice.dart';
import '../agent/remote_agent_client.dart';
import '../agent/remote_bootstrap.dart';
import '../agent/remote_version_catalog.dart';
import '../agent/resume_notification_buffer.dart';
import '../agent/thread_session_cache.dart';
import '../agent/thread_title.dart';
import '../domain/model_catalog.dart';
import '../domain/conversation_deep_link.dart';
import '../domain/models.dart';
import '../domain/thread_ordering.dart';
import '../domain/async_question_reply.dart';
import 'fork_thread_title.dart';
import 'older_timeline_merge.dart';
import 'profile_scoped_back_stack.dart';
import 'request_usage_controller.dart';
import 'thread_markdown_export.dart';
import '../persistence/profile_store.dart';
import '../persistence/thread_list_cache_store.dart';
import '../persistence/thread_snapshot_store.dart';
import '../platform/background_connection_bridge.dart';
import '../platform/diagnostic_logger.dart';
import '../platform/diagnostic_timing.dart';
import '../platform/local_linux_manager.dart';
import '../platform/turn_completion_notifications.dart';
import '../platform/windows_local_server_client.dart';
import '../ssh/server_connection_manager.dart';
import '../ssh/ssh_server_client.dart';
import '../ssh/terminal_manager.dart';
import '../ui/work_content.dart' show normalizeTimelineEntriesForDisplay;

part 'app_controller_message_queue.dart';
part 'app_controller_history_edit.dart';
part 'app_controller_thread_repair.dart';
part 'app_controller_original_repair.dart';
part 'app_controller_thread_title.dart';

typedef VersionCatalogState = ({
  List<String> versions,
  bool loading,
  String? error,
});

final profileStoreProvider = Provider<ProfileStore>((ref) {
  return SecureProfileStore();
});

final threadSnapshotStoreProvider = Provider<ThreadSnapshotStore>(
  (ref) => EncryptedThreadSnapshotStore(),
);

final threadListCacheStoreProvider = Provider<ThreadListCacheStore>(
  (ref) => SharedPreferencesThreadListCacheStore(),
);

final serverConnectionManagerProvider = Provider<ServerConnectionManager>((
  ref,
) {
  final manager = ServerConnectionManager(
    profiledClientFactory: (profile) =>
        Platform.isWindows && isLocalWindowsProfile(profile)
        ? WindowsLocalServerClient()
        : DartSshServerClient(),
  );
  ref.onDispose(() => unawaited(manager.close()));
  return manager;
});

final terminalManagerProvider = Provider<TerminalManager>((ref) {
  final manager = TerminalManager(ref.watch(serverConnectionManagerProvider));
  ref.onDispose(() => unawaited(manager.close()));
  return manager;
});

final agentConnectionManagerProvider = Provider<AgentConnectionManager>((ref) {
  final manager = AgentConnectionManager(
    ref.watch(serverConnectionManagerProvider),
  );
  ref.onDispose(() => unawaited(manager.close()));
  return manager;
});

final appControllerProvider = StateNotifierProvider<AppController, AppUiState>((
  ref,
) {
  return AppController(
    ref.watch(profileStoreProvider),
    ref.watch(serverConnectionManagerProvider),
    ref.watch(agentConnectionManagerProvider),
    ref.watch(diagnosticLoggerProvider),
    null,
    ref.watch(backgroundRestoreIntentProvider),
    ref.watch(localLinuxControllerProvider.notifier),
    null,
    ref.watch(threadSnapshotStoreProvider),
    null,
    null,
    ref.watch(requestUsageProvider.notifier),
    ref.watch(threadListCacheStoreProvider),
  );
});

final diagnosticLoggerProvider = Provider<DiagnosticLogger>((ref) {
  return DiagnosticLogger.instance;
});

final backgroundRestoreIntentProvider = Provider<BackgroundConnectionIntent>((
  ref,
) {
  return const BackgroundConnectionIntent();
});

class AppController extends StateNotifier<AppUiState> {
  AppController(
    this._store,
    this._connections, [
    AgentConnectionManager? agentConnections,
    DiagnosticLogger? diagnosticLogger,
    List<Duration>? reconnectDelays,
    BackgroundConnectionIntent? backgroundRestoreIntent,
    LocalLinuxRuntime? localLinuxRuntime,
    CodexVersionCatalog? codexVersionCatalog,
    ThreadSnapshotStore? threadSnapshotStore,
    OpenCodeVersionCatalog? openCodeVersionCatalog,
    ClaudeCodeVersionCatalog? claudeCodeVersionCatalog,
    RequestUsageController? requestUsageController,
    ThreadListCacheStore? threadListCacheStore,
  ]) : _agents = agentConnections ?? AgentConnectionManager(_connections),
       _diagnostics = diagnosticLogger ?? DiagnosticLogger.instance,
       _reconnectDelays = List<Duration>.unmodifiable(
         reconnectDelays ?? _defaultReconnectDelays,
       ),
       _backgroundRestoreIntent =
           backgroundRestoreIntent ?? const BackgroundConnectionIntent(),
       _localLinuxRuntime =
           localLinuxRuntime ?? const UnsupportedLocalLinuxRuntime(),
       _codexVersionCatalog =
           codexVersionCatalog ?? const CodexVersionCatalog(),
       _openCodeVersionCatalog =
           openCodeVersionCatalog ?? const OpenCodeVersionCatalog(),
       _claudeCodeVersionCatalog =
           claudeCodeVersionCatalog ?? const ClaudeCodeVersionCatalog(),
       _ownsAgentConnections = agentConnections == null,
       _threadSnapshotStore =
           threadSnapshotStore ?? const NoopThreadSnapshotStore(),
       _requestUsage = requestUsageController,
       _threadListCacheStore =
           threadListCacheStore ?? const NoopThreadListCacheStore(),
       super(const AppUiState(loading: true)) {
    _connectionSubscription = _connections.stateChanges.listen(
      _applyConnectionStates,
    );
    _serverMetricsSubscription = _connections.serverMetricChanges.listen(
      _applyServerMetrics,
    );
    _agentConnectionSubscription = _agents.stateChanges.listen(
      _applyAgentConnectionStates,
    );
    _agentEventSubscription = _agents.events.listen(_applyAgentEvent);
    _initialization = _initialize();
    unawaited(_initialization);
    unawaited(_syncDiagnosticMode());
  }

  final ProfileStore _store;
  final ServerConnectionManager _connections;
  final AgentConnectionManager _agents;
  final DiagnosticLogger _diagnostics;
  final List<Duration> _reconnectDelays;
  final BackgroundConnectionIntent _backgroundRestoreIntent;
  final LocalLinuxRuntime _localLinuxRuntime;
  final CodexVersionCatalog _codexVersionCatalog;
  final OpenCodeVersionCatalog _openCodeVersionCatalog;
  final ClaudeCodeVersionCatalog _claudeCodeVersionCatalog;
  final bool _ownsAgentConnections;
  final ThreadSnapshotStore _threadSnapshotStore;
  final RequestUsageController? _requestUsage;
  final ThreadListCacheStore _threadListCacheStore;
  final LinkedHashMap<String, (int, int?, int, int?)> _liveThreadSnapshots =
      LinkedHashMap();
  late final StreamSubscription<Map<String, ConnectionState>>
  _connectionSubscription;
  late final StreamSubscription<Map<String, ServerMetrics>>
  _serverMetricsSubscription;
  late final StreamSubscription<Map<AgentConnectionKey, ConnectionState>>
  _agentConnectionSubscription;
  late final StreamSubscription<AgentEventEnvelope> _agentEventSubscription;
  late final Future<void> _initialization;
  bool _openingConversationLink = false;
  final Lock _persistenceLock = Lock();
  final Map<String, Lock> _versionChangeLocks = {};
  final Map<AgentConnectionKey, int> _versionChangeRevisions = {};
  final Map<AgentKind, ({String profileId, Object? request})> _versionQueries =
      {};
  final StreamController<TurnCompletion> _turnCompletionController =
      StreamController<TurnCompletion>.broadcast(sync: true);
  final _configNotices = StreamController<String>.broadcast(sync: true);
  final Map<String, String> _pendingConfigNoticeDigests = {};
  final TurnCompletionDeduplicator _turnCompletionDeduplicator =
      TurnCompletionDeduplicator();
  // Coalesce completion echoes by lane, connection epoch and thread. Keep
  // waiting events bounded, even if a server stops answering metadata reads.
  final Map<
    (AgentConnectionKey, String, int, int?),
    Map<String, TurnCompletion>
  >
  _pendingCompletionChecks = {};
  final SubAgentThreadRegistry _subAgentThreadRegistry =
      SubAgentThreadRegistry();
  final LinkedHashMap<String, _SubAgentTurnState> _subAgentTurns =
      LinkedHashMap();
  final LinkedHashMap<String, Set<String>> _inheritedSubAgentTurns =
      LinkedHashMap();
  final LinkedHashMap<String, String> _subAgentParents = LinkedHashMap();
  final Map<AgentConnectionKey, Future<void>> _agentLoadRequests = {};
  final Map<AgentConnectionKey, (int, Future<void>)> _modelLoadRequests = {};
  final Map<AgentConnectionKey, (String, int)> _threadTotals = {};
  final Map<AgentConnectionKey, DateTime> _lastReturnRefresh = {};
  final Map<AgentConnectionKey, int> _agentLoadRevisions = {};
  final Set<String> _retainedHostConnections = <String>{};
  final Set<String> _cancelledConnectionProfiles = <String>{};
  final Set<AgentConnectionKey> _retainedAgentConnections =
      <AgentConnectionKey>{};
  final Map<String, int> _connectionRecoveryRevisions = <String, int>{};
  final Map<String, Future<void>> _connectionRecoveryRequests =
      <String, Future<void>>{};
  final Map<AgentConnectionKey, String?> _agentThreadNextCursors = {};
  final Map<AgentConnectionKey, String> _agentThreadCursorSearches = {};
  final Map<AgentConnectionKey, Future<void>> _agentThreadPageRequests = {};
  final Map<AgentConnectionKey, List<AgentModel>> _remoteModelsByLane = {};
  final Map<AgentConnectionKey, Timer> _customModelSyncTimers = {};
  final Map<AgentConnectionKey, int> _customModelSyncRevisions = {};
  final Map<AgentConnectionKey, Lock> _customModelSyncLocks = {};
  final Map<AgentConnectionKey, ThreadSessionCache> _threadCaches = {};
  final Map<String, _ThreadMessageQueue> _messageQueues = {};
  final Map<String, _ThreadTitleAttempt> _threadTitleAttempts = {};
  int _queuedMessageSequence = 0;

  @override
  AppUiState get state => super.state;

  @override
  set state(AppUiState value) {
    if (_forkStatusTimeline != null && _forkStatusTimeline != value.timeline) {
      _forkStatusTimeline = null;
      _completedForkTurns = const {};
      _firstUserMessages = const {};
      _lastReplies = const {};
    }
    final profileId = value.selectedProfileId;
    final threadId = value.activeThread?.id;
    final queue = profileId == null || threadId == null
        ? null
        : _messageQueues[threadPreferenceKey(
            profileId,
            value.activeAgent,
            threadId,
          )];
    super.state = value.copyWith(
      messageSending:
          queue != null &&
          value.screen == AppScreen.work &&
          queue.items.any((item) => item.message.sending),
      queuedMessages: queue == null || value.screen == AppScreen.agentWork
          ? const <QueuedMessage>[]
          : List<QueuedMessage>.unmodifiable(
              queue.items
                  .where((item) => item.visibleInQueue)
                  .map((item) => item.message),
            ),
    );
  }

  final Map<AgentConnectionKey, ResumeNotificationBuffer>
  _resumeNotificationBuffers = {};
  final Map<String, _ThreadOpenRequest> _threadOpenRequests = {};
  int _olderTurnsRequestId = 0;
  ({AgentConnectionKey key, String threadId, int generation})?
  _startingThreadOpen;
  final ProfileScopedBackStack<_SubAgentNavigationFrame>
  _subAgentNavigationStacks = ProfileScopedBackStack();
  final Map<AgentConnectionKey, int> _sessionNavigationGenerations = {};
  final Set<AgentConnectionKey> _subAgentOpenStarting = {};
  final Set<AgentConnectionKey> _threadMutationLanes = {};
  final Set<AgentConnectionKey> _repairingCodexConnections = {};
  final Set<String> _historyEdits = {};
  Map<String, TimelineEntry> _firstUserMessages = const {};
  List<TimelineEntry>? _forkStatusTimeline;
  Set<String> _completedForkTurns = const {};
  Map<String, TimelineEntry> _lastReplies = const {};
  final Map<String, ThreadGoal> _threadGoals = {};
  int _localHeartbeatSequence = 0;

  /// Pending server requests are retained per `(lane, threadId)`.  A Codex
  /// app-server channel is shared by all threads in a lane, so filtering only
  /// by the lane lets a late request from another conversation replace the
  /// approval currently shown on screen.
  final Map<AgentConnectionKey, Map<String, List<ApprovalPrompt>>>
  _pendingApprovalsByThread = {};
  Timer? _threadSearchTimer;
  Timer? _draftPersistTimer;
  Timer? _externallyOwnedRefreshTimer;
  AgentConnectionKey? _externallyOwnedRefreshKey;
  String? _externallyOwnedRefreshThreadId;
  bool _externallyOwnedRefreshInFlight = false;
  String? _pendingDraftKey;
  String? _pendingDraftValue;
  int _workspaceRequestId = 0;
  String? _workspaceStateProfileId;
  int _fileManagerListRequestId = 0;
  int _fileManagerOperationRequestId = 0;
  int _agentSettingsRequestId = 0;
  int _apiModelOptionsRequestId = 0;
  String? _agentSettingsProfileId;
  AgentKind? _agentSettingsAgent;
  StoredProfiles _stored = const StoredProfiles();
  ServerProfile? _pendingFingerprintProfile;
  final Map<AgentConnectionKey, Future<void>> _setupRequests = {};
  final Set<AgentConnectionKey> _setupStarting = {};
  final Map<AgentConnectionKey, ServerProfile> _setupProfiles = {};

  /// Completes once for each non-child turn.  The root widget consumes this
  /// stream and decides whether a system notification is needed based on the
  /// current app lifecycle.
  Stream<TurnCompletion> get turnCompletions =>
      _turnCompletionController.stream;

  Stream<String> get codexConfigNotices => _configNotices.stream;

  BackgroundConnectionIntent get backgroundConnectionIntent {
    final hosts = _retainedHostConnections.toList()..sort();
    final agents =
        _retainedAgentConnections
            .map(
              (key) =>
                  backgroundAgentConnectionKey(key.profileId, key.agent.name),
            )
            .toList()
          ..sort();
    return BackgroundConnectionIntent(
      hostProfileIds: List<String>.unmodifiable(hosts),
      agentConnectionKeys: List<String>.unmodifiable(agents),
    );
  }

  Future<void> _initialize() async {
    try {
      _stored = await _store.load();
      if (Platform.isWindows) {
        final existing = _stored.profiles.firstWhereOrNull(
          isLocalWindowsProfile,
        );
        final local = localWindowsProfile(existing: existing);
        final profiles =
            _stored.profiles
                .where((profile) => !isLocalWindowsProfile(profile))
                .toList(growable: true)
              ..insert(0, local);
        _stored = _stored.copyWith(
          profiles: profiles,
          selectedProfileId: _stored.selectedProfileId ?? local.id,
        );
        await _store.save(_stored);
      }
      for (final profile in _stored.profiles) {
        _connections.registerProfile(profile);
        _agents.registerProfile(profile);
      }
      _restoreRetainedConnectionIntent(_stored.profiles);
      if (!mounted) return;
      final selected =
          _stored.selectedProfileId ?? _stored.profiles.firstOrNull?.id;
      final connections = _connections.states;
      final selectedProfile = _stored.profiles.firstWhereOrNull(
        (profile) => profile.id == selected,
      );
      final activeAgent = selectedProfile?.activeAgent ?? AgentKind.codex;
      final activeKey = selected == null
          ? null
          : AgentConnectionKey(profileId: selected, agent: activeAgent);
      state = state.copyWith(
        profiles: _stored.profiles,
        selectedProfileId: selected,
        activeAgent: activeAgent,
        activeAgentCapabilities: activeKey == null
            ? AgentCapabilities.none
            : _connectedCapabilities(activeKey),
        approvalMode:
            selectedProfile?.approvalMode ?? ApprovalMode.requestApproval,
        sandbox:
            selectedProfile?.approvalMode.sandbox ??
            SandboxChoice.workspaceWrite,
        connectionStates: connections,
        connection: selected == null
            ? const ConnectionState()
            : connections[selected] ?? const ConnectionState(),
        serverMetrics: _connectedServerMetrics(
          _connections.serverMetrics,
          connections,
          _retainedHostConnections,
        ),
        agentConnectionStates: _agents.states,
        models: activeKey == null
            ? const <AgentModel>[]
            : state.agentModelLists[activeKey] ?? const <AgentModel>[],
        loading: false,
      );
      // Do not hold the first frame on a secondary SharedPreferences read.
      // The remote list refresh will merge into this state asynchronously.
      unawaited(_restoreCachedThreadLists());
      if (_retainedHostConnections.isNotEmpty) {
        _diagnostics.info(
          'SSH',
          'background_restore_requested profiles=${_retainedHostConnections.length} '
              'agents=${_retainedAgentConnections.length}',
        );
        for (final profileId in _retainedHostConnections) {
          _scheduleConnectionRecovery(profileId, source: 'process_restart');
        }
      }
    } catch (error) {
      if (!mounted) return;
      state = state.copyWith(loading: false, error: _message(error, '读取配置失败'));
    }
  }

  Future<void> _restoreCachedThreadLists() async {
    final timing = DiagnosticTiming.start(
      stage: 'thread_list_disk_cache',
      log: (message) => _diagnostics.info('Performance', message),
    );
    try {
      final cached = await _threadListCacheStore.readAll();
      if (!mounted || cached.isEmpty) {
        timing.finish(
          status: mounted ? TimingStatus.success : TimingStatus.stale,
          cacheHit: cached.isNotEmpty,
          count: cached.length,
        );
        return;
      }

      final lists = Map<AgentConnectionKey, List<AgentThread>>.of(
        state.agentThreadLists,
      );
      var changed = false;
      for (final entry in cached.entries) {
        final current = lists[entry.key];
        // An already-present empty list is a valid remote result. Never let
        // an older cache resurrect deleted threads after that refresh.
        if (current != null) continue;
        lists[entry.key] = entry.value;
        changed = true;
      }
      if (!mounted || !changed) {
        timing.finish(status: TimingStatus.stale, count: cached.length);
        return;
      }

      final activeKey = state.selectedProfileId == null
          ? null
          : AgentConnectionKey(
              profileId: state.selectedProfileId!,
              agent: state.activeAgent,
            );
      final activeThreads = activeKey == null || state.threads.isNotEmpty
          ? state.threads
          : lists[activeKey] ?? state.threads;
      state = state.copyWith(
        agentThreadLists: Map.unmodifiable(lists),
        threads: activeThreads,
      );
      timing.finish(cacheHit: true, count: cached.length);
    } catch (error) {
      timing.fail(error);
      // A stale or malformed cache must never delay app startup.
    }
  }

  void _restoreRetainedConnectionIntent(List<ServerProfile> profiles) {
    if (_backgroundRestoreIntent.isEmpty) return;
    final validProfileIds = profiles.map((profile) => profile.id).toSet();
    _retainedHostConnections.addAll(
      _backgroundRestoreIntent.hostProfileIds.where(validProfileIds.contains),
    );
    for (final encoded in _backgroundRestoreIntent.agentConnectionKeys) {
      final decoded = decodeBackgroundAgentConnectionKey(encoded);
      if (decoded == null || !validProfileIds.contains(decoded.profileId)) {
        continue;
      }
      final agent = AgentKind.values.firstWhereOrNull(
        (candidate) => candidate.name == decoded.agent,
      );
      if (agent == null) continue;
      _retainedHostConnections.add(decoded.profileId);
      _retainedAgentConnections.add(
        AgentConnectionKey(profileId: decoded.profileId, agent: agent),
      );
    }
  }

  ServerProfile newProfile() => ServerProfile.create();

  /// Changes presentation order only; existing connections and selection stay
  /// attached to their profile IDs. A null anchor moves the server to the end.
  Future<void> moveServer(String profileId, {String? beforeProfileId}) async {
    await _ensureInitialized();
    final profiles = _moveServerBefore(
      state.profiles,
      profileId,
      beforeProfileId,
    );
    if (identical(profiles, state.profiles)) return;
    state = state.copyWith(profiles: profiles);
    await _persist(
      (stored) => stored.copyWith(
        profiles: _moveServerBefore(
          stored.profiles,
          profileId,
          beforeProfileId,
        ),
      ),
    );
  }

  Future<ServerProfile> prepareLocalLinux() async {
    await _ensureInitialized();
    _diagnostics.info('LocalLinux', 'prepare_requested');
    try {
      final instance = await _localLinuxRuntime.ensureStarted();
      final existing = state.profiles.firstWhereOrNull(
        (profile) => profile.id == localLinuxProfileId,
      );
      final profile = await _saveLocalLinuxProfile(
        localLinuxProfile(instance, existing: existing),
      );
      _diagnostics.info(
        'LocalLinux',
        'prepare_success port=${instance.port} arch=${instance.architecture}',
      );
      return profile;
    } catch (error, stack) {
      _diagnostics.warn('LocalLinux', 'prepare_failed', error, stack);
      rethrow;
    }
  }

  Future<void> connectLocalLinux() async {
    final profile = await prepareLocalLinux();
    await _requestConnect(profile, localLinuxPrepared: true);
  }

  Future<ServerProfile> _saveLocalLinuxProfile(ServerProfile profile) async {
    final retainHost = _retainedHostConnections.contains(profile.id);
    final retainedAgents = _retainedAgentConnections
        .where((key) => key.profileId == profile.id)
        .toList(growable: false);
    try {
      return await saveProfile(profile);
    } finally {
      if (retainHost) {
        _retainedHostConnections.add(profile.id);
        _retainedAgentConnections.addAll(retainedAgents);
      }
    }
  }

  Future<void> uninstallLocalLinux() async {
    await _ensureInitialized();
    final existing = state.profiles.firstWhereOrNull(
      (profile) => profile.id == localLinuxProfileId,
    );
    if (existing != null) await disconnectProfile(existing.id);
    await _localLinuxRuntime.uninstall();
    if (existing != null) await deleteProfile(existing.id);
    _diagnostics.info('LocalLinux', 'uninstall_success');
  }

  Future<ServerProfile> saveProfile(ServerProfile profile) async {
    await _ensureInitialized();
    var normalized = _normalizeProfile(profile);
    final existing = state.profiles.firstWhereOrNull(
      (candidate) => candidate.id == normalized.id,
    );
    final connectionIdentityChanged =
        existing != null && !existing.hasSameConnectionIdentity(normalized);
    final codexVersionChanged =
        existing != null &&
        existing.codexVersion.trim() != normalized.codexVersion.trim();
    final openCodeVersionChanged =
        existing != null &&
        existing.openCodeVersion.trim() != normalized.openCodeVersion.trim();
    final claudeCodeVersionChanged =
        existing != null &&
        existing.claudeCodeVersion.trim() !=
            normalized.claudeCodeVersion.trim();
    final versionChanges = <AgentKind, bool>{
      AgentKind.codex: codexVersionChanged,
      AgentKind.openCode: openCodeVersionChanged,
      AgentKind.claudeCode: claudeCodeVersionChanged,
    };
    for (final entry in versionChanges.entries) {
      final key = AgentConnectionKey(
        profileId: normalized.id,
        agent: entry.key,
      );
      if (entry.value &&
          (_setupStarting.contains(key) ||
              _setupRequests.containsKey(key) ||
              state.agentSetupStates[key]?.inProgress == true)) {
        throw StateError('${entry.key.label} 正在安装，请等待安装结束后再切换版本');
      }
    }
    final sharedLaunchIdentityChanged =
        existing != null &&
        (existing.remoteCommand.trim() != normalized.remoteCommand.trim() ||
            existing.workspace.trim() != normalized.workspace.trim());
    final affectedAgents =
        connectionIdentityChanged || sharedLaunchIdentityChanged
        ? AgentKind.values.toSet()
        : versionChanges.entries
              .where((entry) => entry.value)
              .map((entry) => entry.key)
              .toSet();
    if (existing != null && affectedAgents.isNotEmpty) {
      _removeStoredProfileSnapshots(existing, agents: affectedAgents);
      for (final agent in affectedAgents) {
        final key = AgentConnectionKey(profileId: normalized.id, agent: agent);
        _invalidateMessageQueuesForLane(key, '服务器配置已改变，请删除旧队列后重新添加消息');
        _agentLoadRevisions[key] = (_agentLoadRevisions[key] ?? 0) + 1;
        _agentLoadRequests.remove(key);
        if (state.agentLoadingStates[key] == true) {
          _setAgentLoading(key, false);
        }
      }
    }
    if (connectionIdentityChanged) {
      _forgetRetainedConnection(normalized.id);
      _clearSetupStates(normalized.id);
    } else if (affectedAgents.isNotEmpty) {
      _retainedAgentConnections.removeWhere(
        (key) =>
            key.profileId == normalized.id &&
            affectedAgents.contains(key.agent),
      );
      for (final entry in versionChanges.entries) {
        if (entry.value) {
          _removeSetupState(
            AgentConnectionKey(profileId: normalized.id, agent: entry.key),
          );
        }
      }
    }
    if (existing != null &&
        !connectionIdentityChanged &&
        existing.workspacePromptShown &&
        !normalized.workspacePromptShown) {
      normalized = normalized.copyWith(workspacePromptShown: true);
    }
    if (existing != null &&
        (existing.host.trim() != normalized.host.trim() ||
            existing.port != normalized.port)) {
      normalized = normalized.copyWith(hostFingerprint: '');
    }

    final profiles = [...state.profiles];
    final index = profiles.indexWhere(
      (candidate) => candidate.id == normalized.id,
    );
    if (index < 0) {
      profiles.add(normalized);
    } else {
      profiles[index] = normalized;
    }
    for (final agent in affectedAgents) {
      try {
        await _agents.disconnect(normalized.id, agent: agent);
      } catch (error, stack) {
        _diagnostics.warn(
          'Agent',
          'profile_cleanup_failed profile=${normalized.id}',
          error,
          stack,
        );
      }
    }
    if (connectionIdentityChanged) {
      try {
        await _connections.disconnect(normalized.id);
      } catch (error, stack) {
        _diagnostics.warn(
          'SSH',
          'profile_cleanup_failed profile=${normalized.id}',
          error,
          stack,
        );
      }
    }
    _connections.registerProfile(normalized);
    _agents.registerProfile(normalized);
    if (connectionIdentityChanged) {
      _clearSubAgentNavigationForProfile(normalized.id);
      if (_agentSettingsProfileId == normalized.id) _closeAgentSettings();
      if (state.fileManagerProfileId == normalized.id) {
        _invalidateFileManagerRequests();
      }
      if (_workspaceStateProfileId == normalized.id) {
        _workspaceRequestId++;
        _workspaceStateProfileId = null;
      }
      _threadCaches.removeWhere((key, _) => key.profileId == normalized.id);
      for (final agent in AgentKind.values) {
        unawaited(
          _threadListCacheStore.remove(
            AgentConnectionKey(profileId: normalized.id, agent: agent),
          ),
        );
      }
      _invalidateThreadTitles((key) => key.profileId == normalized.id);
      _clearSubAgentHistory('${normalized.id}\u0000');
      _subAgentTurns.removeWhere(
        (key, _) => key.startsWith('${normalized.id}\u0000'),
      );
      _resumeNotificationBuffers.removeWhere(
        (key, _) => key.profileId == normalized.id,
      );
      _remoteModelsByLane.removeWhere(
        (key, _) => key.profileId == normalized.id,
      );
      _clearAgentThreadPaginationForProfile(normalized.id);
      _threadGoals.removeWhere(
        (key, _) => key.startsWith('${normalized.id}\u0000'),
      );
    }
    final agentData = connectionIdentityChanged
        ? _withoutAgentProfileData(state, normalized.id)
        : null;
    final activeKey = AgentConnectionKey(
      profileId: normalized.id,
      agent: normalized.activeAgent,
    );
    final threadLists = agentData?.threadLists ?? state.agentThreadLists;
    final modelLists = agentData?.modelLists ?? state.agentModelLists;
    state = state.copyWith(
      profiles: profiles,
      selectedProfileId: normalized.id,
      connection: _connections.states[normalized.id] ?? const ConnectionState(),
      agentConnectionStates: _agents.states,
      activeAgent: normalized.activeAgent,
      activeAgentCapabilities: _connectedCapabilities(activeKey),
      approvalMode: normalized.approvalMode,
      sandbox: normalized.approvalMode.sandbox,
      agentThreadLists: threadLists,
      agentModelLists: modelLists,
      agentLoadingStates: agentData?.loadingStates ?? state.agentLoadingStates,
      threads: threadLists[activeKey] ?? const <AgentThread>[],
      models: modelLists[activeKey] ?? const <AgentModel>[],
      workspacePickerVisible: connectionIdentityChanged
          ? false
          : state.workspacePickerVisible,
      workspaceLoading: connectionIdentityChanged
          ? false
          : state.workspaceLoading,
      workspaceCurrentPath: connectionIdentityChanged
          ? ''
          : state.workspaceCurrentPath,
      workspaceParentPath: connectionIdentityChanged
          ? null
          : state.workspaceParentPath,
      workspaceDirectories: connectionIdentityChanged
          ? const <RemoteDirectory>[]
          : state.workspaceDirectories,
      workspaceError: connectionIdentityChanged ? null : state.workspaceError,
    );
    if (connectionIdentityChanged &&
        state.fileManagerProfileId == normalized.id) {
      state = _resetFileManagerState(state, screen: AppScreen.servers);
    }
    await _persist((stored) {
      var next = stored.copyWith(
        profiles: profiles,
        selectedProfileId: normalized.id,
      );
      if (connectionIdentityChanged) {
        next = _removeProfileScopedData(next, normalized.id);
      }
      return next;
    });
    return normalized;
  }

  Future<void> deleteProfile(String profileId) async {
    await _ensureInitialized();
    _messageQueues.removeWhere((_, queue) => queue.key.profileId == profileId);
    _forgetRetainedConnection(profileId);
    _cancelCustomModelSync(profileId);
    _clearSubAgentNavigationForProfile(profileId);
    _clearSetupStates(profileId);
    if (_agentSettingsProfileId == profileId) _closeAgentSettings();
    if (_workspaceStateProfileId == profileId) {
      _workspaceRequestId++;
      _workspaceStateProfileId = null;
    }
    if (state.fileManagerProfileId == profileId) {
      _invalidateFileManagerRequests();
    }
    try {
      await _agents.disconnect(profileId);
    } catch (error, stack) {
      _diagnostics.warn(
        'Agent',
        'profile_delete_cleanup_failed profile=$profileId',
        error,
        stack,
      );
    }
    try {
      await _connections.disconnect(profileId);
    } catch (error, stack) {
      _diagnostics.warn(
        'SSH',
        'profile_delete_cleanup_failed profile=$profileId',
        error,
        stack,
      );
    }
    _agents.remove(profileId);
    final removedProfile = state.profiles.firstWhereOrNull(
      (p) => p.id == profileId,
    );
    if (removedProfile != null) _removeStoredProfileSnapshots(removedProfile);
    _connections.remove(profileId);
    final profiles = state.profiles
        .where((profile) => profile.id != profileId)
        .toList();
    final selected = state.selectedProfileId == profileId
        ? profiles.firstOrNull?.id
        : state.selectedProfileId;
    final agentData = _withoutAgentProfileData(state, profileId);
    _threadCaches.removeWhere((key, _) => key.profileId == profileId);
    for (final agent in AgentKind.values) {
      unawaited(
        _threadListCacheStore.remove(
          AgentConnectionKey(profileId: profileId, agent: agent),
        ),
      );
    }
    _invalidateThreadTitles((key) => key.profileId == profileId);
    _clearSubAgentHistory('$profileId\u0000');
    _subAgentTurns.removeWhere((key, _) => key.startsWith('$profileId\u0000'));
    _resumeNotificationBuffers.removeWhere(
      (key, _) => key.profileId == profileId,
    );
    _remoteModelsByLane.removeWhere((key, _) => key.profileId == profileId);
    _clearAgentThreadPaginationForProfile(profileId);
    _pendingApprovalsByThread.removeWhere(
      (key, _) => key.profileId == profileId,
    );
    _threadOpenRequests.removeWhere(
      (key, _) => key.startsWith('$profileId\u0000'),
    );
    _threadMutationLanes.removeWhere((key) => key.profileId == profileId);
    _threadGoals.removeWhere((key, _) => key.startsWith('$profileId\u0000'));
    state = state.copyWith(
      profiles: profiles,
      selectedProfileId: selected,
      connectionStates: _connections.states,
      connection: selected == null
          ? const ConnectionState()
          : _connections.states[selected] ?? const ConnectionState(),
      serverMetrics: _withoutServerMetrics(state.serverMetrics, profileId),
      agentConnectionStates: _agents.states,
      agentThreadLists: agentData.threadLists,
      agentModelLists: agentData.modelLists,
      agentLoadingStates: agentData.loadingStates,
      threads: const <AgentThread>[],
      models: const <AgentModel>[],
      approvalQueue: const <ApprovalPrompt>[],
      approval: null,
      workspacePickerVisible: false,
      workspaceLoading: false,
      workspaceCurrentPath: '',
      workspaceParentPath: null,
      workspaceDirectories: const <RemoteDirectory>[],
      workspaceError: null,
      screen: AppScreen.servers,
    );
    if (state.fileManagerProfileId == profileId) {
      state = _resetFileManagerState(state, screen: AppScreen.servers);
    }
    await _persist(
      (stored) => _removeProfileScopedData(
        stored.copyWith(profiles: profiles, selectedProfileId: selected),
        profileId,
      ),
    );
  }

  void selectProfile(String profileId) {
    unawaited(_selectProfile(profileId));
  }

  Future<void> _selectProfile(String profileId, {bool loadAgent = true}) async {
    await _initialization;
    if (!mounted) return;
    final profile = state.profiles.firstWhereOrNull(
      (candidate) => candidate.id == profileId,
    );
    if (profile == null) return;
    if (state.selectedProfileId != profileId) {
      _clearAllSubAgentNavigation();
    }
    if (state.agentSettingsVisible && state.selectedProfileId != profileId) {
      _closeAgentSettings();
    }
    if (state.fileManagerProfileId != null &&
        state.fileManagerProfileId != profileId) {
      _invalidateFileManagerRequests();
      state = _resetFileManagerState(state);
    }
    final connection =
        _connections.states[profileId] ?? const ConnectionState();
    final agent = profile.activeAgent;
    final key = AgentConnectionKey(profileId: profileId, agent: agent);
    final preserveActiveThread = state.selectedProfileId == profileId;
    if (_workspaceStateProfileId != profileId) {
      _workspaceRequestId++;
      _workspaceStateProfileId = null;
    }
    state = state.copyWith(
      selectedProfileId: profileId,
      connection: connection,
      loading: preserveActiveThread
          ? state.loading
          : connection.phase == ConnectionPhase.connecting ||
                connection.phase == ConnectionPhase.probing ||
                (connection.phase == ConnectionPhase.connected &&
                    state.agentLoadingStates[key] == true),
      activeAgent: agent,
      activeAgentCapabilities: _connectedCapabilities(key),
      approvalMode: profile.approvalMode,
      sandbox: profile.approvalMode.sandbox,
      threads: state.agentThreadLists[key] ?? const <AgentThread>[],
      models: state.agentModelLists[key] ?? const <AgentModel>[],
      approvalQueue: preserveActiveThread
          ? _approvalQueueFor(key, state.activeThread?.id)
          : const <ApprovalPrompt>[],
      approval: preserveActiveThread
          ? _approvalQueueFor(key, state.activeThread?.id).firstOrNull
          : null,
      workspacePickerVisible: false,
      workspaceLoading: false,
      workspaceCurrentPath: _workspaceStateProfileId == profileId
          ? state.workspaceCurrentPath
          : '',
      workspaceParentPath: _workspaceStateProfileId == profileId
          ? state.workspaceParentPath
          : null,
      workspaceDirectories: _workspaceStateProfileId == profileId
          ? state.workspaceDirectories
          : const <RemoteDirectory>[],
      workspaceError: null,
      apiModelOptions: const <ApiModelOption>[],
      apiModelOptionsProfileId: null,
      apiModelOptionsLoading: false,
      apiModelOptionsError: null,
      error: state.selectedProfileId == profileId ? state.error : null,
      screen: connection.phase == ConnectionPhase.connected
          ? AppScreen.threads
          : AppScreen.servers,
    );
    await _persist((stored) => stored.copyWith(selectedProfileId: profileId));
    if (loadAgent && connection.phase == ConnectionPhase.connected) {
      unawaited(ensureActiveAgent());
    }
  }

  Future<void> requestConnect(ServerProfile profile) =>
      _requestConnect(profile);

  void cancelConnection(String profileId) {
    _cancelledConnectionProfiles.add(profileId);
    _invalidateConnectionRecovery(profileId);
    _connections.cancelConnection(profileId);
    if (mounted && state.selectedProfileId == profileId) {
      state = state.copyWith(loading: false, error: null);
    }
  }

  Future<void> _requestConnect(
    ServerProfile profile, {
    bool localLinuxPrepared = false,
  }) async {
    await _ensureInitialized();
    if (isLocalWindowsProfile(profile) && !Platform.isWindows) {
      _setError(
        UnsupportedError('本机 Windows 仅支持 Windows EXE'),
        '本机 Windows 不可用',
      );
      return;
    }
    if (isLocalLinuxProfile(profile) && !localLinuxPrepared) {
      try {
        profile = await prepareLocalLinux();
        localLinuxPrepared = true;
      } catch (error) {
        _setError(error, '本机 Linux 启动失败');
        return;
      }
    }
    state = state.copyWith(
      selectedProfileId: profile.id,
      activeAgent: profile.activeAgent,
      activeAgentCapabilities: AgentCapabilities.none,
      approvalMode: profile.approvalMode,
      sandbox: profile.approvalMode.sandbox,
      error: null,
    );
    await _persist((stored) => stored.copyWith(selectedProfileId: profile.id));
    if (isLocalWindowsProfile(profile)) {
      await _connectVerified(profile);
      return;
    }
    if (profile.hostFingerprint.trim().isEmpty) {
      try {
        final fingerprint = await _connections.probeFingerprint(profile);
        _stageFingerprintConfirmation(profile, fingerprint);
      } catch (error) {
        if (_cancelledConnectionProfiles.remove(profile.id)) return;
        if (_isSelectedConnectionProfile(profile)) {
          _setError(error, '读取 SSH 指纹失败');
        }
      }
      return;
    }
    await _connectVerified(profile, localLinuxPrepared: localLinuxPrepared);
  }

  bool _stageFingerprintConfirmation(
    ServerProfile profile,
    String fingerprint,
  ) {
    if (!mounted || state.selectedProfileId != profile.id) return false;
    final current = state.profiles.firstWhereOrNull(
      (candidate) => candidate.id == profile.id,
    );
    if (current == null || !current.hasSameConnectionIdentity(profile)) {
      return false;
    }
    _pendingFingerprintProfile = current;
    state = state.copyWith(
      pendingFingerprint: normalizeSshFingerprint(fingerprint),
      loading: false,
      error: null,
    );
    return true;
  }

  Future<void> confirmFingerprint() async {
    final profile = _pendingFingerprintProfile;
    final fingerprint = state.pendingFingerprint;
    if (profile == null || fingerprint == null) return;
    _pendingFingerprintProfile = null;
    state = state.copyWith(pendingFingerprint: null);
    final current = state.profiles.firstWhereOrNull(
      (candidate) => candidate.id == profile.id,
    );
    if (current == null || !current.hasSameConnectionIdentity(profile)) {
      state = state.copyWith(error: '服务器配置已更新，请重新连接并核对指纹');
      return;
    }
    final saved = await saveProfile(
      current.copyWith(hostFingerprint: fingerprint),
    );
    await _connectVerified(
      saved,
      localLinuxPrepared: isLocalLinuxProfile(saved),
    );
  }

  void cancelFingerprint() {
    _pendingFingerprintProfile = null;
    state = state.copyWith(pendingFingerprint: null);
  }

  Future<void> _connectVerified(
    ServerProfile profile, {
    bool localLinuxPrepared = false,
  }) async {
    if (isLocalLinuxProfile(profile) && !localLinuxPrepared) {
      try {
        final instance = await _localLinuxRuntime.ensureStarted();
        final refreshed = localLinuxProfile(instance, existing: profile);
        if (!profile.hasSameConnectionIdentity(refreshed)) {
          profile = await _saveLocalLinuxProfile(refreshed);
        }
      } catch (error) {
        _setError(error, '本机 Linux 启动失败');
        return;
      }
    }
    _invalidateConnectionRecovery(profile.id);
    _cancelledConnectionProfiles.remove(profile.id);
    _clearSubAgentNavigationForProfile(profile.id);
    final connectionKind = isLocalWindowsProfile(profile) ? 'Host' : 'SSH';
    _diagnostics.info(
      connectionKind,
      'connect_requested profile=${profile.id}',
    );
    if (_isSelectedConnectionProfile(profile)) {
      state = state.copyWith(loading: true, error: null);
    }
    try {
      await _connections.connect(profile);
      if (!mounted || _connections.connectedLease(profile) == null) return;
      final newlyRetained = _retainedHostConnections.add(profile.id);
      _diagnostics.info(
        connectionKind,
        'connect_success profile=${profile.id}',
      );
      // Keep the host connection in the background without changing screens
      // if the user selected a different server while SSH was connecting.
      if (!_isSelectedConnectionProfile(profile)) {
        // The SSH state event may precede retention; notify the foreground
        // service of the updated intent without touching the active screen.
        if (newlyRetained) state = state.copyWith();
        return;
      }
      state = state.copyWith(
        selectedProfileId: profile.id,
        connection:
            _connections.states[profile.id] ??
            ConnectionState(
              phase: ConnectionPhase.connected,
              message: isLocalWindowsProfile(profile)
                  ? '本机 Host 已连接'
                  : 'SSH 已连接',
            ),
        screen: AppScreen.threads,
        activeAgent: profile.activeAgent,
        activeAgentCapabilities: AgentCapabilities.none,
        approvalMode: profile.approvalMode,
        sandbox: profile.approvalMode.sandbox,
        approvalQueue: const <ApprovalPrompt>[],
        approval: null,
        loading: false,
        error: null,
      );
      unawaited(ensureActiveAgent());
    } on HostKeyMismatchException catch (error, stack) {
      _diagnostics.warn(
        connectionKind,
        'host_key_changed profile=${profile.id}',
        error,
        stack,
      );
      _stageFingerprintConfirmation(profile, error.actual);
    } catch (error, stack) {
      if (_cancelledConnectionProfiles.remove(profile.id)) return;
      _diagnostics.warn(
        connectionKind,
        'connect_failed profile=${profile.id}',
        error,
        stack,
      );
      if (_isSelectedConnectionProfile(profile)) {
        _setError(
          error,
          isLocalWindowsProfile(profile) ? '本机 Host 连接失败' : 'SSH 连接失败',
        );
      }
    }
  }

  bool _isSelectedConnectionProfile(ServerProfile profile) =>
      mounted &&
      state.selectedProfileId == profile.id &&
      state.profiles.any(
        (p) => p.id == profile.id && p.hasSameConnectionIdentity(profile),
      );

  Future<void> disconnectProfile(String profileId) async {
    _forgetRetainedConnection(profileId);
    _diagnostics.info('SSH', 'disconnect_requested profile=$profileId');
    _clearSubAgentNavigationForProfile(profileId);
    if (_agentSettingsProfileId == profileId) _closeAgentSettings();
    if (state.fileManagerProfileId == profileId) {
      _invalidateFileManagerRequests();
    }
    try {
      try {
        Object? agentError;
        StackTrace? agentErrorStack;
        final agentDisconnect = _agents
            .disconnect(profileId)
            .then<void>(
              (_) {},
              onError: (Object error, StackTrace stack) {
                agentError = error;
                agentErrorStack = stack;
              },
            );
        // Give the app-server channel a short chance to stop while the host
        // socket is still usable. A hung remote process is unblocked by closing
        // SSH below, then its cleanup is bounded as well.
        await Future.any<void>([
          agentDisconnect,
          Future<void>.delayed(const Duration(milliseconds: 300)),
        ]);
        try {
          await _connections.disconnect(profileId);
        } finally {
          await agentDisconnect.timeout(
            const Duration(seconds: 2),
            onTimeout: () {},
          );
        }
        if (agentError != null) {
          Error.throwWithStackTrace(agentError!, agentErrorStack!);
        }
      } finally {
        if (profileId == localLinuxProfileId) {
          await _localLinuxRuntime.stop();
        }
      }
      if (mounted) _clearSetupStates(profileId);
      _pendingApprovalsByThread.removeWhere(
        (key, _) => key.profileId == profileId,
      );
      if (!mounted) return;
      _diagnostics.info('SSH', 'disconnect_success profile=$profileId');
      if (state.selectedProfileId == profileId &&
          state.screen != AppScreen.servers) {
        state = _resetFileManagerState(state, screen: AppScreen.servers);
      }
    } catch (error, stack) {
      _diagnostics.warn(
        'SSH',
        'disconnect_failed profile=$profileId',
        error,
        stack,
      );
      _setError(error, '断开服务器失败');
    }
  }

  Future<void> refreshServerMetrics(String profileId) async {
    await _initialization;
    if (!mounted) return;
    final connection = _connections.states[profileId];
    if (connection?.phase != ConnectionPhase.connected) {
      // A transport recovery briefly reports disconnected/connecting. Keep
      // the last sample visible until the user explicitly disconnects.
      if (_retainedHostConnections.contains(profileId)) return;
      final metrics = _withoutServerMetrics(state.serverMetrics, profileId);
      if (metrics.length != state.serverMetrics.length) {
        state = state.copyWith(serverMetrics: metrics);
      }
      return;
    }
    await _connections.refreshServerMetrics(profileId);
  }

  /// Loads the official stable Codex CLI releases for the server settings UI.
  /// This is deliberately non-fatal: a catalog outage must not interrupt SSH
  /// or an already running Agent lane.
  Future<void> refreshCodexVersions(String profileId) async {
    await refreshAgentVersions(profileId, AgentKind.codex);
  }

  Future<void> refreshOpenCodeVersions(String profileId) async {
    await refreshAgentVersions(profileId, AgentKind.openCode);
  }

  Future<void> refreshClaudeCodeVersions(String profileId) async {
    await refreshAgentVersions(profileId, AgentKind.claudeCode);
  }

  VersionCatalogState versionCatalogFor(String profileId, AgentKind agent) {
    final owner = _versionQueries[agent]?.profileId;
    if (owner != null && owner != profileId) {
      return const (versions: <String>[], loading: false, error: null);
    }
    return switch (agent) {
      AgentKind.codex => (
        versions: state.codexVersions,
        loading: state.codexVersionsLoading,
        error: state.codexVersionsError,
      ),
      AgentKind.openCode => (
        versions: state.openCodeVersions,
        loading: state.openCodeVersionsLoading,
        error: state.openCodeVersionsError,
      ),
      AgentKind.claudeCode => (
        versions: state.claudeCodeVersions,
        loading: state.claudeCodeVersionsLoading,
        error: state.claudeCodeVersionsError,
      ),
    };
  }

  // A change of network, pending proxy edit, or dismissed dialog supersedes
  // any in-flight query. Do not disconnect SSH or affect other Agent lanes.
  void cancelVersionRefresh(String profileId, AgentKind agent) {
    if (!mounted || _versionQueries[agent]?.profileId != profileId) return;
    final catalog = versionCatalogFor(profileId, agent);
    if (!catalog.loading && catalog.error == null) return;
    _versionQueries[agent] = (profileId: profileId, request: null);
    _setVersionCatalogState(agent, loading: false);
  }

  Future<void> refreshAgentVersions(
    String profileId,
    AgentKind agent, {
    VersionNetwork? network,
    String? proxyUrl,
  }) async {
    if (!mounted) return;
    final profile = state.profiles.firstWhereOrNull((p) => p.id == profileId);
    final lease = profile == null ? null : _connections.connectedLease(profile);
    final route =
        network ??
        (lease?.client is RemoteServerScriptClient
            ? VersionNetwork.server
            : VersionNetwork.device);
    final cached = versionCatalogFor(profileId, agent);
    final request = Object();
    _versionQueries[agent] = (profileId: profileId, request: request);
    _setVersionCatalogState(agent, loading: true, versions: cached.versions);
    List<String>? versions;
    String? message;
    try {
      if (route == VersionNetwork.device) {
        versions = await switch (agent) {
          AgentKind.codex => _codexVersionCatalog.fetch(),
          AgentKind.openCode => _openCodeVersionCatalog.fetch(),
          AgentKind.claudeCode => _claudeCodeVersionCatalog.fetch(),
        };
      } else {
        final host = lease?.client;
        if (host is! RemoteServerScriptClient || profile == null) {
          throw StateError('SSH 未连接，请重连服务器或改用本机查询');
        }
        versions = await RemoteVersionCatalog(host as RemoteServerScriptClient)
            .fetch(
              agent,
              proxyUrl: route == VersionNetwork.serverProxy
                  ? proxyUrl ?? profile.proxyUrl
                  : null,
            );
      }
    } on TimeoutException {
      message = '获取版本超时，请检查网络或切换查询方式';
    } on FormatException {
      message = '版本列表格式无效，请稍后重试';
    } on ArgumentError catch (error) {
      message = error.message.toString();
    } on StateError catch (error) {
      message = error.message;
    } catch (_) {
      message = '无法读取 ${agent.label} 版本列表，请检查网络或切换查询方式';
    }
    if (!mounted || _versionQueries[agent]?.request != request) return;
    if (route != VersionNetwork.device &&
        profile != null &&
        lease != null &&
        !_connections.isLeaseCurrent(profile, lease)) {
      versions = null;
      message = '服务器连接已变化，请重新获取版本';
    }
    _versionQueries[agent] = (profileId: profileId, request: null);
    _setVersionCatalogState(
      agent,
      versions: versions,
      loading: false,
      error: message,
    );
  }

  void _setVersionCatalogState(
    AgentKind agent, {
    List<String>? versions,
    required bool loading,
    String? error,
  }) {
    state = switch (agent) {
      AgentKind.codex => state.copyWith(
        codexVersions: versions ?? state.codexVersions,
        codexVersionsLoading: loading,
        codexVersionsError: error,
      ),
      AgentKind.openCode => state.copyWith(
        openCodeVersions: versions ?? state.openCodeVersions,
        openCodeVersionsLoading: loading,
        openCodeVersionsError: error,
      ),
      AgentKind.claudeCode => state.copyWith(
        claudeCodeVersions: versions ?? state.claudeCodeVersions,
        claudeCodeVersionsLoading: loading,
        claudeCodeVersionsError: error,
      ),
    };
  }

  /// Changes only the managed Codex CLI version for one server.
  ///
  /// The next lane load will inspect the selected version and show the normal
  /// runtime setup flow when an install or downgrade is required.
  Future<void> changeCodexVersion(String profileId, String version) async {
    await changeAgentVersion(profileId, AgentKind.codex, version);
  }

  Future<void> changeOpenCodeVersion(String profileId, String version) async {
    await changeAgentVersion(profileId, AgentKind.openCode, version);
  }

  Future<void> changeClaudeCodeVersion(String profileId, String version) async {
    await changeAgentVersion(profileId, AgentKind.claudeCode, version);
  }

  Future<void> changeAgentVersion(
    String profileId,
    AgentKind agent,
    String version,
  ) async {
    await _ensureInitialized();
    final normalized = switch (agent) {
      AgentKind.codex => RemoteBootstrap.validateCodexVersion(version),
      AgentKind.openCode => OpenCodeBootstrap.validateVersion(version),
      AgentKind.claudeCode => ClaudeCodeBootstrap.validateVersion(version),
    };
    final key = AgentConnectionKey(profileId: profileId, agent: agent);
    final revision = (_versionChangeRevisions[key] ?? 0) + 1;
    _versionChangeRevisions[key] = revision;
    final lock = _versionChangeLocks.putIfAbsent(profileId, Lock.new);
    final saved = await lock.synchronized(() async {
      final profile = state.profiles.firstWhereOrNull(
        (candidate) => candidate.id == profileId,
      );
      if (profile == null) throw StateError('服务器配置不存在');
      if (_agentVersion(profile, agent) == normalized) return profile;
      final updated = switch (agent) {
        AgentKind.codex => profile.copyWith(codexVersion: normalized),
        AgentKind.openCode => profile.copyWith(openCodeVersion: normalized),
        AgentKind.claudeCode => profile.copyWith(claudeCodeVersion: normalized),
      };
      return saveProfile(updated);
    });
    if (!mounted || state.selectedProfileId != profileId) return;
    final current = state.profiles.firstWhereOrNull(
      (candidate) => candidate.id == profileId,
    );
    if (_versionChangeRevisions[key] != revision ||
        current == null ||
        _agentVersion(current, agent) != normalized ||
        !current.hasSameConnectionIdentity(saved) ||
        current.workspace != saved.workspace ||
        current.remoteCommand != saved.remoteCommand) {
      return;
    }
    if (_connections.states[profileId]?.phase != ConnectionPhase.connected) {
      return;
    }
    await _loadAgentData(key, current, includeModels: true);
  }

  /// Called by the Android foreground service while the Activity is paused.
  /// Host features and Agent lanes own separate SSH transports, matching the
  /// original Android architecture, so their heartbeats cannot disrupt an
  /// active app-server exec channel through metrics or file operations.
  Future<void> keepAliveRetainedConnections({int? heartbeatSequence}) async {
    await _initialization;
    if (!mounted) return;
    final sequence = heartbeatSequence != null && heartbeatSequence > 0
        ? heartbeatSequence
        : ++_localHeartbeatSequence;
    final profileIds = _retainedHostConnections.toList()..sort();
    final agentKeys = _retainedAgentConnections.toList()
      ..sort((left, right) {
        final profile = left.profileId.compareTo(right.profileId);
        return profile != 0
            ? profile
            : left.agent.name.compareTo(right.agent.name);
      });
    await Future.wait<void>([
      for (final profileId in profileIds)
        _traceHeartbeatLane(
          sequence: sequence,
          lane: 'host',
          profileId: profileId,
          agent: null,
          phase: _connections.states[profileId]?.phase,
          operation: () => _connections.keepAlive(profileId),
        ),
      for (final key in agentKeys)
        _traceHeartbeatLane(
          sequence: sequence,
          lane: 'agent',
          profileId: key.profileId,
          agent: key.agent.name,
          phase: _agents.states[key]?.phase,
          operation: () => _agents.keepAlive(key),
        ),
    ]);
  }

  /// Closes every active lane before Android destroys the recent-task entry.
  /// This path is separate from transport-loss recovery so durable Codex
  /// sessions receive the same cleanup as an explicit user disconnect.
  Future<void> shutdownForTaskRemoval() async {
    await _initialization;
    if (!mounted) return;
    final profileIds = <String>{
      ...state.profiles.map((profile) => profile.id),
      ..._connections.states.keys,
      ..._agents.states.keys.map((key) => key.profileId),
      ..._retainedHostConnections,
    };
    for (final profileId in profileIds) {
      _invalidateConnectionRecovery(profileId);
    }
    await Future.wait<void>(
      profileIds.map(disconnectProfile),
      eagerError: false,
    );
  }

  Future<void> _traceHeartbeatLane({
    required int sequence,
    required String lane,
    required String profileId,
    required String? agent,
    required ConnectionPhase? phase,
    required Future<void> Function() operation,
  }) async {
    final agentDetail = agent == null ? '' : ' agent=$agent';
    final startedAt = Stopwatch()..start();
    try {
      await operation();
      if (startedAt.elapsed > const Duration(seconds: 5)) {
        _diagnostics.warn(
          'Heartbeat',
          'lane_slow sequence=$sequence lane=$lane profile=$profileId$agentDetail '
              'phase=${phase?.name ?? 'none'} '
              'elapsedMs=${startedAt.elapsedMilliseconds}',
        );
      }
    } catch (error, stack) {
      _diagnostics.warn(
        'Heartbeat',
        'lane_failed sequence=$sequence lane=$lane profile=$profileId$agentDetail '
            'elapsedMs=${startedAt.elapsedMilliseconds}',
        error,
        stack,
      );
      rethrow;
    }
  }

  void selectAgent(AgentKind agent) {
    unawaited(_selectAgent(agent));
  }

  Future<void> _selectAgent(AgentKind agent) async {
    await _ensureInitialized();
    final profileId = state.selectedProfileId;
    if (profileId == null) return;
    final profile = state.profiles.firstWhereOrNull(
      (candidate) => candidate.id == profileId,
    );
    if (profile == null) return;
    final key = AgentConnectionKey(profileId: profileId, agent: agent);
    final changingAgent = state.activeAgent != agent;
    if (changingAgent) {
      _clearSubAgentNavigationForProfile(profileId);
      _workspaceRequestId++;
      if (state.agentSettingsVisible) _closeAgentSettings();
      _apiModelOptionsRequestId++;
    }
    final profiles = state.profiles
        .map(
          (candidate) => candidate.id == profileId
              ? candidate.copyWith(activeAgent: agent)
              : candidate,
        )
        .toList(growable: false);
    final updatedProfile = profiles.firstWhere(
      (candidate) => candidate.id == profileId,
    );
    _agents.registerProfile(updatedProfile);
    state = state.copyWith(
      profiles: profiles,
      activeAgent: agent,
      activeAgentCapabilities: _connectedCapabilities(key),
      approvalMode: updatedProfile.approvalMode,
      sandbox: updatedProfile.approvalMode.sandbox,
      threads: state.agentThreadLists[key] ?? const <AgentThread>[],
      models: state.agentModelLists[key] ?? const <AgentModel>[],
      threadSearch: '',
      diagnostic: null,
      approvalQueue: changingAgent
          ? const <ApprovalPrompt>[]
          : _approvalQueueFor(key, state.activeThread?.id),
      approval: changingAgent
          ? null
          : _approvalQueueFor(key, state.activeThread?.id).firstOrNull,
      workspacePickerVisible: changingAgent
          ? false
          : state.workspacePickerVisible,
      workspaceLoading: changingAgent ? false : state.workspaceLoading,
      workspaceError: changingAgent ? null : state.workspaceError,
      apiModelOptions: changingAgent
          ? const <ApiModelOption>[]
          : state.apiModelOptions,
      apiModelOptionsProfileId: changingAgent
          ? null
          : state.apiModelOptionsProfileId,
      apiModelOptionsLoading: changingAgent
          ? false
          : state.apiModelOptionsLoading,
      apiModelOptionsError: changingAgent ? null : state.apiModelOptionsError,
      error: changingAgent ? null : state.error,
    );
    await _persist((stored) => stored.copyWith(profiles: profiles));
    await ensureActiveAgent();
  }

  Future<void> selectApprovalMode(ApprovalMode mode) async {
    await _ensureInitialized();
    if (state.isThreadReadOnly) return;
    final profileId = state.selectedProfileId;
    if (profileId == null || state.approvalMode == mode) return;
    final profiles = state.profiles
        .map(
          (profile) => profile.id == profileId
              ? profile.copyWith(approvalMode: mode)
              : profile,
        )
        .toList(growable: false);
    final updated = profiles.firstWhereOrNull(
      (profile) => profile.id == profileId,
    );
    if (updated == null) return;
    _agents.registerProfile(updated);
    state = state.copyWith(
      profiles: profiles,
      approvalMode: mode,
      sandbox: mode.sandbox,
      error: null,
    );
    await _persist((stored) => stored.copyWith(profiles: profiles));
  }

  Future<void> ensureActiveAgent() async {
    await _initialization;
    if (!mounted) return;
    final profileId = state.selectedProfileId;
    if (profileId == null ||
        _connections.states[profileId]?.phase != ConnectionPhase.connected) {
      return;
    }
    final profile = state.profiles.firstWhereOrNull(
      (candidate) => candidate.id == profileId,
    );
    if (profile == null) return;
    final key = AgentConnectionKey(
      profileId: profileId,
      agent: state.activeAgent,
    );
    // Returning from the server list should reuse the live lane and its last
    // snapshot. Explicit refresh/search paths still call _loadAgentData.
    final agentState = _agents.states[key];
    if (agentState?.phase == ConnectionPhase.connected &&
        state.agentThreadLists.containsKey(key)) {
      if (!state.agentModelLists.containsKey(key)) {
        unawaited(_loadLaneModels(key));
      }
      _startTiming(
        'agent_load_cache',
        key,
      ).finish(count: state.agentThreadLists[key]!.length, cacheHit: true);
      return;
    }
    await _loadAgentData(key, profile, includeModels: true);
  }

  Future<void> installRemoteSetup(String proxyUrl) async {
    await _ensureInitialized();
    final prompt = state.remoteSetup;
    final profileId = state.selectedProfileId;
    if (prompt == null || profileId == null) return;
    final key = AgentConnectionKey(profileId: profileId, agent: prompt.agent);
    if (_setupRequests.containsKey(key) || !_setupStarting.add(key)) return;

    try {
      late final String normalizedProxy;
      try {
        normalizedProxy = RemoteBootstrap.validateProxyUrl(proxyUrl);
      } catch (error) {
        _setError(error, '代理地址无效');
        return;
      }
      final sourceProfile = state.profiles.firstWhereOrNull(
        (candidate) => candidate.id == profileId,
      );
      if (sourceProfile == null) return;
      final profile = sourceProfile.copyWith(proxyUrl: normalizedProxy);
      _setupProfiles[key] = profile;
      final profiles = state.profiles
          .map(
            (candidate) => candidate.id == profileId
                ? candidate.copyWith(proxyUrl: normalizedProxy)
                : candidate,
          )
          .toList(growable: false);
      state = state.copyWith(profiles: profiles, error: null);
      _connections.registerProfile(profile);
      _agents.registerProfile(profile);
      await _persist(
        (stored) => stored.copyWith(
          profiles: stored.profiles
              .map(
                (candidate) => candidate.id == profileId
                    ? candidate.copyWith(proxyUrl: normalizedProxy)
                    : candidate,
              )
              .toList(growable: false),
        ),
      );
      if (!mounted || !_isCurrentSetupProfile(key, profile)) return;

      _updateSetupState(
        key,
        (current) => current.copyWith(
          prompt: prompt.copyWith(
            targetVersion: _agentVersion(profile, key.agent),
          ),
          inProgress: true,
          progress: '准备安装',
          percent: 0,
          detail: '',
          downloadPercent: null,
          downloadedBytes: null,
          totalBytes: null,
          bytesPerSecond: null,
          elapsedSeconds: null,
          progressIndeterminate: false,
          minimized: false,
        ),
      );
      late final Future<void> request;
      request = _runRemoteSetup(key, profile).whenComplete(() {
        if (identical(_setupRequests[key], request)) {
          _setupRequests.remove(key);
        }
      });
      _setupRequests[key] = request;
      await request;
    } finally {
      _setupStarting.remove(key);
    }
  }

  Future<void> _runRemoteSetup(
    AgentConnectionKey key,
    ServerProfile profile,
  ) async {
    try {
      await _agents.installRuntime(
        profile,
        key.agent,
        onProgress: (progress) {
          if (!mounted || !_isCurrentSetupProfile(key, profile)) return;
          _updateSetupState(
            key,
            (current) => current.copyWith(
              inProgress: true,
              progress: progress.message,
              percent: progress.percent.clamp(0, 100).toInt(),
              detail: progress.detail,
              downloadPercent: progress.downloadPercent,
              downloadedBytes: progress.downloadedBytes,
              totalBytes: progress.totalBytes,
              bytesPerSecond: progress.bytesPerSecond,
              elapsedSeconds: progress.elapsedSeconds,
              progressIndeterminate: progress.indeterminate,
            ),
          );
        },
      );
      final inspection = await _agents.inspectRuntime(profile, key.agent);
      if (inspection.compatibleCommand == null) {
        throw StateError('安装完成，但未检测到兼容的 ${key.agent.label}');
      }
      if (!mounted || !_isCurrentSetupProfile(key, profile)) return;
      _removeSetupState(key);
      if (_connections.states[key.profileId]?.phase ==
          ConnectionPhase.connected) {
        await _loadAgentData(
          key,
          profile,
          includeModels: true,
          runtimePrepared: true,
        );
      }
    } catch (error) {
      if (!mounted || !_isCurrentSetupProfile(key, profile)) return;
      final message = _message(error, '远程 Agent 安装失败');
      _updateSetupState(
        key,
        (current) => current.copyWith(
          inProgress: false,
          progress: '安装失败',
          detail: message,
          downloadPercent: null,
        ),
      );
      if (_isActiveKey(key)) state = state.copyWith(error: message);
    }
  }

  void cancelRemoteSetup() {
    final prompt = state.remoteSetup;
    final profileId = state.selectedProfileId;
    if (prompt == null || profileId == null) return;
    final key = AgentConnectionKey(profileId: profileId, agent: prompt.agent);
    if (state.agentSetupStates[key]?.inProgress == true) return;
    _removeSetupState(key);
    unawaited(_agents.disconnect(profileId, agent: key.agent));
  }

  void minimizeRemoteSetup() {
    final prompt = state.remoteSetup;
    final profileId = state.selectedProfileId;
    if (prompt == null || profileId == null) return;
    final key = AgentConnectionKey(profileId: profileId, agent: prompt.agent);
    final setup = state.agentSetupStates[key];
    if (setup == null) return;
    state = state.copyWith(
      remoteSetup: null,
      setupInProgress: false,
      setupProgress: '',
      setupProgressPercent: 0,
      setupProgressDetail: '',
      setupDownloadPercent: null,
      setupDownloadedBytes: null,
      setupTotalBytes: null,
      setupBytesPerSecond: null,
      setupElapsedSeconds: null,
      setupProgressIndeterminate: false,
      agentSetupStates: Map.unmodifiable({
        ...state.agentSetupStates,
        key: setup.copyWith(minimized: true),
      }),
    );
  }

  /// Reopens a minimized remote runtime installation for the active lane.
  ///
  /// The installation task remains owned by [agentSetupStates], so restoring
  /// the dialog never starts a second download request.
  void resumeRemoteSetup() {
    final profileId = state.selectedProfileId;
    if (profileId == null) return;
    final key = AgentConnectionKey(
      profileId: profileId,
      agent: state.activeAgent,
    );
    final setup = state.agentSetupStates[key];
    if (setup?.prompt == null) return;
    _showRemoteSetup(key);
  }

  Future<void> uninstallRemoteRuntime(String profileId) async {
    await _ensureInitialized();
    final profile = state.profiles.firstWhereOrNull(
      (candidate) => candidate.id == profileId,
    );
    if (profile == null) throw StateError('服务器配置不存在');
    if (_connections.states[profileId]?.phase != ConnectionPhase.connected) {
      throw StateError('请先连接 SSH 服务器');
    }
    final agent = state.selectedProfileId == profileId
        ? state.activeAgent
        : profile.activeAgent;
    final key = AgentConnectionKey(profileId: profileId, agent: agent);
    _clearSubAgentNavigation(key);
    _clearSetupStates(profileId);
    await _agents.uninstallRuntime(profile, agent);
    if (!mounted ||
        !state.profiles.any((candidate) => candidate.id == profileId)) {
      return;
    }
    final threadLists = Map<AgentConnectionKey, List<AgentThread>>.of(
      state.agentThreadLists,
    )..remove(key);
    final modelLists = Map<AgentConnectionKey, List<AgentModel>>.of(
      state.agentModelLists,
    )..remove(key);
    _clearAgentThreadPagination(key);
    _threadCaches.remove(key);
    unawaited(_threadListCacheStore.remove(key));
    _invalidateThreadTitles((candidate) => candidate == key);
    unawaited(_threadSnapshotStore.removeScope(_snapshotScope(profile, agent)));
    _clearSubAgentHistory(threadPreferenceKey(key.profileId, key.agent, ''));
    _subAgentTurns.removeWhere(
      (storageKey, _) => storageKey.startsWith(
        threadPreferenceKey(key.profileId, key.agent, ''),
      ),
    );
    _resumeNotificationBuffers.remove(key);
    _remoteModelsByLane.remove(key);
    state = state.copyWith(
      agentThreadLists: Map.unmodifiable(threadLists),
      agentModelLists: Map.unmodifiable(modelLists),
      threads: _isActiveKey(key) ? const <AgentThread>[] : state.threads,
      models: _isActiveKey(key) ? const <AgentModel>[] : state.models,
      activeAgentCapabilities: _isActiveKey(key)
          ? AgentCapabilities.none
          : state.activeAgentCapabilities,
      diagnostic: _isActiveKey(key)
          ? '托管 ${agent.label} 已卸载'
          : state.diagnostic,
    );
  }

  Future<void> refreshThreads({bool silent = false}) async {
    await _initialization;
    if (!mounted) return;
    final profileId = state.selectedProfileId;
    if (profileId == null) return;
    final profile = state.profiles.firstWhereOrNull(
      (candidate) => candidate.id == profileId,
    );
    if (profile == null) return;
    final key = AgentConnectionKey(
      profileId: profileId,
      agent: state.activeAgent,
    );
    await _loadAgentData(key, profile, silent: silent);
  }

  bool get activeThreadListHasMore {
    final profileId = state.selectedProfileId;
    if (profileId == null) return false;
    final key = AgentConnectionKey(
      profileId: profileId,
      agent: state.activeAgent,
    );
    if (_agentThreadCursorSearches[key] != state.threadSearch.trim()) {
      return false;
    }
    final cursor = _agentThreadNextCursors[key];
    return cursor?.trim().isNotEmpty ?? false;
  }

  int? get activeThreadListTotal {
    final profileId = state.selectedProfileId;
    if (profileId == null) return null;
    final total =
        _threadTotals[AgentConnectionKey(
          profileId: profileId,
          agent: state.activeAgent,
        )];
    return total?.$1 == state.threadSearch.trim() ? total?.$2 : null;
  }

  /// Loads the next server-provided thread-list page for the active lane.
  /// Requests are deduplicated and an old cursor cannot append into a newer
  /// search/refresh result.
  Future<void> loadMoreThreads() async {
    await _initialization;
    if (!mounted) return;
    final profileId = state.selectedProfileId;
    if (profileId == null) return;
    final profile = state.profiles.firstWhereOrNull(
      (candidate) => candidate.id == profileId,
    );
    if (profile == null) return;
    final key = AgentConnectionKey(
      profileId: profileId,
      agent: state.activeAgent,
    );
    final activeLoad = _agentLoadRequests[key];
    if (activeLoad != null) await activeLoad;
    if (!mounted || !_isActiveKey(key)) return;
    final cursor = _agentThreadNextCursors[key]?.trim();
    if (cursor == null ||
        cursor.isEmpty ||
        _agentThreadCursorSearches[key] != state.threadSearch.trim()) {
      return;
    }
    final pending = _agentThreadPageRequests[key];
    if (pending != null) return pending;
    final search = state.threadSearch.trim();
    late final Future<void> request;
    request = _loadMoreThreadsPage(key, cursor: cursor, searchTerm: search)
        .whenComplete(() {
          if (identical(_agentThreadPageRequests[key], request)) {
            _agentThreadPageRequests.remove(key);
          }
        });
    _agentThreadPageRequests[key] = request;
    return request;
  }

  Future<void> _loadMoreThreadsPage(
    AgentConnectionKey key, {
    required String cursor,
    required String searchTerm,
  }) async {
    final revision = _agentLoadRevisions[key];
    final generation = _agents.generation(key);
    try {
      final page = await _agents.listMoreThreads(
        key,
        cursor: cursor,
        searchTerm: searchTerm,
      );
      if (!mounted ||
          !_isActiveKey(key) ||
          _agentLoadRevisions[key] != revision ||
          !_agents.isCurrentGeneration(key, generation) ||
          state.threadSearch.trim() != searchTerm ||
          _agentThreadCursorSearches[key] != searchTerm ||
          _agentThreadNextCursors[key] != cursor) {
        return;
      }
      final current = state.agentThreadLists[key] ?? const <AgentThread>[];
      final merged = _mergeListedThreads(current, page.threads);
      final lists = Map<AgentConnectionKey, List<AgentThread>>.of(
        state.agentThreadLists,
      )..[key] = merged;
      _agentThreadNextCursors[key] = page.nextCursor;
      if (page.totalCount != null) {
        _threadTotals[key] = (searchTerm.trim(), page.totalCount!);
      } else if (page.nextCursor?.isNotEmpty != true) {
        _threadTotals[key] = (searchTerm.trim(), merged.length);
      }
      _rememberListedThreadRoles(key, page.threads);
      state = state.copyWith(
        agentThreadLists: Map.unmodifiable(lists),
        threads: merged,
        diagnostic: null,
      );
    } catch (error) {
      if (mounted &&
          _isActiveKey(key) &&
          _agentLoadRevisions[key] == revision &&
          _agents.isCurrentGeneration(key, generation) &&
          state.threadSearch.trim() == searchTerm &&
          _agentThreadCursorSearches[key] == searchTerm &&
          _agentThreadNextCursors[key] == cursor) {
        state = state.copyWith(
          error: _message(error, '读取更多会话失败'),
          diagnostic: _message(error, '读取更多会话失败'),
        );
      }
    }
  }

  Future<void> showAgentSettings() async {
    await _ensureInitialized();
    if (state.agentSettingsVisible ||
        state.agentSettingsSaving ||
        state.agentSettingsTesting) {
      return;
    }
    if (!state.activeAgentCapabilities.globalSettings) return;
    final profileId = state.selectedProfileId;
    final agent = state.activeAgent;
    final profile = profileId == null
        ? null
        : state.profiles.firstWhereOrNull(
            (candidate) => candidate.id == profileId,
          );
    if (profile == null) return;
    final key = AgentConnectionKey(profileId: profile.id, agent: agent);
    if (_agents.states[key]?.phase != ConnectionPhase.connected) {
      state = state.copyWith(error: '服务器未连接，无法读取 ${agent.label} 配置');
      return;
    }

    final requestId = ++_agentSettingsRequestId;
    final generation = _agents.generation(key);
    _workspaceRequestId++;
    _workspaceStateProfileId = null;
    _agentSettingsProfileId = profile.id;
    _agentSettingsAgent = agent;
    state = state.copyWith(
      agentSettingsVisible: true,
      agentSettingsLoading: true,
      agentSettingsSaving: false,
      agentSettingsTesting: false,
      agentSettings: null,
      agentSettingsTestResult: null,
      agentSettingsError: null,
      workspacePickerVisible: false,
      workspaceLoading: false,
      workspaceCurrentPath: '',
      workspaceParentPath: null,
      workspaceDirectories: const <RemoteDirectory>[],
      workspaceError: null,
    );
    try {
      final settings = await _agents.readGlobalSettings(key, profile);
      if (!_isAgentSettingsRequestCurrent(
        requestId,
        profile,
        agent,
        generation,
      )) {
        return;
      }
      state = state.copyWith(
        agentSettingsLoading: false,
        agentSettings: settings,
        agentSettingsError: null,
      );
    } catch (error) {
      if (!_isAgentSettingsRequestCurrent(
        requestId,
        profile,
        agent,
        generation,
      )) {
        return;
      }
      state = state.copyWith(
        agentSettingsLoading: false,
        agentSettingsError: _message(error, '无法读取 ${agent.label} 全局配置'),
      );
    }
  }

  void dismissAgentSettings() {
    if (state.agentSettingsSaving || state.agentSettingsTesting) return;
    _closeAgentSettings();
  }

  Future<void> testAgentSettings({
    required String baseUrl,
    required String apiKey,
    required String proxyUrl,
    required String testModel,
  }) async {
    await _ensureInitialized();
    if (!state.agentSettingsVisible ||
        state.agentSettings == null ||
        state.agentSettingsLoading ||
        state.agentSettingsSaving ||
        state.agentSettingsTesting ||
        !state.activeAgentCapabilities.globalSettings) {
      return;
    }
    final profileId = state.selectedProfileId;
    final agent = state.activeAgent;
    final profile = profileId == null
        ? null
        : state.profiles.firstWhereOrNull(
            (candidate) => candidate.id == profileId,
          );
    if (profile == null) return;
    final key = AgentConnectionKey(profileId: profile.id, agent: agent);
    if (_agents.states[key]?.phase != ConnectionPhase.connected) {
      state = state.copyWith(
        agentSettingsError: '服务器未连接，无法测试 ${agent.label} API',
      );
      return;
    }

    final requestId = ++_agentSettingsRequestId;
    final generation = _agents.generation(key);
    _agentSettingsProfileId = profile.id;
    _agentSettingsAgent = agent;
    _diagnostics.info(
      'AgentSettings',
      'test_requested profile=${profile.id} agent=${agent.name} '
          'baseUrl=${baseUrl.trim().isNotEmpty ? 'configured' : 'default'} '
          'apiKey=${apiKey.trim().isNotEmpty ? 'configured' : 'missing'} '
          'proxy=${proxyUrl.trim().isNotEmpty ? 'configured' : 'none'} '
          'model=${testModel.trim().isNotEmpty ? 'configured' : 'missing'}',
    );
    state = state.copyWith(
      agentSettingsTesting: true,
      agentSettingsTestResult: null,
      agentSettingsError: null,
    );
    try {
      final result = await _agents.testGlobalSettings(
        key,
        profile,
        baseUrl: baseUrl,
        apiKey: apiKey,
        proxyUrl: proxyUrl,
        testModel: testModel,
      );
      if (!_isAgentSettingsRequestCurrent(
        requestId,
        profile,
        agent,
        generation,
      )) {
        return;
      }
      state = state.copyWith(
        agentSettingsTesting: false,
        agentSettingsTestResult: result,
        agentSettingsError: null,
      );
      _diagnostics.info(
        'AgentSettings',
        'test_completed profile=${profile.id} agent=${agent.name} '
            'successful=${result.successful} '
            'reason=${_agentSettingsTestReason(result)}',
      );
    } catch (error) {
      if (!_isAgentSettingsRequestCurrent(
        requestId,
        profile,
        agent,
        generation,
      )) {
        return;
      }
      final message = _message(error, '无法测试 ${agent.label} API 连接');
      state = state.copyWith(
        agentSettingsTesting: false,
        agentSettingsTestResult: null,
        agentSettingsError: message,
      );
      _diagnostics.warn(
        'AgentSettings',
        'test_failed profile=${profile.id} agent=${agent.name} '
            'error=${error.runtimeType}',
      );
    }
  }

  Future<void> saveAgentSettings({
    required String baseUrl,
    required String apiKey,
    required String proxyUrl,
    required String defaultModel,
    required String defaultSubagentModel,
    required String defaultReasoningEffort,
    required String testModel,
    required String websocketPolicy,
    required bool preserveCurrentProvider,
    required int contextLimit,
  }) async {
    await _ensureInitialized();
    if (!state.agentSettingsVisible ||
        state.agentSettings == null ||
        state.agentSettingsLoading ||
        state.agentSettingsSaving ||
        state.agentSettingsTesting ||
        !state.activeAgentCapabilities.globalSettings) {
      return;
    }
    final profileId = state.selectedProfileId;
    final agent = state.activeAgent;
    final profile = profileId == null
        ? null
        : state.profiles.firstWhereOrNull(
            (candidate) => candidate.id == profileId,
          );
    if (profile == null) return;

    late final String normalizedDefaultModel;
    late final String normalizedDefaultSubagentModel;
    late final String normalizedDefaultEffort;
    late final String normalizedTestModel;
    try {
      normalizedDefaultModel = normalizeAgentModelId(agent, defaultModel);
      // 空值即 跟随主模型；"inherit" 是 CLI 自己的写法，一并归一化为空。
      final requestedDefaultSubagent = defaultSubagentModel.trim();
      normalizedDefaultSubagentModel =
          agent != AgentKind.claudeCode ||
              requestedDefaultSubagent.isEmpty ||
              requestedDefaultSubagent.toLowerCase() == 'inherit'
          ? ''
          : normalizeAgentModelId(agent, requestedDefaultSubagent);
      normalizedDefaultEffort = state.activeAgentCapabilities.reasoningEffort
          ? agent == AgentKind.claudeCode
                ? normalizeClaudeCodeReasoningEffort(defaultReasoningEffort)
                : normalizeCodexReasoningEffort(defaultReasoningEffort)
          : '';
      normalizedTestModel = normalizeAgentModelId(agent, testModel);
      if (agent == AgentKind.codex) {
        normalizeCodexWebSocketPolicy(websocketPolicy);
      }
    } catch (error) {
      state = state.copyWith(
        agentSettingsError: _message(error, '${agent.label} 配置格式错误'),
      );
      return;
    }

    final key = AgentConnectionKey(profileId: profile.id, agent: agent);
    if (_agents.states[key]?.phase != ConnectionPhase.connected) {
      state = state.copyWith(
        agentSettingsError: '服务器未连接，无法保存 ${agent.label} 配置',
      );
      return;
    }
    final effectivePreserveCurrentProvider =
        agent == AgentKind.codex || preserveCurrentProvider;
    final preserveExistingThreads = _preserveThreadsAfterSettingsSave(
      agent: agent,
      currentSettings: state.agentSettings!,
      preserveCurrentProvider: effectivePreserveCurrentProvider,
    );
    final requestId = ++_agentSettingsRequestId;
    final generation = _agents.generation(key);
    _agentSettingsProfileId = profile.id;
    _agentSettingsAgent = agent;
    _diagnostics.info(
      'AgentSettings',
      'save_requested profile=${profile.id} agent=${agent.name} '
          'baseUrl=${baseUrl.trim().isNotEmpty ? 'configured' : 'default'} '
          'apiKey=${apiKey.trim().isNotEmpty ? 'provided' : 'unchanged'} '
          'proxy=${proxyUrl.trim().isNotEmpty ? 'configured' : 'none'} '
          'defaultModel=${normalizedDefaultModel.isNotEmpty ? 'configured' : 'none'} '
          'testModel=${normalizedTestModel.isNotEmpty ? 'configured' : 'none'}',
    );
    state = state.copyWith(
      agentSettingsSaving: true,
      agentSettingsTestResult: null,
      agentSettingsError: null,
    );

    var saved = false;
    var stage = 'remote_write';
    try {
      await _agents.writeGlobalSettings(
        key,
        profile,
        baseUrl: baseUrl,
        apiKey: apiKey,
        proxyUrl: proxyUrl,
        defaultModel: normalizedDefaultModel,
        defaultSubagentModel: normalizedDefaultSubagentModel,
        defaultReasoningEffort: normalizedDefaultEffort,
        websocketPolicy: agent == AgentKind.codex ? websocketPolicy : null,
        preserveCurrentProvider: effectivePreserveCurrentProvider,
        contextLimit: contextLimit,
      );
      stage = 'profile_persist';
      await _updateProfileAgentDefaults(
        profileId: profile.id,
        agent: agent,
        defaultModel: normalizedDefaultModel,
        defaultSubagentModel: normalizedDefaultSubagentModel,
        defaultEffort: normalizedDefaultEffort,
        testModel: normalizedTestModel,
        contextWindowTokens: contextLimit,
      );
      saved = true;
      if (_isAgentSettingsRequestCurrent(
        requestId,
        profile,
        agent,
        generation,
      )) {
        _closeAgentSettings();
      }
    } catch (error) {
      _diagnostics.warn(
        'AgentSettings',
        'save_failed profile=${profile.id} agent=${agent.name} '
            'stage=$stage error=${error.runtimeType}',
      );
      if (_isAgentSettingsRequestCurrent(
        requestId,
        profile,
        agent,
        generation,
      )) {
        state = state.copyWith(
          agentSettingsSaving: false,
          agentSettingsError: _message(error, '无法保存 ${agent.label} 全局配置'),
        );
      }
    }
    if (!saved || !mounted) return;

    final updatedProfile = state.profiles.firstWhereOrNull(
      (candidate) => candidate.id == profile.id,
    );
    if (updatedProfile == null) return;
    try {
      await _restartAgentAfterSettingsSave(
        key,
        updatedProfile,
        preserveExistingThreads: preserveExistingThreads,
      );
      _diagnostics.info(
        'AgentSettings',
        'save_completed profile=${profile.id} agent=${agent.name} '
            'restart=success',
      );
    } catch (error) {
      _diagnostics.warn(
        'AgentSettings',
        'save_restart_failed profile=${profile.id} agent=${agent.name} '
            'error=${error.runtimeType}',
      );
      if (mounted) {
        state = state.copyWith(
          error:
              '${agent.label} 配置已保存，但重新连接失败：'
              '${_message(error, '请手动重新连接')}',
        );
      }
    }
  }

  Future<Uint8List> loadImagePreview(
    String path, {
    bool forceReload = false,
    void Function(int receivedBytes, int totalBytes)? onProgress,
  }) async {
    await _ensureInitialized();
    final profileId = state.selectedProfileId;
    if (profileId == null) throw StateError('未选择服务器');
    return _connections.readRemoteImage(
      profileId,
      path,
      forceReload: forceReload,
      onProgress: onProgress,
    );
  }

  Future<void> showWorkspacePicker() async {
    await _ensureInitialized();
    if (state.agentSettingsVisible) return;
    final profile = _activeHostProfile();
    if (profile == null) return;
    final cachedPath = _workspaceStateProfileId == profile.id
        ? state.workspaceCurrentPath.trim()
        : '';
    final path = profile.workspace.trim().isNotEmpty
        ? profile.workspace.trim()
        : cachedPath;
    await _browseWorkspace(
      profile,
      state.activeAgent,
      path.isEmpty ? null : path,
      initial: true,
    );
  }

  Future<void> browseWorkspace(String? path) async {
    await _ensureInitialized();
    final profile = _activeHostProfile();
    if (profile == null) return;
    await _browseWorkspace(profile, state.activeAgent, path);
  }

  Future<void> confirmWorkspace() async {
    await _ensureInitialized();
    final profile = _activeHostProfile();
    final path = state.workspaceCurrentPath.trim();
    if (profile == null ||
        !state.workspacePickerVisible ||
        state.workspaceLoading ||
        state.workspaceError != null ||
        _workspaceStateProfileId != profile.id ||
        path.isEmpty) {
      return;
    }
    final key = AgentConnectionKey(
      profileId: profile.id,
      agent: state.activeAgent,
    );
    final retryFailedAgent =
        profile.workspace.trim() != path &&
        _agents.states[key]?.phase == ConnectionPhase.failed;
    _workspaceRequestId++;
    state = state.copyWith(
      workspacePickerVisible: false,
      workspaceLoading: false,
      workspaceError: null,
    );
    await saveProfile(
      profile.copyWith(workspace: path, workspacePromptShown: true),
    );
    if (retryFailedAgent &&
        mounted &&
        _isActiveKey(key) &&
        state.screen == AppScreen.threads &&
        _activeHostProfile()?.workspace == path) {
      await ensureActiveAgent();
    }
  }

  void dismissWorkspacePicker() {
    _workspaceRequestId++;
    state = state.copyWith(
      workspacePickerVisible: false,
      workspaceLoading: false,
      workspaceError: null,
    );
  }

  Future<void> _browseWorkspace(
    ServerProfile profile,
    AgentKind agent,
    String? path, {
    bool initial = false,
  }) async {
    final requestId = ++_workspaceRequestId;
    _workspaceStateProfileId = profile.id;
    state = state.copyWith(
      workspacePickerVisible: true,
      workspaceLoading: true,
      workspaceError: null,
    );
    try {
      final listing = await _listWithInitialHomeFallback(
        path,
        list: (path) => _connections.listDirectories(profile, path),
        fallbackToHome: initial,
        isCurrent: () => _isWorkspaceRequestCurrent(requestId, profile, agent),
      );
      if (!_isWorkspaceRequestCurrent(requestId, profile, agent)) return;
      _workspaceStateProfileId = profile.id;
      state = state.copyWith(
        workspaceLoading: false,
        workspaceCurrentPath: listing.currentPath,
        workspaceParentPath: listing.parentPath,
        workspaceDirectories: listing.directories,
        workspaceError: null,
      );
    } catch (error) {
      if (!_isWorkspaceRequestCurrent(requestId, profile, agent)) return;
      state = state.copyWith(
        workspaceLoading: false,
        workspaceError: _message(error, '无法读取目录'),
      );
    }
  }

  bool _isWorkspaceRequestCurrent(
    int requestId,
    ServerProfile profile,
    AgentKind agent,
  ) {
    if (!mounted ||
        requestId != _workspaceRequestId ||
        !state.workspacePickerVisible ||
        state.selectedProfileId != profile.id ||
        state.activeAgent != agent) {
      return false;
    }
    final current = state.profiles.firstWhereOrNull(
      (candidate) => candidate.id == profile.id,
    );
    return current != null &&
        current.hasSameConnectionIdentity(profile) &&
        _connections.states[profile.id]?.phase == ConnectionPhase.connected;
  }

  void _showInitialWorkspacePickerIfNeeded(
    AgentConnectionKey key,
    ServerProfile connectedProfile,
  ) {
    if (!mounted || !_isActiveKey(key)) return;
    final profile = state.profiles.firstWhereOrNull(
      (candidate) => candidate.id == key.profileId,
    );
    if (profile == null ||
        !profile.hasSameConnectionIdentity(connectedProfile) ||
        profile.workspacePromptShown) {
      return;
    }

    final updated = profile.copyWith(workspacePromptShown: true);
    final profiles = state.profiles
        .map((candidate) => candidate.id == updated.id ? updated : candidate)
        .toList(growable: false);
    _connections.registerProfile(updated);
    _agents.registerProfile(updated);
    state = state.copyWith(profiles: profiles);
    unawaited(
      _persist(
        (stored) => stored.copyWith(
          profiles: stored.profiles
              .map(
                (candidate) => candidate.id == updated.id ? updated : candidate,
              )
              .toList(growable: false),
        ),
      ),
    );
    if (updated.workspace.trim().isNotEmpty || state.workspacePickerVisible) {
      return;
    }

    _workspaceStateProfileId = updated.id;
    state = state.copyWith(
      workspacePickerVisible: true,
      workspaceLoading: true,
      workspaceCurrentPath: '/',
      workspaceParentPath: null,
      workspaceDirectories: const <RemoteDirectory>[],
      workspaceError: null,
    );
    unawaited(_browseWorkspace(updated, key.agent, null));
  }

  void showFileManager() {
    unawaited(_showFileManager());
  }

  Future<void> _showFileManager() async {
    await _ensureInitialized();
    final profile = _activeHostProfile();
    if (profile == null) {
      state = state.copyWith(error: '服务器未连接，无法打开文件管理');
      return;
    }
    final initialPath =
        state.fileManagerProfileId == profile.id &&
            state.fileManagerCurrentPath.trim().isNotEmpty
        ? state.fileManagerCurrentPath
        : profile.workspace.trim().isEmpty
        ? '.'
        : profile.workspace;
    _fileManagerListRequestId++;
    _fileManagerOperationRequestId++;
    state = state.copyWith(
      screen: AppScreen.fileManager,
      fileManagerProfileId: profile.id,
      fileManagerLoading: true,
      fileManagerCurrentPath: initialPath,
      fileManagerParentPath: null,
      fileManagerEntries: const <RemoteFileEntry>[],
      fileManagerClipboard: null,
      fileManagerOperation: null,
      fileManagerError: null,
    );
    await _browseFileManager(profile, initialPath, initial: true);
  }

  void closeFileManager() {
    _invalidateFileManagerRequests();
    final connected =
        state.selectedProfileId != null &&
        _connections.states[state.selectedProfileId]?.phase ==
            ConnectionPhase.connected;
    state = _resetFileManagerState(
      state,
      screen: connected ? AppScreen.threads : AppScreen.servers,
    );
  }

  void refreshFileManager() {
    final path = state.fileManagerCurrentPath.trim();
    if (path.isNotEmpty) browseFileManager(path);
  }

  void browseFileManagerParent() {
    final parent = state.fileManagerParentPath;
    if (state.screen != AppScreen.fileManager ||
        state.fileManagerLoading ||
        parent == null) {
      return;
    }
    browseFileManager(parent);
  }

  void browseFileManager(String path) {
    final profile = _activeFileManagerProfile();
    if (profile == null || state.fileManagerOperation != null) return;
    unawaited(_browseFileManager(profile, path));
  }

  Future<T> _listWithInitialHomeFallback<T>(
    String? path, {
    required Future<T> Function(String?) list,
    required bool fallbackToHome,
    required bool Function() isCurrent,
  }) async {
    try {
      return await list(path);
    } catch (error) {
      if (fallbackToHome &&
          path != null &&
          path != '.' &&
          isMissingRemoteDirectory(error) &&
          isCurrent()) {
        return list(null);
      }
      rethrow;
    }
  }

  Future<void> _browseFileManager(
    ServerProfile profile,
    String path, {
    bool initial = false,
  }) async {
    final requestId = ++_fileManagerListRequestId;
    state = state.copyWith(fileManagerLoading: true, fileManagerError: null);
    try {
      final listing = await _listWithInitialHomeFallback(
        path,
        list: (path) => _connections.listRemoteFiles(profile, path),
        fallbackToHome: initial,
        isCurrent: () => _isFileManagerRequestCurrent(requestId, profile),
      );
      if (!_isFileManagerRequestCurrent(requestId, profile)) return;
      state = state.copyWith(
        fileManagerLoading: false,
        fileManagerCurrentPath: listing.currentPath,
        fileManagerParentPath: listing.parentPath,
        fileManagerEntries: listing.entries,
        fileManagerError: null,
      );
    } catch (error) {
      if (!_isFileManagerRequestCurrent(requestId, profile)) return;
      state = state.copyWith(
        fileManagerLoading: false,
        fileManagerError: _message(error, '无法读取目录'),
      );
    }
  }

  Future<void> uploadRemoteFiles(
    Iterable<LocalRemoteFileUpload> uploads,
  ) async {
    final files = uploads.toList(growable: false);
    if (files.isEmpty) return;
    await _runFileManagerOperation(
      label: '正在上传 ${files.length} 个文件',
      successMessage: '已上传 ${files.length} 个文件',
      action: (profile, directory) async {
        for (final file in files) {
          await _connections.uploadRemoteFile(
            profile,
            directory,
            file.name,
            file.chunks,
            declaredSize: file.sizeBytes,
          );
        }
      },
    );
  }

  Future<void> downloadFileManagerFile(
    String path, {
    required Future<void> Function(Uint8List chunk) writeChunk,
  }) async {
    if (path.trim().isEmpty) return;
    await _runFileManagerOperation(
      label: '正在下载文件',
      successMessage: '已保存到本地',
      rethrowError: true,
      action: (profile, _) => _connections.downloadRemoteFile(
        profile,
        path,
        writeChunk: writeChunk,
      ),
    );
  }

  Future<void> renameRemoteFile(RemoteFileEntry entry, String newName) =>
      _runFileManagerOperation(
        label: '正在重命名',
        successMessage: '已重命名',
        action: (profile, _) =>
            _connections.renameRemoteFile(profile, entry.path, newName),
      );

  Future<void> createRemoteDirectory(String name) => _runFileManagerOperation(
    label: '正在新建文件夹',
    successMessage: '已新建文件夹',
    action: (profile, directory) =>
        _connections.createRemoteDirectory(profile, directory, name),
  );

  Future<void> deleteRemoteFiles(Iterable<RemoteFileEntry> entries) {
    final paths = entries.map((entry) => entry.path).toSet().toList();
    if (paths.isEmpty) return Future<void>.value();
    return _runFileManagerOperation(
      label: '正在删除 ${paths.length} 项',
      successMessage: '已删除 ${paths.length} 项',
      action: (profile, _) => _connections.deleteRemoteFiles(profile, paths),
    );
  }

  void copyRemoteFiles(Iterable<RemoteFileEntry> entries) {
    _setRemoteFileClipboard(entries, RemoteFileTransferMode.copy);
  }

  void cutRemoteFiles(Iterable<RemoteFileEntry> entries) {
    _setRemoteFileClipboard(entries, RemoteFileTransferMode.move);
  }

  void _setRemoteFileClipboard(
    Iterable<RemoteFileEntry> entries,
    RemoteFileTransferMode mode,
  ) {
    if (_activeFileManagerProfile() == null ||
        state.fileManagerOperation != null) {
      return;
    }
    final selected = <String, RemoteFileEntry>{};
    for (final entry in entries) {
      if (entry.path.trim().isNotEmpty) selected[entry.path] = entry;
    }
    if (selected.isEmpty) return;
    state = state.copyWith(
      fileManagerClipboard: RemoteFileClipboard(
        entries: selected.values.toList(growable: false),
        mode: mode,
      ),
      fileManagerError: null,
    );
  }

  Future<void> pasteRemoteFiles() async {
    final clipboard = state.fileManagerClipboard;
    if (clipboard == null || clipboard.entries.isEmpty) return;
    await _runFileManagerOperation(
      label: clipboard.mode == RemoteFileTransferMode.copy
          ? '正在复制 ${clipboard.entries.length} 项'
          : '正在移动 ${clipboard.entries.length} 项',
      successMessage: clipboard.mode == RemoteFileTransferMode.copy
          ? '已复制 ${clipboard.entries.length} 项'
          : '已移动 ${clipboard.entries.length} 项',
      clearClipboardOnSuccess: clipboard.mode == RemoteFileTransferMode.move,
      action: (profile, directory) => _connections.transferRemoteFiles(
        profile,
        clipboard.entries.map((entry) => entry.path).toList(growable: false),
        directory,
        clipboard.mode,
      ),
    );
  }

  Future<void> _runFileManagerOperation({
    required String label,
    required String successMessage,
    required Future<void> Function(ServerProfile profile, String directory)
    action,
    bool clearClipboardOnSuccess = false,
    bool rethrowError = false,
  }) async {
    final profile = _activeFileManagerProfile();
    final directory = state.fileManagerCurrentPath.trim();
    if (profile == null ||
        directory.isEmpty ||
        state.fileManagerOperation != null) {
      return;
    }
    final requestId = ++_fileManagerOperationRequestId;
    _fileManagerListRequestId++;
    state = state.copyWith(
      fileManagerLoading: false,
      fileManagerOperation: label,
      fileManagerError: null,
    );
    try {
      await action(profile, directory);
      final listing = await _connections.listRemoteFiles(profile, directory);
      if (!_isFileManagerOperationCurrent(requestId, profile)) return;
      state = state.copyWith(
        fileManagerLoading: false,
        fileManagerCurrentPath: listing.currentPath,
        fileManagerParentPath: listing.parentPath,
        fileManagerEntries: listing.entries,
        fileManagerClipboard: clearClipboardOnSuccess
            ? null
            : state.fileManagerClipboard,
        fileManagerOperation: null,
        fileManagerError: null,
        diagnostic: successMessage,
      );
    } catch (error, stackTrace) {
      if (_isFileManagerOperationCurrent(requestId, profile)) {
        state = state.copyWith(
          fileManagerLoading: false,
          fileManagerOperation: null,
          fileManagerError: _message(error, '文件操作失败'),
        );
      }
      if (rethrowError) Error.throwWithStackTrace(error, stackTrace);
    }
  }

  ServerProfile? _activeHostProfile() {
    final profileId = state.selectedProfileId;
    if (profileId == null ||
        _connections.states[profileId]?.phase != ConnectionPhase.connected) {
      return null;
    }
    return state.profiles.firstWhereOrNull(
      (candidate) => candidate.id == profileId,
    );
  }

  ServerProfile? _activeFileManagerProfile() {
    if (state.screen != AppScreen.fileManager ||
        state.fileManagerProfileId == null ||
        state.fileManagerProfileId != state.selectedProfileId) {
      return null;
    }
    return _activeHostProfile();
  }

  bool _isFileManagerRequestCurrent(int requestId, ServerProfile profile) =>
      mounted &&
      requestId == _fileManagerListRequestId &&
      _isFileManagerProfileCurrent(profile);

  bool _isFileManagerOperationCurrent(int requestId, ServerProfile profile) =>
      mounted &&
      requestId == _fileManagerOperationRequestId &&
      _isFileManagerProfileCurrent(profile);

  bool _isFileManagerProfileCurrent(ServerProfile profile) {
    final current = _activeFileManagerProfile();
    return current != null && current.hasSameConnectionIdentity(profile);
  }

  void _invalidateFileManagerRequests() {
    _fileManagerListRequestId++;
    _fileManagerOperationRequestId++;
  }

  AppUiState _resetFileManagerState(AppUiState current, {AppScreen? screen}) =>
      current.copyWith(
        screen: screen ?? current.screen,
        fileManagerProfileId: null,
        fileManagerLoading: false,
        fileManagerCurrentPath: '',
        fileManagerParentPath: null,
        fileManagerEntries: const <RemoteFileEntry>[],
        fileManagerClipboard: null,
        fileManagerOperation: null,
        fileManagerError: null,
      );

  Future<int> downloadRemoteFile(
    String path, {
    required Future<void> Function(Uint8List chunk) writeChunk,
  }) async {
    await _ensureInitialized();
    final profileId = state.selectedProfileId;
    if (profileId == null) throw StateError('未选择服务器');
    final profile = state.profiles.firstWhereOrNull(
      (candidate) => candidate.id == profileId,
    );
    if (profile == null) throw StateError('未选择服务器');
    return _connections.downloadRemoteFile(
      profile,
      path,
      writeChunk: writeChunk,
    );
  }

  final _attachmentUploads =
      Expando<({ServerProfile profile, Future<PendingAttachment> result})>();
  int _localAttachmentSequence = 0;

  /// Keeps picker results locally. No SSH upload occurs until the message is
  /// actually dispatched (not when a running conversation queues it).
  Future<void> uploadAttachments(
    Iterable<LocalAttachmentUpload> uploads,
  ) async {
    await _ensureInitialized();
    if (!mounted || state.isThreadReadOnly || state.loading) return;
    final items = uploads.toList(growable: false);
    final profileId = state.selectedProfileId;
    final threadId = state.activeThread?.id;
    if (items.isEmpty ||
        profileId == null ||
        threadId == null ||
        threadId.isEmpty) {
      return;
    }
    var attachments = List<PendingAttachment>.of(state.attachments);
    Object? firstError;
    for (final item in items) {
      try {
        attachments = prepareLocalAttachments([item], existing: attachments);
      } catch (error) {
        firstError ??= error;
      }
    }
    state = state.copyWith(
      attachments: List.unmodifiable(attachments),
      error: firstError == null ? null : _message(firstError, '添加附件失败'),
    );
  }

  /// Validates and stages a message's local files without mutating the composer
  /// or touching the server. Queue editors can discard the result on cancel.
  List<PendingAttachment> prepareLocalAttachments(
    Iterable<LocalAttachmentUpload> uploads, {
    List<PendingAttachment> existing = const [],
  }) {
    final attachments = List<PendingAttachment>.of(existing);
    // Queue payloads stay in memory; keep the complete local outbox bounded,
    // independently of the per-message 40 MiB / eight-attachment limits.
    final sources = <LocalAttachmentUpload>{
      for (final attachment in [
        ...state.attachments,
        ...attachments,
        ..._queuedAttachments,
      ])
        if (attachment.localUpload != null) attachment.localUpload!,
    };
    var retainedBytes = sources.fold<int>(
      0,
      (sum, item) => sum + item.bytes.length,
    );
    var messageBytes = attachments.fold<int>(
      0,
      (sum, item) => sum + (item.localUpload?.bytes.length ?? 0),
    );
    for (final item in uploads) {
      if (attachments.length >= maxPendingAttachmentCount) {
        throw StateError('每条消息最多保留 $maxPendingAttachmentCount 个附件');
      }
      final isText = item.textContent != null;
      final maxBytes = isText
          ? maxInlineTextAttachmentBytes
          : maxLocalAttachmentBytes;
      if (item.bytes.isEmpty) throw StateError('附件不能为空');
      if (item.bytes.length > maxBytes) {
        throw StateError(isText ? '文本附件不能超过 512 KB' : '附件不能超过 20 MB');
      }
      if (messageBytes + item.bytes.length > maxPendingAttachmentTotalBytes) {
        throw StateError('每条消息的附件总大小不能超过 40 MB');
      }
      if (retainedBytes + item.bytes.length > 80 * 1024 * 1024) {
        throw StateError('待发送附件总大小不能超过 80 MB，请先发送或删除部分消息');
      }
      final local = LocalAttachmentUpload(
        name: item.name,
        bytes: Uint8List.fromList(item.bytes).asUnmodifiableView(),
        mimeType: item.mimeType,
        textContent: item.textContent,
      );
      attachments.add(
        PendingAttachment(
          name: item.name,
          remotePath: '',
          localId: 'local-attachment-${++_localAttachmentSequence}',
          localUpload: local,
          mimeType: item.mimeType,
          textContent: item.textContent,
        ),
      );
      messageBytes += item.bytes.length;
      retainedBytes += item.bytes.length;
    }
    return List.unmodifiable(attachments);
  }

  /// Resolves only the captured message's attachments. Successful files are
  /// reused if a later file or the turn request fails, so retries do not upload
  /// them repeatedly. Expando ownership lets removed local payloads be freed.
  Future<List<PendingAttachment>> _uploadMessageAttachments(
    ServerProfile profile,
    List<PendingAttachment> attachments, {
    required bool Function() isCurrent,
  }) async {
    final resolved = <PendingAttachment>[];
    for (final attachment in attachments) {
      if (!mounted || !isCurrent()) throw StateError('附件发送已取消');
      final local = attachment.localUpload;
      if (local == null) {
        if (attachment.remotePath.isEmpty) throw StateError('附件已不可用，请重新添加');
        resolved.add(attachment);
        continue;
      }
      var cached = _attachmentUploads[local];
      if (cached != null &&
          !cached.profile.hasSameConnectionIdentity(profile)) {
        throw StateError('服务器连接配置已更新，请重新添加附件');
      }
      if (cached == null) {
        final result = _connections
            .uploadAttachment(
              profile,
              local.name,
              local.bytes,
              maxBytes: local.textContent == null
                  ? maxLocalAttachmentBytes
                  : maxInlineTextAttachmentBytes,
            )
            .then((path) => attachment.copyWith(remotePath: path));
        cached = (profile: profile, result: result);
        _attachmentUploads[local] = cached;
      }
      try {
        resolved.add(await cached.result);
      } catch (_) {
        if (identical(_attachmentUploads[local]?.result, cached.result)) {
          _attachmentUploads[local] = null;
        }
        rethrow;
      }
      if (!mounted || !isCurrent()) throw StateError('附件发送已取消');
    }
    return List.unmodifiable(resolved);
  }

  /// Stages selected local diagnostic sessions as compressed file attachments.
  /// Nothing is sent here; the existing composer send action remains the only
  /// operation that submits them to the active conversation.
  Future<void> addDebugLogAttachments(Iterable<String> logIds) async {
    await _ensureInitialized();
    if (!mounted || state.isThreadReadOnly) return;
    final profileId = state.selectedProfileId;
    final threadId = state.activeThread?.id;
    if (profileId == null || threadId == null) return;
    final key = AgentConnectionKey(
      profileId: profileId,
      agent: state.activeAgent,
    );
    final navigationGeneration = _sessionNavigationGenerations[key] ?? 0;
    bool isCurrent() =>
        mounted &&
        _isCurrentSessionNavigation(key, navigationGeneration, threadId) &&
        state.screen == AppScreen.work &&
        !state.isThreadReadOnly;
    final ids = logIds
        .map((id) => id.trim())
        .where((id) => id.isNotEmpty)
        .toSet();
    if (ids.isEmpty) return;
    final availableSlots = maxPendingAttachmentCount - state.attachments.length;
    if (availableSlots <= 0) {
      state = state.copyWith(error: '输入框最多保留 $maxPendingAttachmentCount 个附件');
      return;
    }
    final uploads = <LocalAttachmentUpload>[];
    Object? firstError;
    for (final id in ids.take(availableSlots)) {
      try {
        final bytes = await _diagnostics.attachmentBytes(id);
        if (bytes == null || bytes.isEmpty) {
          throw StateError('所选 Debug 日志已不可用');
        }
        uploads.add(
          LocalAttachmentUpload(
            name: 'agent-diagnostic-${id.endsWith('.gz') ? id : '$id.gz'}',
            bytes: bytes,
            mimeType: 'application/gzip',
          ),
        );
      } catch (error) {
        firstError ??= error;
      }
    }
    if (uploads.isNotEmpty && isCurrent()) await uploadAttachments(uploads);
    if (firstError != null && isCurrent()) {
      state = state.copyWith(error: _message(firstError, '添加 Debug 日志失败'));
    }
  }

  void removeAttachment(String attachmentId) {
    if (state.isThreadReadOnly) return;
    if (!mounted || attachmentId.trim().isEmpty) return;
    state = state.copyWith(
      attachments: state.attachments
          .where((attachment) => attachment.id != attachmentId)
          .toList(growable: false),
    );
  }

  Future<void> createThread() async {
    await _ensureInitialized();
    final profileId = state.selectedProfileId;
    if (profileId == null || state.loading || state.submitting) return;
    final profile = state.profiles.firstWhereOrNull(
      (candidate) => candidate.id == profileId,
    );
    if (profile == null) return;
    final key = AgentConnectionKey(
      profileId: profileId,
      agent: state.activeAgent,
    );
    _clearSubAgentNavigation(key);
    final settings = profile.modelSettings(key.agent);
    state = state.copyWith(submitting: true, error: null);
    try {
      await _agents.connect(profile, key.agent);
      final preferred = settings.preferredModel.trim();
      final session = await _agents.startThread(
        key,
        cwd: profile.workspace.trim().isEmpty ? null : profile.workspace.trim(),
        model: _modelForRequest(key, preferred, null),
        approvalMode: profile.approvalMode,
        sandbox: profile.approvalMode.sandbox,
      );
      if (!mounted || !_isActiveKey(key)) return;
      _threadTotals.remove(key);
      _lastReturnRefresh.remove(key);
      final threads = <AgentThread>[
        session.thread,
        ...state.threads.where((thread) => thread.id != session.thread.id),
      ];
      final lists = Map<AgentConnectionKey, List<AgentThread>>.of(
        state.agentThreadLists,
      )..[key] = List<AgentThread>.unmodifiable(threads);
      state = state.copyWith(
        agentThreadLists: Map.unmodifiable(lists),
        threads: threads,
        submitting: false,
      );
      final cache = _threadCaches.putIfAbsent(key, ThreadSessionCache.new);
      cache.put(
        session.thread,
        session.timeline,
        nextTurnsCursor: session.nextTurnsCursor,
        reachedHistoryStart: _canConfirmHistoryStart(session),
        tokenUsage: session.tokenUsage,
      );
      _rememberNewThreadForTitle(profile, key, session.thread.id);
      _threadGoals.remove(
        threadPreferenceKey(key.profileId, key.agent, session.thread.id),
      );
      _showThreadSnapshot(key, session, loading: false, activeGoal: null);
    } catch (error) {
      if (mounted && _isActiveKey(key)) {
        state = state.copyWith(
          submitting: false,
          loading: false,
          error: _message(error, '新建会话失败'),
        );
      }
    }
  }

  bool get canRepairActiveThread => !state.submitting && _repairSourceReady;

  Future<void> repairActiveThread() => _repairActiveThread();

  String? get originalRepairBlockReason => _originalRepairBlockReason;

  String? get historyRepairBlockReason => _historyRepairBlockReason;

  Future<String?> reconnectActiveThread() => _repairOriginalThread(null);

  Future<String?> rebuildActiveThread({bool restore = false}) =>
      _repairOriginalThread(restore ? 'restore' : 'repair');

  bool get supportsActiveThreadFork {
    final profileId = state.selectedProfileId;
    if (state.screen != AppScreen.work ||
        state.activeAgent != AgentKind.codex ||
        state.activeThread == null ||
        state.isThreadReadOnly ||
        profileId == null) {
      return false;
    }
    final key = AgentConnectionKey(
      profileId: profileId,
      agent: AgentKind.codex,
    );
    return _isHostAndAgentConnected(key) && _agents.supportsForkAtTurn(key);
  }

  bool isCompletedTurn(String turnId) {
    if (turnId.isEmpty) return false;
    _indexTurnActions();
    return _completedForkTurns.contains(turnId);
  }

  void _indexTurnActions() {
    // Freezed's list view compares the identity of its underlying list. Scan
    // once per timeline change, not once per visible footer on every frame.
    final timeline = state.timeline;
    if (_forkStatusTimeline != timeline) {
      _forkStatusTimeline = timeline;
      final completed = <String>{};
      final otherStatuses = <String>{};
      final finalAnswers = <String, TimelineEntry>{};
      final lastMessages = <String, TimelineEntry>{};
      final firstUsers = <String, TimelineEntry>{};
      for (final entry in timeline) {
        final id = entry.turnId;
        if (id.isEmpty) continue;
        if (entry.kind == TimelineKind.userMessage) {
          firstUsers.putIfAbsent(id, () => entry);
        }
        if (entry.turnStatus.isNotEmpty) {
          (entry.turnStatus == 'completed' ? completed : otherStatuses).add(id);
        }
        if (entry.kind != TimelineKind.agentMessage) continue;
        lastMessages[id] = entry;
        if (entry.agentMessagePhase == 'final_answer') {
          finalAnswers[id] = entry;
        } else if (isCodexRestrictedAnswer(entry) &&
            entry.agentMessagePhase.isEmpty) {
          // A restricted legacy item could be the final answer. Don't fall
          // back to a different, earlier answer on its behalf.
          finalAnswers.remove(id);
        }
      }
      _firstUserMessages = firstUsers;
      _completedForkTurns = completed..removeAll(otherStatuses);
      _lastReplies = {
        for (final id in _completedForkTurns)
          if ((finalAnswers[id] ?? lastMessages[id]) case final reply?
              when _isCopyableAnswer(reply))
            id: reply,
      };
    }
  }

  static bool _isCopyableAnswer(TimelineEntry row) =>
      row.kind == TimelineKind.agentMessage &&
      !isCodexRestrictedAnswer(row) &&
      (row.agentMessagePhase == 'final_answer' ||
          row.agentMessagePhase.isEmpty) &&
      (row.detailsItemId.isNotEmpty || row.text.trim().isNotEmpty);

  TimelineEntry? finalReplyForTurn(String turnId) {
    if (state.screen != AppScreen.work ||
        state.activeAgent != AgentKind.codex ||
        state.activeThread == null ||
        !isCompletedTurn(turnId)) {
      return null;
    }
    return _lastReplies[turnId];
  }

  Future<String?> textForCopyAtTurn(String turnId) async {
    final reply = finalReplyForTurn(turnId);
    if (reply == null) return null;
    String? fullText(TimelineEntry row) =>
        row.detailsItemId.isEmpty &&
            _isCopyableAnswer(row) &&
            !row.text.endsWith(codexTextTruncationMarker)
        ? row.text
        : null;
    if (reply.detailsItemId.isEmpty) return fullText(reply);

    final profileId = state.selectedProfileId;
    if (profileId == null) return null;
    final threadId = state.activeThread!.id;
    final key = AgentConnectionKey(
      profileId: profileId,
      agent: state.activeAgent,
    );
    final navigation = _sessionNavigationGenerations[key] ?? 0;
    final generation = _agents.generation(key);
    final remote = _agents.remoteGeneration(key);
    // A long historical reply is normally just a preview. Fetch that exact
    // item on demand, without expanding the visible row or moving the scroll.
    final details = await _agents.readHistoryItem(
      key,
      threadId: threadId,
      turnId: turnId,
      itemId: reply.detailsItemId,
    );
    if (!_isCurrentSessionNavigation(key, navigation, threadId) ||
        _agents.generation(key) != generation ||
        _agents.remoteGeneration(key) != remote) {
      return null;
    }
    final current = finalReplyForTurn(turnId);
    if (current == null || current.id != reply.id) return null;
    if (current.detailsItemId.isEmpty) return fullText(current);
    // Never copy a stale detail if the native item changed during the read.
    if (details.notifications.isNotEmpty ||
        current.detailsItemId != reply.detailsItemId) {
      return null;
    }
    final row = details.timeline
        .where(
          (e) =>
              e.id == reply.detailsItemId &&
              e.turnId == turnId &&
              e.kind == TimelineKind.agentMessage,
        )
        .singleOrNull;
    return row == null ? null : fullText(row);
  }

  bool get _forkSourceIdle =>
      !state.loading &&
      !state.running &&
      state.activeTurnId == null &&
      !state.messageSending &&
      state.queuedMessages.isEmpty &&
      state.approvalQueue.isEmpty &&
      state.approval == null &&
      !state.attachmentUploading &&
      state.attachments.isEmpty;

  bool canForkAtTurn(String turnId) =>
      supportsActiveThreadFork &&
      !state.submitting &&
      _forkSourceIdle &&
      isCompletedTurn(turnId);

  Future<void> forkAtTurn(String turnId) async {
    if (!canForkAtTurn(turnId)) return;
    final thread = state.activeThread!;
    final key = AgentConnectionKey(
      profileId: state.selectedProfileId!,
      agent: AgentKind.codex,
    );
    final navigation = _sessionNavigationGenerations[key] ?? 0;
    final generation = _agents.generation(key);
    final remoteGeneration = _agents.remoteGeneration(key);
    bool onSource() =>
        _isCurrentSessionNavigation(key, navigation, thread.id) &&
        state.screen == AppScreen.work;
    bool sameConnection() =>
        mounted &&
        _agents.isCurrentGeneration(key, generation) &&
        _agents.remoteGeneration(key) == remoteGeneration;
    bool mayCreate() =>
        onSource() &&
        sameConnection() &&
        _forkSourceIdle &&
        supportsActiveThreadFork &&
        isCompletedTurn(turnId);
    if (!_beginThreadMutation(key, thread.id)) return;
    try {
      final name = await _nextForkTitle(key, thread, mayCreate);
      if (name == null || !mayCreate()) return;
      var fork = await _agents.forkAtTurn(
        key,
        threadId: thread.id,
        turnId: turnId,
        approvalMode: state.approvalMode,
        sandbox: state.sandbox,
      );
      if (!sameConnection()) return;
      if (fork.id.trim().isEmpty || fork.id == thread.id) {
        throw StateError('Codex 未返回独立的分支会话');
      }
      // Creation succeeded. Never retry the fork in response to a rename
      // failure; the native branch is already independent and usable.
      String? renameWarning;
      try {
        await _agents.setThreadName(key, threadId: fork.id, name: name);
        if (!sameConnection()) return;
        fork = fork.copyWith(title: name);
      } catch (_) {
        if (!sameConnection()) return;
        renameWarning = '分支已创建，但自动命名未确认。可在新对话菜单中重命名，无需再次分叉。';
      }
      _threadTotals.remove(key);
      _lastReturnRefresh.remove(key);
      if (_isActiveKey(key) && state.threadSearch.trim().isEmpty) {
        final lists = _replaceLaneThread(state.agentThreadLists, key, fork);
        state = state.copyWith(agentThreadLists: lists, threads: lists[key]!);
      }
      if (!onSource()) {
        if (renameWarning != null &&
            _isActiveKey(key) &&
            state.screen == AppScreen.threads) {
          state = state.copyWith(error: renameWarning);
        }
        return;
      }
      if (!_forkSourceIdle || state.isThreadReadOnly) {
        state = state.copyWith(
          diagnostic: '分支已创建，可从会话列表打开',
          error: renameWarning,
        );
        return;
      }
      _cacheActiveThreadSession(key, expectedThreadId: thread.id);
      // Use the normal opener: it flushes the source's draft, clears child
      // navigation and loads the branch under its own (profile, agent, id).
      _startOpenThread(fork, warning: renameWarning);
    } catch (error) {
      if (onSource()) {
        _setThreadMutationError(key, thread.id, error, '从此处分叉失败');
      }
    } finally {
      if (onSource()) {
        _finishThreadMutation(key, thread.id);
      } else {
        _threadMutationLanes.remove(key);
      }
    }
  }

  Future<String?> _nextForkTitle(
    AgentConnectionKey key,
    AgentThread source,
    bool Function() mayCreate,
  ) async {
    if (source.title.length == codexMaxThreadFieldChars &&
        source.title.endsWith(codexTextTruncationMarker)) {
      throw StateError('原对话标题超长，未能读取完整标题。请先缩短标题再分叉');
    }
    final numbering = ForkThreadTitle.fromThread(source);
    for (final thread in state.agentThreadLists[key] ?? const <AgentThread>[]) {
      numbering.observe(thread.title);
    }
    // Native search is a substring filter, not an exact count, and may also
    // match inherited previews. Walk only this family's metadata pages,
    // independent of the visible UI search and pagination cursor.
    String? cursor;
    final seen = <String>{};
    final elapsed = Stopwatch()..start();
    const budget = Duration(seconds: 30);
    for (var i = 0; i < 100; i++) {
      if (!mayCreate()) return null;
      final remaining = budget - elapsed.elapsed;
      if (remaining <= Duration.zero) break;
      final request = cursor == null
          ? _agents.listThreads(key, searchTerm: numbering.searchTerm)
          : _agents.listMoreThreads(
              key,
              cursor: cursor,
              searchTerm: numbering.searchTerm,
            );
      final page = await request.timeout(
        remaining,
        onTimeout: () => throw StateError('查询分支编号超时，尚未创建分支，请稍后重试'),
      );
      if (!mayCreate()) return null;
      for (final thread in page.threads) {
        numbering.observe(thread.title);
      }
      cursor = page.nextCursor;
      if (cursor == null || cursor.trim().isEmpty) {
        final title = numbering.next;
        if (title.length > codexMaxThreadFieldChars) {
          throw StateError('编号后的标题过长，尚未创建分支。请先缩短标题再分叉');
        }
        return title;
      }
      if (!seen.add(cursor)) break;
    }
    throw StateError('未能完整核对已有分支编号，尚未创建分支');
  }

  void openThread(AgentThread thread) => _startOpenThread(thread);

  void _startOpenThread(AgentThread thread, {String? warning}) {
    final profileId = state.selectedProfileId;
    if (profileId == null) return;
    final key = AgentConnectionKey(
      profileId: profileId,
      agent: state.activeAgent,
    );
    final currentGeneration = _sessionNavigationGenerations[key] ?? 0;
    final starting = _startingThreadOpen;
    final pending =
        _threadOpenRequests[threadPreferenceKey(
          profileId,
          key.agent,
          thread.id,
        )];
    if ((starting?.key == key &&
            starting?.threadId == thread.id &&
            starting?.generation == currentGeneration) ||
        (pending?.generation == currentGeneration &&
            _isActiveThread(key, thread.id))) {
      return;
    }
    // Capture the target before the first await. A second tap or a back action
    // must invalidate this navigation without letting its completion pop the
    // newly selected conversation.
    _clearSubAgentNavigation(key);
    final intent = (
      key: key,
      threadId: thread.id,
      generation: _sessionNavigationGenerations[key]!,
    );
    _startingThreadOpen = intent;
    unawaited(
      _openThread(
        thread,
        key,
        intent.generation,
        warning: warning,
      ).whenComplete(() {
        if (_startingThreadOpen == intent) _startingThreadOpen = null;
      }),
    );
  }

  Future<void> retryActiveThread() async {
    final thread = state.activeThread;
    final profileId = state.selectedProfileId;
    if (thread == null ||
        profileId == null ||
        state.loading ||
        state.submitting ||
        !thread.isExternallyOwned ||
        state.screen == AppScreen.agentWork) {
      return;
    }
    final key = AgentConnectionKey(
      profileId: profileId,
      agent: state.activeAgent,
    );
    if (!_isHostAndAgentConnected(key)) {
      state = state.copyWith(error: '服务器连接已断开，请重新连接后重试');
      return;
    }
    await _openThreadInternal(
      thread: thread,
      targetScreen: AppScreen.work,
      agentName: null,
      navigationGeneration: _advanceSessionNavigation(key),
    );
  }

  Future<void> forceTakeoverActiveThread() async {
    await _ensureInitialized();
    final thread = state.activeThread;
    final profileId = state.selectedProfileId;
    if (thread == null ||
        profileId == null ||
        !thread.isExternallyOwned ||
        state.activeAgent != AgentKind.codex ||
        state.screen == AppScreen.agentWork ||
        state.loading ||
        state.submitting) {
      return;
    }
    final profile = state.profiles.firstWhereOrNull(
      (candidate) => candidate.id == profileId,
    );
    final host = profile == null ? null : _connections.client(profileId);
    if (profile == null || host is! RemoteServerScriptClient) {
      state = state.copyWith(error: '当前服务器不支持安全的 Codex 接管');
      return;
    }
    final key = AgentConnectionKey(
      profileId: profileId,
      agent: AgentKind.codex,
    );
    var generation = _sessionNavigationGenerations[key] ?? 0;
    bool current() =>
        _isCurrentSessionNavigation(key, generation, thread.id) &&
        state.screen == AppScreen.work;
    _flushPendingDraft();
    state = state.copyWith(loading: true, submitting: true, error: null);
    try {
      // Close this app's lane first, then terminate only matching Codex
      // app-server processes owned by the authenticated SSH user.
      await _agents.disconnect(profileId, agent: AgentKind.codex);
      if (!current()) return;
      final output = await (host as RemoteServerScriptClient).runShellScript(
        buildCodexForceTakeoverScript(),
        timeout: const Duration(seconds: 15),
        maxOutputBytes: 64 * 1024,
      );
      if (!current()) return;
      if (!RegExp(r'CODEX_TAKEOVER\|terminated\|[1-9]').hasMatch(output)) {
        throw StateError('未找到可接管的 Codex app-server，仍保持只读');
      }
      generation = _advanceSessionNavigation(key);
      await _openThreadInternal(
        thread: thread,
        targetScreen: AppScreen.work,
        agentName: null,
        navigationGeneration: generation,
      );
    } catch (error) {
      if (current()) {
        state = state.copyWith(
          loading: false,
          submitting: false,
          error: _message(error, '强制接管失败，仍保持只读'),
        );
      }
    }
  }

  /// A bookmark is scoped to an existing local profile. Never accept host,
  /// workspace or authentication parameters from an Android VIEW intent.
  Future<void> openConversationDeepLink(
    ConversationDeepLink link, {
    required Future<bool> Function(ServerProfile) confirmConnection,
  }) async {
    await _ensureInitialized();
    if (!mounted) return;
    if (_openingConversationLink) {
      state = state.copyWith(error: '正在打开另一个会话链接，请稍后重试');
      return;
    }
    final profile = state.profiles.firstWhereOrNull(
      (p) => p.id == link.profileId,
    );
    if (profile == null) {
      state = state.copyWith(error: '此设备没有该链接对应的服务器配置');
      return;
    }
    if (state.selectedProfileId == profile.id &&
        state.activeAgent == link.agent &&
        (state.screen == AppScreen.work ||
            state.screen == AppScreen.agentWork) &&
        state.activeThread?.id == link.threadId) {
      return;
    }
    if (state.submitting ||
        state.attachmentUploading ||
        state.approvalQueue.isNotEmpty ||
        state.pendingFingerprint != null ||
        state.remoteSetup != null ||
        state.workspacePickerVisible ||
        state.agentSettingsVisible ||
        state.screen == AppScreen.terminal ||
        state.screen == AppScreen.fileManager) {
      state = state.copyWith(error: '请先结束当前操作，再打开会话链接');
      return;
    }
    _openingConversationLink = true;
    try {
      final disconnected =
          _connections.states[profile.id]?.phase != ConnectionPhase.connected;
      if (disconnected && !await confirmConnection(profile)) return;
      if (!mounted ||
          !(state.profiles
                  .firstWhereOrNull((p) => p.id == profile.id)
                  ?.hasSameConnectionIdentity(profile) ??
              false)) {
        return;
      }
      // Preserve the old thread's scoped draft before selecting another lane.
      if (state.screen == AppScreen.work ||
          state.screen == AppScreen.agentWork) {
        backToThreadList();
      }
      if (state.selectedProfileId != profile.id ||
          state.screen != AppScreen.threads) {
        await _selectProfile(profile.id, loadAgent: false);
      }
      if (!mounted || state.selectedProfileId != profile.id) return;
      if (_connections.states[profile.id]?.phase != ConnectionPhase.connected) {
        if (!disconnected) throw StateError('服务器已断开，请重新打开链接');
        // Use the normal saved profile/fingerprint flow, never approve a new
        // or changed fingerprint on behalf of a link.
        await requestConnect(profile);
        if (!mounted || state.selectedProfileId != profile.id) return;
        if (state.pendingFingerprint != null) {
          state = state.copyWith(error: '请先核对 SSH 指纹，连接后重新打开会话链接');
          return;
        }
        if (_connections.states[profile.id]?.phase !=
            ConnectionPhase.connected) {
          return;
        }
      }
      if (state.activeAgent != link.agent) {
        await _selectAgent(link.agent);
      } else {
        await ensureActiveAgent();
      }
      final key = AgentConnectionKey(profileId: profile.id, agent: link.agent);
      final generation = _sessionNavigationGenerations[key] ?? 0;
      bool current() =>
          mounted &&
          _isActiveKey(key) &&
          state.screen == AppScreen.threads &&
          (_sessionNavigationGenerations[key] ?? 0) == generation;
      if (!current()) return;
      if (!_isHostAndAgentConnected(key)) {
        if (state.error == null) {
          state = state.copyWith(error: '${link.agent.label} 未连接，无法打开会话链接');
        }
        return;
      }
      // A link can reference a thread outside the first page or a child
      // timeline. Resolve real metadata; never manufacture a writable thread.
      var thread = state.agentThreadLists[key]?.firstWhereOrNull(
        (t) => t.id == link.threadId,
      );
      if (thread == null) {
        final snapshot = await _agents.readThread(
          key,
          link.threadId,
          externallyOwned: false,
        );
        if (snapshot.thread.id == link.threadId) thread = snapshot.thread;
      }
      if (!current()) return;
      if (thread == null) throw StateError('未找到此会话，可能已归档或删除');
      _subAgentThreadRegistry.rememberSource(key, thread.id, thread.source);
      openThread(thread);
    } catch (error) {
      if (mounted && state.selectedProfileId == profile.id) {
        state = state.copyWith(error: _message(error, '无法打开会话链接'));
      }
    } finally {
      _openingConversationLink = false;
    }
  }

  /// Opens a thread referenced by a completion-notification payload.  The
  /// notification may arrive for an inactive server/agent lane, so selection
  /// and data hydration are serialized before the normal thread opener runs.
  Future<void> openCompletedThread(
    String profileId,
    AgentKind agent,
    String threadId,
  ) async {
    final normalizedProfileId = profileId.trim();
    final normalizedThreadId = threadId.trim();
    if (normalizedProfileId.isEmpty || normalizedThreadId.isEmpty) return;
    await _ensureInitialized();
    final profile = state.profiles.firstWhereOrNull(
      (candidate) => candidate.id == normalizedProfileId,
    );
    if (profile == null || !mounted) return;

    await _selectProfile(normalizedProfileId);
    if (!mounted || state.selectedProfileId != normalizedProfileId) return;
    if (state.activeAgent != agent) {
      await _selectAgent(agent);
      if (!mounted || state.activeAgent != agent) return;
    }

    final key = AgentConnectionKey(
      profileId: normalizedProfileId,
      agent: agent,
    );
    if (!mounted || !_isActiveKey(key)) return;
    if (_connections.states[normalizedProfileId]?.phase !=
        ConnectionPhase.connected) {
      state = state.copyWith(error: '服务器连接已断开，请重新连接后打开会话');
      return;
    }

    var thread = state.agentThreadLists[key]?.firstWhereOrNull(
      (candidate) => candidate.id == normalizedThreadId,
    );
    final intent = _sessionNavigationGenerations[key] ?? 0;
    bool current() =>
        mounted &&
        _isActiveKey(key) &&
        state.screen == AppScreen.threads &&
        (_sessionNavigationGenerations[key] ?? 0) == intent;
    if (thread == null) {
      // A completion can race the initial thread-list request.
      await _loadAgentData(key, profile, includeModels: false);
      if (!current()) return;
      thread = state.agentThreadLists[key]?.firstWhereOrNull(
        (candidate) => candidate.id == normalizedThreadId,
      );
    }
    if (thread == null && agent == AgentKind.codex) {
      // Even an old notification can refer to a child. Do not fabricate a
      // writable appServer source when the target is outside the list.
      try {
        thread = await _agents.readThreadMetadata(key, normalizedThreadId);
        if (!current()) return;
        if (thread == null ||
            threadRoleFromSource(thread.source) == ThreadRole.unknown) {
          throw StateError('无法确认通知对应的会话，请从最近任务打开');
        }
        _subAgentThreadRegistry.rememberSource(key, thread.id, thread.source);
      } catch (error) {
        if (current()) {
          state = state.copyWith(error: _message(error, '无法打开通知对应的会话'));
        }
        return;
      }
    }
    if (!current()) return;
    thread ??= AgentThread(
      id: normalizedThreadId,
      title: '已完成的会话',
      cwd: profile.workspace,
      source: 'appServer',
      status: 'idle',
    );
    openThread(thread);
  }

  /// Opens a collaborator as a real, independently resumable conversation.
  /// The parent frame is kept until the child navigation has been accepted so
  /// a failed start cannot strand the user on an empty child page.
  void openSubAgentThread(String threadId, String agentName) {
    final current = state;
    final profileId = current.selectedProfileId;
    if (!current.activeAgentCapabilities.subAgents ||
        profileId == null ||
        threadId.trim().isEmpty ||
        threadId.trim() == current.activeThread?.id ||
        current.loading) {
      return;
    }
    if (current.submitting) {
      state = state.copyWith(error: '当前操作尚未完成，请稍后打开智能体');
      return;
    }
    if (!current.isThreadReadOnly && current.approvalQueue.isNotEmpty) {
      state = state.copyWith(error: '请先处理当前审批请求');
      return;
    }
    if (current.screen != AppScreen.work &&
        current.screen != AppScreen.agentWork) {
      return;
    }
    final key = AgentConnectionKey(
      profileId: profileId,
      agent: current.activeAgent,
    );
    if (_subAgentNavigationStacks
            .peek(_subAgentNavigationScope(key))
            ?.snapshot
            .activeThread
            ?.id ==
        threadId.trim()) {
      backFromSubAgentThread();
      return;
    }
    if (!_isHostAndAgentConnected(key)) {
      state = state.copyWith(error: 'Agent 连接已断开，请重新连接后打开智能体');
      return;
    }
    final parent = current.activeThread;
    if (parent == null) return;
    if (!_subAgentOpenStarting.add(key)) return;
    unawaited(
      _startSubAgentNavigation(
        key: key,
        parent: parent,
        threadId: threadId.trim(),
        agentName: agentName.trim(),
      ),
    );
  }

  Future<void> _startSubAgentNavigation({
    required AgentConnectionKey key,
    required AgentThread parent,
    required String threadId,
    required String agentName,
  }) async {
    try {
      await _openSubAgentThread(
        key: key,
        parent: parent,
        threadId: threadId,
        agentName: agentName,
      );
    } catch (error) {
      if (mounted && _isActiveKey(key)) {
        state = state.copyWith(error: _message(error, '无法打开智能体'));
      }
    } finally {
      _subAgentOpenStarting.remove(key);
    }
  }

  Future<void> _openSubAgentThread({
    required AgentConnectionKey key,
    required AgentThread parent,
    required String threadId,
    required String agentName,
  }) async {
    final intent = _sessionNavigationGenerations[key] ?? 0;
    bool stillCurrent() =>
        mounted &&
        _isCurrentSessionNavigation(key, intent, parent.id) &&
        _isHostAndAgentConnected(key);
    await _ensureInitialized();
    if (!stillCurrent()) return;
    final scope = _subAgentNavigationScope(key);
    final cache = _threadCaches.putIfAbsent(key, ThreadSessionCache.new);
    final childSnapshot = cache.get(threadId) ?? cache.getStale(threadId);
    var target =
        state.agentThreadLists[key]?.firstWhereOrNull(
          (thread) => thread.id == threadId,
        ) ??
        childSnapshot?.thread;
    if (_subAgentThreadRegistry.roleOf(key, threadId) == ThreadRole.unknown ||
        (_subAgentThreadRegistry.roleOf(key, threadId) == ThreadRole.root &&
            target == null)) {
      try {
        target = await _agents.readThreadMetadata(key, threadId);
      } catch (_) {
        if (!stillCurrent()) return;
        rethrow;
      }
      if (!stillCurrent() ||
          state.loading ||
          state.submitting ||
          (!state.isThreadReadOnly && state.approvalQueue.isNotEmpty)) {
        return;
      }
      if (target != null) {
        _subAgentThreadRegistry.rememberSource(key, threadId, target.source);
      }
    }
    if (_subAgentThreadRegistry.roleOf(key, threadId) == ThreadRole.root &&
        target != null) {
      openThread(target);
      return;
    }
    if (!_subAgentThreadRegistry.contains(key, threadId)) {
      throw StateError('无法确认此会话的来源，请从最近任务打开');
    }
    if (_subAgentNavigationStacks.size(scope) >= maxSubAgentNavigationDepth) {
      state = state.copyWith(error: '智能体嵌套层级过深，请先返回上一级');
      return;
    }
    _flushPendingDraft();
    final parentSnapshot = _SessionSnapshot.capture(state);
    final childKey = threadPreferenceKey(key.profileId, key.agent, threadId);
    // The navigation stack records where the user tapped, not lineage. A
    // collaborator can message its parent or a peer; neither inherits its turns.
    if (_subAgentParents[childKey] == parent.id) {
      final parentKey = threadPreferenceKey(
        key.profileId,
        key.agent,
        parent.id,
      );
      final inherited = <String>{
        ...?_inheritedSubAgentTurns[parentKey],
        ...?_inheritedSubAgentTurns.remove(childKey),
        for (final entry in parentSnapshot.timeline)
          if (entry.turnId.isNotEmpty) entry.turnId,
      };
      _inheritedSubAgentTurns[childKey] = inherited.length <= 2048
          ? inherited
          : inherited.skip(inherited.length - 2048).toSet();
      while (_inheritedSubAgentTurns.length > 128) {
        _inheritedSubAgentTurns.remove(_inheritedSubAgentTurns.keys.first);
      }
    }
    cache.put(
      parent,
      parentSnapshot.timeline,
      nextTurnsCursor: parentSnapshot.olderTurnsCursor,
      reachedHistoryStart:
          parentSnapshot.timeline.length < state.timeline.length ? false : null,
      tokenUsage: parentSnapshot.tokenUsage,
    );
    final frame = _SubAgentNavigationFrame(
      snapshot: parentSnapshot,
      screen: state.screen,
    );
    _subAgentNavigationStacks.push(scope, frame);

    final child =
        target ??
        AgentThread(
          id: threadId,
          title: agentName.isEmpty ? '智能体' : agentName,
          cwd: parent.cwd,
          source: 'subAgent',
          status: 'idle',
          cliVersion: state.agentConnectionStates[key]?.cliVersion ?? '',
        );
    final generation = _advanceSessionNavigation(key);
    final requestKey = threadPreferenceKey(key.profileId, key.agent, threadId);
    final accepted = await _openThreadInternal(
      thread: child,
      targetScreen: AppScreen.agentWork,
      agentName: agentName.isEmpty ? null : agentName,
      navigationGeneration: generation,
      requestKey: requestKey,
    );
    if (!accepted && mounted) {
      _subAgentNavigationStacks.popIfTop(scope, frame);
    }
  }

  /// Returns to the parent frame. Repeated back presses while the parent
  /// resume is in flight are intentionally idempotent.
  void backFromSubAgentThread() {
    final current = state;
    final profileId = current.selectedProfileId;
    if (profileId == null) return;
    if (current.submitting) {
      state = state.copyWith(error: '当前操作尚未完成，请稍后返回');
      return;
    }
    if (!current.isThreadReadOnly && current.approvalQueue.isNotEmpty) {
      state = state.copyWith(error: '请先处理当前审批请求');
      return;
    }
    final key = AgentConnectionKey(
      profileId: profileId,
      agent: current.activeAgent,
    );
    final scope = _subAgentNavigationScope(key);
    if (_subAgentNavigationStacks.isPopPending(scope)) return;
    final frame = _subAgentNavigationStacks.beginPendingPop(scope);
    if (frame == null) {
      backToThreadList();
      return;
    }
    final parent = frame.snapshot.activeThread;
    if (parent == null) {
      _subAgentNavigationStacks.completePendingPop(scope, frame);
      backToThreadList();
      return;
    }

    _flushPendingDraft();
    final childSnapshot = _SessionSnapshot.capture(current);
    final cache = _threadCaches.putIfAbsent(key, ThreadSessionCache.new);
    if (current.activeThread != null) {
      cache.put(
        current.activeThread!,
        childSnapshot.timeline,
        nextTurnsCursor: childSnapshot.olderTurnsCursor,
        reachedHistoryStart:
            childSnapshot.timeline.length < current.timeline.length
            ? false
            : null,
        tokenUsage: childSnapshot.tokenUsage,
      );
    }
    final generation = _advanceSessionNavigation(key);
    if (!_isHostAndAgentConnected(key)) {
      _restoreParentAfterLocalReturn(key, scope, frame);
      return;
    }
    final requestKey = threadPreferenceKey(key.profileId, key.agent, parent.id);
    unawaited(() async {
      final accepted = await _openThreadInternal(
        thread: parent,
        targetScreen: frame.screen,
        agentName: frame.snapshot.activeAgentName,
        initialSnapshot: frame.snapshot,
        subAgentBackNavigation: true,
        navigationGeneration: generation,
        requestKey: requestKey,
        onResumed: () {
          _subAgentNavigationStacks.completePendingPop(scope, frame);
        },
        onResumeFailure: (error) {
          if (!_subAgentNavigationStacks.cancelPendingPop(scope, frame)) {
            return true;
          }
          if (mounted && _isActiveKey(key)) {
            _restoreNavigationSnapshot(
              key,
              childSnapshot,
              targetScreen: AppScreen.agentWork,
              error: _message(error, '无法返回上级智能体'),
            );
          }
          return true;
        },
      );
      if (!accepted &&
          mounted &&
          _subAgentNavigationStacks.isPopPending(scope)) {
        _restoreParentAfterLocalReturn(key, scope, frame);
      }
    }());
  }

  void _restoreParentAfterLocalReturn(
    AgentConnectionKey key,
    String scope,
    _SubAgentNavigationFrame frame,
  ) {
    if (_subAgentNavigationStacks.completePendingPop(scope, frame) == null ||
        !mounted ||
        !_isActiveKey(key)) {
      return;
    }
    _restoreNavigationSnapshot(
      key,
      frame.snapshot,
      targetScreen: frame.screen,
      subAgentBackNavigation: true,
      error: '服务器连接已断开，已返回上级会话；重连后请重新打开会话',
    );
  }

  void _restoreNavigationSnapshot(
    AgentConnectionKey key,
    _SessionSnapshot snapshot, {
    required AppScreen targetScreen,
    required String error,
    bool subAgentBackNavigation = false,
  }) {
    final thread = snapshot.activeThread;
    if (thread == null) return;
    final cache = _threadCaches[key];
    final latest = cache?.getStale(thread.id);
    // Background events continue updating this thread during a failed return
    // or a disconnect. Restore its composer, but never roll back live output,
    // lane catalogs or the authoritative pending request queue.
    _showThreadSnapshot(
      key,
      AgentSession(
        thread: latest?.thread ?? thread,
        timeline: latest?.timeline ?? snapshot.timeline,
        nextTurnsCursor: latest == null
            ? snapshot.olderTurnsCursor
            : latest.nextTurnsCursor,
        tokenUsage:
            cache?.contextUsage(thread.id) ??
            latest?.tokenUsage ??
            snapshot.tokenUsage,
      ),
      loading: false,
      activeGoal: snapshot.activeGoal,
      targetScreen: targetScreen,
      activeAgentName: snapshot.activeAgentName,
      subAgentBackNavigation: subAgentBackNavigation,
      initialSnapshot: snapshot,
    );
    state = state.copyWith(error: error);
  }

  Future<void> _openThread(
    AgentThread thread,
    AgentConnectionKey key,
    int generation, {
    String? warning,
  }) async {
    await _ensureInitialized();
    if (!_isActiveKey(key) ||
        _sessionNavigationGenerations[key] != generation) {
      return;
    }
    _flushPendingDraft();
    final requestKey = threadPreferenceKey(key.profileId, key.agent, thread.id);
    final accepted = await _openThreadInternal(
      thread: thread,
      targetScreen: AppScreen.work,
      agentName: null,
      navigationGeneration: generation,
      requestKey: requestKey,
      expectedKey: key,
      onResumed: warning == null
          ? null
          : () => state = state.copyWith(error: warning),
    );
    if (!accepted &&
        mounted &&
        _isActiveKey(key) &&
        _sessionNavigationGenerations[key] == generation) {
      state = state.copyWith(
        screen: AppScreen.threads,
        activeThread: null,
        loading: false,
        subAgentBackNavigation: false,
      );
    }
  }

  void backToThreadList() {
    _flushPendingDraft();
    _stopExternallyOwnedRefresh();
    final profileId = state.selectedProfileId;
    if (profileId != null) {
      final key = AgentConnectionKey(
        profileId: profileId,
        agent: state.activeAgent,
      );
      _advanceSessionNavigation(key);
      _cacheActiveThreadSession(key);
      _subAgentNavigationStacks.clear(_subAgentNavigationScope(key));
    }
    state = state.copyWith(
      screen: AppScreen.threads,
      subAgentBackNavigation: false,
      activeThread: null,
      activeGoal: null,
      timeline: const <TimelineEntry>[],
      olderTurnsCursor: null,
      olderTurnsLoading: false,
      activeTurnId: null,
      running: false,
      tokenUsage: null,
      aggregateDiff: '',
      approval: null,
      approvalQueue: const <ApprovalPrompt>[],
      submitting: false,
      attachments: const <PendingAttachment>[],
      attachmentUploading: false,
      loading: false,
      diagnostic: null,
    );
    // Match the original Android behavior: show the retained list immediately,
    // then reconcile recency, preview, status, and ordering in the background.
    if (profileId != null) {
      final key = AgentConnectionKey(
        profileId: profileId,
        agent: state.activeAgent,
      );
      final now = DateTime.now();
      final last = _lastReturnRefresh[key];
      if (last == null || now.difference(last) >= const Duration(seconds: 10)) {
        _lastReturnRefresh[key] = now;
        unawaited(refreshThreads(silent: true));
      }
    }
  }

  void openServerStatus() {
    final id = state.selectedProfileId;
    if (state.screen != AppScreen.threads ||
        id == null ||
        state.connectionStates[id]?.phase != ConnectionPhase.connected) {
      return;
    }
    final profile = state.profiles.firstWhereOrNull((p) => p.id == id);
    if (profile == null || isLocalWindowsProfile(profile)) return;
    state = state.copyWith(screen: AppScreen.serverStatus);
  }

  void closeServerStatus() {
    if (mounted && state.screen == AppScreen.serverStatus) {
      state = state.copyWith(screen: AppScreen.threads);
    }
  }

  /// Shows the interactive SSH terminal for the selected server. The PTY is
  /// kept alive by [TerminalManager] when this screen is hidden.
  void openTerminal() {
    final profileId = state.selectedProfileId;
    if (profileId == null ||
        state.connectionStates[profileId]?.phase != ConnectionPhase.connected) {
      return;
    }
    state = state.copyWith(screen: AppScreen.terminal);
  }

  void closeTerminal() {
    if (!mounted) return;
    state = state.copyWith(screen: AppScreen.threads);
  }

  Future<void> loadOlderTurns() => _loadOlderTurns();

  Future<String> exportActiveThreadMarkdown() async {
    final profileId = state.selectedProfileId;
    final thread = state.activeThread;
    final screen = state.screen;
    if (profileId == null ||
        thread == null ||
        (screen != AppScreen.work && screen != AppScreen.agentWork)) {
      throw StateError('请先打开要复制的对话');
    }
    final key = AgentConnectionKey(
      profileId: profileId,
      agent: state.activeAgent,
    );
    final navigation = _sessionNavigationGenerations[key] ?? 0;
    final connection = _agents.generation(key);
    final remote = _agents.remoteGeneration(key);
    return exportThreadMarkdown(
      title: thread.title,
      threadId: thread.id,
      readThread: () =>
          _agents.readThread(key, thread.id, externallyOwned: false),
      readOlder: (cursor) => _agents.loadOlderTurns(
        key,
        threadId: thread.id,
        cursor: cursor,
        subAgentCreatedAt: _subAgentThreadCreatedAt(thread),
      ),
      readDetails: (entry) => _agents.readHistoryItem(
        key,
        threadId: thread.id,
        turnId: entry.turnId,
        itemId: entry.detailsItemId,
      ),
      visible: (rows) => _isolateSubAgentTimeline(key, thread, rows),
      currentRestrictions: () => state.timeline.where(isCodexRestrictedAnswer),
      checkCurrent: () {
        if (!_isCurrentSessionNavigation(key, navigation, thread.id) ||
            state.screen != screen ||
            _agents.generation(key) != connection ||
            _agents.remoteGeneration(key) != remote) {
          throw StateError('会话或连接已切换，请重新复制');
        }
      },
    );
  }

  Future<void> loadTimelineEntryDetails(TimelineEntry entry) async {
    final profileId = state.selectedProfileId;
    final threadId = state.activeThread?.id;
    if (profileId == null || threadId == null || entry.detailsItemId.isEmpty) {
      return;
    }
    final key = AgentConnectionKey(
      profileId: profileId,
      agent: state.activeAgent,
    );
    final navigation = _sessionNavigationGenerations[key] ?? 0;
    final connection = _agents.generation(key);
    final remote = _agents.remoteGeneration(key);
    final details = await _agents.readHistoryItem(
      key,
      threadId: threadId,
      turnId: entry.turnId,
      itemId: entry.detailsItemId,
    );
    if (!mounted ||
        !_isCurrentSessionNavigation(key, navigation, threadId) ||
        _agents.generation(key) != connection ||
        _agents.remoteGeneration(key) != remote) {
      return;
    }
    final index = state.timeline.indexWhere(
      (candidate) =>
          candidate.id == entry.id &&
          candidate.turnId == entry.turnId &&
          candidate.detailsItemId == entry.detailsItemId,
    );
    // A live item/completed may have supplied newer details while reading.
    if (index < 0) return;
    if (details.timeline.isEmpty) throw StateError('未找到这条记录的详情，请重新进入对话');
    state = state.copyWith(
      timeline: List.unmodifiable([
        ...state.timeline.take(index),
        for (final detail in details.timeline)
          detail.copyWith(turnStatus: state.timeline[index].turnStatus),
        ...state.timeline.skip(index + 1),
      ]),
    );
    for (final notification in details.notifications) {
      state = reduceCodexNotification(state, notification);
    }
    _cacheActiveThreadSession(key, expectedThreadId: threadId);
  }

  Future<void> _loadOlderTurns({bool automatic = false}) async {
    final profileId = state.selectedProfileId;
    final thread = state.activeThread;
    final initialCursor = state.olderTurnsCursor;
    if (profileId == null ||
        thread == null ||
        initialCursor == null ||
        state.olderTurnsLoading ||
        state.loading ||
        (state.screen != AppScreen.work &&
            state.screen != AppScreen.agentWork)) {
      return;
    }
    final key = AgentConnectionKey(
      profileId: profileId,
      agent: state.activeAgent,
    );
    final navigationGeneration = _sessionNavigationGenerations[key] ?? 0;
    final connectionGeneration = _agents.generation(key);
    final remoteGeneration = _agents.remoteGeneration(key);
    final requestId = ++_olderTurnsRequestId;
    var cursor = initialCursor;
    bool isCurrent() =>
        mounted &&
        _olderTurnsRequestId == requestId &&
        _isCurrentSessionNavigation(key, navigationGeneration, thread.id) &&
        _agents.generation(key) == connectionGeneration &&
        _agents.remoteGeneration(key) == remoteGeneration &&
        state.olderTurnsCursor == cursor;
    await _ensureInitialized();
    if (!isCurrent() || state.olderTurnsLoading) return;
    final profile = state.profiles.firstWhereOrNull(
      (candidate) => candidate.id == profileId,
    );
    if (profile == null) return;
    state = state.copyWith(olderTurnsLoading: true);
    final visited = <String>{};
    // A fresh boundary can walk through previously displayed rows. Keep
    // automatic backfill at one page and bound the work for a manual pull.
    final pageLimit = automatic ? 1 : 4;
    DiagnosticTiming? timing;
    try {
      while (isCurrent()) {
        visited.add(cursor);
        timing = _startTiming('thread_older_page', key, threadId: thread.id);
        final page = await _agents.loadOlderTurns(
          key,
          threadId: thread.id,
          cursor: cursor,
          subAgentCreatedAt: _subAgentThreadCreatedAt(thread),
        );
        if (!isCurrent()) return;
        final childPage = _isolateSubAgentTimeline(key, thread, page.timeline);
        final nextCursor = childPage.length == page.timeline.length
            ? page.nextCursor
            : null;
        if (nextCursor != null &&
            (nextCursor.isEmpty || visited.contains(nextCursor))) {
          throw StateError('历史分页位置未前进，请重新打开对话后再试');
        }
        // Read the live rows after every await so deltas received while
        // paging win over the older snapshot.
        final current = state.timeline;
        final history = _isolateSubAgentTimeline(
          key,
          thread,
          _normalizeResumedTimeline(
            mergeOlderTimelinePage(older: childPage, current: current),
          ),
        );
        final merged = key.agent == AgentKind.codex
            ? stripLegacyCodexConfigNotices(history)
            : history;
        final added = merged.length - current.length;
        final readAgain =
            nextCursor != null && added <= 0 && visited.length < pageLimit;
        state = state.copyWith(
          timeline: merged,
          olderTurnsCursor: nextCursor,
          olderTurnsLoading: readAgain,
        );
        final cache = _threadCaches.putIfAbsent(key, ThreadSessionCache.new);
        cache.put(
          state.activeThread ?? thread,
          merged,
          nextTurnsCursor: nextCursor,
          reachedHistoryStart:
              !page.possiblyClipped &&
              (page.itemsView == 'items' || page.itemsView == 'full'),
          tokenUsage: state.tokenUsage,
        );
        timing.finish(count: added, hasMore: nextCursor != null);
        if (!readAgain) return;
        cursor = nextCursor;
      }
    } catch (error) {
      if (isCurrent()) {
        timing?.fail(error);
        state = state.copyWith(
          olderTurnsLoading: false,
          error: automatic ? state.error : _message(error, '读取更早历史失败'),
        );
        if (automatic) {
          _diagnostics.warn('Thread', 'recent_history_backfill_failed', error);
        }
      }
    } finally {
      timing?.finish(status: TimingStatus.stale);
      if (mounted &&
          requestId == _olderTurnsRequestId &&
          state.olderTurnsLoading &&
          _isActiveThread(key, thread.id)) {
        state = state.copyWith(olderTurnsLoading: false);
      }
    }
  }

  /// Keeps the draft in memory immediately and persists it with a short
  /// debounce so rotating the screen or leaving the thread does not lose
  /// partially typed input without issuing a storage write for every key.
  void setComposerDraft(String value) {
    if (state.isThreadReadOnly) return;
    if (!mounted || state.composerDraft == value) return;
    state = state.copyWith(composerDraft: value);
    final profileId = state.selectedProfileId;
    final threadId = state.activeThread?.id;
    if (profileId == null || threadId == null || threadId.isEmpty) return;
    _pendingDraftKey = threadPreferenceKey(
      profileId,
      state.activeAgent,
      threadId,
    );
    _pendingDraftValue = value;
    _draftPersistTimer?.cancel();
    _draftPersistTimer = Timer(const Duration(milliseconds: 260), () {
      final key = _pendingDraftKey;
      final draft = _pendingDraftValue;
      _pendingDraftKey = null;
      _pendingDraftValue = null;
      if (key == null || draft == null || !mounted) return;
      unawaited(
        _persist(
          (stored) => stored.copyWith(
            composerDrafts: {...stored.composerDrafts, key: draft},
          ),
        ),
      );
    });
  }

  void _flushPendingDraft() {
    _draftPersistTimer?.cancel();
    _draftPersistTimer = null;
    final key = _pendingDraftKey;
    final draft = _pendingDraftValue;
    _pendingDraftKey = null;
    _pendingDraftValue = null;
    if (key == null || draft == null || !mounted) return;
    unawaited(
      _persist(
        (stored) => stored.copyWith(
          composerDrafts: {...stored.composerDrafts, key: draft},
        ),
      ),
    );
  }

  Future<void> sendMessage({String? text}) async {
    await _enqueueComposerMessage(text: text);
  }

  bool canEditUserMessage(TimelineEntry entry) =>
      !state.submitting && _editableHistoryEntry(entry);

  Future<bool> editUserMessage(TimelineEntry entry, String text) =>
      _editHistoryMessage(entry, text);

  bool beginEditQueuedMessage(String id) => _beginEditQueuedMessage(id);

  void cancelEditQueuedMessage(String id) => _cancelEditQueuedMessage(id);

  bool updateQueuedMessage(
    String id, {
    required String text,
    required List<PendingAttachment> attachments,
  }) => _updateQueuedMessage(id, text: text, attachments: attachments);

  void deleteQueuedMessage(String id) => _deleteQueuedMessage(id);

  Future<void> steerQueuedMessage(String id) => _steerQueuedMessage(id);

  /// Answers a non-blocking question without consuming the main composer's
  /// draft or attachments. The originating question remains bound to its
  /// profile, Agent, thread and navigation generation across reconnects.
  Future<bool> answerAsyncQuestion({
    required String profileId,
    required AgentKind agent,
    required String threadId,
    required TimelineEntry entry,
    required Map<String, String> answers,
  }) async {
    await _ensureInitialized();
    final key = AgentConnectionKey(profileId: profileId, agent: agent);
    final navigationGeneration = _sessionNavigationGenerations[key] ?? 0;
    bool isCurrent() {
      if (!mounted ||
          state.screen != AppScreen.work ||
          state.isThreadReadOnly ||
          !_isActiveThread(key, threadId) ||
          (_sessionNavigationGenerations[key] ?? 0) != navigationGeneration ||
          entry.id.isEmpty ||
          entry.kind != TimelineKind.agentMessage ||
          entry.questions.isEmpty) {
        return false;
      }
      final current = state.timeline.firstWhereOrNull(
        (candidate) =>
            candidate.id == entry.id &&
            candidate.turnId == entry.turnId &&
            candidate.kind == TimelineKind.agentMessage,
      );
      if (current == null ||
          current.questions.length != entry.questions.length) {
        return false;
      }
      for (var index = 0; index < entry.questions.length; index++) {
        if (current.questions[index] != entry.questions[index]) return false;
      }
      return true;
    }

    if (!isCurrent() ||
        answers.keys.any(
          (id) => !entry.questions.any((question) => question.id == id),
        )) {
      return false;
    }
    final replies = <Map<String, Object?>>[];
    for (var index = 0; index < entry.questions.length; index++) {
      final question = entry.questions[index];
      final answer = answers[question.id]?.trim() ?? '';
      if (answer.isEmpty) continue;
      replies.add({
        'questionItemId': asyncQuestionItemId(entry, index),
        'question': question.question,
        'answer': answer,
      });
    }
    if (replies.isEmpty) return false;
    return _sendMessage(
      text:
          '<send_user_message_question_reply>\n'
          '${jsonEncode(replies)}\n'
          '</send_user_message_question_reply>',
      preserveComposer: true,
      isCurrent: isCurrent,
    );
  }

  Future<bool> _sendMessage({
    String? text,
    bool preserveComposer = false,
    bool Function()? isCurrent,
  }) async {
    await _ensureInitialized();
    if (!mounted ||
        state.isThreadReadOnly ||
        state.loading ||
        isCurrent?.call() == false) {
      return false;
    }
    final profileId = state.selectedProfileId;
    final thread = state.activeThread;
    if (profileId == null ||
        thread == null ||
        state.submitting ||
        (!preserveComposer && state.attachmentUploading)) {
      return false;
    }
    final profile = state.profiles.firstWhereOrNull(
      (candidate) => candidate.id == profileId,
    );
    if (profile == null) return false;
    final draftBeforeSend = text ?? state.composerDraft;
    final content = draftBeforeSend.trimRight();
    final attachments = preserveComposer
        ? const <PendingAttachment>[]
        : List<PendingAttachment>.unmodifiable(state.attachments);
    if (content.trim().isEmpty && attachments.isEmpty) return false;
    final steeringTurnId = state.running ? state.activeTurnId?.trim() : null;
    if (state.running && (steeringTurnId == null || steeringTurnId.isEmpty)) {
      state = state.copyWith(error: '当前回合仍在运行，尚未收到回合 ID，请稍后再试');
      return false;
    }
    if (steeringTurnId?.isNotEmpty == true &&
        !state.activeAgentCapabilities.steerTurn) {
      state = state.copyWith(error: '${state.activeAgent.label} 不支持连续发送');
      return false;
    }
    final key = AgentConnectionKey(
      profileId: profileId,
      agent: state.activeAgent,
    );
    final sendNavigationGeneration = _sessionNavigationGenerations[key] ?? 0;
    bool canApplyToCurrentThread() =>
        mounted &&
        _isActiveThread(key, thread.id) &&
        (!preserveComposer ||
            (_sessionNavigationGenerations[key] ?? 0) ==
                sendNavigationGeneration);
    final modelSettings = profile.modelSettings(state.activeAgent);
    final selectedModel = state.selectedModel;
    final selectedEffort = state.selectedEffort;
    final selectedModels = state.models;
    // 子 Agent 模型只取设置页全局默认值；会话级覆盖已移除，空值表示
    // 跟随主模型，由 bridge 转成 CLI 自己的 "inherit"。
    final subagentModel =
        state.activeAgent == AgentKind.claudeCode &&
            modelSettings.preferredSubagentModel.trim().isNotEmpty
        ? modelSettings.preferredSubagentModel.trim()
        : null;
    _diagnostics.info(
      'Message',
      'send_requested profile=$profileId agent=${state.activeAgent.name} '
          'thread=${thread.id} bytes=${utf8.encode(content).length} '
          'attachments=${attachments.length} steering=${steeringTurnId?.isNotEmpty == true}',
    );
    final optimisticId =
        'local-user-${DateTime.now().microsecondsSinceEpoch.toString()}';
    final optimistic = TimelineEntry(
      id: optimisticId,
      kind: TimelineKind.userMessage,
      text: content,
      attachments: attachments
          .map(
            (attachment) => MessageAttachment(
              name: attachment.name,
              remotePath: attachment.remotePath,
              mimeType: attachment.mimeType,
            ),
          )
          .toList(growable: false),
      turnId: state.activeTurnId ?? '',
    );
    final runningBeforeSend = state.running;
    bool hasCompleted(String? turnId) =>
        turnId != null &&
        state.turnTiming?.threadId == thread.id &&
        state.turnTiming?.turnId == turnId &&
        state.turnTiming?.completedAtMillis != null;
    void discardUnsentQuestion() {
      // Reconnecting can invalidate navigation without changing the visible
      // thread. Remove only our unsent row, even after that generation changes.
      if (!preserveComposer ||
          !mounted ||
          !_isActiveThread(key, thread.id) ||
          !state.timeline.any((entry) => entry.id == optimisticId)) {
        return;
      }
      state = state.copyWith(
        timeline: state.timeline
            .where((entry) => entry.id != optimisticId)
            .toList(growable: false),
        submitting: false,
        running: state.activeTurnId == null ? runningBeforeSend : state.running,
      );
    }

    final sendLease = _beginIndependentMessageSend(profile, key, thread);
    if (sendLease == null) return false;
    String? acceptedTurnId;
    var sendFailed = false;
    state = state.copyWith(
      timeline: [...state.timeline, optimistic],
      composerDraft: preserveComposer ? state.composerDraft : '',
      attachments: preserveComposer ? state.attachments : const [],
      composerClearNonce: state.composerClearNonce + (preserveComposer ? 0 : 1),
      submitting: true,
      running: true,
      error: null,
    );
    final draftKey = threadPreferenceKey(
      profileId,
      state.activeAgent,
      thread.id,
    );
    if (!preserveComposer) {
      unawaited(
        _persist(
          (stored) => stored.copyWith(
            composerDrafts: {...stored.composerDrafts, draftKey: ''},
          ),
        ),
      );
    }
    try {
      await _agents.connect(profile, key.agent);
      if (!mounted ||
          !_isActiveThread(key, thread.id) ||
          state.isThreadReadOnly ||
          sendLease.revision != sendLease.queue.revision ||
          !_queueProfileMatches(sendLease.queue) ||
          isCurrent?.call() == false) {
        discardUnsentQuestion();
        return false;
      }
      late final String turnId;
      String? effort;
      final steering = steeringTurnId?.isNotEmpty == true;
      if (steering) {
        await _agents.steerTurn(
          key,
          threadId: thread.id,
          turnId: steeringTurnId!,
          text: content,
          attachments: attachments,
        );
        turnId = steeringTurnId;
      } else {
        final model = _modelForRequest(
          key,
          selectedModel,
          modelSettings.preferredModel,
        );
        final selectedCustomModel = model == null
            ? null
            : modelSettings.customModels.firstWhereOrNull(
                (definition) => definition.modelId == model,
              );
        final pendingModelRemovals = _pendingManagedModelRemovals(
          modelSettings,
        );
        if (key.agent == AgentKind.openCode &&
            (selectedCustomModel != null || pendingModelRemovals.isNotEmpty)) {
          await _syncCustomModelsNow(
            profileId,
            key.agent,
            requireConnected: true,
          );
        }
        if (isCurrent?.call() == false ||
            sendLease.revision != sendLease.queue.revision ||
            !_queueProfileMatches(sendLease.queue)) {
          discardUnsentQuestion();
          return false;
        }
        effort = _effortForNewTurn(
          key,
          model,
          selectedEffort,
          selectedModels,
          modelSettings,
        );
        turnId = await _agents.startTurn(
          key,
          threadId: thread.id,
          text: content,
          attachments: attachments,
          model: model,
          effort: effort,
          subagentModel: subagentModel,
          approvalMode: state.approvalMode,
          sandbox: state.sandbox,
          cwd: profile.workspace.trim().isEmpty
              ? thread.cwd
              : profile.workspace,
        );
      }
      acceptedTurnId = turnId;
      if (canApplyToCurrentThread()) {
        _diagnostics.info(
          'Message',
          'send_accepted profile=$profileId agent=${key.agent.name} '
              'thread=${thread.id} turn=$turnId',
        );
        final preserveTurnState =
            preserveComposer &&
            (hasCompleted(turnId) ||
                (steering && state.activeTurnId != steeringTurnId));
        state = state.copyWith(
          submitting: false,
          running: preserveTurnState ? state.running : true,
          activeTurnId: preserveTurnState ? state.activeTurnId : turnId,
          timeline: state.timeline
              .map(
                (entry) => entry.id == optimisticId
                    ? entry.copyWith(turnId: turnId)
                    : entry,
              )
              .toList(growable: false),
          activeThread: preserveTurnState
              ? state.activeThread
              : state.activeThread?.copyWith(
                  status: 'active',
                  activeTurnId: turnId,
                ),
          turnTiming: steering || preserveTurnState
              ? state.turnTiming
              : _acceptedTiming(
                  key,
                  thread.id,
                  turnId,
                  effort,
                  state.turnTiming,
                ),
        );
      }
      return true;
    } catch (error, stack) {
      sendFailed = true;
      _diagnostics.warn(
        'Message',
        'send_failed profile=$profileId agent=${key.agent.name} thread=${thread.id}',
        error,
        stack,
      );
      if (canApplyToCurrentThread()) {
        state = state.copyWith(
          submitting: false,
          running:
              preserveComposer &&
                  (hasCompleted(steeringTurnId) ||
                      state.activeTurnId != steeringTurnId)
              ? state.running
              : steeringTurnId?.isNotEmpty == true,
          timeline: state.timeline
              .where((entry) => entry.id != optimisticId)
              .toList(growable: false),
          composerDraft: preserveComposer
              ? state.composerDraft
              : draftBeforeSend,
          attachments: preserveComposer ? state.attachments : attachments,
          composerClearNonce:
              state.composerClearNonce + (preserveComposer ? 0 : 1),
          error: _message(error, '发送消息失败'),
        );
        if (isCodexThreadOwnershipError(error, threadId: thread.id)) {
          _markThreadExternallyOwned(key, thread.id);
        }
        if (!preserveComposer) {
          unawaited(
            _persist(
              (stored) => stored.copyWith(
                composerDrafts: {
                  ...stored.composerDrafts,
                  draftKey: draftBeforeSend,
                },
              ),
            ),
          );
        }
      }
      return false;
    } finally {
      _finishIndependentMessageSend(
        sendLease,
        acceptedTurnId: acceptedTurnId,
        failed: sendFailed,
      );
    }
  }

  Future<void> stopMessage() async {
    await _ensureInitialized();
    if (state.isThreadReadOnly || state.loading) return;
    final profileId = state.selectedProfileId;
    final thread = state.activeThread;
    final turnId = state.activeTurnId;
    if (profileId == null || thread == null) {
      return;
    }
    final key = AgentConnectionKey(
      profileId: profileId,
      agent: state.activeAgent,
    );
    _pauseMessageQueue(key, thread.id, '已暂停队列，点击“引导”继续发送');
    if (turnId == null || turnId.isEmpty) return;
    _settleVisibleTurnLocally(key, thread.id, turnId, stopped: true);
    try {
      await _agents.interruptTurn(key, threadId: thread.id, turnId: turnId);
    } catch (error, stack) {
      _diagnostics.warn(
        'Message',
        'interrupt_failed profile=$profileId agent=${key.agent.name} '
            'thread=${thread.id} turn=$turnId',
        error,
        stack,
      );
      // A completed turn can race the stop request. The server has already
      // done the requested work, so the local settlement is final.
      if (_isNoActiveTurnInterruptError(error)) return;
      final timing = state.turnTiming;
      if (mounted &&
          _isActiveThread(key, thread.id) &&
          !state.running &&
          state.activeTurnId == null &&
          timing?.threadId == thread.id &&
          timing?.turnId == turnId &&
          timing?.completedAtMillis != null) {
        state = state.copyWith(
          error: '已结束本地处理状态；远端停止失败：${_message(error, '请求失败')}',
        );
      }
    }
  }

  void _settleVisibleTurnLocally(
    AgentConnectionKey key,
    String threadId,
    String turnId, {
    required bool stopped,
  }) {
    if (!mounted || !_isActiveThread(key, threadId)) return;
    final before = state;
    final reduced = settleActiveTurnLocally(
      before,
      threadId: threadId,
      turnId: turnId,
      stopped: stopped,
    );
    if (identical(before, reduced)) return;
    final lists = Map<AgentConnectionKey, List<AgentThread>>.of(
      before.agentThreadLists,
    );
    if (reduced.threads != before.threads) lists[key] = reduced.threads;
    final pending = _pendingApprovalsByThread[key];
    pending?.remove(threadId);
    if (pending?.isEmpty == true) _pendingApprovalsByThread.remove(key);
    state = reduced.copyWith(
      agentThreadLists: Map.unmodifiable(lists),
      approvalQueue: const <ApprovalPrompt>[],
      approval: null,
    );
    final activeThread = state.activeThread;
    if (activeThread != null) {
      _threadCaches
          .putIfAbsent(key, ThreadSessionCache.new)
          .put(
            activeThread,
            state.timeline,
            nextTurnsCursor: state.olderTurnsCursor,
            tokenUsage: state.tokenUsage,
          );
    }
    final timing = state.turnTiming;
    if (timing != null) {
      unawaited(
        _persist(
          (stored) => stored.copyWith(
            completedTurnTimings: {
              ...stored.completedTurnTimings,
              threadPreferenceKey(key.profileId, key.agent, threadId): timing,
            },
          ),
        ),
      );
    }
  }

  Future<void> compactActiveThread() async {
    await _ensureInitialized();
    if (state.isThreadReadOnly) return;
    final thread = state.activeThread;
    final profileId = state.selectedProfileId;
    if (!state.activeAgentCapabilities.compactThread ||
        thread == null ||
        profileId == null) {
      return;
    }
    if (state.running) {
      state = state.copyWith(error: '当前回合运行中，完成或停止后才能压缩会话');
      return;
    }
    final key = AgentConnectionKey(
      profileId: profileId,
      agent: state.activeAgent,
    );
    if (!_beginThreadMutation(key, thread.id)) return;
    try {
      await _agents.compactThread(key, threadId: thread.id);
      if (mounted && _isActiveThread(key, thread.id)) {
        state = state.copyWith(diagnostic: '已开始压缩会话上下文');
      }
    } catch (error) {
      _setThreadMutationError(key, thread.id, error, '压缩会话失败');
    } finally {
      _finishThreadMutation(key, thread.id);
    }
  }

  Future<void> reviewChanges() async {
    await _ensureInitialized();
    final thread = state.activeThread;
    final profileId = state.selectedProfileId;
    if (!state.activeAgentCapabilities.reviewChanges ||
        thread == null ||
        profileId == null ||
        state.running) {
      return;
    }
    final key = AgentConnectionKey(
      profileId: profileId,
      agent: state.activeAgent,
    );
    if (!_beginThreadMutation(key, thread.id)) return;
    try {
      await _agents.startReview(key, threadId: thread.id);
    } catch (error) {
      _setThreadMutationError(key, thread.id, error, '启动代码审查失败');
    } finally {
      _finishThreadMutation(key, thread.id);
    }
  }

  Future<void> rollbackActiveThread() async {
    await _ensureInitialized();
    if (state.isThreadReadOnly) return;
    final thread = state.activeThread;
    final profileId = state.selectedProfileId;
    if (!state.activeAgentCapabilities.rollbackThread ||
        thread == null ||
        profileId == null) {
      return;
    }
    if (state.running) {
      state = state.copyWith(error: '回合运行中，完成或停止后才能回退会话历史');
      return;
    }
    final key = AgentConnectionKey(
      profileId: profileId,
      agent: state.activeAgent,
    );
    if (!_beginThreadMutation(key, thread.id)) return;
    try {
      final session = await _agents.rollbackThread(
        key,
        threadId: thread.id,
        approvalMode: state.approvalMode,
      );
      if (!mounted) return;
      _removeStoredThread(key, thread);
      final cache = _threadCaches.putIfAbsent(key, ThreadSessionCache.new);
      cache
        ..remove(thread.id)
        ..put(
          session.thread,
          session.timeline,
          nextTurnsCursor: session.nextTurnsCursor,
          reachedHistoryStart: _canConfirmHistoryStart(session),
          tokenUsage: session.tokenUsage,
        );
      if (!_isActiveThread(key, thread.id)) return;
      final lists = _replaceLaneThread(
        state.agentThreadLists,
        key,
        session.thread,
      );
      state = state.copyWith(
        agentThreadLists: lists,
        threads: lists[key] ?? state.threads,
        activeThread: session.thread,
        timeline: session.timeline,
        olderTurnsCursor: session.nextTurnsCursor,
        olderTurnsLoading: false,
        activeTurnId: session.thread.activeTurnId,
        running: _threadIsRunning(session.thread),
        aggregateDiff: '',
        tokenUsage: session.tokenUsage,
      );
    } catch (error) {
      _setThreadMutationError(key, thread.id, error, '回退会话失败');
    } finally {
      _finishThreadMutation(key, thread.id);
    }
  }

  Future<void> archiveActiveThread() async {
    await _ensureInitialized();
    if (state.isThreadReadOnly) return;
    final thread = state.activeThread;
    final profileId = state.selectedProfileId;
    if (!state.activeAgentCapabilities.archiveThread ||
        thread == null ||
        profileId == null) {
      return;
    }
    if (state.running) {
      state = state.copyWith(error: '回合运行中，完成或停止后才能归档');
      return;
    }
    final key = AgentConnectionKey(
      profileId: profileId,
      agent: state.activeAgent,
    );
    _clearSubAgentNavigation(key);
    if (!_beginThreadMutation(key, thread.id)) return;
    try {
      await _agents.archiveThread(key, threadId: thread.id);
      if (!mounted) return;
      _invalidateThreadTitles(
        (candidate) => candidate == key,
        threadId: thread.id,
      );
      _threadCaches[key]?.remove(thread.id);
      _threadTotals.remove(key);
      _lastReturnRefresh.remove(key);
      _removeStoredThread(key, thread);
      if (!mounted || !_isActiveThread(key, thread.id)) return;
      final storageKey = threadPreferenceKey(
        key.profileId,
        key.agent,
        thread.id,
      );
      _threadGoals.remove(storageKey);
      final approvalBuckets = _pendingApprovalsByThread[key];
      approvalBuckets?.remove(_approvalThreadId(thread.id));
      if (approvalBuckets?.isEmpty == true) {
        _pendingApprovalsByThread.remove(key);
      }
      final laneThreads =
          state.agentThreadLists[key]
              ?.where((candidate) => candidate.id != thread.id)
              .toList(growable: false) ??
          const <AgentThread>[];
      final lists = Map<AgentConnectionKey, List<AgentThread>>.of(
        state.agentThreadLists,
      )..[key] = List<AgentThread>.unmodifiable(laneThreads);
      state = state.copyWith(
        screen: AppScreen.threads,
        agentThreadLists: Map.unmodifiable(lists),
        threads: laneThreads,
        activeThread: null,
        activeGoal: null,
        timeline: const <TimelineEntry>[],
        olderTurnsCursor: null,
        olderTurnsLoading: false,
        activeTurnId: null,
        running: false,
        approval: null,
        approvalQueue: const <ApprovalPrompt>[],
        aggregateDiff: '',
        tokenUsage: null,
        composerDraft: '',
        attachments: const <PendingAttachment>[],
        attachmentUploading: false,
        submitting: false,
      );
      await _persist(
        (stored) => stored.copyWith(
          composerDrafts: _withoutMapKey(stored.composerDrafts, storageKey),
          threadModelPreferences: _withoutMapKey(
            stored.threadModelPreferences,
            storageKey,
          ),
          completedTurnTimings: _withoutMapKey(
            stored.completedTurnTimings,
            storageKey,
          ),
        ),
      );
      if (mounted && _isActiveKey(key)) unawaited(refreshThreads());
    } catch (error) {
      _setThreadMutationError(key, thread.id, error, '归档会话失败');
    } finally {
      _finishThreadMutation(key, thread.id);
    }
  }

  Future<void> renameActiveThread(String name) async {
    await _ensureInitialized();
    final clean = name.trim();
    final thread = state.activeThread;
    final profileId = state.selectedProfileId;
    if (!state.activeAgentCapabilities.renameThread ||
        clean.isEmpty ||
        thread == null ||
        profileId == null) {
      return;
    }
    final key = AgentConnectionKey(
      profileId: profileId,
      agent: state.activeAgent,
    );
    if (!_beginThreadMutation(key, thread.id)) return;
    final attempt =
        _threadTitleAttempts[threadPreferenceKey(
          profileId,
          key.agent,
          thread.id,
        )];
    // Cancel before awaiting anything. If the automatic rename is already in
    // flight, serialize so this explicit user choice is the final remote name.
    attempt?.cancelled = true;
    try {
      Future<void> rename() async {
        await _agents.setThreadName(key, threadId: thread.id, name: clean);
        if (mounted) _applyThreadName(key, thread.id, clean);
      }

      if (attempt == null) {
        await rename();
      } else {
        await attempt.lock.synchronized(rename);
      }
    } catch (error) {
      _setThreadMutationError(key, thread.id, error, '重命名会话失败');
    } finally {
      _finishThreadMutation(key, thread.id);
    }
  }

  Future<void> setActiveGoal(String objective) async {
    final trimmed = objective.trim();
    if (trimmed.isEmpty) {
      await clearActiveGoal();
      return;
    }
    final clean = trimmed.length <= 4000 ? trimmed : trimmed.substring(0, 4000);
    final currentStatus = state.activeGoal?.status;
    final status =
        currentStatus == ThreadGoalStatus.active ||
            currentStatus == ThreadGoalStatus.paused
        ? currentStatus!
        : ThreadGoalStatus.active;
    await _mutateActiveGoal(
      (key, threadId) => _agents.setThreadGoal(
        key,
        threadId: threadId,
        objective: clean,
        status: status,
      ),
    );
  }

  Future<void> toggleActiveGoalPause() async {
    final status = state.activeGoal?.status;
    final next = switch (status) {
      ThreadGoalStatus.active => ThreadGoalStatus.paused,
      ThreadGoalStatus.paused => ThreadGoalStatus.active,
      _ => null,
    };
    if (next == null) return;
    await _mutateActiveGoal(
      (key, threadId) =>
          _agents.setThreadGoal(key, threadId: threadId, status: next),
    );
  }

  Future<void> clearActiveGoal() async {
    if (state.activeGoal == null) return;
    await _mutateActiveGoal((key, threadId) async {
      await _agents.clearThreadGoal(key, threadId: threadId);
      return null;
    });
  }

  Future<void> _mutateActiveGoal(
    Future<ThreadGoal?> Function(AgentConnectionKey key, String threadId)
    mutation,
  ) async {
    await _ensureInitialized();
    final thread = state.activeThread;
    final profileId = state.selectedProfileId;
    if (!state.activeAgentCapabilities.threadGoals ||
        thread == null ||
        profileId == null) {
      return;
    }
    final key = AgentConnectionKey(
      profileId: profileId,
      agent: state.activeAgent,
    );
    if (!_beginThreadMutation(key, thread.id)) return;
    try {
      final goal = await mutation(key, thread.id);
      final storageKey = threadPreferenceKey(
        key.profileId,
        key.agent,
        thread.id,
      );
      if (goal == null) {
        _threadGoals.remove(storageKey);
      } else {
        _threadGoals[storageKey] = goal;
      }
      if (mounted && _isActiveThread(key, thread.id)) {
        state = state.copyWith(activeGoal: goal);
      }
    } catch (error) {
      if (isCodexThreadOwnershipError(error, threadId: thread.id)) {
        _setThreadMutationError(key, thread.id, error, '更新目标失败');
        return;
      }
      final detail = _message(error, '更新目标失败');
      final display =
          detail.toLowerCase().contains('method not found') ||
              detail.contains('-32601')
          ? '远程 Codex 版本不支持目标模式，请升级 Codex CLI 后重试'
          : detail;
      _setThreadMutationError(key, thread.id, display, '更新目标失败');
    } finally {
      _finishThreadMutation(key, thread.id);
    }
  }

  bool _beginThreadMutation(AgentConnectionKey key, String threadId) {
    if (state.isThreadReadOnly ||
        state.loading ||
        state.submitting ||
        !_isActiveThread(key, threadId) ||
        !_threadMutationLanes.add(key)) {
      return false;
    }
    state = state.copyWith(submitting: true, error: null);
    return true;
  }

  void _finishThreadMutation(AgentConnectionKey key, String threadId) {
    _threadMutationLanes.remove(key);
    if (mounted && _isActiveThread(key, threadId) && state.submitting) {
      state = state.copyWith(submitting: false);
    }
  }

  void _setThreadMutationError(
    AgentConnectionKey key,
    String threadId,
    Object error,
    String fallback,
  ) {
    if (mounted && _isActiveThread(key, threadId)) {
      if (isCodexThreadOwnershipError(error, threadId: threadId)) {
        _markThreadExternallyOwned(key, threadId);
        return;
      }
      state = state.copyWith(error: _message(error, fallback));
    }
  }

  void _markThreadExternallyOwned(AgentConnectionKey key, String threadId) {
    if (!mounted || !_isActiveThread(key, threadId)) return;
    _flushPendingDraft();
    state = state.copyWith(
      activeThread: state.activeThread!.copyWith(isExternallyOwned: true),
      submitting: false,
      loading: false,
      error: null,
    );
    _cacheActiveThreadSession(key, expectedThreadId: threadId);
    _startExternallyOwnedRefresh(key, threadId);
  }

  void _startExternallyOwnedRefresh(AgentConnectionKey key, String threadId) {
    _stopExternallyOwnedRefresh();
    if (!mounted || !_isActiveThread(key, threadId)) return;
    _externallyOwnedRefreshKey = key;
    _externallyOwnedRefreshThreadId = threadId;
    // Opening the thread already fetched its latest snapshot. Wait for the
    // first refresh interval instead of immediately reading the same page again.
    _externallyOwnedRefreshTimer = Timer.periodic(
      const Duration(seconds: 2),
      (_) => unawaited(_refreshExternallyOwnedThread(key, threadId)),
    );
  }

  void _stopExternallyOwnedRefresh() {
    _externallyOwnedRefreshTimer?.cancel();
    _externallyOwnedRefreshTimer = null;
    _externallyOwnedRefreshKey = null;
    _externallyOwnedRefreshThreadId = null;
    _externallyOwnedRefreshInFlight = false;
  }

  Future<void> _refreshExternallyOwnedThread(
    AgentConnectionKey key,
    String threadId,
  ) async {
    if (_externallyOwnedRefreshInFlight ||
        !mounted ||
        !_isActiveThread(key, threadId) ||
        state.screen == AppScreen.agentWork ||
        state.activeThread?.isExternallyOwned != true ||
        state.loading ||
        state.olderTurnsLoading ||
        state.submitting) {
      return;
    }
    _externallyOwnedRefreshInFlight = true;
    try {
      final session = await _agents.readThread(key, threadId);
      if (!mounted ||
          !_isActiveThread(key, threadId) ||
          _externallyOwnedRefreshKey != key ||
          _externallyOwnedRefreshThreadId != threadId ||
          state.olderTurnsLoading) {
        return;
      }
      final cache = _threadCaches.putIfAbsent(key, ThreadSessionCache.new);
      final cachedSnapshot = cache.getStale(threadId);
      final refreshedTimeline = _isolateSubAgentTimeline(
        key,
        session.thread,
        session.timeline,
      );
      final reconciled = reconcileResumedTimeline(
        cachedTimeline: cachedSnapshot == null
            ? null
            : _isolateSubAgentTimeline(
                key,
                cachedSnapshot.thread,
                cachedSnapshot.timeline,
              ),
        cachedNextCursor: cachedSnapshot?.nextTurnsCursor,
        cachedHistoryStartKnown: cachedSnapshot?.reachedHistoryStart == true,
        refreshedTimeline: refreshedTimeline,
        refreshedNextCursor: refreshedTimeline.length == session.timeline.length
            ? session.nextTurnsCursor
            : null,
        refreshedTurnIds: session.turnIds,
        cachedThreadUpdatedAt: _knownRevision(cachedSnapshot?.thread.updatedAt),
        refreshedThreadUpdatedAt: _knownRevision(session.thread.updatedAt),
        refreshedItemsView: session.itemsView,
      );
      final resolvedSession = AgentSession(
        thread: session.thread.copyWith(isExternallyOwned: true),
        timeline: _isolateSubAgentTimeline(
          key,
          session.thread,
          reconciled.timeline,
        ),
        nextTurnsCursor: reconciled.nextCursor,
        tokenUsage: session.tokenUsage ?? cachedSnapshot?.tokenUsage,
        responseSequence: session.responseSequence,
        activeTurnStartedAtMillis: session.activeTurnStartedAtMillis,
        turnIds: session.turnIds,
        itemsView: session.itemsView,
      );
      _showThreadSnapshot(
        key,
        resolvedSession,
        loading: false,
        activeGoal: state.activeGoal,
        targetScreen: AppScreen.work,
      );
      _cacheActiveThreadSession(
        key,
        expectedThreadId: threadId,
        reachedHistoryStart: _canConfirmHistoryStart(session),
      );
    } catch (_) {
      // Keep the last snapshot visible. The next tick retries transient SSH
      // or app-server read failures without interrupting the user's view.
    } finally {
      _externallyOwnedRefreshInFlight = false;
    }
  }

  Future<void> answerApproval(
    bool accept, {
    Map<String, String> answers = const <String, String>{},
    ApprovalPrompt? expectedPrompt,
  }) async {
    await _ensureInitialized();
    if (state.isThreadReadOnly || state.loading) return;
    final profileId = state.selectedProfileId;
    final prompt = state.approval;
    final activeThreadId = _approvalThreadId(state.activeThread?.id);
    if (profileId == null ||
        prompt == null ||
        (expectedPrompt != null && prompt != expectedPrompt) ||
        state.submitting ||
        (_approvalThreadId(prompt.threadId).isNotEmpty &&
            _approvalThreadId(prompt.threadId) != activeThreadId)) {
      return;
    }
    final key = AgentConnectionKey(
      profileId: profileId,
      agent: state.activeAgent,
    );
    state = state.copyWith(submitting: true, error: null);
    try {
      await _agents.answerApproval(
        key,
        prompt,
        accept: accept,
        answers: answers,
      );
      _removeApproval(key, prompt);
      if (!mounted ||
          !_isActiveKey(key) ||
          _approvalThreadId(state.activeThread?.id) != activeThreadId) {
        return;
      }
      final remaining = _approvalQueueFor(key, activeThreadId);
      state = state.copyWith(
        approvalQueue: remaining,
        approval: remaining.firstOrNull,
        submitting: false,
      );
    } catch (error) {
      if (mounted && _isActiveKey(key)) {
        state = state.copyWith(
          submitting: false,
          error: _message(error, '回复审批失败'),
        );
        if (_isActiveThread(key, activeThreadId) &&
            isCodexThreadOwnershipError(error, threadId: activeThreadId)) {
          _markThreadExternallyOwned(key, activeThreadId);
        }
      }
    }
  }

  Future<List<ApiModelOption>> fetchApiModelOptions({
    String? baseUrl,
    String? apiKey,
    String? proxyUrl,
  }) async {
    await _ensureInitialized();
    if (!state.activeAgentCapabilities.globalSettings ||
        state.apiModelOptionsLoading) {
      return const <ApiModelOption>[];
    }
    final profileId = state.selectedProfileId;
    final agent = state.activeAgent;
    final profile = state.profiles.firstWhereOrNull(
      (candidate) => candidate.id == profileId,
    );
    if (profileId == null || profile == null) {
      return const <ApiModelOption>[];
    }
    final key = AgentConnectionKey(profileId: profileId, agent: agent);
    if (_agents.states[key]?.phase != ConnectionPhase.connected) {
      state = state.copyWith(
        apiModelOptions: const <ApiModelOption>[],
        apiModelOptionsProfileId: profileId,
        apiModelOptionsLoading: false,
        apiModelOptionsError: '服务器未连接，无法获取模型列表',
      );
      return const <ApiModelOption>[];
    }

    final requestId = ++_apiModelOptionsRequestId;
    final generation = _agents.generation(key);
    state = state.copyWith(
      apiModelOptions: const <ApiModelOption>[],
      apiModelOptionsProfileId: profileId,
      apiModelOptionsLoading: true,
      apiModelOptionsError: null,
    );
    try {
      final useDraftSettings =
          baseUrl != null || apiKey != null || proxyUrl != null;
      final settings = useDraftSettings
          ? AgentGlobalSettings(
              baseUrl: baseUrl ?? '',
              apiKey: apiKey ?? '',
              proxyUrl: proxyUrl ?? '',
              modelProvider: state.agentSettings?.modelProvider ?? '',
            )
          : await _agents.readGlobalSettings(key, profile);
      _diagnostics.info(
        'ApiModels',
        'fetch_start profile=$profileId agent=${agent.label} '
            'provider=${settings.modelProvider} '
            'base_url_configured=${settings.baseUrl.trim().isNotEmpty} '
            'api_key_configured=${settings.apiKey.trim().isNotEmpty} '
            'proxy_configured=${settings.proxyUrl.trim().isNotEmpty}',
      );
      final models = await _agents.fetchApiModels(
        key,
        profile,
        baseUrl: settings.baseUrl,
        apiKey: settings.apiKey,
        proxyUrl: settings.proxyUrl,
      );
      if (!_isApiModelOptionsRequestCurrent(requestId, key, generation)) {
        return const <ApiModelOption>[];
      }
      _diagnostics.info(
        'ApiModels',
        'fetch_success profile=$profileId agent=${agent.label} '
            'models=${models.length}',
      );
      state = state.copyWith(
        apiModelOptions: models,
        apiModelOptionsProfileId: profileId,
        apiModelOptionsLoading: false,
        apiModelOptionsError: null,
      );
      return models;
    } catch (error, stack) {
      _diagnostics.warn(
        'ApiModels',
        'fetch_failed profile=$profileId agent=${agent.label}',
        error,
        stack,
      );
      if (!_isApiModelOptionsRequestCurrent(requestId, key, generation)) {
        return const <ApiModelOption>[];
      }
      state = state.copyWith(
        apiModelOptions: const <ApiModelOption>[],
        apiModelOptionsProfileId: profileId,
        apiModelOptionsLoading: false,
        apiModelOptionsError: _message(error, '无法获取 API 模型列表'),
      );
      return const <ApiModelOption>[];
    }
  }

  void saveCustomModel(
    String? originalModelId,
    CustomModelDefinition definition,
  ) {
    final profileId = state.selectedProfileId;
    if (profileId == null || !state.activeAgentCapabilities.models) return;
    final agent = state.activeAgent;
    late final CustomModelDefinition normalized;
    try {
      normalized = normalizeCustomModelDefinitionForAgent(agent, definition);
    } catch (error) {
      state = state.copyWith(error: _message(error, '自定义模型格式错误'));
      return;
    }
    final profile = state.profiles.firstWhereOrNull(
      (candidate) => candidate.id == profileId,
    );
    if (profile == null) return;
    final settings = profile.modelSettings(agent);
    String? originalId;
    try {
      originalId = originalModelId?.trim().isNotEmpty == true
          ? normalizeAgentModelId(agent, originalModelId!)
          : null;
    } on ArgumentError {
      originalId = null;
    }
    final originalIndex = originalId?.isNotEmpty == true
        ? settings.customModels.indexWhere(
            (model) => model.modelId.trim() == originalId,
          )
        : -1;
    final duplicateIndex = settings.customModels.indexWhere(
      (model) => model.modelId.trim() == normalized.modelId,
    );
    if (duplicateIndex >= 0 && duplicateIndex != originalIndex) {
      state = state.copyWith(error: '已有相同的自定义模型 ID');
      return;
    }
    if (originalIndex < 0 && settings.customModels.length >= maxCustomModels) {
      state = state.copyWith(error: '自定义模型最多可添加 $maxCustomModels 个');
      return;
    }

    _updateProfileModelCatalog(profileId, agent, (current) {
      final replacementIndex = originalId?.isNotEmpty == true
          ? current.customModels.indexWhere(
              (model) => model.modelId.trim() == originalId,
            )
          : current.customModels.indexWhere(
              (model) => model.modelId.trim() == normalized.modelId,
            );
      final customModels = [...current.customModels];
      if (replacementIndex >= 0) {
        customModels[replacementIndex] = normalized;
      } else {
        customModels.add(normalized);
      }
      return current.copyWith(
        customModels: customModels,
        managedModelIds: <String>{
          ...current.managedModelIds,
          if (originalId?.isNotEmpty == true) originalId!,
          normalized.modelId,
        }.toList(growable: false),
      );
    });
  }

  void deleteCustomModel(String modelId) {
    final profileId = state.selectedProfileId;
    final agent = state.activeAgent;
    late final String normalizedId;
    try {
      normalizedId = normalizeAgentModelId(agent, modelId);
    } on ArgumentError {
      return;
    }
    if (profileId == null || normalizedId.isEmpty) return;
    final key = AgentConnectionKey(profileId: profileId, agent: agent);
    final profile = state.profiles.firstWhereOrNull(
      (candidate) => candidate.id == profileId,
    );
    if (profile == null) return;
    final settings = profile.modelSettings(agent);
    final discovered = (state.agentModelLists[key] ?? const <AgentModel>[]).any(
      (model) =>
          model.isCustom &&
          (model.id.trim() == normalizedId ||
              modelWireName(model) == normalizedId),
    );
    if (!discovered &&
        settings.customModels.every(
          (model) => model.modelId.trim() != normalizedId,
        )) {
      return;
    }
    _updateProfileModelCatalog(
      profileId,
      agent,
      (current) => current.copyWith(
        preferredModel: current.preferredModel == normalizedId
            ? ''
            : current.preferredModel,
        testModel: current.testModel == normalizedId ? '' : current.testModel,
        customModels: current.customModels
            .where((model) => model.modelId.trim() != normalizedId)
            .toList(growable: false),
        managedModelIds: agent == AgentKind.openCode
            ? <String>{
                ...current.managedModelIds,
                normalizedId,
              }.toList(growable: false)
            : current.managedModelIds
                  .where((id) => id.trim() != normalizedId)
                  .toList(growable: false),
      ),
    );
  }

  void setModelHidden(String modelId, bool hidden) {
    final profileId = state.selectedProfileId;
    final agent = state.activeAgent;
    late final String normalizedId;
    try {
      normalizedId = normalizeAgentModelId(agent, modelId);
    } on ArgumentError {
      return;
    }
    if (profileId == null || normalizedId.isEmpty) return;
    _updateProfileModelCatalog(profileId, agent, (current) {
      final hiddenIds = <String>{...current.hiddenModelIds};
      if (hidden) {
        hiddenIds.add(normalizedId);
      } else {
        hiddenIds.remove(normalizedId);
      }
      return current.copyWith(
        hiddenModelIds: hiddenIds.toList(growable: false),
      );
    });
  }

  // A native ID can be checked from initialize even while the model list is
  // still loading. Never promote a stale provider preference to an override.
  String? _modelForRequest(
    AgentConnectionKey key,
    String? selected,
    String? preferred,
  ) {
    for (final value in [selected, preferred]) {
      final model = value?.trim() ?? '';
      if (model.isNotEmpty && _agents.allowsModel(key, model)) return model;
    }
    if (key.agent == AgentKind.codex &&
        (selected?.trim().isNotEmpty == true ||
            preferred?.trim().isNotEmpty == true)) {
      final models = state.agentModelLists[key] ?? const <AgentModel>[];
      return resolveModelSelection(
        models
            .where((m) => _agents.allowsModel(key, modelWireName(m)))
            .toList(),
        '',
        '',
        agent: key.agent,
      ).model;
    }
    return null;
  }

  String? _effortForNewTurn(
    AgentConnectionKey key,
    String? model,
    String? selectedEffort,
    List<AgentModel> selectedModels,
    AgentModelSettings defaults,
  ) {
    var requested = selectedEffort;
    if (requested?.trim().isNotEmpty != true) {
      final preferred = defaults.preferredEffort.trim();
      // 持续模式只在打开会话或加载目录时解析。派发时不能用全局默认
      // 覆盖用户已关闭的选择，或改变排队时尚未确认的档位。
      if (key.agent == AgentKind.codex &&
          preferred.toLowerCase() == 'persistent') {
        return null;
      }
      requested = preferred.isEmpty ? null : preferred;
    }
    if (key.agent == AgentKind.claudeCode) {
      return resolveModelSelection(
        selectedModels,
        model ?? '',
        requested ?? '',
        agent: key.agent,
      ).effort;
    }
    if (key.agent != AgentKind.codex) return requested;
    // 排队时固定了用户选择，实际派发前仍须核对所属服务器的最新目录。
    final catalog =
        state.agentModelLists[key] ??
        (_isActiveKey(key) ? state.models : const <AgentModel>[]);
    return codexEffortForModel(catalog, model, requested);
  }

  TurnTiming _acceptedTiming(
    AgentConnectionKey key,
    String threadId,
    String turnId,
    String? effort,
    TurnTiming? current,
  ) {
    final timing = TurnTiming(
      threadId: threadId,
      turnId: turnId,
      startedAtMillis:
          current != null &&
              current.turnId == turnId &&
              _canReuseTurnTiming(current, threadId, turnId)
          ? current.startedAtMillis
          : DateTime.now().millisecondsSinceEpoch,
      effort: effort ?? '',
    );
    // turn/started 可能早于 start 的 RPC 确认，先前落盘的计时还不知道档位。
    if (key.agent == AgentKind.codex && effort == 'persistent') {
      final id = threadPreferenceKey(key.profileId, key.agent, threadId);
      unawaited(
        _persist(
          (stored) => stored.copyWith(
            completedTurnTimings: {...stored.completedTurnTimings, id: timing},
          ),
        ),
      );
    }
    return timing;
  }

  void selectThreadModel(String model, {String? effort}) {
    if (state.isThreadReadOnly) return;
    if (!state.activeAgentCapabilities.models) return;
    final profileId = state.selectedProfileId;
    final threadId = state.activeThread?.id;
    if (profileId == null || threadId == null || model.trim().isEmpty) return;
    late final String normalizedModel;
    try {
      normalizedModel = normalizeAgentModelId(state.activeAgent, model);
    } catch (error) {
      state = state.copyWith(error: _message(error, '模型格式错误'));
      return;
    }
    var normalizedEffort = effort?.trim() ?? state.selectedEffort ?? '';
    if (state.activeAgent == AgentKind.codex) {
      normalizedEffort =
          codexEffortForModel(
            state.models,
            normalizedModel,
            normalizedEffort,
          ) ??
          '';
    }
    if (state.activeAgent == AgentKind.claudeCode) {
      try {
        normalizedEffort = normalizeClaudeCodeReasoningEffort(normalizedEffort);
      } catch (error) {
        state = state.copyWith(error: _message(error, '思考强度格式错误'));
        return;
      }
      normalizedEffort =
          resolveModelSelection(
            state.models,
            normalizedModel,
            normalizedEffort,
            agent: AgentKind.claudeCode,
          ).effort ??
          '';
    }
    state = state.copyWith(
      selectedModel: normalizedModel,
      selectedEffort: normalizedEffort.isEmpty ? null : normalizedEffort,
    );
    final key = threadPreferenceKey(profileId, state.activeAgent, threadId);
    unawaited(
      _persist(
        (stored) => stored.copyWith(
          threadModelPreferences: {
            ...stored.threadModelPreferences,
            key: ThreadModelPreference(
              model: normalizedModel,
              effort: normalizedEffort,
            ),
          },
        ),
      ),
    );
  }

  void selectThreadEffort(String effort) {
    if (!state.activeAgentCapabilities.reasoningEffort) return;
    final model = state.selectedModel;
    if (model == null || model.trim().isEmpty) return;
    selectThreadModel(model, effort: effort);
  }

  void _showThreadSnapshot(
    AgentConnectionKey key,
    AgentSession snapshot, {
    required bool loading,
    required ThreadGoal? activeGoal,
    AppScreen targetScreen = AppScreen.work,
    String? activeAgentName,
    bool subAgentBackNavigation = false,
    _SessionSnapshot? initialSnapshot,
  }) {
    _olderTurnsRequestId++;
    if (targetScreen != AppScreen.work || !snapshot.thread.isExternallyOwned) {
      _stopExternallyOwnedRefresh();
    }
    final isSubAgentThread = _threadIsSubAgent(key, snapshot.thread);
    if (isSubAgentThread) {
      targetScreen = AppScreen.agentWork;
    } else if (_subAgentThreadRegistry.roleOf(key, snapshot.thread.id) ==
        ThreadRole.root) {
      targetScreen = AppScreen.work;
      activeAgentName = null;
    }
    final resolvedAgentName =
        isSubAgentThread &&
            (activeAgentName == null || activeAgentName.trim().isEmpty)
        ? snapshot.thread.title
        : activeAgentName;
    final history = _isolateSubAgentTimeline(
      key,
      snapshot.thread,
      loading
          ? _markLegacyCompactionNotices(snapshot.timeline)
          : snapshot.timeline,
    );
    final timeline = key.agent == AgentKind.codex
        ? stripLegacyCodexConfigNotices(history)
        : history;
    _rememberSpawnedAgents(key, snapshot.thread.id, timeline);
    final active = _isActiveKey(key);
    final preference = active && snapshot.thread.id.isNotEmpty
        ? _stored.threadModelPreferences[threadPreferenceKey(
            key.profileId,
            key.agent,
            snapshot.thread.id,
          )]
        : null;
    final profile = active
        ? state.profiles.firstWhereOrNull(
            (candidate) => candidate.id == key.profileId,
          )
        : null;
    final defaults = profile?.modelSettings(key.agent);
    final sameInitialThread =
        initialSnapshot?.activeThread?.id == snapshot.thread.id;
    final sameVisibleThread =
        active && state.activeThread?.id == snapshot.thread.id;
    // Parent snapshots are display fallbacks. Requests can arrive or resolve
    // while a child is open, and the user can edit while resume is pending.
    final approvalQueue = _approvalQueueFor(key, snapshot.thread.id);
    final draft = sameVisibleThread
        ? state.composerDraft
        : sameInitialThread
        ? initialSnapshot!.composerDraft
        : active && snapshot.thread.id.isNotEmpty
        ? _stored.composerDrafts[threadPreferenceKey(
            key.profileId,
            key.agent,
            snapshot.thread.id,
          )]
        : null;
    final configuredModel = preference?.model.isNotEmpty == true
        ? preference!.model
        : defaults?.preferredModel ?? '';
    final configuredEffort =
        preference != null &&
            (key.agent == AgentKind.claudeCode ||
                preference.effort.isNotEmpty ||
                preference.model == configuredModel)
        ? preference.effort
        : defaults?.preferredEffort ?? '';
    final resolvedModel = resolveModelSelection(
      state.models,
      configuredModel,
      configuredEffort,
      agent: key.agent,
    );
    final candidateModel = sameVisibleThread
        ? state.selectedModel
        : sameInitialThread && initialSnapshot!.selectedModel != null
        ? initialSnapshot.selectedModel
        : resolvedModel.model;
    final selectedModel = key.agent == AgentKind.codex && candidateModel != null
        ? _modelForRequest(key, candidateModel, defaults?.preferredModel)
        : candidateModel;
    final candidateEffort = selectedModel != candidateModel
        ? resolveModelSelection(
            state.models,
            selectedModel ?? '',
            defaults?.preferredEffort ?? '',
            agent: key.agent,
          ).effort
        : sameVisibleThread
        ? state.selectedEffort
        : sameInitialThread && initialSnapshot!.selectedEffort != null
        ? initialSnapshot.selectedEffort
        : resolvedModel.effort;
    final selectedEffort = key.agent == AgentKind.codex
        ? codexEffortForModel(state.models, selectedModel, candidateEffort)
        : candidateEffort;
    final threadHasActiveTurn =
        snapshot.thread.activeTurnId?.trim().isNotEmpty == true;
    final threadStatusRunning = _threadStatusIndicatesRunning(
      snapshot.thread.status,
    );
    final timelineTurnId = threadHasActiveTurn || threadStatusRunning
        ? _activeTimelineTurnId(timeline)
        : null;
    final serverActiveTurnId = threadHasActiveTurn
        ? snapshot.thread.activeTurnId
        : timelineTurnId;
    // A snapshot describes the server's view of the thread, and it can be read
    // before the lane publishes the completion event — the Claude Code bridge
    // deliberately holds it until the CLI process is gone. Such a snapshot
    // carries no completedAt, so preferring it would erase a completed turn's
    // timing and the footer with it. The visible completion wins; a later
    // turn/started replaces the whole timing and clears it.
    final visibleTiming = state.turnTiming?.threadId == snapshot.thread.id
        ? state.turnTiming
        : null;
    final settledVisibleTiming = visibleTiming?.completedAtMillis != null
        ? visibleTiming
        : null;
    final currentTiming = sameInitialThread
        ? settledVisibleTiming ?? initialSnapshot!.turnTiming ?? visibleTiming
        : visibleTiming;
    final storedTiming = active && snapshot.thread.id.isNotEmpty
        ? _stored.completedTurnTimings[threadPreferenceKey(
            key.profileId,
            key.agent,
            snapshot.thread.id,
          )]
        : null;
    final completedTiming = currentTiming?.completedAtMillis != null
        ? currentTiming
        : storedTiming?.threadId == snapshot.thread.id &&
              storedTiming?.completedAtMillis != null
        ? storedTiming
        : null;
    // A turn the visible state watched finish is over, whatever status a
    // snapshot read before the lane published its completion still reports. A
    // timing known only from storage is weaker evidence — the lane can restart
    // a turn under the same id — so there only an explicit stop settles it.
    final locallySettled =
        (settledVisibleTiming != null &&
            _finishedTimingMatchesTurn(
              settledVisibleTiming,
              snapshot.thread.id,
              serverActiveTurnId,
            )) ||
        _completedTimingMatchesTurn(
          completedTiming,
          snapshot.thread.id,
          serverActiveTurnId,
        );
    final activeTurnId = locallySettled ? null : serverActiveTurnId;
    final running =
        !locallySettled &&
        (_threadIsRunning(snapshot.thread) || activeTurnId != null);
    final resolvedThread = locallySettled
        ? snapshot.thread.copyWith(status: 'idle', activeTurnId: null)
        : snapshot.thread;
    final reusableTiming =
        _canReuseTurnTiming(currentTiming, snapshot.thread.id, activeTurnId)
        ? currentTiming
        : null;
    final serverStartedAt = snapshot.activeTurnStartedAtMillis;
    final savedActiveTiming =
        key.agent == AgentKind.codex &&
            activeTurnId != null &&
            storedTiming?.turnId == activeTurnId &&
            _canReuseTurnTiming(storedTiming, snapshot.thread.id, activeTurnId)
        ? storedTiming
        : null;
    final activeEffort =
        (sameVisibleThread || sameInitialThread) &&
            reusableTiming != null &&
            reusableTiming.effort.isNotEmpty
        ? reusableTiming.effort
        : savedActiveTiming?.effort ?? '';
    final turnTiming = running
        ? TurnTiming(
            threadId: snapshot.thread.id,
            turnId: activeTurnId ?? reusableTiming?.turnId,
            startedAtMillis:
                serverStartedAt ??
                reusableTiming?.startedAtMillis ??
                savedActiveTiming?.startedAtMillis ??
                DateTime.now().millisecondsSinceEpoch,
            effort: activeEffort,
          )
        : completedTiming;
    state = state.copyWith(
      screen: targetScreen,
      subAgentBackNavigation: subAgentBackNavigation,
      activeThread: resolvedThread,
      activeAgentName: resolvedAgentName,
      activeGoal: sameInitialThread ? initialSnapshot!.activeGoal : activeGoal,
      timeline: key.agent == AgentKind.codex && !loading
          ? restoreCodexTurnNotices(
              timeline,
              _threadCaches[key]?.getStale(snapshot.thread.id)?.timeline ??
                  const [],
              running ? activeTurnId : null,
            )
          : timeline,
      olderTurnsLoading: false,
      olderTurnsCursor: history.length == snapshot.timeline.length
          ? snapshot.nextTurnsCursor
          : null,
      aggregateDiff: sameVisibleThread
          ? state.aggregateDiff
          : sameInitialThread
          ? initialSnapshot!.aggregateDiff
          : '',
      diagnostic: sameVisibleThread ? state.diagnostic : null,
      tokenUsage: snapshot.tokenUsage,
      loading: active ? loading : state.loading,
      activeTurnId: activeTurnId,
      running: running,
      turnTiming: turnTiming,
      submitting: false,
      composerDraft: draft ?? '',
      composerClearNonce: sameInitialThread
          ? initialSnapshot!.composerClearNonce
          : state.composerClearNonce,
      attachments: sameVisibleThread
          ? state.attachments
          : sameInitialThread
          ? initialSnapshot!.attachments
          : const <PendingAttachment>[],
      attachmentUploading: false,
      selectedModel: selectedModel,
      selectedEffort: selectedEffort,
      approvalQueue: approvalQueue,
      approval: approvalQueue.firstOrNull,
      error: null,
    );
  }

  Future<bool> _openThreadInternal({
    required AgentThread thread,
    required AppScreen targetScreen,
    required String? agentName,
    required int navigationGeneration,
    String? requestKey,
    AgentConnectionKey? expectedKey,
    _SessionSnapshot? initialSnapshot,
    bool subAgentBackNavigation = false,
    void Function()? onResumed,
    bool Function(Object error)? onResumeFailure,
  }) async {
    try {
      await _ensureInitialized();
    } catch (_) {
      return false;
    }
    if (expectedKey != null && !_isActiveKey(expectedKey)) return false;
    final profileId = state.selectedProfileId;
    if (profileId == null) return false;
    final key = AgentConnectionKey(
      profileId: profileId,
      agent: state.activeAgent,
    );
    if ((_sessionNavigationGenerations[key] ?? 0) != navigationGeneration) {
      return false;
    }
    final profile = state.profiles.firstWhereOrNull(
      (candidate) => candidate.id == profileId,
    );
    if (profile == null) return false;
    if (_threadIsSubAgent(key, thread)) targetScreen = AppScreen.agentWork;
    final effectiveRequestKey =
        requestKey ?? threadPreferenceKey(profileId, key.agent, thread.id);
    final cache = _threadCaches.putIfAbsent(key, ThreadSessionCache.new);
    final freshCached = cache.get(thread.id);
    final cached = freshCached ?? cache.getStale(thread.id);
    final proof = _liveThreadSnapshots[effectiveRequestKey];
    final canReuse =
        freshCached != null &&
        freshCached.timeline.isNotEmpty &&
        (key.agent != AgentKind.codex || freshCached.hasHistoryBoundary) &&
        !freshCached.thread.isExternallyOwned &&
        targetScreen == AppScreen.work &&
        !isSubAgentThreadSource(thread.source) &&
        !_subAgentThreadRegistry.contains(key, thread.id) &&
        freshCached.thread.modelProvider == thread.modelProvider &&
        thread.updatedAt <= freshCached.thread.updatedAt &&
        _threadIsRunning(thread) == _threadIsRunning(freshCached.thread) &&
        (thread.activeTurnId == null ||
            thread.activeTurnId == freshCached.thread.activeTurnId) &&
        _isHostAndAgentConnected(key) &&
        proof != null &&
        proof.$1 == _agents.generation(key) &&
        proof.$2 == _agents.remoteGeneration(key) &&
        proof.$3 == cache.invalidationRevision &&
        _agents.canReuseThread(key, thread.id, state.approvalMode);
    final canUseCachedHistory =
        cached != null &&
        cached.timeline.isNotEmpty &&
        (key.agent != AgentKind.codex || cached.hasHistoryBoundary) &&
        !cached.thread.isExternallyOwned &&
        targetScreen == AppScreen.work &&
        !isSubAgentThreadSource(thread.source) &&
        !_subAgentThreadRegistry.contains(key, thread.id) &&
        (cached.thread.modelProvider.isEmpty ||
            thread.modelProvider.isEmpty ||
            cached.thread.modelProvider == thread.modelProvider);
    _diagnostics.info(
      'Thread',
      'open_requested profile=${key.profileId} agent=${key.agent.name} '
          'thread=${thread.id} cachedEntries=${cached?.timeline.length ?? 0}',
    );
    final rememberedTokenUsage =
        cache.contextUsage(thread.id) ??
        cached?.tokenUsage ??
        initialSnapshot?.tokenUsage;
    final displaySession = cached == null
        ? initialSnapshot == null
              ? AgentSession(thread: thread, timeline: const <TimelineEntry>[])
              : AgentSession(
                  thread: initialSnapshot.activeThread ?? thread,
                  timeline: initialSnapshot.timeline,
                  nextTurnsCursor: initialSnapshot.olderTurnsCursor,
                  tokenUsage: initialSnapshot.tokenUsage,
                )
        : AgentSession(
            thread: cached.thread,
            timeline: cached.timeline,
            nextTurnsCursor: cached.nextTurnsCursor,
            tokenUsage: rememberedTokenUsage,
            activeTurnStartedAtMillis: canReuse ? proof.$4 : null,
          );
    final previewTiming = _startTiming(
      'thread_preview_apply',
      key,
      threadId: thread.id,
      generation: navigationGeneration,
    );
    try {
      _showThreadSnapshot(
        key,
        displaySession,
        loading: true,
        activeGoal: _threadGoals[effectiveRequestKey],
        targetScreen: targetScreen,
        activeAgentName: agentName,
        subAgentBackNavigation: subAgentBackNavigation,
        initialSnapshot: initialSnapshot,
      );
      previewTiming.finish(
        count: displaySession.timeline.length,
        cacheHit: cached != null || initialSnapshot != null,
      );
    } catch (error) {
      previewTiming.fail(error);
      rethrow;
    }
    // Pending verification must not refresh an old proof via navigation/cache
    // writes. Only its successfully applied result can establish a new one.
    _liveThreadSnapshots.remove(effectiveRequestKey);
    if (cached == null && initialSnapshot == null) {
      unawaited(
        _hydrateStoredThread(key, profile, thread, cache, navigationGeneration),
      );
    }
    final pending = _threadOpenRequests[effectiveRequestKey];
    if (pending != null && pending.generation == navigationGeneration) {
      return true;
    }
    late final _ThreadOpenRequest request;
    final future =
        _resumeThread(
          key,
          profile,
          thread,
          cache,
          navigationGeneration: navigationGeneration,
          targetScreen: targetScreen,
          activeAgentName: agentName,
          subAgentBackNavigation: subAgentBackNavigation,
          initialSnapshot: initialSnapshot,
          onResumed: onResumed,
          onResumeFailure: onResumeFailure,
          useCachedHistory: canUseCachedHistory,
          reuseCachedHistory: canReuse,
        ).whenComplete(() {
          if (identical(_threadOpenRequests[effectiveRequestKey], request)) {
            _threadOpenRequests.remove(effectiveRequestKey);
          }
        });
    request = _ThreadOpenRequest(navigationGeneration, future);
    _threadOpenRequests[effectiveRequestKey] = request;
    return true;
  }

  Future<void> _resumeThread(
    AgentConnectionKey key,
    ServerProfile profile,
    AgentThread thread,
    ThreadSessionCache cache, {
    required int navigationGeneration,
    required AppScreen targetScreen,
    required String? activeAgentName,
    required bool subAgentBackNavigation,
    required _SessionSnapshot? initialSnapshot,
    void Function()? onResumed,
    bool Function(Object error)? onResumeFailure,
    bool useCachedHistory = false,
    bool reuseCachedHistory = false,
  }) async {
    ResumeNotificationBuffer? resumeBuffer;
    final startedAt = Stopwatch()..start();
    final timing = _startTiming(
      'thread_open',
      key,
      threadId: thread.id,
      generation: navigationGeneration,
    );
    DiagnosticTiming? localTiming;
    try {
      final preparingLane = _agentLoadRequests[key];
      if (!_isHostAndAgentConnected(key) &&
          preparingLane != null &&
          !useCachedHistory) {
        await _startTiming(
          'thread_lane_wait',
          key,
          threadId: thread.id,
        ).run(() => preparingLane);
      }
      if (!_isCurrentSessionNavigation(key, navigationGeneration, thread.id)) {
        return;
      }
      final initialRemoteGeneration = _agents.remoteGeneration(key);
      if (initialRemoteGeneration != null) {
        resumeBuffer = _installResumeNotificationBuffer(
          key,
          thread.id,
          initialRemoteGeneration,
        );
      }
      await _startTiming(
        'thread_connect_wait',
        key,
        threadId: thread.id,
      ).run(() => _agents.connect(profile, key.agent));
      if (!_isCurrentSessionNavigation(key, navigationGeneration, thread.id)) {
        return;
      }
      final remoteGeneration = _agents.remoteGeneration(key);
      if (remoteGeneration != null &&
          (resumeBuffer == null ||
              resumeBuffer.generation != remoteGeneration)) {
        resumeBuffer = _installResumeNotificationBuffer(
          key,
          thread.id,
          remoteGeneration,
        );
      }
      final reusable = useCachedHistory
          ? (reuseCachedHistory
                ? cache.get(thread.id)
                : cache.getStale(thread.id))
          : null;
      // Disk/live previews are already visible. Resume supplies a bounded tail
      // directly; a separate remote preview would download the same page twice.
      final session = await _resumeExpectedThread(
        key,
        thread.id,
        readOnly:
            targetScreen == AppScreen.agentWork ||
            _threadIsSubAgent(key, thread),
        cachedSession:
            reusable == null ||
                (key.agent == AgentKind.codex && !reusable.hasHistoryBoundary)
            ? null
            : AgentSession(
                thread: reusable.thread,
                timeline: reusable.timeline,
                nextTurnsCursor: reusable.nextTurnsCursor,
                tokenUsage: reusable.tokenUsage,
                activeTurnStartedAtMillis:
                    state.turnTiming?.threadId == thread.id
                    ? state.turnTiming?.startedAtMillis
                    : null,
              ),
      );
      if (!_isCurrentSessionNavigation(key, navigationGeneration, thread.id)) {
        return;
      }
      _subAgentThreadRegistry.rememberSource(
        key,
        thread.id,
        session.thread.source,
      );
      localTiming = _startTiming(
        'thread_reconcile',
        key,
        threadId: thread.id,
        generation: navigationGeneration,
      );
      final cachedSnapshot = cache.getStale(thread.id);
      final refreshedTimeline = _isolateSubAgentTimeline(
        key,
        session.thread,
        session.timeline,
      );
      final reconciled = reconcileResumedTimeline(
        cachedTimeline: cachedSnapshot == null
            ? null
            : _isolateSubAgentTimeline(key, thread, cachedSnapshot.timeline),
        cachedNextCursor: cachedSnapshot?.nextTurnsCursor,
        cachedHistoryStartKnown: cachedSnapshot?.reachedHistoryStart == true,
        refreshedTimeline: refreshedTimeline,
        refreshedNextCursor: refreshedTimeline.length == session.timeline.length
            ? session.nextTurnsCursor
            : null,
        refreshedTurnIds: session.turnIds,
        cachedThreadUpdatedAt: _knownRevision(cachedSnapshot?.thread.updatedAt),
        refreshedThreadUpdatedAt: _knownRevision(session.thread.updatedAt),
        refreshedItemsView: session.itemsView,
      );
      final liveTokenUsage =
          _isActiveThread(key, thread.id) &&
              state.tokenUsage?.hasKnownContextWindow == true
          ? state.tokenUsage
          : null;
      final tokenUsage =
          liveTokenUsage ??
          (session.tokenUsage?.hasKnownContextWindow == true
              ? session.tokenUsage
              : cachedSnapshot?.tokenUsage ?? session.tokenUsage);
      final resolvedSession = AgentSession(
        thread: session.thread,
        timeline: _isolateSubAgentTimeline(
          key,
          session.thread,
          reconciled.timeline,
        ),
        nextTurnsCursor: reconciled.nextCursor,
        tokenUsage: tokenUsage,
        responseSequence: session.responseSequence,
        activeTurnStartedAtMillis: session.activeTurnStartedAtMillis,
        turnIds: session.turnIds,
        itemsView: session.itemsView,
      );
      // Compare the incoming continuation here with the visible one in
      // thread_open. Never log the cursor or the messages it points to.
      localTiming.finish(
        count: resolvedSession.timeline.length,
        hasMore: session.nextTurnsCursor?.isNotEmpty == true,
      );
      if (mounted &&
          _isCurrentSessionNavigation(key, navigationGeneration, thread.id)) {
        _diagnostics.info(
          'Thread',
          'open_ready profile=${key.profileId} agent=${key.agent.name} '
              'thread=${thread.id} elapsedMs=${startedAt.elapsedMilliseconds} '
              'source=${session.itemsView == 'cached' ? 'live_cache' : 'server'} '
              'entries=${resolvedSession.timeline.length}',
        );
        localTiming = _startTiming(
          'thread_apply',
          key,
          threadId: thread.id,
          generation: navigationGeneration,
        );
        _showThreadSnapshot(
          key,
          resolvedSession,
          loading: false,
          activeGoal:
              _threadGoals[threadPreferenceKey(
                key.profileId,
                key.agent,
                thread.id,
              )],
          targetScreen: targetScreen,
          activeAgentName: activeAgentName,
          subAgentBackNavigation: subAgentBackNavigation,
          initialSnapshot: initialSnapshot,
        );
        if (resolvedSession.thread.isExternallyOwned &&
            targetScreen == AppScreen.work) {
          _startExternallyOwnedRefresh(key, thread.id);
        }
        if (session.itemsView == 'notLoaded') {
          state = state.copyWith(diagnostic: '最近一个回合内容过大，已跳过详情；会话仍可继续使用');
        }
        localTiming.finish(count: resolvedSession.timeline.length);
        if (resumeBuffer != null) {
          localTiming = _startTiming(
            'thread_notifications_replay',
            key,
            threadId: thread.id,
            generation: navigationGeneration,
          );
          _releaseResumeNotifications(
            key,
            resumeBuffer,
            session.timeline,
            replay: true,
            snapshotSequence: resolvedSession.responseSequence,
          );
          localTiming.finish();
        }
        final reliableSnapshot =
            resumeBuffer?.overflowed != true &&
            _canConfirmHistoryStart(session);
        _cacheActiveThreadSession(
          key,
          expectedThreadId: thread.id,
          reachedHistoryStart: reliableSnapshot,
        );
        final snapshotKey = threadPreferenceKey(
          key.profileId,
          key.agent,
          thread.id,
        );
        _liveThreadSnapshots.remove(snapshotKey);
        if (!resolvedSession.thread.isExternallyOwned &&
            reliableSnapshot &&
            cache.getStale(thread.id) != null) {
          _liveThreadSnapshots[snapshotKey] = (
            _agents.generation(key),
            _agents.remoteGeneration(key),
            cache.invalidationRevision,
            state.turnTiming?.startedAtMillis,
          );
          while (_liveThreadSnapshots.length > 64) {
            _liveThreadSnapshots.remove(_liveThreadSnapshots.keys.first);
          }
        }
        onResumed?.call();
        if (_isCurrentSessionNavigation(key, navigationGeneration, thread.id) &&
            targetScreen == AppScreen.work &&
            (session.itemsView == 'full' || session.itemsView == 'cached') &&
            state.olderTurnsCursor != null &&
            state.timeline.isNotEmpty &&
            state.timeline.every(
              (entry) => entry.kind == TimelineKind.userMessage,
            )) {
          // A new turn may contain only the user's prompt. Populate one older
          // page in the background so this does not look like lost history.
          unawaited(_loadOlderTurns(automatic: true));
        }
        timing.finish(
          count: resolvedSession.timeline.length,
          hasMore: state.olderTurnsCursor?.isNotEmpty == true,
          cacheHit: session.itemsView == 'cached',
        );
      } else if (resumeBuffer != null) {
        _releaseResumeNotifications(
          key,
          resumeBuffer,
          session.timeline,
          replay: false,
        );
      }
      if (_agents.capabilities(key).threadGoals) {
        unawaited(_hydrateThreadGoal(key, thread.id));
      }
    } catch (error) {
      localTiming?.fail(error);
      if (_isCurrentSessionNavigation(key, navigationGeneration, thread.id)) {
        timing.fail(error);
      } else {
        timing.finish(status: TimingStatus.stale);
      }
      if (mounted &&
          _isCurrentSessionNavigation(key, navigationGeneration, thread.id)) {
        if (resumeBuffer != null) {
          _releaseResumeNotifications(
            key,
            resumeBuffer,
            state.timeline,
            replay: true,
            snapshotSequence: -1,
          );
          _cacheActiveThreadSession(key, expectedThreadId: thread.id);
        }
        if (isCodexThreadOwnershipError(error, threadId: thread.id)) {
          _markThreadExternallyOwned(key, thread.id);
          if (error is CodexThreadOwnedException) {
            state = state.copyWith(diagnostic: '暂时无法读取最新内容，请稍后重试');
          }
          onResumed?.call();
          return;
        }
        final handled = onResumeFailure?.call(error) ?? false;
        if (!handled && mounted) {
          _diagnostics.warn(
            'Thread',
            'open_failed profile=${key.profileId} agent=${key.agent.name} '
                'thread=${thread.id} elapsedMs=${startedAt.elapsedMilliseconds}',
            error,
          );
          state = state.copyWith(
            loading: false,
            error: _message(error, '恢复会话失败'),
          );
        }
      } else if (resumeBuffer != null) {
        _releaseResumeNotifications(
          key,
          resumeBuffer,
          const <TimelineEntry>[],
          replay: false,
        );
      }
    } finally {
      timing.finish(status: TimingStatus.stale);
      if (resumeBuffer != null &&
          identical(_resumeNotificationBuffers[key], resumeBuffer)) {
        _resumeNotificationBuffers.remove(key);
      }
    }
  }

  Future<AgentSession> _resumeExpectedThread(
    AgentConnectionKey key,
    String threadId, {
    required bool readOnly,
    AgentSession? cachedSession,
  }) async {
    final first =
        await _startTiming(
          readOnly
              ? 'thread_read'
              : cachedSession == null
              ? 'thread_resume'
              : 'thread_cached_resume',
          key,
          threadId: threadId,
        ).run(
          () => _agents.resumeThread(
            key,
            threadId,
            approvalMode: state.approvalMode,
            readOnly: readOnly,
            cachedSession: readOnly ? null : cachedSession,
          ),
        );
    if (first.thread.id == threadId) return first;
    final retry =
        await _startTiming(
          'thread_resume_identity_retry',
          key,
          threadId: threadId,
        ).run(
          () => _agents.resumeThread(
            key,
            threadId,
            approvalMode: state.approvalMode,
            readOnly: readOnly,
          ),
        );
    if (retry.thread.id == threadId) return retry;
    throw StateError('服务器返回了其他会话，已阻止显示父会话内容');
  }

  ResumeNotificationBuffer _installResumeNotificationBuffer(
    AgentConnectionKey key,
    String threadId,
    int generation,
  ) {
    final previous = _resumeNotificationBuffers[key];
    if (previous != null) {
      _releaseResumeNotifications(
        key,
        previous,
        _isActiveKey(key) ? state.timeline : const <TimelineEntry>[],
        replay: true,
        snapshotSequence: -1,
      );
    }
    final buffer = ResumeNotificationBuffer(
      threadId: threadId,
      generation: generation,
    );
    _resumeNotificationBuffers[key] = buffer;
    return buffer;
  }

  void _releaseResumeNotifications(
    AgentConnectionKey key,
    ResumeNotificationBuffer buffer,
    List<TimelineEntry> snapshot, {
    required bool replay,
    int snapshotSequence = 0x7fffffffffffffff,
  }) {
    if (!identical(_resumeNotificationBuffers[key], buffer)) return;
    _resumeNotificationBuffers.remove(key);
    if (!replay) return;
    final notifications = buffer.drain(
      snapshot,
      snapshotSequence: snapshotSequence,
    );
    for (final notification in notifications) {
      if (!mounted) return;
      _applyAgentEvent(
        AgentEventEnvelope(
          key: key,
          event: RemoteAgentNotification(notification),
        ),
        publishCompletion: false,
      );
    }
    _cacheActiveThreadSession(key, expectedThreadId: buffer.threadId);
    if (buffer.overflowed && mounted && _isActiveKey(key)) {
      state = state.copyWith(diagnostic: '恢复期间消息过多，已保留完整结果并丢弃部分片段');
    }
  }

  void _cacheActiveThreadSession(
    AgentConnectionKey key, {
    String? expectedThreadId,
    bool? reachedHistoryStart,
  }) {
    if (!mounted || !_isActiveKey(key)) return;
    final activeThread = state.activeThread;
    if (activeThread == null ||
        (expectedThreadId != null && activeThread.id != expectedThreadId)) {
      return;
    }
    final cache = _threadCaches.putIfAbsent(key, ThreadSessionCache.new);
    cache.put(
      activeThread,
      _isolateSubAgentTimeline(key, activeThread, state.timeline),
      nextTurnsCursor: state.olderTurnsCursor,
      reachedHistoryStart: reachedHistoryStart,
      tokenUsage: state.tokenUsage,
    );
    if (!state.loading) _saveStoredThread(key, activeThread.id);
  }

  String _snapshotScope(ServerProfile profile, AgentKind agent) => sha256
      .convert(
        utf8.encode(
          jsonEncode([
            profile.id,
            agent.name,
            profile.host,
            profile.port,
            profile.username,
            profile.authMode.name,
            profile.password,
            profile.privateKeyPem,
            profile.privateKeyPassphrase,
            profile.hostFingerprint,
            profile.remoteCommand,
            profile.workspace,
            _agentVersion(profile, agent),
          ]),
        ),
      )
      .toString();

  void _removeStoredProfileSnapshots(
    ServerProfile profile, {
    Iterable<AgentKind> agents = AgentKind.values,
  }) {
    for (final agent in agents) {
      unawaited(
        _threadSnapshotStore.removeScope(_snapshotScope(profile, agent)),
      );
      _liveThreadSnapshots.removeWhere(
        (key, _) => key.startsWith(threadPreferenceKey(profile.id, agent, '')),
      );
    }
  }

  void _saveStoredThread(AgentConnectionKey key, String threadId) {
    if (_threadSnapshotStore is NoopThreadSnapshotStore) return;
    final profile = state.profiles.firstWhereOrNull(
      (p) => p.id == key.profileId,
    );
    final snapshot = _threadCaches[key]?.getStale(threadId);
    if (profile == null) return;
    if (snapshot == null || snapshot.timeline.isEmpty) {
      unawaited(
        _threadSnapshotStore.remove(
          _snapshotScope(profile, key.agent),
          threadId,
        ),
      );
      return;
    }
    unawaited(
      _threadSnapshotStore.write(_snapshotScope(profile, key.agent), snapshot),
    );
  }

  void _removeStoredThread(AgentConnectionKey key, AgentThread thread) {
    final profile = state.profiles.firstWhereOrNull(
      (p) => p.id == key.profileId,
    );
    if (profile != null) {
      unawaited(
        _threadSnapshotStore.remove(
          _snapshotScope(profile, key.agent),
          thread.id,
        ),
      );
    }
    _liveThreadSnapshots.remove(
      threadPreferenceKey(key.profileId, key.agent, thread.id),
    );
  }

  Future<void> _hydrateStoredThread(
    AgentConnectionKey key,
    ServerProfile profile,
    AgentThread thread,
    ThreadSessionCache cache,
    int generation,
  ) async {
    final watch = Stopwatch()..start();
    final timing = _startTiming(
      'thread_disk_cache',
      key,
      threadId: thread.id,
      generation: generation,
    );
    try {
      final snapshot = await _threadSnapshotStore.read(
        _snapshotScope(profile, key.agent),
        thread.id,
      );
      if (snapshot == null ||
          !mounted ||
          !_isCurrentSessionNavigation(key, generation, thread.id) ||
          !state.loading ||
          state.timeline.isNotEmpty ||
          snapshot.thread.id != thread.id ||
          snapshot.thread.modelProvider != thread.modelProvider) {
        timing.finish(
          status:
              _isCurrentSessionNavigation(key, generation, thread.id) &&
                  snapshot == null
              ? TimingStatus.success
              : TimingStatus.stale,
          cacheHit: snapshot != null,
          count: snapshot?.timeline.length ?? 0,
        );
        return;
      }
      final history = _isolateSubAgentTimeline(
        key,
        thread,
        _markLegacyCompactionNotices(snapshot.timeline),
      );
      final timeline = key.agent == AgentKind.codex
          ? stripLegacyCodexConfigNotices(history)
          : history;
      cache.put(
        snapshot.thread,
        timeline,
        nextTurnsCursor: snapshot.nextTurnsCursor,
        reachedHistoryStart: snapshot.reachedHistoryStart,
        tokenUsage: snapshot.tokenUsage,
      );
      // Only paint cached content. Status, ownership, approvals and input remain
      // governed by the live resume; a late disk read cannot replace its response.
      state = state.copyWith(
        timeline: timeline,
        olderTurnsCursor: snapshot.nextTurnsCursor,
        tokenUsage: snapshot.tokenUsage,
      );
      _diagnostics.info(
        'Thread',
        'cache_visible profile=${key.profileId} agent=${key.agent.name} '
            'thread=${thread.id} source=disk elapsedMs=${watch.elapsedMilliseconds} entries=${timeline.length}',
      );
      timing.finish(cacheHit: true, count: timeline.length);
    } catch (error) {
      timing.fail(error);
      rethrow;
    }
  }

  bool _threadIsSubAgent(AgentConnectionKey key, AgentThread thread) =>
      switch (_subAgentThreadRegistry.roleOf(key, thread.id)) {
        ThreadRole.child => true,
        ThreadRole.root => false,
        ThreadRole.unknown => isSubAgentThreadSource(thread.source),
      };

  List<TimelineEntry> _isolateSubAgentTimeline(
    AgentConnectionKey key,
    AgentThread thread,
    List<TimelineEntry> timeline,
  ) {
    if (!_threadIsSubAgent(key, thread)) {
      return timeline;
    }
    final inherited =
        _inheritedSubAgentTurns[threadPreferenceKey(
          key.profileId,
          key.agent,
          thread.id,
        )] ??
        const <String>{};
    final parentId =
        _subAgentParents[threadPreferenceKey(
          key.profileId,
          key.agent,
          thread.id,
        )];
    var normalizedMessage = false;
    final filtered = timeline
        .where(
          (entry) => !CodexPayloadParser.isInheritedSubAgentTurn(
            entry.turnId,
            subAgentThreadId: thread.id,
            subAgentCreatedAt: thread.createdAt,
            inheritedTurnIds: inherited,
          ),
        )
        .map((entry) {
          if (parentId != null &&
              entry.subAgentThreadId == parentId &&
              const {
                'sendMessage',
                'sendInput',
                'interacted',
              }.contains(entry.subAgentActivity)) {
            normalizedMessage = true;
            return entry.copyWith(
              subAgentThreadId: '',
              subAgentPath: '',
              subAgentActivity: 'sendMessageToParent',
            );
          }
          return entry;
        })
        .toList(growable: false);
    return !normalizedMessage && filtered.length == timeline.length
        ? timeline
        : List.unmodifiable(filtered);
  }

  void _rememberSubAgentParent(
    AgentConnectionKey key,
    String childId,
    String parentId, {
    bool fromSpawn = false,
  }) {
    if (childId.isEmpty ||
        parentId.isEmpty ||
        childId == parentId ||
        childId.length > 512 ||
        parentId.length > 512 ||
        _subAgentThreadRegistry.roleOf(key, childId) == ThreadRole.root) {
      return;
    }
    final storageKey = threadPreferenceKey(key.profileId, key.agent, childId);
    // Only the child's own metadata can correct its previously inferred
    // parent. A retained spawn row must not overwrite that metadata.
    if (fromSpawn && _subAgentParents.containsKey(storageKey)) {
      _subAgentThreadRegistry.remember(key, childId);
      return;
    }
    _subAgentParents.remove(storageKey);
    _subAgentParents[storageKey] = parentId;
    while (_subAgentParents.length > 128) {
      _subAgentParents.remove(_subAgentParents.keys.first);
    }
    _subAgentThreadRegistry.remember(key, childId);
  }

  void _clearSubAgentHistory(String prefix) {
    _inheritedSubAgentTurns.removeWhere((key, _) => key.startsWith(prefix));
    _subAgentParents.removeWhere((key, _) => key.startsWith(prefix));
  }

  Future<void> _hydrateThreadGoal(
    AgentConnectionKey key,
    String threadId,
  ) async {
    try {
      final goal = await _agents.getThreadGoal(key, threadId: threadId);
      final storageKey = threadPreferenceKey(
        key.profileId,
        key.agent,
        threadId,
      );
      if (goal == null) {
        _threadGoals.remove(storageKey);
      } else {
        _threadGoals[storageKey] = goal;
      }
      if (mounted && _isActiveThread(key, threadId)) {
        state = state.copyWith(activeGoal: goal);
      }
    } catch (_) {
      // Goal support was introduced after the core app-server protocol. A
      // missing/older endpoint must not turn a successfully resumed thread
      // into an error screen.
    }
  }

  bool _isActiveThread(AgentConnectionKey key, String threadId) =>
      _isActiveKey(key) && state.activeThread?.id == threadId;

  String _approvalThreadId(String? threadId) => threadId?.trim() ?? '';

  List<ApprovalPrompt> _approvalQueueForScope(
    AgentConnectionKey key,
    String? threadId,
  ) {
    final buckets = _pendingApprovalsByThread[key];
    if (buckets == null) return const <ApprovalPrompt>[];
    final scoped =
        buckets[_approvalThreadId(threadId)] ?? const <ApprovalPrompt>[];
    return List<ApprovalPrompt>.unmodifiable(scoped);
  }

  /// Returns the active thread's approvals and, for older adapters that omit
  /// `threadId`, the lane-level fallback bucket.  Requests with a real thread
  /// id never leak into another thread.
  List<ApprovalPrompt> _approvalQueueFor(
    AgentConnectionKey key,
    String? threadId,
  ) {
    final normalizedThreadId = _approvalThreadId(threadId);
    final scoped = _approvalQueueForScope(key, normalizedThreadId);
    if (normalizedThreadId.isEmpty) return scoped;
    final unscoped = _approvalQueueForScope(key, null);
    if (unscoped.isEmpty) return scoped;
    return List<ApprovalPrompt>.unmodifiable(<ApprovalPrompt>[
      ...scoped,
      ...unscoped,
    ]);
  }

  bool _sameApprovalRequest(ApprovalPrompt left, ApprovalPrompt right) =>
      left.requestId == right.requestId &&
      left.requestIdIsString == right.requestIdIsString &&
      _approvalThreadId(left.threadId) == _approvalThreadId(right.threadId);

  void _enqueueApproval(AgentConnectionKey key, ApprovalPrompt prompt) {
    final threadId = _approvalThreadId(prompt.threadId);
    final buckets = _pendingApprovalsByThread.putIfAbsent(
      key,
      () => <String, List<ApprovalPrompt>>{},
    );
    final current = buckets[threadId] ?? const <ApprovalPrompt>[];
    buckets[threadId] = List<ApprovalPrompt>.unmodifiable(<ApprovalPrompt>[
      ...current.where((item) => !_sameApprovalRequest(item, prompt)),
      prompt,
    ]);
  }

  void _removeApproval(AgentConnectionKey key, ApprovalPrompt prompt) {
    final buckets = _pendingApprovalsByThread[key];
    if (buckets == null) return;
    final threadId = _approvalThreadId(prompt.threadId);
    final current = buckets[threadId];
    if (current == null) return;
    final remaining = current
        .where((item) => !_sameApprovalRequest(item, prompt))
        .toList(growable: false);
    if (remaining.isEmpty) {
      buckets.remove(threadId);
    } else {
      buckets[threadId] = List<ApprovalPrompt>.unmodifiable(remaining);
    }
    if (buckets.isEmpty) _pendingApprovalsByThread.remove(key);
  }

  ApprovalPrompt _bindApprovalToActiveThread(
    AgentConnectionKey key,
    ApprovalPrompt prompt,
  ) {
    if (_approvalThreadId(prompt.threadId).isNotEmpty || !_isActiveKey(key)) {
      return prompt;
    }
    final activeThreadId = _approvalThreadId(state.activeThread?.id);
    return activeThreadId.isEmpty
        ? prompt
        : prompt.copyWith(threadId: activeThreadId);
  }

  bool _approvalBelongsToActiveThread(
    AgentConnectionKey key,
    ApprovalPrompt prompt,
  ) {
    if (!_isActiveKey(key)) return false;
    final promptThreadId = _approvalThreadId(prompt.threadId);
    final activeThreadId = _approvalThreadId(state.activeThread?.id);
    return promptThreadId.isEmpty ||
        activeThreadId.isEmpty ||
        promptThreadId == activeThreadId;
  }

  void _syncVisibleApprovals(AgentConnectionKey key, {String? threadId}) {
    if (!_isActiveKey(key)) return;
    final queue = _approvalQueueFor(key, threadId ?? state.activeThread?.id);
    state = state.copyWith(approvalQueue: queue, approval: queue.firstOrNull);
  }

  String _subAgentNavigationScope(AgentConnectionKey key) =>
      sessionKey(key.profileId, key.agent);

  int _advanceSessionNavigation(AgentConnectionKey key) {
    final resumeBuffer = _resumeNotificationBuffers[key];
    if (resumeBuffer != null) {
      _releaseResumeNotifications(
        key,
        resumeBuffer,
        _isActiveKey(key) ? state.timeline : const <TimelineEntry>[],
        replay: true,
        snapshotSequence: -1,
      );
    }
    final next = (_sessionNavigationGenerations[key] ?? 0) + 1;
    _sessionNavigationGenerations[key] = next;
    return next;
  }

  bool _isCurrentSessionNavigation(
    AgentConnectionKey key,
    int generation,
    String threadId,
  ) =>
      mounted &&
      (_sessionNavigationGenerations[key] ?? 0) == generation &&
      _isActiveThread(key, threadId);

  bool _isHostAndAgentConnected(AgentConnectionKey key) =>
      _connections.states[key.profileId]?.phase == ConnectionPhase.connected &&
      _agents.states[key]?.phase == ConnectionPhase.connected;

  void _clearSubAgentNavigation(AgentConnectionKey key) {
    _subAgentNavigationStacks.clear(_subAgentNavigationScope(key));
    _advanceSessionNavigation(key);
  }

  void _clearSubAgentNavigationForProfile(String profileId) {
    final keys = <AgentConnectionKey>{
      ..._sessionNavigationGenerations.keys.where(
        (key) => key.profileId == profileId,
      ),
      ..._subAgentNavigationKeysForProfile(profileId),
    };
    for (final key in keys) {
      _clearSubAgentNavigation(key);
    }
  }

  Iterable<AgentConnectionKey> _subAgentNavigationKeysForProfile(
    String profileId,
  ) sync* {
    for (final key in state.agentConnectionStates.keys) {
      if (key.profileId == profileId) yield key;
    }
    for (final key in _threadCaches.keys) {
      if (key.profileId == profileId) yield key;
    }
  }

  void _clearAllSubAgentNavigation() {
    final keys = <AgentConnectionKey>{
      ..._sessionNavigationGenerations.keys,
      ...state.agentConnectionStates.keys,
      ..._threadCaches.keys,
    };
    for (final key in keys) {
      _clearSubAgentNavigation(key);
    }
  }

  void setThreadSearch(String value) {
    if (state.threadSearch == value) return;
    state = state.copyWith(threadSearch: value);
    _threadSearchTimer?.cancel();
    final profileId = state.selectedProfileId;
    if (profileId == null ||
        _connections.states[profileId]?.phase != ConnectionPhase.connected) {
      return;
    }
    final agent = state.activeAgent;
    final key = AgentConnectionKey(profileId: profileId, agent: agent);
    _threadSearchTimer = Timer(const Duration(milliseconds: 350), () async {
      final pending = _agentLoadRequests[key];
      if (pending != null) await pending;
      if (!mounted ||
          state.selectedProfileId != profileId ||
          state.activeAgent != agent ||
          state.threadSearch != value) {
        return;
      }
      await refreshThreads();
    });
  }

  Future<void> _loadAgentData(
    AgentConnectionKey key,
    ServerProfile profile, {
    bool includeModels = false,
    bool runtimePrepared = false,
    bool silent = false,
    bool preserveExistingThreads = false,
  }) {
    final pending = _agentLoadRequests[key];
    if (pending != null) return pending;
    final loadRevision = (_agentLoadRevisions[key] ?? 0) + 1;
    _agentLoadRevisions[key] = loadRevision;
    late final Future<void> request;
    request =
        _performAgentLoad(
          key,
          profile,
          includeModels: includeModels,
          runtimePrepared: runtimePrepared,
          silent: silent,
          preserveExistingThreads: preserveExistingThreads,
          loadRevision: loadRevision,
        ).whenComplete(() {
          if (identical(_agentLoadRequests[key], request)) {
            _agentLoadRequests.remove(key);
          }
        });
    _agentLoadRequests[key] = request;
    return request;
  }

  Future<void> _performAgentLoad(
    AgentConnectionKey key,
    ServerProfile profile, {
    required bool includeModels,
    required bool runtimePrepared,
    required bool silent,
    required bool preserveExistingThreads,
    required int loadRevision,
  }) async {
    final timing = _startTiming('agent_load', key, generation: loadRevision);
    if (!_isAgentLoadCurrent(key, loadRevision)) {
      timing.finish(status: TimingStatus.stale);
      return;
    }
    // The cursor belongs to the last successful list. Replace both together
    // below; a transient refresh failure must leave the visible page usable.
    // Revision/search checks already invalidate in-flight older-page results.
    if (!silent) _setAgentLoading(key, true);
    try {
      // Refreshing an already connected lane must not run a runtime operation:
      // probing increments its generation and rejects concurrent thread opens.
      final effectiveProfile = runtimePrepared || _isHostAndAgentConnected(key)
          ? profile
          : await _prepareRemoteRuntime(key, profile, loadRevision);
      if (effectiveProfile == null || !_isAgentLoadCurrent(key, loadRevision)) {
        timing.finish(
          status: _isAgentLoadCurrent(key, loadRevision)
              ? TimingStatus.skipped
              : TimingStatus.stale,
        );
        return;
      }
      await _startTiming(
        'agent_connect_wait',
        key,
      ).run(() => _agents.connect(effectiveProfile, key.agent));
      if (!_isAgentLoadCurrent(key, loadRevision)) return;
      _showInitialWorkspacePickerIfNeeded(key, effectiveProfile);
      final generation = _agents.generation(key);
      final search = _isActiveKey(key) ? state.threadSearch.trim() : '';
      if (includeModels || !state.agentModelLists.containsKey(key)) {
        unawaited(_loadLaneModels(key));
      }
      AgentThreadPage? threadPage;
      Object? threadError;
      final listTiming = _startTiming(
        'thread_list',
        key,
        generation: generation,
      );
      try {
        threadPage = await _agents.listThreads(key, searchTerm: search);
        listTiming.finish(
          count: threadPage.threads.length,
          hasMore: threadPage.nextCursor?.isNotEmpty == true,
        );
      } catch (error) {
        listTiming.fail(error);
        threadError = error;
      }
      if (!_isAgentLoadCurrent(key, loadRevision) ||
          !_agents.isCurrentGeneration(key, generation) ||
          (_isActiveKey(key) && state.threadSearch.trim() != search)) {
        return;
      }

      final applyTiming = _startTiming('agent_load_apply', key);
      try {
        final threadLists = Map<AgentConnectionKey, List<AgentThread>>.of(
          state.agentThreadLists,
        );
        if (threadPage != null) {
          threadLists[key] = preserveExistingThreads
              ? _mergeListedThreads(
                  threadLists[key] ?? const <AgentThread>[],
                  threadPage.threads,
                )
              : threadsByUpdatedAt(threadPage.threads);
          _agentThreadNextCursors[key] = threadPage.nextCursor;
          _agentThreadCursorSearches[key] = search;
          final total =
              threadPage.totalCount ??
              (threadPage.nextCursor?.isNotEmpty != true
                  ? threadPage.threads.length
                  : null);
          if (total != null) {
            _threadTotals[key] = (search, total);
          } else {
            _threadTotals.remove(key);
            unawaited(
              _refreshThreadTotal(key, search, loadRevision, generation),
            );
          }
          _rememberListedThreadRoles(key, threadPage.threads);
          final isDefaultThreadList =
              !_isActiveKey(key) || state.threadSearch.isEmpty;
          if (isDefaultThreadList) {
            unawaited(_threadListCacheStore.write(key, threadLists[key]!));
          }
        }
        final active = _isActiveKey(key);
        state = state.copyWith(
          agentThreadLists: Map.unmodifiable(threadLists),
          threads: active
              ? threadLists[key] ?? const <AgentThread>[]
              : state.threads,
          activeAgentCapabilities: active
              ? _agents.capabilities(key)
              : state.activeAgentCapabilities,
          diagnostic: active && state.screen == AppScreen.threads
              ? _agentLoadDiagnostic(threadError, null)
              : state.diagnostic,
        );
        if (!silent &&
            active &&
            state.screen == AppScreen.threads &&
            threadError != null &&
            threadPage == null) {
          state = state.copyWith(error: _message(threadError, '读取会话失败'));
        }
        applyTiming.finish(count: threadPage?.threads.length);
      } catch (error) {
        applyTiming.fail(error);
        rethrow;
      }
      if (threadError != null) {
        timing.fail(threadError);
      } else {
        timing.finish(count: threadPage?.threads.length);
      }
    } catch (error) {
      if (_isAgentLoadCurrent(key, loadRevision)) {
        timing.fail(error);
      } else {
        timing.finish(status: TimingStatus.stale);
      }
      if (_isAgentLoadCurrent(key, loadRevision) &&
          _isActiveKey(key) &&
          state.screen == AppScreen.threads) {
        final message = _message(error, '${key.agent.label} 连接失败');
        state = silent
            ? state.copyWith(diagnostic: message)
            : state.copyWith(error: message);
      }
    } finally {
      // Every early exit after an await is a superseded/invalidated load.
      timing.finish(status: TimingStatus.stale);
      if (!silent && _isAgentLoadCurrent(key, loadRevision)) {
        _setAgentLoading(key, false);
      }
    }
  }

  // A thread can open before model/list finishes. Reconcile a stale provider
  // choice once the native catalogue and this profile's manual models arrive.
  // Never rewrite the saved preference or switch an unrelated lane.
  ResolvedModelSelection? _codexCatalogFallback(
    AgentConnectionKey key,
    List<AgentModel> models,
    AgentModelSettings defaults,
  ) {
    if (key.agent != AgentKind.codex ||
        !_isActiveKey(key) ||
        state.activeThread == null ||
        models.isEmpty) {
      return null;
    }
    final selected = state.selectedModel?.trim();
    if (models.any((m) => m.id == selected || modelWireName(m) == selected)) {
      return null;
    }
    return resolveModelSelection(
      models,
      defaults.preferredModel,
      defaults.preferredEffort,
      agent: AgentKind.codex,
    );
  }

  String? _effortAfterCatalogChange(
    AgentConnectionKey key,
    List<AgentModel> models,
    AgentModelSettings defaults,
  ) {
    final selected = state.selectedEffort;
    if (key.agent != AgentKind.codex || !_isActiveKey(key)) return selected;
    final model = state.selectedModel;
    final thread = state.activeThread;
    // 先打开会话，后拿到目录时，恢复同一模型的已保存偏好。
    if (thread != null && model != null && selected == null) {
      final saved =
          _stored.threadModelPreferences[threadPreferenceKey(
            key.profileId,
            key.agent,
            thread.id,
          )];
      if (models.any((m) => modelWireName(m) == model || m.id == model)) {
        final preferred = saved?.model == model
            ? saved!.effort
            : defaults.preferredModel == model
            ? defaults.preferredEffort
            : '';
        return resolveModelSelection(
          models,
          model,
          preferred,
          agent: key.agent,
        ).effort;
      }
    }
    return codexEffortForModel(models, model, selected);
  }

  Future<void> _loadLaneModels(AgentConnectionKey key) {
    final generation = _agents.generation(key);
    final pending = _modelLoadRequests[key];
    if (pending?.$1 == generation) return pending!.$2;
    late final Future<void> request;
    request =
        () async {
          final timing = _startTiming(
            'model_list',
            key,
            generation: generation,
          );
          try {
            final remoteModels = await _agents.listModels(key);
            if (!mounted || !_agents.isCurrentGeneration(key, generation)) {
              timing.finish(status: TimingStatus.stale);
              return;
            }
            final currentProfile = state.profiles.firstWhereOrNull(
              (p) => p.id == key.profileId,
            );
            if (currentProfile == null) {
              timing.finish(status: TimingStatus.stale);
              return;
            }
            final settings = currentProfile.modelSettings(key.agent);
            _remoteModelsByLane[key] = List.unmodifiable(remoteModels);
            final models = buildModelCatalog(
              remoteModels,
              settings.customModels,
              <String>{
                ...settings.hiddenModelIds,
                if (key.agent == AgentKind.openCode)
                  ..._pendingManagedModelRemovals(settings),
              },
              customReasoningEfforts: _customModelReasoningEfforts(key.agent),
              cataloglessEfforts: standardReasoningEfforts(key.agent),
            );
            final fallback = _codexCatalogFallback(key, models, settings);
            state = state.copyWith(
              agentModelLists: Map.unmodifiable({
                ...state.agentModelLists,
                key: models,
              }),
              models: _isActiveKey(key) ? models : state.models,
              selectedModel: fallback?.model ?? state.selectedModel,
              selectedEffort: fallback != null
                  ? fallback.effort
                  : _effortAfterCatalogChange(key, models, settings),
            );
            _scheduleCustomModelSync(key.profileId, key.agent, immediate: true);
            timing.finish(count: models.length);
          } catch (error) {
            timing.fail(error);
            // A model catalog failure cannot hide a successfully loaded list or
            // overwrite a conversation's writer/loading/error state.
            if (mounted &&
                _agents.isCurrentGeneration(key, generation) &&
                _isActiveKey(key) &&
                state.screen == AppScreen.threads &&
                state.diagnostic == null) {
              state = state.copyWith(diagnostic: _message(error, '读取模型失败'));
            }
          }
        }().whenComplete(() {
          if (identical(_modelLoadRequests[key]?.$2, request)) {
            _modelLoadRequests.remove(key);
          }
        });
    _modelLoadRequests[key] = (generation, request);
    return request;
  }

  Future<void> _refreshThreadTotal(
    AgentConnectionKey key,
    String search,
    int revision,
    int generation,
  ) async {
    final timing = _startTiming('thread_count', key, generation: generation);
    try {
      final total = await _agents.countThreads(key, searchTerm: search);
      if (!_isAgentLoadCurrent(key, revision) ||
          !_agents.isCurrentGeneration(key, generation) ||
          (_isActiveKey(key) && state.threadSearch.trim() != search)) {
        timing.finish(status: TimingStatus.stale);
        return;
      }
      if (total != null) {
        _threadTotals[key] = (search, total);
        state = state.copyWith();
      }
      timing.finish(
        status: total == null ? TimingStatus.skipped : TimingStatus.success,
        count: total,
      );
    } catch (error) {
      timing.fail(error);
    }
  }

  void _observeRequestUsage(
    AgentConnectionKey key,
    CodexRpcNotification message,
    String threadId,
  ) {
    if (_requestUsage == null || threadId.isEmpty) return;
    if (message.method != 'thread/tokenUsage/updated' &&
        message.method != 'thread/requestMetrics/updated' &&
        message.method != 'turn/started') {
      return;
    }
    final visible = _isActiveThread(key, threadId);
    final thread = visible
        ? state.activeThread
        : _threadCaches[key]?.getStale(threadId)?.thread ??
              state.agentThreadLists[key]?.firstWhereOrNull(
                (t) => t.id == threadId,
              );
    _requestUsage.observe(
      profileId: key.profileId,
      agent: key.agent,
      provider: thread?.modelProvider ?? '',
      threadId: threadId,
      params: message.params,
    );
  }

  bool _isAgentLoadCurrent(AgentConnectionKey key, int revision) =>
      mounted &&
      _agentLoadRevisions[key] == revision &&
      _connections.states[key.profileId]?.phase == ConnectionPhase.connected;

  DiagnosticTiming _startTiming(
    String stage,
    AgentConnectionKey key, {
    String? threadId,
    int? generation,
  }) => DiagnosticTiming.start(
    stage: stage,
    log: (message) => _diagnostics.info('Performance', message),
    profileId: key.profileId,
    agent: key.agent.name,
    threadId: threadId,
    generation: generation ?? _agents.generation(key),
  );

  Future<ServerProfile?> _prepareRemoteRuntime(
    AgentConnectionKey key,
    ServerProfile profile,
    int loadRevision,
  ) async {
    if (key.agent == AgentKind.codex &&
        profile.remoteCommand.trim() != managedCodexRemoteCommand) {
      return profile;
    }
    final existingSetup = state.agentSetupStates[key];
    if (existingSetup?.prompt != null) {
      if (!existingSetup!.inProgress &&
          existingSetup.prompt!.targetVersion !=
              _agentVersion(profile, key.agent)) {
        _removeSetupState(key);
      } else {
        if (_isActiveKey(key)) _showRemoteSetup(key);
        return null;
      }
    }
    final inspection = await _startTiming(
      'runtime_probe',
      key,
    ).run(() => _agents.inspectRuntime(profile, key.agent));
    if (!_isAgentLoadCurrent(key, loadRevision)) return null;
    final problem = inspection.installationProblem;
    if (problem != null) throw StateError(problem);
    if (inspection.compatibleCommand != null) return profile;

    final localWindows = isLocalWindowsProfile(profile);
    final targetVersion = _agentVersion(profile, key.agent);
    final installationDetail = '将安装所选版本 ${key.agent.label} $targetVersion。';
    var detail = inspection.detectedVersion == null
        ? localWindows
              ? '${key.agent.label} 尚未安装，将在当前 Windows 用户目录安装。'
              : '${key.agent.label} 尚未安装，将在当前 SSH 用户目录安装。'
        : '${key.agent.label} 检测到 ${inspection.detectedVersion}，$installationDetail';
    var title = localWindows
        ? '安装 Windows 原生 ${key.agent.label}'
        : '安装远程 ${key.agent.label}';
    if (key.agent == AgentKind.claudeCode) {
      final detected = inspection.detectedVersion;
      if ((inspection.systemPath?.isEmpty ?? true) && detected == null) {
        title = '安装 Claude Code';
        detail =
            '当前 SSH 用户尚未安装 Claude Code。确认后将在该用户目录安装 Claude Code $targetVersion 和 App 连接组件，完成后自动连接。';
      } else if (ClaudeCodeRuntimeProbe(
        version: detected,
      ).matchesVersion(targetVersion)) {
        title = '安装 Claude Code 连接组件';
        detail =
            '已安装目标版本 Claude Code $targetVersion，不会重新下载 CLI。确认后将补齐连接所需组件，保留已有登录和配置。';
      } else {
        title = '切换 Claude Code 版本';
        detail =
            '确认后将把当前 SSH 用户已有的 Claude Code 切换到 $targetVersion，并更新 App 连接组件。已有登录和配置会保留。';
      }
    }
    final prompt = RemoteSetupPrompt(
      title: title,
      detail: detail,
      os: inspection.os,
      architecture: inspection.architecture,
      home: inspection.home,
      detectedVersion: inspection.detectedVersion,
      targetVersion: targetVersion,
      agent: key.agent,
    );
    _setupProfiles[key] = profile;
    _updateSetupState(key, (current) => current.copyWith(prompt: prompt));
    if (_isActiveKey(key)) _showRemoteSetup(key);
    return null;
  }

  void _setAgentLoading(AgentConnectionKey key, bool loading) {
    final values = Map<AgentConnectionKey, bool>.of(state.agentLoadingStates);
    // Keep the completed state observable so callers can distinguish an idle
    // lane from one that has never finished its initial load.
    values[key] = loading;
    state = state.copyWith(
      agentLoadingStates: Map.unmodifiable(values),
      loading: _isActiveKey(key) && state.screen == AppScreen.threads
          ? loading
          : state.loading,
    );
  }

  void _clearAgentThreadPagination(AgentConnectionKey key) {
    _threadTotals.remove(key);
    _lastReturnRefresh.remove(key);
    _agentThreadNextCursors.remove(key);
    _agentThreadCursorSearches.remove(key);
    _agentThreadPageRequests.remove(key);
  }

  void _clearAgentThreadPaginationForProfile(String profileId) {
    _threadTotals.removeWhere((key, _) => key.profileId == profileId);
    _lastReturnRefresh.removeWhere((key, _) => key.profileId == profileId);
    _agentThreadNextCursors.removeWhere((key, _) => key.profileId == profileId);
    _agentThreadCursorSearches.removeWhere(
      (key, _) => key.profileId == profileId,
    );
    _agentThreadPageRequests.removeWhere(
      (key, _) => key.profileId == profileId,
    );
  }

  void _updateSetupState(
    AgentConnectionKey key,
    AgentSetupState Function(AgentSetupState current) update,
  ) {
    if (!mounted) return;
    final next = update(state.agentSetupStates[key] ?? const AgentSetupState());
    final visible =
        state.selectedProfileId == key.profileId &&
        state.remoteSetup?.agent == key.agent &&
        !next.minimized;
    state = state.copyWith(
      agentSetupStates: Map.unmodifiable({
        ...state.agentSetupStates,
        key: next,
      }),
      remoteSetup: visible ? next.prompt : state.remoteSetup,
      setupInProgress: visible ? next.inProgress : state.setupInProgress,
      setupProgress: visible ? next.progress : state.setupProgress,
      setupProgressPercent: visible ? next.percent : state.setupProgressPercent,
      setupProgressDetail: visible ? next.detail : state.setupProgressDetail,
      setupDownloadPercent: visible
          ? next.downloadPercent
          : state.setupDownloadPercent,
      setupDownloadedBytes: visible
          ? next.downloadedBytes
          : state.setupDownloadedBytes,
      setupTotalBytes: visible ? next.totalBytes : state.setupTotalBytes,
      setupBytesPerSecond: visible
          ? next.bytesPerSecond
          : state.setupBytesPerSecond,
      setupElapsedSeconds: visible
          ? next.elapsedSeconds
          : state.setupElapsedSeconds,
      setupProgressIndeterminate: visible
          ? next.progressIndeterminate
          : state.setupProgressIndeterminate,
    );
  }

  void _showRemoteSetup(AgentConnectionKey key) {
    final setup = state.agentSetupStates[key];
    final prompt = setup?.prompt;
    if (setup == null ||
        prompt == null ||
        state.selectedProfileId != key.profileId ||
        state.activeAgent != key.agent) {
      return;
    }
    final visible = setup.copyWith(minimized: false);
    state = state.copyWith(
      remoteSetup: prompt,
      setupInProgress: visible.inProgress,
      setupProgress: visible.progress,
      setupProgressPercent: visible.percent,
      setupProgressDetail: visible.detail,
      setupDownloadPercent: visible.downloadPercent,
      setupDownloadedBytes: visible.downloadedBytes,
      setupTotalBytes: visible.totalBytes,
      setupBytesPerSecond: visible.bytesPerSecond,
      setupElapsedSeconds: visible.elapsedSeconds,
      setupProgressIndeterminate: visible.progressIndeterminate,
      agentSetupStates: Map.unmodifiable({
        ...state.agentSetupStates,
        key: visible,
      }),
      loading: false,
    );
  }

  void _removeSetupState(AgentConnectionKey key) {
    _setupProfiles.remove(key);
    final states = Map<AgentConnectionKey, AgentSetupState>.of(
      state.agentSetupStates,
    )..remove(key);
    final visible =
        state.selectedProfileId == key.profileId &&
        state.remoteSetup?.agent == key.agent;
    state = state.copyWith(
      agentSetupStates: Map.unmodifiable(states),
      remoteSetup: visible ? null : state.remoteSetup,
      setupInProgress: visible ? false : state.setupInProgress,
      setupProgress: visible ? '' : state.setupProgress,
      setupProgressPercent: visible ? 0 : state.setupProgressPercent,
      setupProgressDetail: visible ? '' : state.setupProgressDetail,
      setupDownloadPercent: visible ? null : state.setupDownloadPercent,
      setupDownloadedBytes: visible ? null : state.setupDownloadedBytes,
      setupTotalBytes: visible ? null : state.setupTotalBytes,
      setupBytesPerSecond: visible ? null : state.setupBytesPerSecond,
      setupElapsedSeconds: visible ? null : state.setupElapsedSeconds,
      setupProgressIndeterminate: visible
          ? false
          : state.setupProgressIndeterminate,
    );
  }

  void _clearSetupStates(String profileId) {
    _setupProfiles.removeWhere((key, _) => key.profileId == profileId);
    final states = Map<AgentConnectionKey, AgentSetupState>.of(
      state.agentSetupStates,
    )..removeWhere((key, _) => key.profileId == profileId);
    final visible =
        state.selectedProfileId == profileId && state.remoteSetup != null;
    state = state.copyWith(
      agentSetupStates: Map.unmodifiable(states),
      remoteSetup: visible ? null : state.remoteSetup,
      setupInProgress: visible ? false : state.setupInProgress,
      setupProgress: visible ? '' : state.setupProgress,
      setupProgressPercent: visible ? 0 : state.setupProgressPercent,
      setupProgressDetail: visible ? '' : state.setupProgressDetail,
      setupDownloadPercent: visible ? null : state.setupDownloadPercent,
      setupDownloadedBytes: visible ? null : state.setupDownloadedBytes,
      setupTotalBytes: visible ? null : state.setupTotalBytes,
      setupBytesPerSecond: visible ? null : state.setupBytesPerSecond,
      setupElapsedSeconds: visible ? null : state.setupElapsedSeconds,
      setupProgressIndeterminate: visible
          ? false
          : state.setupProgressIndeterminate,
    );
  }

  bool _isCurrentSetupProfile(AgentConnectionKey key, ServerProfile profile) {
    final setupProfile = _setupProfiles[key];
    final current = state.profiles.firstWhereOrNull(
      (candidate) => candidate.id == key.profileId,
    );
    return setupProfile != null &&
        current != null &&
        setupProfile.hasSameConnectionIdentity(profile) &&
        current.hasSameConnectionIdentity(profile) &&
        setupProfile.proxyUrl == profile.proxyUrl &&
        current.proxyUrl == profile.proxyUrl &&
        _agentVersion(setupProfile, key.agent) ==
            _agentVersion(profile, key.agent) &&
        _agentVersion(current, key.agent) == _agentVersion(profile, key.agent);
  }

  bool _isActiveKey(AgentConnectionKey key) =>
      state.selectedProfileId == key.profileId &&
      state.activeAgent == key.agent;

  bool _isAgentSettingsRequestCurrent(
    int requestId,
    ServerProfile profile,
    AgentKind agent,
    int generation,
  ) {
    if (!mounted ||
        requestId != _agentSettingsRequestId ||
        !state.agentSettingsVisible ||
        _agentSettingsProfileId != profile.id ||
        _agentSettingsAgent != agent ||
        state.selectedProfileId != profile.id ||
        state.activeAgent != agent) {
      return false;
    }
    final current = state.profiles.firstWhereOrNull(
      (candidate) => candidate.id == profile.id,
    );
    final key = AgentConnectionKey(profileId: profile.id, agent: agent);
    return current != null &&
        current.hasSameConnectionIdentity(profile) &&
        _agents.generation(key) == generation &&
        _agents.states[key]?.phase == ConnectionPhase.connected;
  }

  void _closeAgentSettings() {
    _agentSettingsRequestId++;
    _agentSettingsProfileId = null;
    _agentSettingsAgent = null;
    state = state.copyWith(
      agentSettingsVisible: false,
      agentSettingsLoading: false,
      agentSettingsSaving: false,
      agentSettingsTesting: false,
      agentSettings: null,
      agentSettingsTestResult: null,
      agentSettingsError: null,
    );
  }

  Future<void> _updateProfileAgentDefaults({
    required String profileId,
    required AgentKind agent,
    required String defaultModel,
    required String defaultSubagentModel,
    required String defaultEffort,
    required String testModel,
    required int contextWindowTokens,
  }) async {
    final profiles = state.profiles
        .map((profile) {
          if (profile.id != profileId) return profile;
          return profile.withModelSettings(
            agent,
            profile
                .modelSettings(agent)
                .copyWith(
                  preferredModel: defaultModel,
                  preferredSubagentModel: defaultSubagentModel,
                  preferredEffort: defaultEffort,
                  testModel: testModel,
                  contextWindowTokens: contextWindowTokens,
                ),
          );
        })
        .toList(growable: false);
    state = state.copyWith(profiles: profiles);
    await _persist(
      (stored) => stored.copyWith(
        profiles: stored.profiles
            .map((profile) {
              if (profile.id != profileId) return profile;
              return profile.withModelSettings(
                agent,
                profile
                    .modelSettings(agent)
                    .copyWith(
                      preferredModel: defaultModel,
                      preferredSubagentModel: defaultSubagentModel,
                      preferredEffort: defaultEffort,
                      testModel: testModel,
                      contextWindowTokens: contextWindowTokens,
                    ),
              );
            })
            .toList(growable: false),
      ),
    );
  }

  Future<void> _restartAgentAfterSettingsSave(
    AgentConnectionKey key,
    ServerProfile profile, {
    required bool preserveExistingThreads,
  }) async {
    _diagnostics.info(
      'AgentSettings',
      'restart_requested profile=${key.profileId} agent=${key.agent.name}',
    );
    _agentLoadRevisions[key] = (_agentLoadRevisions[key] ?? 0) + 1;
    _agentLoadRequests.remove(key);
    if (!preserveExistingThreads) {
      _invalidateMessageQueuesForLane(key, '服务商已改变，请删除旧队列后重新添加消息');
      // A Provider switch changes the server's thread namespace. Do not let a
      // stale transcript be used when the new Provider reuses a thread ID.
      _threadCaches[key]?.clear();
      unawaited(
        _threadSnapshotStore.removeScope(_snapshotScope(profile, key.agent)),
      );
      _liveThreadSnapshots.removeWhere(
        (id, _) =>
            id.startsWith(threadPreferenceKey(key.profileId, key.agent, '')),
      );
      _clearSubAgentHistory(threadPreferenceKey(key.profileId, key.agent, ''));
      _subAgentTurns.removeWhere(
        (storageKey, _) => storageKey.startsWith(
          threadPreferenceKey(key.profileId, key.agent, ''),
        ),
      );
    }
    final retained = _retainedAgentConnections.remove(key);
    try {
      await _agents.disconnect(key.profileId, agent: key.agent);
      if (!mounted ||
          _connections.states[key.profileId]?.phase !=
              ConnectionPhase.connected) {
        return;
      }
      if (retained && _retainedHostConnections.contains(key.profileId)) {
        _retainedAgentConnections.add(key);
      }
      await _agents.connect(profile, key.agent);
      // Reconnecting after a global settings update must not discard older
      // pages already visible in the lane while the server is reloading.
      await _loadAgentData(
        key,
        profile,
        includeModels: true,
        silent: true,
        preserveExistingThreads: preserveExistingThreads,
      );
    } finally {
      if (retained &&
          mounted &&
          _retainedHostConnections.contains(key.profileId)) {
        _retainedAgentConnections.add(key);
        if (_connectionNeedsRecovery(key.profileId)) {
          _scheduleConnectionRecovery(
            key.profileId,
            source: 'agent_settings_restart',
          );
        }
      }
    }
  }

  void backToServers() {
    _clearAllSubAgentNavigation();
    _workspaceRequestId++;
    _invalidateFileManagerRequests();
    if (state.agentSettingsVisible) _closeAgentSettings();
    state = _resetFileManagerState(
      state.copyWith(
        screen: AppScreen.servers,
        workspacePickerVisible: false,
        workspaceLoading: false,
        workspaceError: null,
      ),
      screen: AppScreen.servers,
    );
  }

  void enableDebugMode() {
    state = state.copyWith(debugModeEnabled: true);
    unawaited(_setDiagnosticMode(true));
  }

  void disableDebugMode() {
    state = state.copyWith(debugModeEnabled: false);
    unawaited(_setDiagnosticMode(false));
  }

  DiagnosticLogger get diagnosticLogger => _diagnostics;

  Future<void> _syncDiagnosticMode() async {
    try {
      final enabled = await _diagnostics.initialize();
      if (mounted && enabled && !state.debugModeEnabled) {
        state = state.copyWith(debugModeEnabled: true);
      }
    } catch (_) {
      // Diagnostics are optional and must never block normal app startup.
    }
  }

  Future<void> _setDiagnosticMode(bool enabled) async {
    try {
      await _diagnostics.setEnabled(enabled);
    } catch (error, stack) {
      _diagnostics.recordError(
        error,
        stack,
        tag: 'Debug',
        message: 'diagnostic_mode_change_failed',
      );
    }
  }

  void clearError() {
    if (state.error != null) state = state.copyWith(error: null);
  }

  void _invalidateConnectionRecovery(String profileId) {
    _connectionRecoveryRevisions[profileId] =
        (_connectionRecoveryRevisions[profileId] ?? 0) + 1;
  }

  void _forgetRetainedConnection(String profileId) {
    _retainedHostConnections.remove(profileId);
    _retainedAgentConnections.removeWhere((key) => key.profileId == profileId);
    _invalidateConnectionRecovery(profileId);
  }

  bool _isConnectionRecoveryCurrent(String profileId, int revision) =>
      mounted &&
      _retainedHostConnections.contains(profileId) &&
      (_connectionRecoveryRevisions[profileId] ?? 0) == revision;

  void _scheduleConnectionRecovery(String profileId, {required String source}) {
    if (!_retainedHostConnections.contains(profileId) ||
        _connectionRecoveryRequests.containsKey(profileId)) {
      return;
    }
    final revision = _connectionRecoveryRevisions[profileId] ?? 0;
    _diagnostics.info(
      'SSH',
      'reconnect_scheduled profile=$profileId source=$source',
    );
    _showConnectionRecoveryPending(profileId, attempt: 1);
    late final Future<void> request;
    request = _recoverConnection(profileId, revision).whenComplete(() {
      if (identical(_connectionRecoveryRequests[profileId], request)) {
        _connectionRecoveryRequests.remove(profileId);
        if (_connectionNeedsRecovery(profileId)) {
          _scheduleConnectionRecovery(profileId, source: 'recovery_completion');
        }
      }
    });
    _connectionRecoveryRequests[profileId] = request;
  }

  Future<void> _recoverConnection(String profileId, int revision) async {
    var attempt = 0;
    while (_isConnectionRecoveryCurrent(profileId, revision)) {
      final delay = _reconnectDelay(attempt);
      // Always yield once so a synchronous host -> Agent state cascade can
      // finish publishing its disconnected snapshot before reconnect emits.
      await Future<void>.delayed(delay);
      if (!_isConnectionRecoveryCurrent(profileId, revision)) return;
      var profile = state.profiles.firstWhereOrNull(
        (candidate) => candidate.id == profileId,
      );
      if (profile == null) {
        _forgetRetainedConnection(profileId);
        return;
      }

      attempt++;
      _showConnectionRecoveryPending(profileId, attempt: attempt);
      _diagnostics.info(
        'SSH',
        'reconnect_attempt profile=$profileId attempt=$attempt',
      );
      try {
        if (isLocalLinuxProfile(profile)) {
          final instance = await _localLinuxRuntime.ensureStarted();
          final refreshed = localLinuxProfile(instance, existing: profile);
          if (!profile.hasSameConnectionIdentity(refreshed)) {
            profile = await _saveLocalLinuxProfile(refreshed);
          }
          if (!_isConnectionRecoveryCurrent(profileId, revision)) return;
        }
        await _connections.connect(profile);
        if (!_isConnectionRecoveryCurrent(profileId, revision)) return;

        final agentKeys = _retainedAgentConnections
            .where(
              (key) =>
                  key.profileId == profileId &&
                  !_repairingCodexConnections.contains(key),
            )
            .toList(growable: false);
        for (final key in agentKeys) {
          await _agents.connect(profile, key.agent);
          if (!_isConnectionRecoveryCurrent(profileId, revision)) return;
        }
        await _restoreActiveConnectionView(profile, agentKeys);
        if (!_isConnectionRecoveryCurrent(profileId, revision)) return;
        if (_connections.states[profileId]?.phase !=
                ConnectionPhase.connected ||
            agentKeys.any(
              (key) => _agents.states[key]?.phase != ConnectionPhase.connected,
            )) {
          throw StateError('恢复期间连接再次断开');
        }
        _diagnostics.info(
          'SSH',
          'reconnect_success profile=$profileId attempt=$attempt '
              'agents=${agentKeys.length}',
        );
        return;
      } catch (error, stack) {
        if (!_isConnectionRecoveryCurrent(profileId, revision)) return;
        _diagnostics.warn(
          'SSH',
          'reconnect_failed profile=$profileId attempt=$attempt',
          error,
          stack,
        );
        _showConnectionRecoveryPending(profileId, attempt: attempt + 1);
      }
    }
  }

  bool _connectionNeedsRecovery(String profileId) {
    if (!mounted || !_retainedHostConnections.contains(profileId)) return false;
    final hostPhase = _connections.states[profileId]?.phase;
    if (hostPhase == ConnectionPhase.disconnected ||
        hostPhase == ConnectionPhase.failed) {
      return true;
    }
    if (hostPhase != ConnectionPhase.connected) return false;
    return _retainedAgentConnections
        .where(
          (key) =>
              key.profileId == profileId &&
              !_repairingCodexConnections.contains(key),
        )
        .any(
          (key) =>
              _agents.states[key]?.phase == ConnectionPhase.disconnected ||
              _agents.states[key]?.phase == ConnectionPhase.failed,
        );
  }

  Duration _reconnectDelay(int attempt) {
    if (_reconnectDelays.isEmpty) return const Duration(seconds: 30);
    final index = attempt < _reconnectDelays.length
        ? attempt
        : _reconnectDelays.length - 1;
    return _reconnectDelays[index];
  }

  void _showConnectionRecoveryPending(
    String profileId, {
    required int attempt,
  }) {
    if (!mounted || !_retainedHostConnections.contains(profileId)) return;
    if (_connections.states[profileId]?.phase == ConnectionPhase.connected) {
      return;
    }
    final reconnecting = ConnectionState(
      phase: ConnectionPhase.connecting,
      message: 'SSH 意外断开，正在重连（第 $attempt 次）',
    );
    final connections = Map<String, ConnectionState>.of(state.connectionStates)
      ..[profileId] = reconnecting;
    state = state.copyWith(
      connectionStates: Map.unmodifiable(connections),
      connection: state.selectedProfileId == profileId
          ? reconnecting
          : state.connection,
    );
  }

  Future<void> _restoreActiveConnectionView(
    ServerProfile profile,
    List<AgentConnectionKey> restoredAgents,
  ) async {
    if (!mounted || state.selectedProfileId != profile.id) return;
    final key = AgentConnectionKey(
      profileId: profile.id,
      agent: state.activeAgent,
    );
    if (!restoredAgents.contains(key) ||
        _agents.states[key]?.phase != ConnectionPhase.connected) {
      return;
    }
    final thread = state.activeThread;
    final targetScreen = state.screen;
    if (thread != null &&
        (targetScreen == AppScreen.work ||
            targetScreen == AppScreen.agentWork)) {
      final scope = _subAgentNavigationScope(key);
      final pendingParent = _subAgentNavigationStacks.isPopPending(scope)
          ? _subAgentNavigationStacks.peek(scope)
          : null;
      if (pendingParent?.snapshot.activeThread?.id == thread.id) {
        // The parent is already visible. Recovery supersedes its old resume,
        // whose completion callback can no longer finish the pending pop.
        _subAgentNavigationStacks.completePendingPop(scope, pendingParent!);
      }
      final requestKey = threadPreferenceKey(profile.id, key.agent, thread.id);
      final snapshot = _SessionSnapshot.capture(state);
      final generation = _advanceSessionNavigation(key);
      final accepted = await _openThreadInternal(
        thread: thread,
        targetScreen: targetScreen,
        agentName: state.activeAgentName,
        navigationGeneration: generation,
        requestKey: requestKey,
        initialSnapshot: snapshot,
        subAgentBackNavigation: state.subAgentBackNavigation,
      );
      if (accepted) await _threadOpenRequests[requestKey]?.future;
      return;
    }
    // The thread list already owns a lane-scoped cache. Connection recovery
    // must not replace it with a full-screen loading state or issue an
    // automatic thread/list request merely because Android resumed the app.
    // A process restart or an interrupted first load has no cache and still
    // needs the normal initial request.
    if (targetScreen == AppScreen.threads &&
        !state.agentThreadLists.containsKey(key)) {
      await _loadAgentData(
        key,
        profile,
        includeModels: false,
        runtimePrepared: true,
      );
    }
  }

  void _applyConnectionStates(Map<String, ConnectionState> connections) {
    if (!mounted) return;
    final recoverProfiles = <String>{};
    for (final profileId in <String>{
      ...state.connectionStates.keys,
      ...connections.keys,
    }) {
      final previous = state.connectionStates[profileId]?.phase;
      final nextState = connections[profileId];
      final next = nextState?.phase;
      if (previous != next) {
        final detail = nextState?.message.trim();
        _diagnostics.info(
          'SSH',
          'state profile=$profileId from=${previous?.name ?? 'none'} '
              'to=${next?.name ?? 'none'}'
              '${detail == null || detail.isEmpty ? '' : ' detail=$detail'}',
        );
      }
      if (_retainedHostConnections.contains(profileId) &&
          (next == ConnectionPhase.disconnected ||
              next == ConnectionPhase.failed) &&
          previous != next) {
        recoverProfiles.add(profileId);
      }
    }
    final selected = state.selectedProfileId;
    final loadingStates = Map<AgentConnectionKey, bool>.of(
      state.agentLoadingStates,
    );
    var activeAgentLoadInvalidated = false;
    final invalidLoads =
        <AgentConnectionKey>{
          ..._agentLoadRequests.keys,
          ...loadingStates.entries
              .where((entry) => entry.value)
              .map((entry) => entry.key),
        }.where(
          (key) =>
              connections[key.profileId]?.phase != ConnectionPhase.connected,
        );
    for (final key in invalidLoads) {
      _agentLoadRevisions[key] = (_agentLoadRevisions[key] ?? 0) + 1;
      _agentLoadRequests.remove(key);
      loadingStates[key] = false;
      if (key.profileId == selected && key.agent == state.activeAgent) {
        activeAgentLoadInvalidated = true;
      }
    }
    final settingsDisconnected =
        state.agentSettingsVisible &&
        selected != null &&
        connections[selected]?.phase != ConnectionPhase.connected;
    final workspaceDisconnected =
        state.workspacePickerVisible &&
        selected != null &&
        connections[selected]?.phase != ConnectionPhase.connected;
    final fileManagerDisconnected =
        state.screen == AppScreen.fileManager &&
        state.fileManagerProfileId != null &&
        connections[state.fileManagerProfileId]?.phase !=
            ConnectionPhase.connected;
    if (settingsDisconnected) _closeAgentSettings();
    if (workspaceDisconnected) _workspaceRequestId++;
    if (fileManagerDisconnected) _invalidateFileManagerRequests();
    state = state.copyWith(
      connectionStates: connections,
      connection: selected == null
          ? const ConnectionState()
          : connections[selected] ?? const ConnectionState(),
      agentLoadingStates: Map.unmodifiable(loadingStates),
      loading: activeAgentLoadInvalidated ? false : state.loading,
      serverMetrics: _connectedServerMetrics(
        state.serverMetrics,
        connections,
        _retainedHostConnections,
      ),
      workspacePickerVisible: workspaceDisconnected
          ? false
          : state.workspacePickerVisible,
      workspaceLoading: workspaceDisconnected ? false : state.workspaceLoading,
      workspaceError: workspaceDisconnected ? null : state.workspaceError,
    );
    if (fileManagerDisconnected) {
      state = _resetFileManagerState(state, screen: AppScreen.servers);
    }
    for (final profileId in recoverProfiles) {
      _scheduleConnectionRecovery(profileId, source: 'ssh_state');
    }
  }

  void _applyServerMetrics(Map<String, ServerMetrics> metrics) {
    if (!mounted) return;
    state = state.copyWith(
      serverMetrics: _connectedServerMetrics(
        metrics,
        _connections.states,
        _retainedHostConnections,
      ),
    );
  }

  void _applyAgentConnectionStates(
    Map<AgentConnectionKey, ConnectionState> connections,
  ) {
    if (!mounted) return;
    final previousConnections = state.agentConnectionStates;
    final profileId = state.selectedProfileId;
    final activeKey = profileId == null
        ? null
        : AgentConnectionKey(profileId: profileId, agent: state.activeAgent);
    var clearVisibleApprovals = false;
    final recoverProfiles = <String>{};
    for (final key in <AgentConnectionKey>{
      ...previousConnections.keys,
      ...connections.keys,
    }) {
      final previousPhase = previousConnections[key]?.phase;
      final nextPhase = connections[key]?.phase;
      if (previousPhase == nextPhase) continue;
      if (previousPhase == ConnectionPhase.connected &&
          nextPhase != ConnectionPhase.connected) {
        // Cursor preservation on a failed refresh only applies to that live
        // connection. A replacement app-server may not recognize old cursors.
        _agentThreadNextCursors.remove(key);
        _agentThreadCursorSearches.remove(key);
        _pauseMessageQueuesForLane(key, '连接已中断，重连后点击“引导”发送');
      }
      _diagnostics.info(
        'Agent',
        'state profile=${key.profileId} agent=${key.agent.name} '
            'from=${previousPhase?.name ?? 'none'} to=${nextPhase?.name ?? 'none'}',
      );
      if (nextPhase == ConnectionPhase.connected &&
          _retainedHostConnections.contains(key.profileId)) {
        _retainedAgentConnections.add(key);
      }
      // A deliberate restart keeps the same navigation and owns reconnect.
      if (_repairingCodexConnections.contains(key)) continue;
      final recoverableLoss =
          _retainedHostConnections.contains(key.profileId) &&
          _retainedAgentConnections.contains(key) &&
          (nextPhase == ConnectionPhase.disconnected ||
              nextPhase == ConnectionPhase.failed);
      if (previousPhase == ConnectionPhase.connected &&
          nextPhase != ConnectionPhase.connected &&
          !recoverableLoss) {
        _clearSubAgentNavigation(key);
      }
      if (recoverableLoss) recoverProfiles.add(key.profileId);
      if (nextPhase != ConnectionPhase.connected &&
          _pendingApprovalsByThread.remove(key) != null &&
          key == activeKey) {
        clearVisibleApprovals = true;
      }
    }
    final settingsDisconnected =
        state.agentSettingsVisible &&
        activeKey != null &&
        connections[activeKey]?.phase != ConnectionPhase.connected;
    if (settingsDisconnected) _closeAgentSettings();
    state = state.copyWith(
      agentConnectionStates: connections,
      activeAgentCapabilities:
          activeKey != null &&
              connections[activeKey]?.phase == ConnectionPhase.connected
          ? _agents.capabilities(activeKey)
          : AgentCapabilities.none,
      approvalQueue: clearVisibleApprovals
          ? const <ApprovalPrompt>[]
          : state.approvalQueue,
      approval: clearVisibleApprovals ? null : state.approval,
    );
    for (final profileId in recoverProfiles) {
      _scheduleConnectionRecovery(profileId, source: 'agent_state');
    }
  }

  void _applyAgentEvent(
    AgentEventEnvelope envelope, {
    bool publishCompletion = true,
  }) {
    if (!mounted) return;
    _observeMessageQueueEvent(envelope);
    final active = _isActiveKey(envelope.key);
    switch (envelope.event) {
      case RemoteAgentDiagnostic(
        :final message,
        :final isStderr,
        :final isTransport,
      ):
        if (isTransport) {
          _diagnostics.info(
            'AgentTransport',
            'profile=${envelope.key.profileId} '
                'agent=${envelope.key.agent.name} detail=$message',
          );
        } else if (isStderr) {
          _diagnostics.info(
            'AgentStderr',
            'profile=${envelope.key.profileId} '
                'agent=${envelope.key.agent.name} detail=$message',
          );
        } else if (active) {
          state = state.copyWith(diagnostic: message);
        }
      case RemoteAgentConnectionLost(:final message):
        if (_repairingCodexConnections.contains(envelope.key)) return;
        _liveThreadSnapshots.removeWhere(
          (id, _) => id.startsWith(
            threadPreferenceKey(envelope.key.profileId, envelope.key.agent, ''),
          ),
        );
        _diagnostics.info(
          'Agent',
          'connection_lost profile=${envelope.key.profileId} '
              'agent=${envelope.key.agent.name} detail=$message',
        );
        final resumeBuffer = _resumeNotificationBuffers[envelope.key];
        if (resumeBuffer != null) {
          _releaseResumeNotifications(
            envelope.key,
            resumeBuffer,
            active && state.activeThread?.id == resumeBuffer.threadId
                ? state.timeline
                : const <TimelineEntry>[],
            replay: true,
            snapshotSequence: -1,
          );
        }
        final recoverable =
            _retainedHostConnections.contains(envelope.key.profileId) &&
            _retainedAgentConnections.contains(envelope.key);
        if (recoverable) {
          _scheduleConnectionRecovery(
            envelope.key.profileId,
            source: 'agent_event',
          );
        } else {
          _clearSubAgentNavigation(envelope.key);
        }
        _pendingApprovalsByThread.remove(envelope.key);
        if (active) {
          state = state.copyWith(
            diagnostic: message,
            approvalQueue: const <ApprovalPrompt>[],
            approval: null,
          );
        }
      case RemoteAgentNotification(:final message):
        if (envelope.key.agent == AgentKind.codex) {
          final notice = codexConfigNoticeMessage(message);
          if (notice != null) {
            final generation = _agents.remoteGeneration(envelope.key);
            if (active &&
                (generation == null || generation == message.generation) &&
                (_notificationThreadId(message).isEmpty ||
                    _notificationTargetsVisibleThread(envelope.key, message))) {
              _showConfigNoticeOnce(envelope.key.profileId, notice);
            }
            return; // A server advisory is never a conversation entry.
          }
        }
        if (message.method == 'serverRequest/resolved') {
          final id = CodexRequestId.tryParse(message.params['requestId']);
          final threadId = _requestString(message.params, const ['threadId']);
          if (id != null && threadId.isNotEmpty) {
            for (final prompt in _approvalQueueFor(envelope.key, threadId)) {
              if (prompt.requestId == id.wireValue.toString() &&
                  prompt.requestIdIsString == id.isString) {
                _removeApproval(envelope.key, prompt);
              }
            }
            _syncVisibleApprovals(envelope.key);
          }
          return;
        }
        final before = state;
        final routedMessage = _withResolvedNotificationThreadId(message);
        final threadMetadata = _notificationMap(routedMessage.params['thread']);
        final eventThreadId = _notificationThreadId(routedMessage);
        if (threadMetadata != null &&
            eventThreadId.isNotEmpty &&
            _notificationString(threadMetadata, const [
                  'id',
                  'threadId',
                  'thread_id',
                ]) ==
                eventThreadId) {
          _subAgentThreadRegistry.rememberSource(
            envelope.key,
            eventThreadId,
            CodexPayloadParser.threadSource(threadMetadata),
          );
          final source = _notificationMap(threadMetadata['source']);
          final subAgent = _notificationMap(
            source?['subAgent'] ?? source?['sub_agent'],
          );
          final spawn = _notificationMap(
            subAgent?['thread_spawn'] ?? subAgent?['threadSpawn'],
          );
          _rememberSubAgentParent(
            envelope.key,
            eventThreadId,
            _notificationString(threadMetadata, const [
              'parentThreadId',
              'parent_thread_id',
            ]).ifEmpty(
              () => _notificationString(spawn, const [
                'parent_thread_id',
                'parentThreadId',
              ]),
            ),
          );
        }
        if (const {
              'thread/archived',
              'thread/deleted',
              'thread/reverted',
              'thread/compacted',
            }.contains(message.method) &&
            eventThreadId.isNotEmpty) {
          final cached = _threadCaches[envelope.key]?.getStale(eventThreadId);
          _removeStoredThread(
            envelope.key,
            cached?.thread ?? AgentThread(id: eventThreadId),
          );
          _threadCaches[envelope.key]?.remove(eventThreadId);
        }
        if (_subAgentThreadRegistry.contains(envelope.key, eventThreadId)) {
          final turn = _notificationMap(routedMessage.params['turn']);
          final turnId = _notificationString(routedMessage.params, const [
            'turnId',
            'turn_id',
          ]).ifEmpty(() => _notificationString(turn, const ['id']));
          if (CodexPayloadParser.isInheritedSubAgentTurn(
            turnId,
            subAgentThreadId: eventThreadId,
            inheritedTurnIds:
                _inheritedSubAgentTurns[threadPreferenceKey(
                  envelope.key.profileId,
                  envelope.key.agent,
                  eventThreadId,
                )] ??
                const <String>{},
          )) {
            return;
          }
        }
        if (routedMessage.method == 'item/started' ||
            routedMessage.method == 'item/completed') {
          final item = _notificationMap(routedMessage.params['item']);
          if (item != null &&
              ((item['type'] == 'subAgentActivity' &&
                      item['kind'] == 'started') ||
                  (item['type'] == 'collabAgentToolCall' &&
                      item['tool'] == 'spawnAgent'))) {
            _rememberSpawnedAgents(
              envelope.key,
              eventThreadId,
              CodexPayloadParser.parseItems(item, turnId: ''),
            );
          }
        }
        if (publishCompletion) {
          _observeRequestUsage(envelope.key, routedMessage, eventThreadId);
        }
        // Delayed server timing enriches one usage record only. Replaying its
        // old counters through the timeline reducer would regress the ring.
        if (routedMessage.method == 'thread/requestMetrics/updated') return;
        if (!_applyChildSubAgentLifecycle(envelope.key, routedMessage)) return;
        final resumeBuffer = _resumeNotificationBuffers[envelope.key];
        final buffered = resumeBuffer?.offer(routedMessage) ?? false;
        if (publishCompletion) {
          _publishTurnCompletionIfNeeded(envelope.key, routedMessage, before);
        }
        if (buffered) return;
        if (!_notificationTargetsVisibleThread(envelope.key, routedMessage)) {
          _applyBackgroundAgentNotification(envelope.key, routedMessage);
          return;
        }
        final reduced = reduceCodexNotification(state, routedMessage);
        if (identical(before, reduced)) return;
        final lists = Map<AgentConnectionKey, List<AgentThread>>.of(
          state.agentThreadLists,
        );
        if (reduced.threads != before.threads) {
          lists[envelope.key] = reduced.threads;
        }
        state = reduced.copyWith(
          timeline: reduced.activeThread == null
              ? reduced.timeline
              : _isolateSubAgentTimeline(
                  envelope.key,
                  reduced.activeThread!,
                  reduced.timeline,
                ),
          agentThreadLists: Map.unmodifiable(lists),
          threads: _isActiveKey(envelope.key) ? reduced.threads : state.threads,
          submitting: reduced.running ? false : reduced.submitting,
        );
        final activeThread = state.activeThread;
        if (activeThread != null &&
            (routedMessage.method == 'thread/goal/updated' ||
                routedMessage.method == 'thread/goal/cleared')) {
          final storageKey = threadPreferenceKey(
            envelope.key.profileId,
            envelope.key.agent,
            activeThread.id,
          );
          final goal = state.activeGoal;
          if (goal == null) {
            _threadGoals.remove(storageKey);
          } else {
            _threadGoals[storageKey] = goal;
          }
        }
        if (activeThread != null &&
            (reduced.timeline != before.timeline ||
                reduced.activeThread != before.activeThread ||
                reduced.activeTurnId != before.activeTurnId ||
                reduced.running != before.running ||
                reduced.tokenUsage != before.tokenUsage)) {
          final cache = _threadCaches.putIfAbsent(
            envelope.key,
            ThreadSessionCache.new,
          );
          cache.put(
            activeThread,
            state.timeline,
            nextTurnsCursor: state.olderTurnsCursor,
            tokenUsage: state.tokenUsage,
          );
          if (routedMessage.method == 'turn/completed') {
            _saveStoredThread(envelope.key, activeThread.id);
          }
        }
        if (routedMessage.method == 'turn/started' ||
            routedMessage.method == 'turn/completed' ||
            routedMessage.method == 'thread/status/changed') {
          final timing = state.turnTiming;
          if (timing != null) {
            unawaited(
              _persist(
                (stored) => stored.copyWith(
                  completedTurnTimings: {
                    ...stored.completedTurnTimings,
                    threadPreferenceKey(
                      envelope.key.profileId,
                      envelope.key.agent,
                      timing.threadId,
                    ): timing,
                  },
                ),
              ),
            );
          }
        }
      case RemoteAgentServerRequest(:final message):
        final parsedPrompt = _approvalPromptFromRequest(message);
        if (parsedPrompt == null) {
          if (active) {
            state = state.copyWith(
              diagnostic: '${envelope.key.agent.label} 请求了移动端暂不支持的操作',
            );
          }
          return;
        }
        final prompt = _bindApprovalToActiveThread(envelope.key, parsedPrompt);
        _enqueueApproval(envelope.key, prompt);
        if (_approvalBelongsToActiveThread(envelope.key, prompt)) {
          _syncVisibleApprovals(envelope.key, threadId: state.activeThread?.id);
        }
    }
  }

  void _publishTurnCompletionIfNeeded(
    AgentConnectionKey key,
    CodexRpcNotification message,
    AppUiState before,
  ) {
    if (!_isCompletionNotification(message)) return;
    final params = message.params;
    final turn = _notificationMap(params['turn']);
    final threadObject = _notificationMap(params['thread']);
    final threadId =
        _notificationString(params, const ['threadId', 'thread_id'])
            .ifEmpty(
              () => _notificationString(turn, const ['threadId', 'thread_id']),
            )
            .ifEmpty(
              () => _notificationString(threadObject, const [
                'id',
                'threadId',
                'thread_id',
              ]),
            );
    if (threadId.isEmpty) return;

    final listedThread = before.agentThreadLists[key]?.firstWhereOrNull(
      (thread) => thread.id == threadId,
    );
    final activeCandidate = before.activeThread;
    final activeThread = _isActiveKey(key) && activeCandidate?.id == threadId
        ? activeCandidate
        : null;
    final thread = listedThread ?? activeThread;
    final matchingWireThread =
        _notificationString(threadObject, const [
              'id',
              'threadId',
              'thread_id',
            ]) ==
            threadId
        ? threadObject
        : null;
    // Matching inline metadata was registered before lifecycle routing.
    if (key.agent == AgentKind.codex &&
        _subAgentThreadRegistry.roleOf(key, threadId) == ThreadRole.unknown) {
      _subAgentThreadRegistry.rememberSource(
        key,
        threadId,
        thread?.source ?? '',
      );
    }
    if (_subAgentThreadRegistry.contains(key, threadId) ||
        (key.agent != AgentKind.codex &&
            isSubAgentThreadSource(
              (thread?.source ?? '').ifEmpty(
                () => _notificationString(threadObject, const ['source']),
              ),
            ))) {
      return;
    }

    final profile = before.profiles.firstWhereOrNull(
      (candidate) => candidate.id == key.profileId,
    );
    if (profile == null) return;
    final listedTurnId = thread?.activeTurnId ?? '';
    final turnId = _notificationString(turn, const ['id', 'turnId', 'turn_id'])
        .ifEmpty(() => _notificationString(params, const ['turnId', 'turn_id']))
        .ifEmpty(() => listedTurnId)
        .ifEmpty(() => activeThread != null ? before.activeTurnId ?? '' : '');
    final completion = TurnCompletion(
      profileId: key.profileId,
      agent: key.agent,
      profileName: profile.name.trim().isEmpty ? profile.host : profile.name,
      threadId: threadId,
      turnId: turnId,
      threadTitle:
          thread?.title ??
          _notificationString(matchingWireThread, const ['title', 'name']),
      threadPreview: thread?.preview ?? '',
    );
    if (key.agent == AgentKind.codex &&
        _subAgentThreadRegistry.roleOf(key, threadId) == ThreadRole.unknown) {
      _verifyCompletionThread(key, completion);
      return;
    }
    _emitTurnCompletion(completion);
  }

  void _verifyCompletionThread(AgentConnectionKey key, TurnCompletion event) {
    if (_agents.states[key]?.phase != ConnectionPhase.connected ||
        event.threadId.length > 512 ||
        event.turnId.length > 512) {
      return;
    }
    final check = (
      key,
      event.threadId,
      _agents.generation(key),
      _agents.remoteGeneration(key),
    );
    final pending = _pendingCompletionChecks[check];
    if (pending != null) {
      if (pending.length < 16) pending.putIfAbsent(event.turnId, () => event);
      return;
    }
    if (_pendingCompletionChecks.length >= 32) return;
    _pendingCompletionChecks[check] = {event.turnId: event};
    unawaited(_resolveCompletionThread(check));
  }

  Future<void> _resolveCompletionThread(
    (AgentConnectionKey, String, int, int?) check,
  ) async {
    final (key, threadId, generation, remoteGeneration) = check;
    try {
      final metadata = await _agents.readThreadMetadata(key, threadId);
      if (!mounted ||
          metadata == null ||
          metadata.id != threadId ||
          _agents.states[key]?.phase != ConnectionPhase.connected ||
          !_agents.isCurrentGeneration(key, generation) ||
          _agents.remoteGeneration(key) != remoteGeneration) {
        return;
      }
      final metadataRole = threadRoleFromSource(metadata.source);
      if (_subAgentThreadRegistry.roleOf(key, threadId) == ThreadRole.unknown) {
        _subAgentThreadRegistry.rememberSource(key, threadId, metadata.source);
      }
      if (metadataRole == ThreadRole.child ||
          _subAgentThreadRegistry.roleOf(key, threadId) != ThreadRole.root) {
        return;
      }
      for (final event in _pendingCompletionChecks[check]!.values) {
        _emitTurnCompletion(
          TurnCompletion(
            profileId: event.profileId,
            agent: event.agent,
            profileName: event.profileName,
            threadId: threadId,
            turnId: event.turnId,
            threadTitle: event.threadTitle.ifEmpty(() => metadata.title),
            threadPreview: event.threadPreview.ifEmpty(() => metadata.preview),
          ),
        );
      }
    } catch (_) {
      // A notification is best effort. Never claim the writer or read the
      // conversation history just to decide whether to notify.
    } finally {
      _pendingCompletionChecks.remove(check);
    }
  }

  void _emitTurnCompletion(TurnCompletion completion) {
    if (!_turnCompletionController.isClosed &&
        _turnCompletionDeduplicator.shouldPublish(completion)) {
      _turnCompletionController.add(completion);
    }
  }

  void _rememberListedThreadRoles(
    AgentConnectionKey key,
    List<AgentThread> threads,
  ) {
    for (final thread in threads) {
      _subAgentThreadRegistry.rememberSource(key, thread.id, thread.source);
    }
  }

  void _rememberSpawnedAgents(
    AgentConnectionKey key,
    String ownerId,
    List<TimelineEntry> timeline,
  ) {
    for (final entry in timeline) {
      if (entry.kind == TimelineKind.subAgent &&
          entry.subAgentThreadId != ownerId &&
          (entry.subAgentActivity == 'spawnAgent' ||
              entry.subAgentActivity == 'started')) {
        _rememberSubAgentParent(
          key,
          entry.subAgentThreadId,
          ownerId,
          fromSpawn: true,
        );
      }
    }
  }

  void _applyBackgroundAgentNotification(
    AgentConnectionKey key,
    CodexRpcNotification message,
  ) {
    final laneThreads = state.agentThreadLists[key] ?? const <AgentThread>[];
    final threadId = _notificationThreadId(message);
    if (threadId.isEmpty) return;
    final cache = _threadCaches[key];
    final cached = cache?.getStale(threadId);
    final listedThread = laneThreads.firstWhereOrNull(
      (thread) => thread.id == threadId,
    );
    final seedThread = cached?.thread ?? listedThread;
    if (seedThread == null) return;
    final base = AppUiState(
      // Supplying a work surface makes the pure reducer apply timeline and
      // token updates to the cached thread while leaving the visible lane
      // state untouched below.
      screen: AppScreen.work,
      threads: laneThreads,
      activeThread: seedThread,
      timeline: _isolateSubAgentTimeline(
        key,
        seedThread,
        cached?.timeline ?? const <TimelineEntry>[],
      ),
      olderTurnsCursor: cached?.nextTurnsCursor,
      activeTurnId: seedThread.activeTurnId,
      running: _threadIsRunning(seedThread),
      tokenUsage: cache?.contextUsage(threadId) ?? cached?.tokenUsage,
    );
    final reduced = reduceCodexNotification(base, message);
    final changedThreads = !identical(reduced.threads, laneThreads);
    final changedSession =
        reduced.activeThread != base.activeThread ||
        !identical(reduced.timeline, base.timeline) ||
        reduced.olderTurnsCursor != base.olderTurnsCursor ||
        reduced.tokenUsage != base.tokenUsage;
    final goalEvent =
        message.method == 'thread/goal/updated' ||
        message.method == 'thread/goal/cleared';
    if (!changedThreads && !changedSession && !goalEvent) return;
    final reducedThread =
        reduced.activeThread ??
        reduced.threads.firstWhereOrNull((thread) => thread.id == threadId);
    if (changedThreads) {
      final lists = Map<AgentConnectionKey, List<AgentThread>>.of(
        state.agentThreadLists,
      )..[key] = reduced.threads;
      state = state.copyWith(
        agentThreadLists: Map.unmodifiable(lists),
        threads: _isActiveKey(key) ? reduced.threads : state.threads,
      );
    }
    if (changedSession && reducedThread != null) {
      final nextCache =
          cache ?? _threadCaches.putIfAbsent(key, ThreadSessionCache.new);
      nextCache.put(
        reducedThread,
        _isolateSubAgentTimeline(key, reducedThread, reduced.timeline),
        nextTurnsCursor: reduced.olderTurnsCursor,
        tokenUsage: reduced.tokenUsage,
      );
      if (message.method == 'turn/completed') _saveStoredThread(key, threadId);
    }
    if (message.method == 'thread/goal/updated') {
      final goal = reduced.activeGoal;
      if (goal != null) {
        _threadGoals[threadPreferenceKey(key.profileId, key.agent, threadId)] =
            goal;
      }
    } else if (message.method == 'thread/goal/cleared') {
      _threadGoals.remove(
        threadPreferenceKey(key.profileId, key.agent, threadId),
      );
    }
  }

  bool _applyChildSubAgentLifecycle(
    AgentConnectionKey key,
    CodexRpcNotification message,
  ) {
    final childThreadId = _notificationThreadId(message);
    final terminalStatus = _subAgentTerminalStatusFromCompletion(message);
    final started =
        message.method == 'turn/started' ||
        (message.method == 'thread/status/changed' &&
            _threadStatusIndicatesRunning(
              _notificationStatus(message.params['status']),
            ));
    if (childThreadId.isEmpty || (!started && terminalStatus == null)) {
      return true;
    }
    final turn = _notificationMap(message.params['turn']);
    final turnId = _notificationString(turn, const ['id', 'turnId', 'turn_id'])
        .ifEmpty(
          () => _notificationString(message.params, const [
            'turnId',
            'turn_id',
            'activeTurnId',
            'active_turn_id',
          ]),
        );
    if (childThreadId.length > 512 || turnId.length > 512) return true;
    final storageKey = threadPreferenceKey(
      key.profileId,
      key.agent,
      childThreadId,
    );
    var tracked = _subAgentTurns.remove(storageKey);
    final cachedActiveTurn = _threadCaches[key]
        ?.getStale(childThreadId)
        ?.thread
        .activeTurnId;
    final visibleActiveTurn = _isActiveThread(key, childThreadId)
        ? state.activeTurnId
        : null;
    final knownActiveTurn = visibleActiveTurn ?? cachedActiveTurn;
    if (tracked == null && knownActiveTurn?.isNotEmpty == true) {
      tracked = _SubAgentTurnState(knownActiveTurn!);
    }
    if (tracked != null) _rememberSubAgentTurn(storageKey, tracked);
    final isChild = _subAgentThreadRegistry.contains(key, childThreadId);
    if (started && turnId.isNotEmpty) {
      if (tracked?.retiredTurnIds.contains(turnId) == true ||
          (tracked?.turnId == turnId && tracked!.terminal)) {
        return !isChild;
      }
      if (tracked == null) {
        tracked = _SubAgentTurnState(turnId);
        _rememberSubAgentTurn(storageKey, tracked);
      } else if (tracked.turnId != turnId) {
        tracked.start(turnId);
      }
    } else if (terminalStatus != null) {
      if (tracked != null &&
          ((turnId.isNotEmpty && tracked.turnId != turnId) ||
              (turnId.isEmpty && !tracked.terminal))) {
        return !isChild;
      }
      if (turnId.isNotEmpty) {
        tracked ??= _SubAgentTurnState(turnId);
        tracked.terminal = true;
        _rememberSubAgentTurn(storageKey, tracked);
      }
    }
    if (!isChild || (started && turnId.isEmpty)) return true;
    final status = started ? 'running' : terminalStatus!;

    var visibleTimelineChanged = false;
    if (_isActiveKey(key)) {
      final timeline = _withSubAgentStatus(
        state.timeline,
        childThreadId,
        status,
        allowRestart: started,
      );
      if (!identical(timeline, state.timeline)) {
        visibleTimelineChanged = true;
        state = state.copyWith(timeline: timeline);
      }
    }

    final cache = _threadCaches[key];
    cache?.updateSubAgentStatus(childThreadId, status, allowRestart: started);
    if (visibleTimelineChanged && state.activeThread != null) {
      (cache ?? _threadCaches.putIfAbsent(key, ThreadSessionCache.new)).put(
        state.activeThread!,
        state.timeline,
        nextTurnsCursor: state.olderTurnsCursor,
        tokenUsage: state.tokenUsage,
      );
    }
    return true;
  }

  void _rememberSubAgentTurn(String key, _SubAgentTurnState value) {
    _subAgentTurns.remove(key);
    _subAgentTurns[key] = value;
    while (_subAgentTurns.length > 512) {
      _subAgentTurns.remove(_subAgentTurns.keys.first);
    }
  }

  void _showConfigNoticeOnce(String profileId, String message) {
    if (!_configNotices.hasListener) return;
    final profile = state.profiles.firstWhereOrNull((p) => p.id == profileId);
    if (profile == null) return;
    final digest = codexConfigNoticeDigest(message);
    final lastDigest =
        _pendingConfigNoticeDigests[profileId] ??
        _stored.codexConfigNoticeDigests[profileId];
    if (lastDigest == digest) return;

    // Reserve synchronously: initialize and resume can deliver identical
    // warnings before the secure-store write has even started.
    _pendingConfigNoticeDigests[profileId] = digest;
    _configNotices.add(message);
    unawaited(
      _persist((stored) {
        final current = stored.profiles.firstWhereOrNull(
          (p) => p.id == profileId,
        );
        if (current == null ||
            !current.hasSameConnectionIdentity(profile) ||
            _pendingConfigNoticeDigests[profileId] != digest) {
          return stored;
        }
        final digests = Map.of(stored.codexConfigNoticeDigests)
          ..remove(profileId)
          ..[profileId] = digest;
        return stored.copyWith(codexConfigNoticeDigests: digests);
      }).whenComplete(() {
        if (_pendingConfigNoticeDigests[profileId] == digest) {
          _pendingConfigNoticeDigests.remove(profileId);
        }
      }),
    );
  }

  bool _notificationTargetsVisibleThread(
    AgentConnectionKey key,
    CodexRpcNotification message,
  ) {
    if (!_isActiveKey(key) ||
        (state.screen != AppScreen.work &&
            state.screen != AppScreen.agentWork)) {
      return false;
    }
    final activeThreadId = state.activeThread?.id.trim() ?? '';
    if (activeThreadId.isEmpty) return false;
    final threadId = _notificationThreadId(message);
    return threadId.isEmpty || threadId == activeThreadId;
  }

  bool _isApiModelOptionsRequestCurrent(
    int requestId,
    AgentConnectionKey key,
    int generation,
  ) =>
      mounted &&
      _apiModelOptionsRequestId == requestId &&
      _isActiveKey(key) &&
      _agents.isCurrentGeneration(key, generation);

  void _updateProfileModelCatalog(
    String profileId,
    AgentKind agent,
    AgentModelSettings Function(AgentModelSettings current) transform, {
    bool scheduleSync = true,
  }) {
    final profile = state.profiles.firstWhereOrNull(
      (candidate) => candidate.id == profileId,
    );
    if (profile == null) return;
    final key = AgentConnectionKey(profileId: profileId, agent: agent);
    final previousSettings = normalizeAgentModelSettings(
      agent,
      profile.modelSettings(agent),
    );
    final updatedSettings = normalizeAgentModelSettings(
      agent,
      transform(previousSettings),
    );
    final updatedProfile = profile.withModelSettings(agent, updatedSettings);
    final remoteModels =
        _remoteModelsByLane[key] ??
        (state.agentModelLists[key] ?? const <AgentModel>[])
            .where((model) => !model.isCustom)
            .toList(growable: false);
    final catalog = buildModelCatalog(
      remoteModels,
      updatedSettings.customModels,
      <String>{
        ...updatedSettings.hiddenModelIds,
        if (agent == AgentKind.openCode)
          ..._pendingManagedModelRemovals(updatedSettings),
      },
      customReasoningEfforts: _customModelReasoningEfforts(agent),
      cataloglessEfforts: standardReasoningEfforts(agent),
    );
    final profiles = state.profiles
        .map(
          (candidate) => candidate.id == profileId ? updatedProfile : candidate,
        )
        .toList(growable: false);
    final modelLists = Map<AgentConnectionKey, List<AgentModel>>.of(
      state.agentModelLists,
    )..[key] = catalog;
    final active = _isActiveKey(key);
    final selectedIsAvailable =
        state.selectedModel?.trim().isNotEmpty == true &&
        catalog.any(
          (model) =>
              model.id.trim() == state.selectedModel!.trim() ||
              modelWireName(model) == state.selectedModel!.trim(),
        );
    final fallback = resolveModelSelection(
      catalog,
      updatedSettings.preferredModel,
      updatedSettings.preferredEffort,
      agent: agent,
    );
    state = state.copyWith(
      profiles: profiles,
      agentModelLists: Map<AgentConnectionKey, List<AgentModel>>.unmodifiable(
        modelLists,
      ),
      models: active ? catalog : state.models,
      selectedModel: active && !selectedIsAvailable
          ? fallback.model
          : state.selectedModel,
      selectedEffort: active && !selectedIsAvailable
          ? fallback.effort
          : _effortAfterCatalogChange(key, catalog, updatedSettings),
      error: null,
    );
    _connections.registerProfile(updatedProfile);
    _agents.registerProfile(updatedProfile);
    unawaited(
      _persist(
        (stored) => stored.copyWith(
          profiles: stored.profiles
              .map(
                (candidate) =>
                    candidate.id == profileId ? updatedProfile : candidate,
              )
              .toList(growable: false),
        ),
      ),
    );
    if (scheduleSync &&
        agent == AgentKind.openCode &&
        (previousSettings.customModels != updatedSettings.customModels ||
            previousSettings.managedModelIds !=
                updatedSettings.managedModelIds)) {
      _scheduleCustomModelSync(profileId, agent);
    }
  }

  List<String> _pendingManagedModelRemovals(AgentModelSettings settings) {
    final currentIds = settings.customModels
        .map((model) => model.modelId.trim())
        .where((id) => id.isNotEmpty)
        .toSet();
    return settings.managedModelIds
        .map((id) => id.trim())
        .where((id) => id.isNotEmpty && !currentIds.contains(id))
        .toSet()
        .toList(growable: false);
  }

  void _scheduleCustomModelSync(
    String profileId,
    AgentKind agent, {
    bool immediate = false,
  }) {
    if (!mounted || agent != AgentKind.openCode) return;
    final key = AgentConnectionKey(profileId: profileId, agent: agent);
    final revision = (_customModelSyncRevisions[key] ?? 0) + 1;
    _customModelSyncRevisions[key] = revision;
    _customModelSyncTimers.remove(key)?.cancel();
    late final Timer timer;
    timer = Timer(immediate ? Duration.zero : _customModelSyncDebounce, () {
      if (identical(_customModelSyncTimers[key], timer)) {
        _customModelSyncTimers.remove(key);
      }
      unawaited(
        _syncCustomModelsNow(
          profileId,
          agent,
          expectedRevision: revision,
          requireConnected: false,
        ).catchError((Object error, StackTrace stack) {
          _diagnostics.warn(
            'Models',
            'sync_failed profile=$profileId agent=${agent.label}',
            error,
            stack,
          );
        }),
      );
    });
    _customModelSyncTimers[key] = timer;
  }

  Future<void> _syncCustomModelsNow(
    String profileId,
    AgentKind agent, {
    int? expectedRevision,
    required bool requireConnected,
  }) async {
    if (!mounted || agent != AgentKind.openCode) return;
    final key = AgentConnectionKey(profileId: profileId, agent: agent);
    final lock = _customModelSyncLocks.putIfAbsent(key, Lock.new);
    await lock.synchronized(() async {
      final profile = state.profiles.firstWhereOrNull(
        (candidate) => candidate.id == profileId,
      );
      if (profile == null) return;
      final settings = normalizeAgentModelSettings(
        agent,
        profile.modelSettings(agent),
      );
      final removals = _pendingManagedModelRemovals(settings);
      if (settings.customModels.isEmpty && removals.isEmpty) return;
      if (_agents.states[key]?.phase != ConnectionPhase.connected) {
        if (requireConnected) {
          throw StateError('OpenCode 连接已断开，无法同步模型');
        }
        return;
      }
      _diagnostics.info(
        'Models',
        'sync_start profile=$profileId agent=${agent.label} '
            'models=${settings.customModels.length} removals=${removals.length}',
      );
      await _agents.syncCustomModels(
        key,
        profile,
        definitions: settings.customModels,
        removedModelIds: removals,
      );
      if (!mounted ||
          (expectedRevision != null &&
              _customModelSyncRevisions[key] != expectedRevision)) {
        return;
      }
      _clearSyncedModelTombstones(profileId, agent, removals);
      _diagnostics.info(
        'Models',
        'sync_success profile=$profileId agent=${agent.label}',
      );
    });
  }

  void _clearSyncedModelTombstones(
    String profileId,
    AgentKind agent,
    List<String> syncedIds,
  ) {
    if (!mounted || syncedIds.isEmpty) return;
    final key = AgentConnectionKey(profileId: profileId, agent: agent);
    final synced = syncedIds.toSet();
    final remoteModels = _remoteModelsByLane[key];
    if (remoteModels != null) {
      _remoteModelsByLane[key] = List<AgentModel>.unmodifiable(
        remoteModels.where(
          (model) =>
              !synced.contains(model.id) &&
              !synced.contains(modelWireName(model)),
        ),
      );
    }
    _updateProfileModelCatalog(profileId, agent, (settings) {
      final currentIds = settings.customModels
          .map((model) => model.modelId)
          .toSet();
      return settings.copyWith(
        managedModelIds: settings.managedModelIds
            .where((id) => !synced.contains(id) || currentIds.contains(id))
            .toList(growable: false),
      );
    }, scheduleSync: false);
  }

  void _cancelCustomModelSync(String profileId) {
    final keys = _customModelSyncTimers.keys
        .where((key) => key.profileId == profileId)
        .toList(growable: false);
    for (final key in keys) {
      _customModelSyncTimers.remove(key)?.cancel();
      _customModelSyncRevisions.remove(key);
    }
  }

  Future<void> _persist(
    StoredProfiles Function(StoredProfiles stored) update,
  ) async {
    await _initialization;
    await _persistenceLock.synchronized(() async {
      final next = normalizeStoredProfiles(update(_stored));
      _stored = next;
      try {
        await _store.save(next);
      } catch (error) {
        _setError(error, '保存配置失败');
      }
    });
  }

  Future<void> _ensureInitialized() async {
    await _initialization;
    if (!mounted) throw StateError('应用控制器已经关闭');
  }

  AgentCapabilities _connectedCapabilities(AgentConnectionKey key) =>
      _agents.states[key]?.phase == ConnectionPhase.connected
      ? _agents.capabilities(key)
      : AgentCapabilities.none;

  ServerProfile _normalizeProfile(ServerProfile profile) {
    if (isLocalWindowsProfile(profile)) {
      return localWindowsProfile(existing: profile);
    }
    if (profile.host.trim().isEmpty) throw StateError('服务器地址不能为空');
    if (profile.port < 1 || profile.port > 65535) {
      throw StateError('SSH 端口必须在 1 到 65535 之间');
    }
    return profile.copyWith(
      id: profile.id.trim().isEmpty ? newProfile().id : profile.id.trim(),
      name: profile.name.trim().isEmpty ? '我的服务器' : profile.name.trim(),
      host: profile.host.trim(),
      username: profile.username.trim().isEmpty
          ? 'root'
          : profile.username.trim(),
      codexVersion: _normalizedCodexVersion(profile.codexVersion),
      openCodeVersion: _normalizedOpenCodeVersion(profile.openCodeVersion),
      claudeCodeVersion: _normalizedClaudeCodeVersion(
        profile.claudeCodeVersion,
      ),
    );
  }

  String _agentVersion(ServerProfile profile, AgentKind agent) =>
      switch (agent) {
        AgentKind.codex => profile.codexVersion,
        AgentKind.openCode => profile.openCodeVersion,
        AgentKind.claudeCode => profile.claudeCodeVersion,
      };

  String _normalizedCodexVersion(String value) {
    final version = value.trim();
    if (version.isEmpty) return defaultCodexVersion;
    try {
      return RemoteBootstrap.validateCodexVersion(version);
    } on ArgumentError {
      return defaultCodexVersion;
    }
  }

  String _normalizedOpenCodeVersion(String value) {
    final version = value.trim();
    if (version.isEmpty) return defaultOpenCodeVersion;
    try {
      return OpenCodeBootstrap.validateVersion(version);
    } on ArgumentError {
      return defaultOpenCodeVersion;
    }
  }

  String _normalizedClaudeCodeVersion(String value) {
    final version = value.trim();
    if (version.isEmpty) return defaultClaudeCodeVersion;
    try {
      return ClaudeCodeBootstrap.validateVersion(version);
    } on ArgumentError {
      return defaultClaudeCodeVersion;
    }
  }

  void _setError(Object error, String fallback) {
    if (!mounted) return;
    _diagnostics.warn('AppError', 'operation_failed fallback=$fallback', error);
    state = state.copyWith(loading: false, error: _message(error, fallback));
  }

  @override
  void dispose() {
    _messageQueues.clear();
    _invalidateThreadTitles((_) => true);
    for (final profileId in _retainedHostConnections.toList()) {
      _invalidateConnectionRecovery(profileId);
    }
    _retainedHostConnections.clear();
    _retainedAgentConnections.clear();
    _threadSearchTimer?.cancel();
    _draftPersistTimer?.cancel();
    _stopExternallyOwnedRefresh();
    _agentThreadNextCursors.clear();
    _agentThreadCursorSearches.clear();
    _agentThreadPageRequests.clear();
    _agentLoadRevisions.clear();
    _modelLoadRequests.clear();
    _threadTotals.clear();
    _lastReturnRefresh.clear();
    for (final timer in _customModelSyncTimers.values) {
      timer.cancel();
    }
    _customModelSyncTimers.clear();
    _resumeNotificationBuffers.clear();
    unawaited(_connectionSubscription.cancel());
    unawaited(_serverMetricsSubscription.cancel());
    unawaited(_agentConnectionSubscription.cancel());
    unawaited(_agentEventSubscription.cancel());
    unawaited(_turnCompletionController.close());
    unawaited(_configNotices.close());
    if (_ownsAgentConnections) unawaited(_agents.close());
    super.dispose();
  }
}

const int maxSubAgentNavigationDepth = 8;
const List<Duration> _defaultReconnectDelays = <Duration>[
  Duration.zero,
  Duration(seconds: 1),
  Duration(seconds: 2),
  Duration(seconds: 5),
  Duration(seconds: 10),
  Duration(seconds: 30),
  Duration(seconds: 60),
];
const int _maxSessionSnapshotEntries = 512;
const int _maxSessionSnapshotWeightChars = 2 * 1024 * 1024;
const Duration _customModelSyncDebounce = Duration(milliseconds: 350);

/// 自定义模型没有上游元数据，但只要能选就该能设思考强度。
List<String> Function(String) _customModelReasoningEfforts(AgentKind agent) =>
    switch (agent) {
      AgentKind.openCode => openCodeReasoningEfforts,
      AgentKind.claudeCode => claudeCodeReasoningEfforts,
      AgentKind.codex => _noModelReasoningEfforts,
    };

List<String> _noModelReasoningEfforts(String _) => const <String>[];

class _ThreadOpenRequest {
  const _ThreadOpenRequest(this.generation, this.future);

  final int generation;
  final Future<void> future;
}

class _SubAgentNavigationFrame {
  const _SubAgentNavigationFrame({
    required this.snapshot,
    required this.screen,
  });

  final _SessionSnapshot snapshot;
  final AppScreen screen;
}

class _SessionSnapshot {
  const _SessionSnapshot({
    required this.threads,
    required this.threadSearch,
    required this.models,
    required this.selectedModel,
    required this.selectedEffort,
    required this.activeThread,
    required this.activeAgentName,
    required this.activeGoal,
    required this.timeline,
    required this.olderTurnsCursor,
    required this.activeTurnId,
    required this.running,
    required this.turnTiming,
    required this.submitting,
    required this.loading,
    required this.aggregateDiff,
    required this.tokenUsage,
    required this.attachments,
    required this.composerClearNonce,
    required this.composerDraft,
    required this.workspaceCurrentPath,
    required this.workspaceParentPath,
    required this.workspaceDirectories,
    required this.workspaceError,
    required this.approval,
    required this.approvalQueue,
    required this.error,
    required this.diagnostic,
  });

  final List<AgentThread> threads;
  final String threadSearch;
  final List<AgentModel> models;
  final String? selectedModel;
  final String? selectedEffort;
  final AgentThread? activeThread;
  final String? activeAgentName;
  final ThreadGoal? activeGoal;
  final List<TimelineEntry> timeline;
  final String? olderTurnsCursor;
  final String? activeTurnId;
  final bool running;
  final TurnTiming? turnTiming;
  final bool submitting;
  final bool loading;
  final String aggregateDiff;
  final TokenUsage? tokenUsage;
  final List<PendingAttachment> attachments;
  final int composerClearNonce;
  final String composerDraft;
  final String workspaceCurrentPath;
  final String? workspaceParentPath;
  final List<RemoteDirectory> workspaceDirectories;
  final String? workspaceError;
  final ApprovalPrompt? approval;
  final List<ApprovalPrompt> approvalQueue;
  final String? error;
  final String? diagnostic;

  factory _SessionSnapshot.capture(AppUiState state) {
    final bounded = _boundSessionTimeline(state.timeline);
    return _SessionSnapshot(
      threads: state.threads,
      threadSearch: state.threadSearch,
      models: state.models,
      selectedModel: state.selectedModel,
      selectedEffort: state.selectedEffort,
      activeThread: state.activeThread,
      activeAgentName: state.activeAgentName,
      activeGoal: state.activeGoal,
      timeline: bounded.timeline,
      olderTurnsCursor: bounded.truncated ? null : state.olderTurnsCursor,
      activeTurnId: state.activeTurnId,
      running: state.running,
      turnTiming: state.turnTiming,
      submitting: false,
      loading: false,
      aggregateDiff: state.aggregateDiff,
      tokenUsage: state.tokenUsage,
      attachments: List<PendingAttachment>.unmodifiable(state.attachments),
      composerClearNonce: state.composerClearNonce,
      composerDraft: state.composerDraft,
      workspaceCurrentPath: state.workspaceCurrentPath,
      workspaceParentPath: state.workspaceParentPath,
      workspaceDirectories: List<RemoteDirectory>.unmodifiable(
        state.workspaceDirectories,
      ),
      workspaceError: state.workspaceError,
      approval: state.approval,
      approvalQueue: List<ApprovalPrompt>.unmodifiable(state.approvalQueue),
      error: state.error,
      diagnostic: state.diagnostic,
    );
  }
}

class _BoundedSessionTimeline {
  const _BoundedSessionTimeline(this.timeline, this.truncated);

  final List<TimelineEntry> timeline;
  final bool truncated;
}

_BoundedSessionTimeline _boundSessionTimeline(List<TimelineEntry> timeline) {
  if (timeline.length <= _maxSessionSnapshotEntries &&
      estimateTimelineWeightChars(timeline) <= _maxSessionSnapshotWeightChars) {
    return _BoundedSessionTimeline(
      List<TimelineEntry>.unmodifiable(timeline),
      false,
    );
  }
  final newest = <TimelineEntry>[];
  var weight = 0;
  for (
    var index = timeline.length - 1;
    index >= 0 && newest.length < _maxSessionSnapshotEntries;
    index--
  ) {
    final entry = timeline[index];
    final entryWeight = estimateTimelineWeightChars([entry]);
    if (entryWeight > _maxSessionSnapshotWeightChars - weight) break;
    newest.add(entry);
    weight += entryWeight;
  }
  return _BoundedSessionTimeline(
    List<TimelineEntry>.unmodifiable(newest.reversed),
    true,
  );
}

int? _subAgentThreadCreatedAt(AgentThread thread) {
  if (!isSubAgentThreadSource(thread.source) || thread.createdAt <= 0) {
    return null;
  }
  return thread.createdAt;
}

Map<String, ServerMetrics> _connectedServerMetrics(
  Map<String, ServerMetrics> metrics,
  Map<String, ConnectionState> connections, [
  Set<String>? retainedProfileIds,
]) => Map.unmodifiable(
  Map.fromEntries(
    metrics.entries.where(
      (entry) =>
          connections[entry.key]?.phase == ConnectionPhase.connected ||
          retainedProfileIds?.contains(entry.key) == true,
    ),
  ),
);

List<AgentThread> _mergeListedThreads(
  List<AgentThread> current,
  List<AgentThread> nextPage,
) {
  final providers = nextPage
      .map((thread) => thread.modelProvider.trim())
      .where((provider) => provider.isNotEmpty)
      .toSet();
  final retainedCurrent = providers.isEmpty
      ? current
      : current.where(
          (thread) => providers.contains(thread.modelProvider.trim()),
        );
  final merged = <AgentThread>[];
  final indexes = <String, int>{};
  for (final thread in retainedCurrent) {
    final id = thread.id.trim();
    final identity = id.isNotEmpty
        ? id
        : '${thread.title}\u0000${thread.cwd}\u0000${thread.createdAt}';
    if (indexes.containsKey(identity)) continue;
    indexes[identity] = merged.length;
    merged.add(thread);
  }
  for (final thread in nextPage) {
    final id = thread.id.trim();
    final identity = id.isNotEmpty
        ? id
        : '${thread.title}\u0000${thread.cwd}\u0000${thread.createdAt}';
    final existingIndex = indexes[identity];
    if (existingIndex == null) {
      indexes[identity] = merged.length;
      merged.add(thread);
    } else {
      // Fresh timestamps can move a thread ahead of the previously loaded page.
      merged[existingIndex] = thread;
    }
  }
  return threadsByUpdatedAt(merged);
}

String _defaultAgentProvider(AgentKind agent) => switch (agent) {
  AgentKind.codex => 'openai',
  AgentKind.openCode => openCodeManagedProviderId,
  AgentKind.claudeCode => 'anthropic',
};

bool _preserveThreadsAfterSettingsSave({
  required AgentKind agent,
  required AgentGlobalSettings currentSettings,
  required bool preserveCurrentProvider,
}) {
  final defaultProvider = _defaultAgentProvider(agent);
  final currentProvider = currentSettings.modelProvider.trim().isEmpty
      ? defaultProvider
      : currentSettings.modelProvider.trim();
  final nextProvider = preserveCurrentProvider
      ? currentProvider
      : defaultProvider;
  return currentProvider == nextProvider;
}

Map<String, ServerMetrics> _withoutServerMetrics(
  Map<String, ServerMetrics> metrics,
  String profileId,
) => Map.unmodifiable(
  Map.fromEntries(metrics.entries.where((entry) => entry.key != profileId)),
);

class _AgentProfileData {
  const _AgentProfileData({
    required this.threadLists,
    required this.modelLists,
    required this.loadingStates,
  });

  final Map<AgentConnectionKey, List<AgentThread>> threadLists;
  final Map<AgentConnectionKey, List<AgentModel>> modelLists;
  final Map<AgentConnectionKey, bool> loadingStates;
}

_AgentProfileData _withoutAgentProfileData(
  AppUiState state,
  String profileId,
) => _AgentProfileData(
  threadLists: Map.unmodifiable(
    Map.fromEntries(
      state.agentThreadLists.entries.where(
        (entry) => entry.key.profileId != profileId,
      ),
    ),
  ),
  modelLists: Map.unmodifiable(
    Map.fromEntries(
      state.agentModelLists.entries.where(
        (entry) => entry.key.profileId != profileId,
      ),
    ),
  ),
  loadingStates: Map.unmodifiable(
    Map.fromEntries(
      state.agentLoadingStates.entries.where(
        (entry) => entry.key.profileId != profileId,
      ),
    ),
  ),
);

String? _agentLoadDiagnostic(Object? threadError, Object? modelError) {
  final messages = <String>[
    if (threadError != null) _message(threadError, '读取会话失败'),
    if (modelError != null) _message(modelError, '读取模型失败'),
  ];
  return messages.isEmpty ? null : messages.join('；');
}

bool _threadIsRunning(AgentThread thread) {
  if (thread.activeTurnId?.trim().isNotEmpty ?? false) return true;
  return _threadStatusIndicatesRunning(thread.status);
}

bool _threadStatusIndicatesRunning(String status) {
  return switch (status.trim().toLowerCase()) {
    'active' || 'running' || 'working' || 'inprogress' || 'in_progress' => true,
    _ => false,
  };
}

bool _isNoActiveTurnInterruptError(Object error) {
  final message = error is CodexRpcException ? error.message : error.toString();
  return message.toLowerCase().contains('no active turn to interrupt');
}

String? _activeTimelineTurnId(List<TimelineEntry> timeline) {
  for (final entry in timeline.reversed) {
    if (entry.status == 'inProgress' && entry.turnId.isNotEmpty) {
      return entry.turnId;
    }
  }
  return null;
}

bool _canReuseTurnTiming(
  TurnTiming? timing,
  String threadId,
  String? activeTurnId,
) {
  if (timing == null ||
      timing.threadId != threadId ||
      timing.completedAtMillis != null) {
    return false;
  }
  final retainedTurnId = timing.turnId?.trim() ?? '';
  if (retainedTurnId.isEmpty) return true;
  final resumedTurnId = activeTurnId?.trim() ?? '';
  return resumedTurnId.isNotEmpty && retainedTurnId == resumedTurnId;
}

bool _completedTimingMatchesTurn(
  TurnTiming? timing,
  String threadId,
  String? activeTurnId,
) {
  if (timing == null || !timing.stopped) return false;
  return _finishedTimingMatchesTurn(timing, threadId, activeTurnId);
}

bool _finishedTimingMatchesTurn(
  TurnTiming? timing,
  String threadId,
  String? activeTurnId,
) {
  if (timing == null ||
      timing.completedAtMillis == null ||
      timing.threadId != threadId) {
    return false;
  }
  final completedTurnId = timing.turnId?.trim() ?? '';
  final resumedTurnId = activeTurnId?.trim() ?? '';
  return completedTurnId.isNotEmpty && completedTurnId == resumedTurnId;
}

bool _isCompletionNotification(CodexRpcNotification message) {
  if (message.method == 'turn/completed') {
    return true;
  }
  if (message.method != 'thread/status/changed') return false;
  final status = _notificationString(message.params, const [
    'status',
  ]).toLowerCase();
  return switch (status) {
    'idle' ||
    'completed' ||
    'complete' ||
    'failed' ||
    'error' ||
    'stopped' ||
    'interrupted' ||
    'cancelled' ||
    'canceled' => true,
    _ => false,
  };
}

String? _subAgentTerminalStatusFromCompletion(CodexRpcNotification message) {
  final method = message.method;
  final params = message.params;
  final turn = _notificationMap(params['turn']);
  final status = _notificationStatus(
    method == 'turn/completed'
        ? (turn == null ? null : turn['status'])
        : params['status'],
  ).toLowerCase();
  if (method == 'turn/completed') {
    return switch (status) {
      'interrupted' ||
      'stopped' ||
      'aborted' ||
      'cancelled' ||
      'canceled' => 'interrupted',
      'failed' || 'errored' || 'error' || 'systemerror' => 'errored',
      _ => 'completed',
    };
  }
  if (method != 'thread/status/changed') return null;
  return switch (status) {
    'idle' || 'completed' || 'complete' || 'done' => 'completed',
    'interrupted' ||
    'stopped' ||
    'aborted' ||
    'cancelled' ||
    'canceled' => 'interrupted',
    'failed' || 'errored' || 'error' || 'systemerror' => 'errored',
    _ => null,
  };
}

String _notificationStatus(Object? value) {
  if (value is String) return value.trim();
  return _notificationString(_notificationMap(value), const ['type', 'status']);
}

List<TimelineEntry> _withSubAgentStatus(
  List<TimelineEntry> timeline,
  String childThreadId,
  String status, {
  bool allowRestart = false,
}) {
  String? latestParentTurn;
  for (final entry in timeline.reversed) {
    if (entry.kind == TimelineKind.subAgent &&
        entry.subAgentThreadId == childThreadId) {
      latestParentTurn = entry.turnId;
      break;
    }
  }
  var changed = false;
  final result = timeline
      .map((entry) {
        if (entry.kind != TimelineKind.subAgent ||
            entry.subAgentThreadId != childThreadId ||
            entry.turnId != latestParentTurn) {
          return entry;
        }
        final currentStatus = entry.status.trim();
        final nextStatus =
            allowRestart && _isActiveSubAgentTimelineStatus(status)
            ? status
            : _mergeSubAgentTerminalStatus(currentStatus, status);
        if (nextStatus == currentStatus) return entry;
        changed = true;
        return entry.copyWith(status: nextStatus);
      })
      .toList(growable: false);
  return changed ? List<TimelineEntry>.unmodifiable(result) : timeline;
}

class _SubAgentTurnState {
  _SubAgentTurnState(this.turnId);

  String turnId;
  bool terminal = false;
  final LinkedHashSet<String> retiredTurnIds = LinkedHashSet();

  void start(String nextTurnId) {
    retiredTurnIds.add(turnId);
    while (retiredTurnIds.length > 8) {
      retiredTurnIds.remove(retiredTurnIds.first);
    }
    turnId = nextTurnId;
    terminal = false;
  }
}

String _mergeSubAgentTerminalStatus(String current, String next) {
  if (_isActiveSubAgentTimelineStatus(current)) return next;
  if (!_isTerminalSubAgentTimelineStatus(current) ||
      !_isTerminalSubAgentTimelineStatus(next)) {
    return current;
  }
  int rank(String status) => switch (status) {
    'completed' => 5,
    'errored' || 'failed' => 4,
    'interrupted' => 3,
    'shutdown' => 2,
    'notFound' => 1,
    _ => 0,
  };
  return rank(next) >= rank(current) ? next : current;
}

bool _isActiveSubAgentTimelineStatus(String status) => const <String>{
  'pendingInit',
  'running',
  'inProgress',
  'started',
  'interacted',
  'unknown',
}.contains(status);

bool _isTerminalSubAgentTimelineStatus(String status) => const <String>{
  'completed',
  'interrupted',
  'errored',
  'failed',
  'shutdown',
  'notFound',
}.contains(status);

Map<String, Object?>? _notificationMap(Object? value) {
  if (value is! Map) return null;
  final result = <String, Object?>{};
  for (final entry in value.entries) {
    if (entry.key is String) result[entry.key as String] = entry.value;
  }
  return result;
}

String _notificationThreadId(CodexRpcNotification message) {
  final params = message.params;
  return _notificationString(params, const ['threadId', 'thread_id'])
      .ifEmpty(
        () => _notificationString(_notificationMap(params['turn']), const [
          'threadId',
          'thread_id',
        ]),
      )
      .ifEmpty(
        () => _notificationString(_notificationMap(params['thread']), const [
          'id',
          'threadId',
          'thread_id',
        ]),
      );
}

CodexRpcNotification _withResolvedNotificationThreadId(
  CodexRpcNotification message,
) {
  final threadId = _notificationThreadId(message);
  if (threadId.isEmpty) return message;
  if (message.params['threadId'] == threadId) return message;
  final params = Map<String, Object?>.unmodifiable(<String, Object?>{
    ...message.params,
    'threadId': threadId,
  });
  return CodexRpcNotification(
    generation: message.generation,
    sequence: message.sequence,
    raw: Map<String, Object?>.unmodifiable(<String, Object?>{
      ...message.raw,
      'params': params,
    }),
    method: message.method,
    params: params,
    isKnown: message.isKnown,
  );
}

String _notificationString(Map<String, Object?>? value, List<String> keys) {
  if (value == null) return '';
  for (final key in keys) {
    final candidate = value[key];
    if (candidate is String && candidate.trim().isNotEmpty) {
      return candidate.trim();
    }
    if (candidate is num || candidate is bool) return candidate.toString();
  }
  return '';
}

// A projection without item bodies or a clipped response cannot certify
// that a missing continuation covers all older messages.
bool _canConfirmHistoryStart(AgentSession session) =>
    !session.possiblyClipped &&
    const {'full', 'items', 'cached'}.contains(session.itemsView);

final class ResumedTimelineMerge {
  const ResumedTimelineMerge({required this.timeline, this.nextCursor});

  final List<TimelineEntry> timeline;
  final String? nextCursor;
}

ResumedTimelineMerge reconcileResumedTimeline({
  required List<TimelineEntry>? cachedTimeline,
  required String? cachedNextCursor,
  bool cachedHistoryStartKnown = false,
  required List<TimelineEntry> refreshedTimeline,
  required String? refreshedNextCursor,
  List<String>? refreshedTurnIds,
  int? cachedThreadUpdatedAt,
  int? refreshedThreadUpdatedAt,
  String refreshedItemsView = 'full',
}) {
  // A resumed snapshot can contain the same user item more than once when a
  // connection is recovered while the previous snapshot is still being
  // replayed. Normalize both sides before matching; otherwise every formal
  // item id is treated as a new bubble and the cached copies accumulate.
  final (safeCache, safeRefresh) = protectCodexAnswerOverlaps(
    cachedTimeline ?? const [],
    refreshedTimeline,
  );
  final normalizedCachedTimeline = cachedTimeline == null
      ? null
      : _normalizeResumedTimeline(safeCache);
  final normalizedRefreshedTimeline = _normalizeResumedTimeline(safeRefresh);
  // Cached prefixes and expanded tool details may predate authoritative turn
  // completion. Refresh their *turn* metadata too, even if the item's body is
  // kept. A missing or inconsistent server status must not enable a fork.
  final refreshedStatuses = <String, String>{};
  for (final row in normalizedRefreshedTimeline) {
    if (row.turnId.isEmpty) continue;
    refreshedStatuses.update(
      row.turnId,
      (old) => old == row.turnStatus ? old : '',
      ifAbsent: () => row.turnStatus,
    );
  }
  TimelineEntry currentTurnStatus(TimelineEntry row) {
    final status = refreshedStatuses[row.turnId];
    return status == null || status == row.turnStatus
        ? row
        : row.copyWith(turnStatus: status);
  }

  if (refreshedItemsView == 'items') {
    // A page can begin halfway through a turn. Only an item overlap proves
    // which cached prefix is contiguous; a shared turn ID is not enough.
    final cached = normalizedCachedTimeline ?? const <TimelineEntry>[];
    final first = normalizedRefreshedTimeline.firstOrNull;
    final overlap = first == null
        ? -1
        : cached.indexWhere(
            (entry) => entry.id == first.id && entry.turnId == first.turnId,
          );
    // A common item proves where the tail starts, not that a cache built
    // from background notifications goes all the way back. Without a proven
    // boundary use the server page and its matching cursor as a pair.
    final preservePrefix =
        overlap > 0 &&
        refreshedNextCursor != null &&
        (cachedHistoryStartKnown ||
            cachedNextCursor?.startsWith('mobile-items-v1:') == true);
    final details = normalizedRefreshedTimeline.map((entry) {
      final previous = cached.firstWhereOrNull(
        (candidate) =>
            candidate.id == entry.id && candidate.turnId == entry.turnId,
      );
      if (entry.detailsItemId.isNotEmpty &&
          previous != null &&
          previous.detailsItemId.isEmpty &&
          previous.status == entry.status &&
          const {
            'completed',
            'failed',
            'interrupted',
            'cancelled',
            'canceled',
          }.contains(entry.status)) {
        return previous;
      }
      return entry;
    });
    return ResumedTimelineMerge(
      timeline: List.unmodifiable([
        if (preservePrefix) ...cached.take(overlap).map(currentTurnStatus),
        ...details.map(currentTurnStatus),
      ]),
      nextCursor: preservePrefix ? cachedNextCursor : refreshedNextCursor,
    );
  }
  final refreshedTurns =
      (refreshedTurnIds ??
              normalizedRefreshedTimeline
                  .map((entry) => entry.turnId)
                  .where((id) => id.isNotEmpty))
          .toSet();
  final overlapIndex =
      normalizedCachedTimeline?.indexWhere(
        (entry) => refreshedTurns.contains(entry.turnId),
      ) ??
      -1;
  final retainedPrefix = overlapIndex < 0
      ? const <TimelineEntry>[]
      : normalizedCachedTimeline!.take(overlapIndex).toList(growable: false);
  final refreshedDetails = overlapIndex < 0
      ? normalizedRefreshedTimeline
      : _mergeRefreshedTimeline(
          normalizedCachedTimeline!
              .skip(overlapIndex)
              .where((entry) => refreshedTurns.contains(entry.turnId))
              .toList(growable: false),
          normalizedRefreshedTimeline,
        );
  final revisionUnchanged =
      cachedThreadUpdatedAt != null &&
      refreshedThreadUpdatedAt != null &&
      cachedThreadUpdatedAt == refreshedThreadUpdatedAt;
  final cursorFamilyMatches =
      cachedNextCursor == null ||
      refreshedNextCursor == null ||
      cachedNextCursor.startsWith('mobile-items-v1:') ==
          refreshedNextCursor.startsWith('mobile-items-v1:');
  final cachedBoundaryUsable =
      (cachedNextCursor != null ||
          (cachedHistoryStartKnown && overlapIndex > 0) ||
          refreshedNextCursor == null) &&
      cursorFamilyMatches;
  final hasVerifiedOverlap =
      overlapIndex >= 0 && revisionUnchanged && cachedBoundaryUsable;
  // updatedAt changes during ordinary progress, not just history mutations.
  // An overlapping bounded page still proves its older cached prefix exists;
  // only cached turns after the server's latest turns must be discarded.
  final hasPagedOverlap = overlapIndex >= 0 && refreshedNextCursor != null;
  final unchangedSummary =
      normalizedCachedTimeline != null &&
      revisionUnchanged &&
      cachedBoundaryUsable &&
      refreshedItemsView == 'summary';
  final unchangedNotLoaded =
      cachedTimeline != null &&
      revisionUnchanged &&
      cachedBoundaryUsable &&
      refreshedItemsView == 'notLoaded';
  final unchangedEmptyPage =
      normalizedCachedTimeline != null &&
      normalizedRefreshedTimeline.isEmpty &&
      cachedNextCursor == refreshedNextCursor &&
      revisionUnchanged;

  final List<TimelineEntry> timeline;
  if (unchangedNotLoaded || unchangedEmptyPage) {
    timeline = normalizedCachedTimeline!;
  } else if (unchangedSummary) {
    timeline = _mergeRefreshedTimeline(
      normalizedCachedTimeline,
      normalizedRefreshedTimeline,
    );
  } else if (hasVerifiedOverlap || hasPagedOverlap) {
    timeline = <TimelineEntry>[...retainedPrefix, ...refreshedDetails];
  } else if (overlapIndex >= 0) {
    timeline = refreshedDetails;
  } else {
    timeline = normalizedRefreshedTimeline;
  }
  final retainCursor =
      hasVerifiedOverlap ||
      unchangedSummary ||
      unchangedNotLoaded ||
      unchangedEmptyPage;
  return ResumedTimelineMerge(
    timeline: List<TimelineEntry>.unmodifiable(
      _normalizeResumedTimeline(timeline).map(currentTurnStatus),
    ),
    nextCursor: retainCursor ? cachedNextCursor : refreshedNextCursor,
  );
}

List<TimelineEntry> _normalizeResumedTimeline(List<TimelineEntry> entries) {
  final result = <TimelineEntry>[];
  final identityIndexes = <(String, TimelineKind, String), int>{};
  final userIndexes = <(String, String, String), int>{};
  for (final entry in entries) {
    final identity = _timelineIdentity(entry);
    final existingIdentityIndex = identityIndexes[identity];
    if (existingIdentityIndex != null) {
      result[existingIdentityIndex] = mergeCodexTimelineEntry(
        result[existingIdentityIndex],
        entry,
      );
      continue;
    }
    if (entry.kind == TimelineKind.userMessage) {
      final semanticKey = (
        entry.turnId,
        entry.text.trim(),
        _timelineAttachmentKey(entry),
      );
      final existingUserIndex = _findResumedUserIndex(
        result,
        entry,
        userIndexes,
      );
      if (existingUserIndex != null) {
        final merged = mergeCodexTimelineEntry(
          result[existingUserIndex],
          entry,
        );
        // Prefer the authoritative server id over a local optimistic id.
        result[existingUserIndex] = merged;
        identityIndexes[identity] = existingUserIndex;
        continue;
      }
      userIndexes[semanticKey] = result.length;
    }
    identityIndexes[identity] = result.length;
    result.add(entry);
  }
  return List<TimelineEntry>.unmodifiable(result);
}

int? _findResumedUserIndex(
  List<TimelineEntry> entries,
  TimelineEntry incoming,
  Map<(String, String, String), int> indexed,
) {
  final key = (
    incoming.turnId,
    incoming.text.trim(),
    _timelineAttachmentKey(incoming),
  );
  final exact = indexed[key];
  if (exact != null) return exact;
  for (var index = entries.length - 1; index >= 0; index -= 1) {
    final candidate = entries[index];
    if (candidate.kind != TimelineKind.userMessage ||
        candidate.text.trim() != incoming.text.trim() ||
        _timelineAttachmentKey(candidate) != _timelineAttachmentKey(incoming)) {
      continue;
    }
    final sameTurn =
        candidate.turnId.isNotEmpty &&
        incoming.turnId.isNotEmpty &&
        candidate.turnId == incoming.turnId;
    final unresolvedTurn = candidate.turnId.isEmpty && incoming.turnId.isEmpty;
    final optimisticPair =
        candidate.id.startsWith('local-user-') ||
        incoming.id.startsWith('local-user-');
    if (sameTurn || unresolvedTurn || optimisticPair) return index;
  }
  return null;
}

String _timelineAttachmentKey(TimelineEntry entry) {
  final keys = entry.attachments.map((attachment) {
    final remotePath = attachment.remotePath.trim();
    // Text attachments are sent as inline text and the server therefore
    // cannot echo the temporary upload path. Their stable identity is the
    // filename; images and binary files remain path based so two different
    // uploads with the same name are never collapsed.
    final identity = attachment.mimeType == 'text/plain'
        ? 'name:${attachment.name.trim()}'
        : remotePath.isNotEmpty
        ? 'path:$remotePath'
        : 'name:${attachment.name.trim()}';
    if (identity.startsWith('path:')) return identity;
    final mimeType = attachment.mimeType.startsWith('image/')
        ? 'image/*'
        : attachment.mimeType;
    return '$identity|$mimeType';
  }).toList()..sort();
  return keys.join(';;');
}

List<TimelineEntry> _mergeRefreshedTimeline(
  List<TimelineEntry> cached,
  List<TimelineEntry> refreshed,
) {
  final matches = <int, int>{};
  final cachedByRefreshed = <int, int>{};
  final consumed = <int>{};
  final cachedCommandIdCounts = _commandIdCounts(cached);
  final refreshedCommandIdCounts = _commandIdCounts(refreshed);
  var minimumRefreshedIndex = 0;
  for (var cachedIndex = 0; cachedIndex < cached.length; cachedIndex += 1) {
    final cachedEntry = cached[cachedIndex];
    var refreshedIndex = -1;
    var matchedCommandGlobally = false;
    final commandIdIsUnique =
        cachedEntry.kind == TimelineKind.command &&
        cachedEntry.id.isNotEmpty &&
        cachedCommandIdCounts[cachedEntry.id] == 1 &&
        refreshedCommandIdCounts[cachedEntry.id] == 1;
    // A live turn can receive a command after its final answer, while a fresh
    // snapshot places that command at its original wire position. Commands
    // have stable item ids, so match them across the whole page before the
    // ordered fallback; otherwise the cached row is retained and the server
    // row is appended a second time.
    if (commandIdIsUnique) {
      for (var index = 0; index < refreshed.length; index += 1) {
        if (!consumed.contains(index) &&
            _timelineIdentity(refreshed[index]) ==
                _timelineIdentity(cachedEntry)) {
          refreshedIndex = index;
          matchedCommandGlobally = true;
          break;
        }
      }
      if (refreshedIndex < 0) {
        for (var index = 0; index < refreshed.length; index += 1) {
          if (!consumed.contains(index) &&
              _sameStableCommandIdentity(
                cachedEntry,
                refreshed[index],
                commandIdIsUnique: true,
              )) {
            refreshedIndex = index;
            matchedCommandGlobally = true;
            break;
          }
        }
      }
    }
    // Stable identities remain valid even when an older client cached a row
    // at the wrong position. Search the whole snapshot to repair that order.
    for (var index = 0; index < refreshed.length; index += 1) {
      if (refreshedIndex >= 0) break;
      if (!consumed.contains(index) &&
          _timelineIdentity(refreshed[index]) ==
              _timelineIdentity(cachedEntry)) {
        refreshedIndex = index;
        break;
      }
    }
    if (refreshedIndex < 0) {
      for (
        var index = minimumRefreshedIndex;
        index < refreshed.length;
        index += 1
      ) {
        if (!consumed.contains(index) &&
            _sameResumedTimelineItem(
              cachedEntry,
              refreshed[index],
              commandIdIsUnique: commandIdIsUnique,
            )) {
          refreshedIndex = index;
          break;
        }
      }
    }
    if (refreshedIndex < 0) continue;
    matches[cachedIndex] = refreshedIndex;
    cachedByRefreshed[refreshedIndex] = cachedIndex;
    consumed.add(refreshedIndex);
    if (!matchedCommandGlobally && refreshedIndex >= minimumRefreshedIndex) {
      minimumRefreshedIndex = refreshedIndex + 1;
    }
  }

  // Preserve cache-only details at their next known anchor. A trailing segment
  // stays immediately after its last anchor, ahead of genuinely new output.
  // Every refreshed row (not only matched rows) must retain server order.
  final cacheSegments = <int, List<TimelineEntry>>{};
  var segment = <TimelineEntry>[];
  var trailingPosition = 0;
  for (var cachedIndex = 0; cachedIndex < cached.length; cachedIndex += 1) {
    final anchor = matches[cachedIndex];
    if (anchor == null) {
      segment.add(cached[cachedIndex]);
    } else {
      (cacheSegments[anchor] ??= []).addAll(segment);
      segment = [];
      trailingPosition = anchor + 1;
    }
  }
  (cacheSegments[trailingPosition] ??= []).addAll(segment);
  final result = <TimelineEntry>[];
  for (var index = 0; index <= refreshed.length; index += 1) {
    result.addAll(cacheSegments[index] ?? const []);
    if (index == refreshed.length) break;
    final cachedIndex = cachedByRefreshed[index];
    result.add(
      cachedIndex == null
          ? refreshed[index]
          : mergeCodexTimelineEntry(cached[cachedIndex], refreshed[index]),
    );
  }
  return result;
}

bool _sameResumedTimelineItem(
  TimelineEntry cached,
  TimelineEntry refreshed, {
  bool commandIdIsUnique = false,
}) {
  if (cached.kind != refreshed.kind) {
    return false;
  }
  if (_sameStableCommandIdentity(
    cached,
    refreshed,
    commandIdIsUnique: commandIdIsUnique,
  )) {
    return true;
  }
  if ((cached.turnId.isNotEmpty &&
      refreshed.turnId.isNotEmpty &&
      cached.turnId != refreshed.turnId)) {
    return false;
  }
  if (cached.kind == TimelineKind.userMessage &&
      cached.id.startsWith('local-user-')) {
    return findMatchingOptimisticUserTimelineEntry(
          <TimelineEntry>[cached],
          refreshed,
          allowEmptyContent: false,
        ) ==
        0;
  }
  return switch (cached.kind) {
    TimelineKind.agentMessage || TimelineKind.plan =>
      cached.text.trim().isNotEmpty &&
          cached.text.trim() == refreshed.text.trim(),
    TimelineKind.reasoning =>
      cached.reasoningSummary.isNotEmpty || cached.reasoningContent.isNotEmpty
          ? _sameStringList(
                  cached.reasoningSummary,
                  refreshed.reasoningSummary,
                ) &&
                _sameStringList(
                  cached.reasoningContent,
                  refreshed.reasoningContent,
                )
          : cached.text.trim().isNotEmpty &&
                cached.text.trim() == refreshed.text.trim(),
    TimelineKind.command =>
      cached.command.trim().isNotEmpty &&
          cached.command.trim() == refreshed.command.trim() &&
          (cached.cwd.trim().isEmpty ||
              refreshed.cwd.trim().isEmpty ||
              cached.cwd.trim() == refreshed.cwd.trim()),
    _ => false,
  };
}

bool _sameStableCommandIdentity(
  TimelineEntry cached,
  TimelineEntry refreshed, {
  required bool commandIdIsUnique,
}) {
  if (cached.kind != TimelineKind.command ||
      refreshed.kind != TimelineKind.command ||
      !commandIdIsUnique ||
      cached.id.isEmpty ||
      cached.id != refreshed.id ||
      cached.turnId == refreshed.turnId) {
    return false;
  }
  final cachedCommand = cached.command.trim();
  final refreshedCommand = refreshed.command.trim();
  if (cachedCommand.isNotEmpty &&
      refreshedCommand.isNotEmpty &&
      cachedCommand != refreshedCommand) {
    return false;
  }
  final cachedCwd = cached.cwd.trim();
  final refreshedCwd = refreshed.cwd.trim();
  return cachedCwd.isEmpty || refreshedCwd.isEmpty || cachedCwd == refreshedCwd;
}

Map<String, int> _commandIdCounts(List<TimelineEntry> entries) {
  final counts = <String, int>{};
  for (final entry in entries) {
    if (entry.kind != TimelineKind.command || entry.id.isEmpty) continue;
    counts[entry.id] = (counts[entry.id] ?? 0) + 1;
  }
  return counts;
}

bool _sameStringList(List<String> left, List<String> right) {
  if (left.length != right.length) return false;
  for (var index = 0; index < left.length; index += 1) {
    if (left[index].trim() != right[index].trim()) return false;
  }
  return true;
}

(String, TimelineKind, String) _timelineIdentity(TimelineEntry entry) =>
    (entry.turnId, entry.kind, entry.id);

int? _knownRevision(int? value) => value != null && value > 0 ? value : null;

List<TimelineEntry> _markLegacyCompactionNotices(
  List<TimelineEntry> timeline,
) => List<TimelineEntry>.unmodifiable(
  timeline.map((entry) {
    // Snapshots written before compaction status was persisted contain the
    // successful text with no way to tell that it came from an older turn.
    // Mark it while the cache is being painted; the next server snapshot can
    // then replace it with the authoritative item status.
    if (entry.kind == TimelineKind.notice && entry.text.trim() == '上下文已压缩') {
      return entry.copyWith(text: '历史：上下文已压缩');
    }
    return entry;
  }),
);

Map<AgentConnectionKey, List<AgentThread>> _replaceLaneThread(
  Map<AgentConnectionKey, List<AgentThread>> source,
  AgentConnectionKey key,
  AgentThread thread,
) {
  final lane = source[key] ?? const <AgentThread>[];
  final index = lane.indexWhere((candidate) => candidate.id == thread.id);
  final updated = index < 0
      ? <AgentThread>[thread, ...lane]
      : <AgentThread>[...lane.take(index), thread, ...lane.skip(index + 1)];
  final result = Map<AgentConnectionKey, List<AgentThread>>.of(source)
    ..[key] = List<AgentThread>.unmodifiable(updated);
  return Map<AgentConnectionKey, List<AgentThread>>.unmodifiable(result);
}

Map<String, V> _withoutMapKey<V>(Map<String, V> source, String key) {
  if (!source.containsKey(key)) return source;
  final result = Map<String, V>.of(source)..remove(key);
  return Map<String, V>.unmodifiable(result);
}

StoredProfiles _removeProfileScopedData(
  StoredProfiles stored,
  String profileId,
) => stored.copyWith(
  codexConfigNoticeDigests: _withoutMapKey(
    stored.codexConfigNoticeDigests,
    profileId,
  ),
  composerDrafts: _withoutProfileEntries(stored.composerDrafts, profileId),
  threadModelPreferences: _withoutProfileEntries(
    stored.threadModelPreferences,
    profileId,
  ),
  completedTurnTimings: _withoutProfileEntries(
    stored.completedTurnTimings,
    profileId,
  ),
);

Map<String, V> _withoutProfileEntries<V>(
  Map<String, V> values,
  String profileId,
) {
  final prefix = '$profileId\u0000';
  return Map<String, V>.unmodifiable(
    Map<String, V>.fromEntries(
      values.entries.where((entry) => !entry.key.startsWith(prefix)),
    ),
  );
}

String _message(Object error, String fallback) {
  final message = error
      .toString()
      .replaceFirst(RegExp(r'^[^:]+:\s*'), '')
      .trim();
  return message.isEmpty ? fallback : message;
}

String _agentSettingsTestReason(AgentConnectionTestResult result) {
  if (result.successful) return 'success';
  final message = result.message;
  if (message.contains('API 密钥后再测试')) return 'missing_api_key';
  if (message.contains('测试模型后再测试')) return 'missing_test_model';
  if (message.contains('无法解析 API 域名')) return 'dns';
  if (message.contains('无法连接 API 服务端口')) return 'connect';
  if (message.contains('连接 API 服务超时')) return 'timeout';
  if (message.contains('TLS')) return 'tls';
  if (message.contains('API 密钥无效')) return 'unauthorized';
  if (message.contains('API 服务返回异常')) return 'http_error';
  if (message.contains('未安装 curl')) return 'curl_unavailable';
  return 'rejected';
}

extension _StringFallback on String {
  String ifEmpty(String Function() fallback) => isEmpty ? fallback() : this;
}

ApprovalPrompt? _approvalPromptFromRequest(CodexServerRequest request) {
  final params = request.params;
  final method = request.method;
  final kind = switch (method) {
    'item/commandExecution/requestApproval' ||
    'execCommandApproval' => ApprovalKind.command,
    'item/fileChange/requestApproval' ||
    'applyPatchApproval' => ApprovalKind.fileChange,
    'item/permissions/requestApproval' ||
    'permissions/requestApproval' => ApprovalKind.permission,
    'item/tool/requestUserInput' ||
    'tool/requestUserInput' => ApprovalKind.userInput,
    _ => null,
  };
  if (kind == null) return null;
  final rawQuestions = _requestList(params['questions'], 16);
  final questions = rawQuestions
      .map(_requestMap)
      .whereType<Map<String, Object?>>()
      .map((question) {
        final options = _requestList(question['options'], 24)
            .map((value) {
              final object = _requestMap(value);
              final label = object == null
                  ? value is String
                        ? value
                        : ''
                  : _requestString(object, const ['label']);
              return label.trim().isEmpty
                  ? null
                  : InputOption(
                      label: _boundedRequest(label, 4096),
                      description: object == null
                          ? ''
                          : _boundedRequest(
                              _requestString(object, const ['description']),
                              16384,
                            ),
                    );
            })
            .whereType<InputOption>()
            .toList(growable: false);
        return InputQuestion(
          id: _boundedRequest(_requestString(question, const ['id']), 4096),
          header: _boundedRequest(
            _requestString(question, const ['header']),
            4096,
          ),
          question: _boundedRequest(
            _requestString(question, const ['question']),
            16384,
          ),
          options: options,
          isOther: question['isOther'] == true,
          isSecret: question['isSecret'] == true,
        );
      })
      .where((question) => question.id.isNotEmpty)
      .toList(growable: false);
  final firstQuestion = questions.firstOrNull;
  final rawDetail = _requestString(params, const ['reason', 'message']);
  final detail = kind == ApprovalKind.userInput
      ? firstQuestion?.question ?? rawDetail
      : rawDetail;
  return ApprovalPrompt(
    requestId: request.id.wireValue.toString(),
    requestIdIsString: request.id.isString,
    kind: kind,
    threadId: _requestString(params, const ['threadId', 'thread_id']),
    turnId: _requestString(params, const ['turnId', 'turn_id']),
    itemId: _requestString(params, const ['itemId', 'item_id']),
    title: switch (kind) {
      ApprovalKind.command => '批准执行命令',
      ApprovalKind.fileChange => '批准文件修改',
      ApprovalKind.permission => '批准额外权限',
      ApprovalKind.userInput =>
        firstQuestion?.header.isNotEmpty == true
            ? firstQuestion!.header
            : 'Codex 需要信息',
    },
    detail: detail.isNotEmpty
        ? detail
        : switch (kind) {
            ApprovalKind.command => 'Codex 请求执行以下命令',
            ApprovalKind.fileChange => 'Codex 请求写入工作区文件',
            ApprovalKind.permission => 'Codex 请求额外权限',
            ApprovalKind.userInput => 'Codex 需要你提供信息',
          },
    command: _requestString(params, const ['command']),
    cwd: _requestString(params, const ['cwd']),
    questions: questions,
  );
}

Map<String, Object?>? _requestMap(Object? value) {
  if (value is! Map) return null;
  final result = <String, Object?>{};
  for (final entry in value.entries.take(128)) {
    if (entry.key is String) result[entry.key as String] = entry.value;
  }
  return result;
}

List<Object?> _requestList(Object? value, int limit) {
  if (value is! List || limit < 1) return const <Object?>[];
  return value.take(limit).cast<Object?>().toList(growable: false);
}

String _boundedRequest(String value, int limit) =>
    value.length <= limit ? value : '${value.substring(0, limit - 8)}\n[已截断]';

String _requestString(Map<String, Object?> value, List<String> keys) {
  for (final key in keys) {
    final candidate = value[key];
    if (candidate is String) return candidate;
    if (candidate is num || candidate is bool) return candidate.toString();
  }
  return '';
}

List<ServerProfile> _moveServerBefore(
  List<ServerProfile> profiles,
  String profileId,
  String? beforeProfileId,
) {
  bool isRemote(ServerProfile profile) =>
      !isLocalLinuxProfile(profile) && !isLocalWindowsProfile(profile);
  if (profileId == beforeProfileId) return profiles;
  final remote = profiles.where(isRemote).toList();
  final oldIndex = remote.indexWhere((profile) => profile.id == profileId);
  if (oldIndex < 0) return profiles;
  final moved = remote.removeAt(oldIndex);
  final newIndex = beforeProfileId == null
      ? remote.length
      : remote.indexWhere((profile) => profile.id == beforeProfileId);
  if (newIndex < 0 || newIndex == oldIndex) return profiles;
  remote.insert(newIndex, moved);
  // Local runtime panels aren't part of the draggable list. Keep their stored
  // slots and reuse current profile objects, including any recently edited data.
  var index = 0;
  return List<ServerProfile>.unmodifiable([
    for (final profile in profiles)
      if (isRemote(profile)) remote[index++] else profile,
  ]);
}

extension _FirstWhereOrNull<T> on Iterable<T> {
  T? firstWhereOrNull(bool Function(T value) test) {
    for (final value in this) {
      if (test(value)) return value;
    }
    return null;
  }
}
